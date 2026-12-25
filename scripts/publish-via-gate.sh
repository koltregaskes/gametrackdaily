#!/usr/bin/env bash
# Publish the current HEAD commit to main through the release gate and all PR checks.
#
# main is protected by a required "release-gate" check, so a direct bot push
# is rejected (GH006). Instead this script:
#   1. Rebases onto current origin/main and propagates every git fetch, rebase,
#      rev-parse, and diff error fail-closed (distinguishing operational errors
#      from a genuine no-change tree).
#   2. Validates any existing open PR for bot/publish-<slug> before pushing,
#      requiring base == main, non-draft state, matching repository, and at most
#      one open PR.
#   3. Computes the fail-closed PR check inventory from .github/workflows/
#      (requiring unique 1-to-1 job and matrix-shard display names per workflow,
#      evaluating branches/paths/types filters, and rejecting broken YAML,
#      unsupported triggers such as pull_request_target, or empty diffs).
#   4. Pushes HEAD with --force-with-lease, approves only trusted action_required
#      workflow runs bound to this exact PR, repo, branch, base=main, and
#      EXPECTED_SHA when .github/workflows/ is untouched relative to origin/main.
#   5. Requires presence and conclusion == "success" for:
#        - every applicable PR workflow and its complete job/matrix inventory
#          (skipped allowed only for non-release-gate jobs explicitly named as
#          <workflow_path>#<job_name> in PUBLISH_GATE_ALLOWED_SKIP_JOBS, default
#          empty; neutral is never allowed),
#        - every configured mandatory external check-run named as
#          <app_slug>#<check_name> in PUBLISH_GATE_REQUIRED_EXTERNAL_CHECKS
#          (default empty), and
#        - every configured mandatory commit-status context named in
#          PUBLISH_GATE_REQUIRED_STATUS_CONTEXTS (default empty).
#      Evaluates head-wide every additional check-run (filter=latest, deduplicated
#      only by numeric check-run id so distinct same-named checks never conceal
#      failures) and commit status (deduplicated by context via numeric id) that
#      has registered on EXPECTED_SHA (coderabbitai#CodeRabbit is the sole
#      external check permitted to conclude skipped; unlisted external providers
#      that never register cannot be inferred unless configured above).
#   6. Re-verifies PR state, clean mergeability, and HEAD == EXPECTED_SHA
#      immediately before squash-merging locked to sha=${EXPECTED_SHA}.
#
# Usage: publish-via-gate.sh "<pr title>" <branch-slug>
# Requires: git, gh (GH_TOKEN), jq, python3, GITHUB_REPOSITORY.
set -euo pipefail

TITLE="${1:?usage: publish-via-gate.sh <title> <branch-slug>}"
SLUG="${2:?usage: publish-via-gate.sh <title> <branch-slug>}"
BRANCH="bot/publish-${SLUG}"
BASE_BRANCH="main"
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
OWNER="${GITHUB_REPOSITORY_OWNER:-${REPO%%/*}}"
DEADLINE_SECONDS="${PUBLISH_GATE_TIMEOUT_SECONDS:-1800}"
POLL_SECONDS="${PUBLISH_GATE_POLL_SECONDS:-20}"
SYNC_POLL_SECONDS="${PUBLISH_GATE_SYNC_POLL_SECONDS:-5}"
APPROVE_COOLDOWN_SECONDS="${PUBLISH_GATE_APPROVE_COOLDOWN_SECONDS:-60}"
ALLOWED_SKIP_WORKFLOW_JOBS="${PUBLISH_GATE_ALLOWED_SKIP_JOBS:-}"
REQUIRED_EXTERNAL_CHECKS="${PUBLISH_GATE_REQUIRED_EXTERNAL_CHECKS:-}"
REQUIRED_STATUS_CONTEXTS="${PUBLISH_GATE_REQUIRED_STATUS_CONTEXTS:-}"

WORKTREE_STATUS="$(git status --porcelain --untracked-files=no)"
if [ -n "${WORKTREE_STATUS}" ]; then
  echo "Refusing to publish with uncommitted changes." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
COOLDOWN_FILE="${TMP_DIR}/approve_cooldowns.tsv"
: > "${COOLDOWN_FILE}"

is_approval_cooling_down() {
  local run_id="$1"
  local now="$2"
  awk -v id="${run_id}" -v now="${now}" '$1 == id && $2 > now { found=1 } END { exit(found ? 0 : 1) }' "${COOLDOWN_FILE}"
}

record_approval_cooldown() {
  local run_id="$1"
  local expires_at="$2"
  printf '%s\t%s\n' "${run_id}" "${expires_at}" >> "${COOLDOWN_FILE}"
}

discover_expected_pr_workflows() {
  local event_type="$1"
  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required for fail-closed PR workflow discovery." >&2
    return 1
  fi
  GATE_WF_DIR=".github/workflows" \
  GATE_REQUIRE_CHANGED_FILES="1" \
  GATE_CHANGED_FILES_FILE="${TMP_DIR}/changed_files.txt" \
  GATE_BASE_BRANCH="${BASE_BRANCH}" \
  GATE_PR_EVENT_TYPE="${event_type}" \
  GATE_ALLOWED_SKIP_WORKFLOW_JOBS="${ALLOWED_SKIP_WORKFLOW_JOBS}" \
  GATE_REQUIRED_EXTERNAL_CHECKS="${REQUIRED_EXTERNAL_CHECKS}" \
  GATE_REQUIRED_STATUS_CONTEXTS="${REQUIRED_STATUS_CONTEXTS}" \
  python3 - <<'PY' || return 1
# BEGIN_DISCOVER_PY
import itertools, json, os, re, sys

try:
    import yaml as _pyyaml
except Exception:
    _pyyaml = None

if os.environ.get("GATE_FORCE_STDLIB_YAML") == "1":
    _pyyaml = None

QUOTE_STARTERS = {" ", "\t", ":", "-", "[", "{", ","}
FORBIDDEN_UNQUOTED_STARTERS = ("!", "&", "*", "%", "@", "`")

def parse_yaml_stdlib(text):
    if "\x00" in text:
        raise ValueError("NUL byte in YAML")
    raw_lines = text.splitlines()

    def strip_comment(s):
        in_sq = False
        in_dq = False
        esc = False
        for idx, ch in enumerate(s):
            if esc:
                esc = False
                continue
            if in_dq:
                if ch == "\\":
                    esc = True
                elif ch == '"':
                    in_dq = False
            elif in_sq:
                if ch == "'":
                    in_sq = False
            else:
                prev = s[idx - 1] if idx > 0 else " "
                if ch == '"' and prev in QUOTE_STARTERS:
                    in_dq = True
                elif ch == "'" and prev in QUOTE_STARTERS:
                    in_sq = True
                elif ch == "#" and (idx == 0 or s[idx - 1].isspace()):
                    return s[:idx].rstrip()
        if in_sq or in_dq:
            raise ValueError(f"unclosed quote in line: {s!r}")
        return s.rstrip()

    def parse_scalar(tok):
        tok = tok.strip()
        if not tok:
            return None
        if tok.startswith('"') and tok.endswith('"') and len(tok) >= 2:
            return bytes(tok[1:-1], "utf-8").decode("unicode_escape")
        if tok.startswith("'") and tok.endswith("'") and len(tok) >= 2:
            return tok[1:-1].replace("''", "'")
        if tok[0] in ('"', "'", "[", "]", "{", "}") or tok.startswith(FORBIDDEN_UNQUOTED_STARTERS):
            raise ValueError(f"malformed or unsupported YAML token: {tok!r}")
        low = tok.lower()
        if low == "true":
            return True
        if low == "false":
            return False
        if low in ("null", "~"):
            return None
        if tok.isdigit() or (tok.startswith("-") and tok[1:].isdigit()):
            return int(tok)
        return tok

    def split_flow_items(inner):
        items = []
        buf = []
        depth = 0
        in_sq = False
        in_dq = False
        esc = False
        for idx, ch in enumerate(inner):
            if esc:
                buf.append(ch)
                esc = False
                continue
            if in_dq:
                buf.append(ch)
                if ch == "\\":
                    esc = True
                elif ch == '"':
                    in_dq = False
                continue
            if in_sq:
                buf.append(ch)
                if ch == "'":
                    in_sq = False
                continue
            prev = inner[idx - 1] if idx > 0 else " "
            if ch == '"' and prev in QUOTE_STARTERS:
                in_dq = True
                buf.append(ch)
            elif ch == "'" and prev in QUOTE_STARTERS:
                in_sq = True
                buf.append(ch)
            elif ch in ("[", "{"):
                depth += 1
                buf.append(ch)
            elif ch in ("]", "}"):
                depth -= 1
                if depth < 0:
                    raise ValueError("unbalanced closing bracket")
                buf.append(ch)
            elif ch == "," and depth == 0:
                items.append("".join(buf).strip())
                buf = []
            else:
                buf.append(ch)
        if in_sq or in_dq or depth != 0:
            raise ValueError(f"unbalanced flow collection: {inner!r}")
        tail = "".join(buf).strip()
        if tail:
            items.append(tail)
        return items

    def split_key_val(s):
        in_sq = False
        in_dq = False
        esc = False
        for idx, ch in enumerate(s):
            if esc:
                esc = False
                continue
            if in_dq:
                if ch == "\\":
                    esc = True
                elif ch == '"':
                    in_dq = False
            elif in_sq:
                if ch == "'":
                    in_sq = False
            else:
                prev = s[idx - 1] if idx > 0 else " "
                if ch == '"' and prev in QUOTE_STARTERS:
                    in_dq = True
                elif ch == "'" and prev in QUOTE_STARTERS:
                    in_sq = True
                elif ch == ":" and (idx + 1 == len(s) or s[idx + 1].isspace()):
                    key = s[:idx].strip()
                    if not key or key == "<<":
                        raise ValueError(f"invalid or merge key in {s!r}")
                    return key, s[idx + 1:].strip()
        raise ValueError(f"expected mapping key:value in {s!r}")

    def parse_flow_or_scalar(val):
        val = val.strip()
        if val.startswith("["):
            if not val.endswith("]"):
                raise ValueError(f"unclosed flow sequence: {val!r}")
            inner = val[1:-1].strip()
            if not inner:
                return []
            return [parse_flow_or_scalar(x) for x in split_flow_items(inner)]
        if val.startswith("{"):
            if not val.endswith("}"):
                raise ValueError(f"unclosed flow mapping: {val!r}")
            inner = val[1:-1].strip()
            if not inner:
                return {}
            out = {}
            for part in split_flow_items(inner):
                k, v = split_key_val(part)
                if v == "":
                    raise ValueError(f"missing value in flow mapping: {part!r}")
                out[parse_scalar(k)] = parse_flow_or_scalar(v)
            return out
        return parse_scalar(val)

    tokens = []
    doc_ended = False
    i = 0
    n = len(raw_lines)
    while i < n:
        raw = raw_lines[i]
        lead = raw[:len(raw) - len(raw.lstrip())]
        if "\t" in lead:
            raise ValueError("tab indentation is invalid in YAML")
        cleaned = strip_comment(raw)
        if not cleaned.strip():
            i += 1
            continue
        stripped = cleaned.strip()
        if stripped == "---":
            if tokens:
                raise ValueError("multiple YAML documents are unsupported")
            i += 1
            continue
        if stripped == "...":
            doc_ended = True
            i += 1
            continue
        if doc_ended:
            raise ValueError("content after YAML document end marker")
        indent = len(cleaned) - len(cleaned.lstrip(" "))
        content = stripped
        tokens.append((indent, content, i + 1))

        val_candidate = ""
        has_scalar_val = False
        if content.startswith("- "):
            sub = content[2:].strip()
            if sub and sub[0] in ("|", ">") and all(c in "+-0123456789" for c in sub[1:]):
                val_candidate = sub
            else:
                try:
                    _, vc = split_key_val(sub)
                    val_candidate = vc
                    has_scalar_val = bool(vc) and not vc.startswith("[") and not vc.startswith("{")
                except ValueError:
                    has_scalar_val = True
        else:
            try:
                _, vc = split_key_val(content)
                val_candidate = vc
                has_scalar_val = bool(vc) and not vc.startswith("[") and not vc.startswith("{")
            except ValueError:
                pass

        if val_candidate and val_candidate[0] in ("|", ">") and all(c in "+-0123456789" for c in val_candidate[1:]):
            i += 1
            while i < n:
                braw = raw_lines[i]
                if not braw.strip():
                    i += 1
                    continue
                bind = len(braw) - len(braw.lstrip(" "))
                if bind <= indent:
                    break
                i += 1
            continue
        if has_scalar_val and not (val_candidate in (":",) or val_candidate.startswith(": ")) and not val_candidate.startswith(FORBIDDEN_UNQUOTED_STARTERS):
            j = i + 1
            while j < n:
                nraw = raw_lines[j]
                if "\t" in nraw[:len(nraw) - len(nraw.lstrip())]:
                    raise ValueError("tab indentation is invalid in YAML")
                nclean = strip_comment(nraw)
                if not nclean.strip():
                    j += 1
                    continue
                nind = len(nclean) - len(nclean.lstrip(" "))
                if nind <= indent:
                    break
                j += 1
            i = j
            continue
        i += 1

    if not tokens:
        return None

    pos = 0
    total = len(tokens)

    def parse_block(expected_indent):
        nonlocal pos
        if pos >= total:
            return None
        ind, content, _ = tokens[pos]
        if ind < expected_indent:
            return None
        if content == "-" or content.startswith("- "):
            return parse_seq(ind)
        return parse_map(ind)

    def parse_seq(seq_indent):
        nonlocal pos
        arr = []
        while pos < total:
            ind, content, lno = tokens[pos]
            if ind < seq_indent:
                break
            if ind > seq_indent:
                raise ValueError(f"unexpected indentation at line {lno}")
            if not (content == "-" or content.startswith("- ")):
                break
            rest = content[1:].strip()
            pos += 1
            if not rest:
                if pos < total and tokens[pos][0] > seq_indent:
                    arr.append(parse_block(tokens[pos][0]))
                else:
                    arr.append(None)
            elif rest[0] in ("|", ">") and all(c in "+-0123456789" for c in rest[1:]):
                arr.append("<block>")
            else:
                is_kv = False
                if not (rest.startswith('"') or rest.startswith("'") or rest.startswith("[") or rest.startswith("{")):
                    try:
                        k, v = split_key_val(rest)
                        is_kv = True
                    except ValueError:
                        is_kv = False
                if is_kv:
                    item_map = {}
                    k_parsed = parse_scalar(k)
                    if v == "":
                        if pos < total and tokens[pos][0] > seq_indent:
                            item_map[k_parsed] = parse_block(tokens[pos][0])
                        else:
                            item_map[k_parsed] = None
                    elif v[0] in ("|", ">") and all(c in "+-0123456789" for c in v[1:]):
                        item_map[k_parsed] = "<block>"
                    else:
                        if v == ":" or v.startswith(": "):
                            raise ValueError(f"invalid mapping value {v!r} at line {lno}")
                        item_map[k_parsed] = parse_flow_or_scalar(v)
                    if pos < total and tokens[pos][0] > seq_indent:
                        sub_indent = tokens[pos][0]
                        while pos < total and tokens[pos][0] == sub_indent and not (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")):
                            _, sc, slno = tokens[pos]
                            sk, sv = split_key_val(sc)
                            sk_p = parse_scalar(sk)
                            pos += 1
                            if sv == "":
                                if pos < total and tokens[pos][0] > sub_indent:
                                    item_map[sk_p] = parse_block(tokens[pos][0])
                                elif pos < total and tokens[pos][0] == sub_indent and (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")):
                                    item_map[sk_p] = parse_seq(sub_indent)
                                else:
                                    item_map[sk_p] = None
                            elif sv[0] in ("|", ">") and all(c in "+-0123456789" for c in sv[1:]):
                                item_map[sk_p] = "<block>"
                            else:
                                if sv == ":" or sv.startswith(": "):
                                    raise ValueError(f"invalid mapping value {sv!r} at line {slno}")
                                item_map[sk_p] = parse_flow_or_scalar(sv)
                    arr.append(item_map)
                else:
                    arr.append(parse_flow_or_scalar(rest))
        return arr

    def parse_map(map_indent):
        nonlocal pos
        mapping = {}
        while pos < total:
            ind, content, lno = tokens[pos]
            if ind < map_indent:
                break
            if ind > map_indent:
                raise ValueError(f"unexpected indentation at line {lno}: {content!r}")
            if content == "-" or content.startswith("- "):
                break
            k, v = split_key_val(content)
            k_parsed = parse_scalar(k)
            pos += 1
            if v == "":
                if pos < total and tokens[pos][0] > map_indent:
                    mapping[k_parsed] = parse_block(tokens[pos][0])
                elif pos < total and tokens[pos][0] == map_indent and (tokens[pos][1] == "-" or tokens[pos][1].startswith("- ")):
                    mapping[k_parsed] = parse_seq(map_indent)
                else:
                    mapping[k_parsed] = None
            elif v[0] in ("|", ">") and all(c in "+-0123456789" for c in v[1:]):
                mapping[k_parsed] = "<block>"
            else:
                if v == ":" or v.startswith(": "):
                    raise ValueError(f"invalid mapping value {v!r} at line {lno}")
                mapping[k_parsed] = parse_flow_or_scalar(v)
        return mapping

    res = parse_block(tokens[0][0])
    if pos != total:
        raise ValueError(f"unconsumed YAML content at line {tokens[pos][2]}")
    return res

def load_yaml_strict(raw_text):
    if _pyyaml is not None:
        return _pyyaml.safe_load(raw_text)
    return parse_yaml_stdlib(raw_text)

ALLOWED_PR_FILTER_KEYS = {"branches", "branches-ignore", "paths", "paths-ignore", "types"}
DEFAULT_PR_TYPES = {"opened", "synchronize", "reopened"}
ALLOWED_SKIP_EXTERNAL_CHECKS = [{"app": "coderabbitai", "name": "CodeRabbit"}]

def fail(msg):
    sys.stderr.write(f"workflow discovery error: {msg}\n")
    sys.exit(1)

def glob_to_regex(pattern):
    for unsupported in ("[", "]", "{", "}"):
        if unsupported in pattern:
            fail(f"unsupported glob metacharacter {unsupported!r} in pattern {pattern!r}")
    i = 0
    n = len(pattern)
    out = ["^"]
    while i < n:
        ch = pattern[i]
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                if i + 2 < n and pattern[i + 2] == "*":
                    fail(f"invalid '***' in glob pattern {pattern!r}")
                prev_ok = (i == 0) or (pattern[i - 1] == "/")
                next_ok = (i + 2 == n) or (pattern[i + 2] == "/")
                if not (prev_ok and next_ok):
                    fail(f"unsupported '**' placement in glob pattern {pattern!r}")
                if i == 0 and i + 2 < n and pattern[i + 2] == "/":
                    out.append("(?:.+/)?")
                    i += 3
                    continue
                out.append(".*")
                i += 2
                continue
            out.append("[^/]*")
            i += 1
        elif ch == "?":
            out.append("[^/]")
            i += 1
        elif ch == "/" and pattern[i:i + 4] == "/**/":
            out.append("/(?:.+/)?")
            i += 4
        else:
            out.append(re.escape(ch))
            i += 1
    out.append("$")
    return re.compile("".join(out))

def normalize_str_list(val, label):
    if isinstance(val, str) and val:
        return [val]
    if isinstance(val, list) and val and all(isinstance(x, str) and x for x in val):
        return val
    fail(f"invalid or empty filter list for {label}")

def eval_ordered_patterns(patterns, candidate):
    matched = False
    for raw in patterns:
        neg = False
        pat = raw
        if pat.startswith("!"):
            neg = True
            pat = pat[1:]
        elif pat.startswith("\\!"):
            pat = pat[1:]
        if pat.startswith("./"):
            pat = pat[2:]
        elif pat.startswith("/"):
            pat = pat.lstrip("/")
        if not pat:
            fail("empty glob pattern")
        rx = glob_to_regex(pat)
        if neg:
            if matched and rx.match(candidate):
                matched = False
        else:
            if rx.match(candidate):
                matched = True
    return matched

def fmt_matrix_val(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if v is None:
        return ""
    if isinstance(v, (int, float, str)):
        return str(v)
    fail(f"unsupported non-scalar matrix value: {v!r}")

def expand_workflow_jobs(wf_path, doc):
    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        fail(f"{wf_path} has no valid jobs mapping")
    required = []
    for job_id, job_cfg in jobs.items():
        if not isinstance(job_id, str) or not job_id.strip() or not isinstance(job_cfg, dict):
            fail(f"{wf_path} job {job_id!r} is invalid")
        if "uses" in job_cfg:
            fail(f"{wf_path} job {job_id} uses reusable workflow without static job inventory")
        strategy = job_cfg.get("strategy")
        matrix = None
        if strategy is not None:
            if not isinstance(strategy, dict):
                fail(f"{wf_path} job {job_id} has invalid strategy")
            matrix = strategy.get("matrix")
        raw_name = job_cfg.get("name")
        if raw_name is not None and (not isinstance(raw_name, str) or not raw_name.strip()):
            fail(f"{wf_path} job {job_id} has invalid or empty name")
        if matrix is None:
            final_name = raw_name if raw_name else job_id
            if "${{" in final_name:
                fail(f"{wf_path} job {job_id} has dynamic expression name {final_name!r}")
            required.append(final_name)
            continue
        if not isinstance(matrix, dict) or not matrix:
            fail(f"{wf_path} job {job_id} has dynamic or invalid matrix")
        axes = [k for k in matrix.keys() if k not in ("include", "exclude")]
        combos = []
        if axes:
            axis_lists = []
            for k in axes:
                vals = matrix[k]
                if not isinstance(vals, list) or not vals:
                    fail(f"{wf_path} job {job_id} matrix axis {k!r} is not a non-empty list")
                for item in vals:
                    if isinstance(item, str) and "${{" in item:
                        fail(f"{wf_path} job {job_id} matrix axis {k!r} uses expression")
                axis_lists.append(vals)
            for prod in itertools.product(*axis_lists):
                combos.append(dict(zip(axes, prod)))
        excludes = matrix.get("exclude")
        if excludes is not None:
            if not isinstance(excludes, list) or not all(isinstance(e, dict) for e in excludes):
                fail(f"{wf_path} job {job_id} has invalid matrix exclude")
            combos = [
                c for c in combos
                if not any(all(c.get(ek) == ev for ek, ev in exc.items()) for exc in excludes)
            ]
        includes = matrix.get("include")
        if includes is not None:
            if not isinstance(includes, list) or not all(isinstance(inc, dict) for inc in includes):
                fail(f"{wf_path} job {job_id} has invalid matrix include")
            for inc in includes:
                matched_existing = False
                if axes and all(k in inc for k in axes):
                    for c in combos:
                        if all(c.get(k) == inc[k] for k in axes):
                            c.update(inc)
                            matched_existing = True
                if not matched_existing:
                    combos.append(dict(inc))
        if not combos:
            fail(f"{wf_path} job {job_id} matrix produced zero combinations")
        for combo in combos:
            if raw_name:
                had_expr = "${{" in raw_name
                sub_name = re.sub(
                    r"\$\{\{\s*matrix\.([A-Za-z0-9_-]+)\s*\}\}",
                    lambda m: fmt_matrix_val(combo[m.group(1)]) if m.group(1) in combo else m.group(0),
                    raw_name,
                )
                if "${{" in sub_name:
                    fail(f"{wf_path} job {job_id} has unresolvable name expression {raw_name!r}")
                if not had_expr and len(combos) > 1:
                    suffix = ", ".join(fmt_matrix_val(v) for v in combo.values())
                    sub_name = f"{sub_name} ({suffix})"
                required.append(sub_name)
            else:
                suffix = ", ".join(fmt_matrix_val(v) for v in combo.values())
                required.append(f"{job_id} ({suffix})")

    seen_names = set()
    for jn in required:
        if not isinstance(jn, str) or not jn.strip():
            fail(f"{wf_path} produced an empty job display name")
        if jn in seen_names:
            fail(f"{wf_path} produces duplicate job display name {jn!r}; job names within a workflow must be unique")
        seen_names.add(jn)
    return required

wf_dir = os.environ.get("GATE_WF_DIR") or os.path.join(".github", "workflows")
if not os.path.isdir(wf_dir):
    fail(f"missing workflow directory: {wf_dir}")

require_changed = os.environ.get("GATE_REQUIRE_CHANGED_FILES") == "1"
changed_files_path = os.environ.get("GATE_CHANGED_FILES_FILE") or ""
if require_changed and not changed_files_path:
    fail("GATE_CHANGED_FILES_FILE is required when GATE_REQUIRE_CHANGED_FILES=1")

changed_files = None
if changed_files_path:
    try:
        with open(changed_files_path, "r", encoding="utf-8") as cf:
            changed_files = [line.strip() for line in cf if line.strip()]
    except Exception as exc:
        fail(f"cannot read changed files list {changed_files_path}: {exc}")
    if not changed_files:
        fail(f"changed files list {changed_files_path} is empty")

base_branch = os.environ.get("GATE_BASE_BRANCH") or "main"
pr_event_type = (os.environ.get("GATE_PR_EVENT_TYPE") or "").strip()

try:
    entries = sorted(
        e for e in os.listdir(wf_dir)
        if e.endswith(".yml") or e.endswith(".yaml")
    )
except Exception as exc:
    fail(f"cannot list {wf_dir}: {exc}")

if not entries:
    fail(f"no workflow YAML files found in {wf_dir}")

all_canonical_paths = set()
workflows = []
for entry in entries:
    full = os.path.join(wf_dir, entry)
    canonical_path = f".github/workflows/{entry}"
    all_canonical_paths.add(canonical_path)
    if not os.path.isfile(full):
        fail(f"workflow entry is not a regular file: {full}")
    try:
        with open(full, "r", encoding="utf-8") as f:
            raw_text = f.read()
    except Exception as exc:
        fail(f"cannot read workflow {full}: {exc}")
    try:
        doc = load_yaml_strict(raw_text)
    except Exception as exc:
        fail(f"invalid YAML in workflow {full}: {exc}")
    if not isinstance(doc, dict):
        fail(f"workflow {full} did not parse to a YAML mapping")

    triggers = doc.get("on") if "on" in doc else doc.get(True)
    if triggers is None:
        fail(f"workflow {full} is missing 'on' trigger block")

    pr_applies = False
    if isinstance(triggers, str):
        if triggers == "pull_request_target":
            fail(f"workflow {full} uses unsupported pull_request_target trigger")
        pr_applies = (triggers == "pull_request")
    elif isinstance(triggers, list):
        if not all(isinstance(t, str) for t in triggers):
            fail(f"workflow {full} has non-string items in 'on' list")
        if "pull_request_target" in triggers:
            fail(f"workflow {full} uses unsupported pull_request_target trigger")
        pr_applies = "pull_request" in triggers
    elif isinstance(triggers, dict):
        if "pull_request_target" in triggers:
            fail(f"workflow {full} uses unsupported pull_request_target trigger")
        if "pull_request" in triggers:
            cfg = triggers["pull_request"]
            if cfg is None:
                pr_applies = True
            elif isinstance(cfg, dict):
                unknown = set(cfg.keys()) - ALLOWED_PR_FILTER_KEYS
                if unknown:
                    fail(f"workflow {full} uses unsupported pull_request filter keys: {sorted(unknown)}")
                if "branches" in cfg and "branches-ignore" in cfg:
                    fail(f"workflow {full} defines both branches and branches-ignore")
                if "paths" in cfg and "paths-ignore" in cfg:
                    fail(f"workflow {full} defines both paths and paths-ignore")

                branch_ok = True
                if "branches" in cfg:
                    branch_ok = eval_ordered_patterns(normalize_str_list(cfg["branches"], f"{full}:branches"), base_branch)
                elif "branches-ignore" in cfg:
                    branch_ok = not eval_ordered_patterns(normalize_str_list(cfg["branches-ignore"], f"{full}:branches-ignore"), base_branch)

                types_ok = True
                if "types" in cfg:
                    tset = set(normalize_str_list(cfg["types"], f"{full}:types"))
                    types_ok = (pr_event_type in tset) if pr_event_type else bool(tset & DEFAULT_PR_TYPES)

                paths_ok = True
                if "paths" in cfg:
                    if changed_files is None:
                        fail(f"workflow {full} uses 'paths' filter but GATE_CHANGED_FILES_FILE was not supplied")
                    plist = normalize_str_list(cfg["paths"], f"{full}:paths")
                    paths_ok = any(eval_ordered_patterns(plist, cf) for cf in changed_files)
                elif "paths-ignore" in cfg:
                    if changed_files is None:
                        fail(f"workflow {full} uses 'paths-ignore' filter but GATE_CHANGED_FILES_FILE was not supplied")
                    pilist = normalize_str_list(cfg["paths-ignore"], f"{full}:paths-ignore")
                    paths_ok = len(changed_files) > 0 and any(not eval_ordered_patterns(pilist, cf) for cf in changed_files)

                pr_applies = branch_ok and types_ok and paths_ok
            else:
                fail(f"workflow {full} has invalid pull_request trigger definition")
    else:
        fail(f"workflow {full} has unsupported 'on' trigger structure")

    if pr_applies:
        req_jobs = expand_workflow_jobs(canonical_path, doc)
        workflows.append({
            "path": canonical_path,
            "required_jobs": req_jobs,
        })

gate_entries = [w for w in workflows if w["path"] == ".github/workflows/release-gate.yml"]
if not gate_entries or "release-gate" not in gate_entries[0]["required_jobs"]:
    fail("mandatory .github/workflows/release-gate.yml (job 'release-gate') is missing from applicable PR workflows")

wf_by_path = {w["path"]: set(w["required_jobs"]) for w in workflows}
raw_allowed_skip = (os.environ.get("GATE_ALLOWED_SKIP_WORKFLOW_JOBS") or "").strip()
allowed_skip_wf_jobs = []
if raw_allowed_skip:
    for token in raw_allowed_skip.split(","):
        tok = token.strip()
        if not tok:
            fail("empty entry in GATE_ALLOWED_SKIP_WORKFLOW_JOBS")
        if "#" not in tok:
            fail(f"GATE_ALLOWED_SKIP_WORKFLOW_JOBS entry {tok!r} must use '<workflow_path>#<job_name>'")
        wf_p, job_n = tok.split("#", 1)
        wf_p = wf_p.strip()
        job_n = job_n.strip()
        if not wf_p or not job_n or "#" in job_n:
            fail(f"invalid GATE_ALLOWED_SKIP_WORKFLOW_JOBS entry {tok!r}")
        if wf_p == ".github/workflows/release-gate.yml" and job_n == "release-gate":
            fail("mandatory release-gate job cannot be allowlisted to skip")
        if wf_p not in all_canonical_paths:
            fail(f"GATE_ALLOWED_SKIP_WORKFLOW_JOBS references unknown workflow {wf_p!r}")
        if wf_p in wf_by_path and job_n not in wf_by_path[wf_p]:
            fail(f"GATE_ALLOWED_SKIP_WORKFLOW_JOBS references unknown job {job_n!r} in {wf_p!r}")
        allowed_skip_wf_jobs.append(f"{wf_p}#{job_n}")

raw_req_ext = (os.environ.get("GATE_REQUIRED_EXTERNAL_CHECKS") or "").strip()
required_external_checks = []
seen_req_ext = set()
allowed_ext_pairs = {(e["app"], e["name"]) for e in ALLOWED_SKIP_EXTERNAL_CHECKS}
if raw_req_ext:
    for token in raw_req_ext.split(","):
        tok = token.strip()
        if not tok or "#" not in tok:
            fail(f"GATE_REQUIRED_EXTERNAL_CHECKS entry {tok!r} must use '<app_slug>#<check_name>'")
        app_slug, check_name = tok.split("#", 1)
        app_slug = app_slug.strip()
        check_name = check_name.strip()
        if not app_slug or not check_name:
            fail(f"invalid GATE_REQUIRED_EXTERNAL_CHECKS entry {tok!r}")
        if app_slug == "github-actions":
            fail("GATE_REQUIRED_EXTERNAL_CHECKS must specify external app providers, not github-actions")
        pair = (app_slug, check_name)
        if pair in allowed_ext_pairs:
            fail(f"GATE_REQUIRED_EXTERNAL_CHECKS entry {tok!r} conflicts with allowed_skip_external_checks")
        if pair in seen_req_ext:
            fail(f"duplicate GATE_REQUIRED_EXTERNAL_CHECKS entry {tok!r}")
        seen_req_ext.add(pair)
        required_external_checks.append({"app": app_slug, "name": check_name})

raw_req_ctx = (os.environ.get("GATE_REQUIRED_STATUS_CONTEXTS") or "").strip()
required_status_contexts = []
seen_req_ctx = set()
if raw_req_ctx:
    for token in raw_req_ctx.split(","):
        ctx = token.strip()
        if not ctx:
            fail("empty entry in GATE_REQUIRED_STATUS_CONTEXTS")
        if ctx in seen_req_ctx:
            fail(f"duplicate GATE_REQUIRED_STATUS_CONTEXTS entry {ctx!r}")
        seen_req_ctx.add(ctx)
        required_status_contexts.append(ctx)

print(json.dumps({
    "workflows": workflows,
    "allowed_skip_workflow_jobs": sorted(set(allowed_skip_wf_jobs)),
    "allowed_skip_external_checks": ALLOWED_SKIP_EXTERNAL_CHECKS,
    "required_external_checks": required_external_checks,
    "required_status_contexts": required_status_contexts,
}))
# END_DISCOVER_PY
PY
}

# BEGIN_REFRESH_FN
refresh_local_head_and_diff() {
  REFRESH_RESULT=""
  EXPECTED_SHA=""
  BASE_SHA=""
  rm -f "${TMP_DIR}/changed_files.txt" "${TMP_DIR}/workflow_diff.txt" \
        "${TMP_DIR}/changed_files.txt.tmp" "${TMP_DIR}/workflow_diff.txt.tmp" || return 1

  git fetch --no-tags origin "${BASE_BRANCH}" || {
    echo "Failed to fetch origin/${BASE_BRANCH}." >&2
    return 1
  }
  git rebase "origin/${BASE_BRANCH}" || {
    echo "Failed to rebase onto origin/${BASE_BRANCH}." >&2
    git rebase --abort >/dev/null 2>&1 || true
    return 1
  }

  local head_sha base_sha
  head_sha="$(git rev-parse --verify HEAD)" || {
    echo "Failed to resolve local HEAD SHA." >&2
    return 1
  }
  base_sha="$(git rev-parse --verify "origin/${BASE_BRANCH}")" || {
    echo "Failed to resolve origin/${BASE_BRANCH} SHA." >&2
    return 1
  }
  if [[ ! "${head_sha}" =~ ^[0-9a-f]{40}$ ]] || [[ ! "${base_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Resolved invalid commit SHA (head=${head_sha}, base=${base_sha})." >&2
    return 1
  fi

  if [ "${head_sha}" = "${base_sha}" ]; then
    EXPECTED_SHA="${head_sha}"
    BASE_SHA="${base_sha}"
    REFRESH_RESULT="NO_CHANGES"
    return 0
  fi

  git diff --name-only "${base_sha}...${head_sha}" > "${TMP_DIR}/changed_files.txt.tmp" || {
    echo "Failed to compute changed files between ${base_sha} and ${head_sha}." >&2
    rm -f "${TMP_DIR}/changed_files.txt.tmp"
    return 1
  }
  if [ ! -s "${TMP_DIR}/changed_files.txt.tmp" ]; then
    echo "Commit range ${base_sha}...${head_sha} produced an empty file diff; refusing to promote empty commit." >&2
    rm -f "${TMP_DIR}/changed_files.txt.tmp"
    return 1
  fi

  git diff --name-only "${base_sha}...${head_sha}" -- '.github/workflows' > "${TMP_DIR}/workflow_diff.txt.tmp" || {
    echo "Failed to compute .github/workflows diff between ${base_sha} and ${head_sha}." >&2
    rm -f "${TMP_DIR}/changed_files.txt.tmp" "${TMP_DIR}/workflow_diff.txt.tmp"
    return 1
  }

  mv -f "${TMP_DIR}/changed_files.txt.tmp" "${TMP_DIR}/changed_files.txt" || return 1
  mv -f "${TMP_DIR}/workflow_diff.txt.tmp" "${TMP_DIR}/workflow_diff.txt" || return 1
  EXPECTED_SHA="${head_sha}"
  BASE_SHA="${base_sha}"
  REFRESH_RESULT="READY"
  return 0
}
# END_REFRESH_FN

# BEGIN_POLL_PR_FN
evaluate_poll_pr_state() {
  local pull_rc="$1"
  local pull_file="$2"
  local expected_sha="$3"
  local prev_sha="$4"
  local sync_wait="$5"
  local base_branch="$6"
  local branch="$7"
  local repo="$8"

  if [ "${pull_rc}" -ne 0 ] || [ ! -s "${pull_file}" ]; then
    printf 'RETRY_POLL\t%s\ttransient PR fetch failure\n' "${sync_wait}"
    return 0
  fi

  local out
  out="$(jq -r \
    --arg expected_sha "${expected_sha}" \
    --arg prev_sha "${prev_sha}" \
    --arg sync_wait "${sync_wait}" \
    --arg base "${base_branch}" \
    --arg branch "${branch}" \
    --arg repo "${repo}" '
    # BEGIN_POLL_PR_JQ
    if (type != "object") then
      "RETRY_POLL\t\($sync_wait)\tinvalid PR payload type"
    else
      ($sync_wait | tonumber) as $sw
      | (.state // "") as $st
      | (.draft // false) as $dr
      | (.merged // false) as $mg
      | (.base.ref // "") as $bref
      | (.head.ref // "") as $href
      | (.head.sha // "") as $hsha
      | (.head.repo.full_name // "") as $hrepo
      | (.base.repo.full_name // "") as $brepo
      | (.mergeable_state // "unknown") as $mstate
      | if ($st != "open" or $mg == true or $dr == true or $bref != $base or $href != $branch or $hrepo != $repo or $brepo != $repo) then
          "ABORT\t0\tPR state invalid (state=\($st), merged=\($mg), draft=\($dr), base=\($bref), head=\($href), repo=\($hrepo))"
        elif $hsha == $expected_sha then
          if ($mstate == "dirty" or ((.mergeable == false) and ($mstate != "behind"))) then
            "ABORT\t0\tPR has merge conflicts or is unmergeable"
          elif $mstate == "behind" then
            "BEHIND\t0\tPR fell behind \($base)"
          else
            "PROCEED\t0\tPR head matches expected SHA"
          end
        elif ($sw > 0 and $prev_sha != "" and $hsha == $prev_sha) then
          "WAIT_SYNC\t\($sw - 1)\twaiting for PR head to advance from previous SHA"
        else
          "ABORT\t0\tPR head SHA changed unexpectedly to \($hsha) (expected \($expected_sha))"
        end
    end
    # END_POLL_PR_JQ
  ' "${pull_file}" 2>/dev/null)" || {
    printf 'RETRY_POLL\t%s\tmalformed PR JSON payload\n' "${sync_wait}"
    return 0
  }

  printf '%s\n' "${out}"
}
# END_POLL_PR_FN

# BEGIN_PRE_MERGE_FN
evaluate_pre_merge_state() {
  local pull_rc="$1"
  local pull_file="$2"
  local expected_sha="$3"
  local base_branch="$4"
  local branch="$5"
  local repo="$6"

  if [ "${pull_rc}" -ne 0 ] || [ ! -s "${pull_file}" ]; then
    printf 'RETRY_POLL\tpre-merge PR read failed\n'
    return 0
  fi

  local out
  out="$(jq -r \
    --arg expected_sha "${expected_sha}" \
    --arg base "${base_branch}" \
    --arg branch "${branch}" \
    --arg repo "${repo}" '
    # BEGIN_PRE_MERGE_JQ
    if (type != "object") then
      "RETRY_POLL\tinvalid pre-merge PR payload type"
    else
      (.state // "") as $st
      | (.draft // false) as $dr
      | (.merged // false) as $mg
      | (.base.ref // "") as $bref
      | (.head.ref // "") as $href
      | (.head.sha // "") as $hsha
      | (.head.repo.full_name // "") as $hrepo
      | (.base.repo.full_name // "") as $brepo
      | (.mergeable_state // "") as $mstate
      | if ($st != "open" or $mg == true or $dr == true or $bref != $base or $href != $branch or $hrepo != $repo or $brepo != $repo or $hsha != $expected_sha) then
          "ABORT\tPre-merge PR state mismatch (head=\($hsha), expected=\($expected_sha), base=\($bref), head_ref=\($href), state=\($st), draft=\($dr), repo=\($hrepo))"
        elif ($mstate == "dirty" or ((.mergeable == false) and ($mstate != "behind"))) then
          "ABORT\tPR has merge conflicts or is unmergeable"
        elif $mstate == "behind" then
          "BEHIND\tPR fell behind \($base)"
        elif ((.mergeable != true) or ([$mstate] | inside(["", "unknown", "blocked", "unstable"]))) then
          "RETRY_SYNC\tmergeability not yet clean (mergeable=\(.mergeable), state=\($mstate))"
        elif ([$mstate] | inside(["clean", "has_hooks"])) then
          "MERGE\tready to squash-merge"
        else
          "ABORT\tunrecognised pre-merge state (\($mstate))"
        end
    end
    # END_PRE_MERGE_JQ
  ' "${pull_file}" 2>/dev/null)" || {
    printf 'RETRY_POLL\tmalformed pre-merge PR JSON payload\n'
    return 0
  }

  printf '%s\n' "${out}"
}
# END_PRE_MERGE_FN

rebase_behind_pr_branch() {
  behind_updates=$((behind_updates + 1))
  if [ "${behind_updates}" -gt 3 ]; then
    echo "PR #${PR} fell behind ${BASE_BRANCH} repeatedly; not promoting" >&2
    exit 1
  fi
  local old_expected_sha="${EXPECTED_SHA}"
  if ! refresh_local_head_and_diff; then
    exit 1
  fi
  if [ "${REFRESH_RESULT}" = "NO_CHANGES" ]; then
    echo "No remaining commits to publish after rebasing onto origin/${BASE_BRANCH}."
    exit 0
  fi
  if [ "${REFRESH_RESULT}" != "READY" ] || [ ! -f "${TMP_DIR}/changed_files.txt" ] || [ ! -f "${TMP_DIR}/workflow_diff.txt" ]; then
    echo "Unexpected refresh state (${REFRESH_RESULT:-empty}) during behind update; not promoting" >&2
    exit 1
  fi
  discover_expected_pr_workflows "synchronize" > "${TMP_DIR}/expected.json.tmp" || exit 1
  mv -f "${TMP_DIR}/expected.json.tmp" "${TMP_DIR}/expected.json" || exit 1
  git push --force-with-lease="refs/heads/${BRANCH}:${old_expected_sha}" origin "HEAD:refs/heads/${BRANCH}" || exit 1
  PREV_REMOTE_SHA="${old_expected_sha}"
  SYNC_WAIT_REMAINING=6
  : > "${COOLDOWN_FILE}"
}

git config user.name "github-actions[bot]" 2>/dev/null || true
git config user.email "41898282+github-actions[bot]@users.noreply.github.com" 2>/dev/null || true

if ! refresh_local_head_and_diff; then
  exit 1
fi
if [ "${REFRESH_RESULT}" = "NO_CHANGES" ]; then
  echo "No new commits to publish."
  exit 0
fi
if [ "${REFRESH_RESULT}" != "READY" ] || [ ! -f "${TMP_DIR}/changed_files.txt" ] || [ ! -f "${TMP_DIR}/workflow_diff.txt" ]; then
  echo "Unexpected refresh state (${REFRESH_RESULT:-empty}); not promoting" >&2
  exit 1
fi

# Inspect existing open PRs for BRANCH before pushing so a mis-targeted PR (base != main) is never mutated.
gh api "repos/${REPO}/pulls?head=${OWNER}:${BRANCH}&state=open" > "${TMP_DIR}/open_pulls.json"
PR_SELECT_OUT="$(jq -r \
  --arg repo "${REPO}" \
  --arg branch "${BRANCH}" \
  --arg base "${BASE_BRANCH}" '
  # BEGIN_SELECT_PR_JQ
  if (type != "array") then
    "FAIL\tinvalid open pull requests payload\t"
  elif (length == 0) then
    "CREATE"
  elif (length > 1) then
    "FAIL\tmultiple open pull requests found for \($branch): \(map("#\(.number)") | join(", "))\t"
  else
    .[0] as $pr
    | if ($pr.base.ref // "") != $base then
        "FAIL\texisting open PR #\($pr.number) for \($branch) targets base \u0027\($pr.base.ref // "unknown")\u0027 instead of \u0027\($base)\u0027\t"
      elif ($pr.head.ref // "") != $branch then
        "FAIL\texisting open PR #\($pr.number) head ref \u0027\($pr.head.ref // "unknown")\u0027 does not match \u0027\($branch)\u0027\t"
      elif ($pr.head.repo.full_name // "") != $repo or ($pr.base.repo.full_name // "") != $repo then
        "FAIL\texisting open PR #\($pr.number) repository mismatch\t"
      elif ($pr.draft // false) == true then
        "FAIL\texisting open PR #\($pr.number) for \($branch) is a draft pull request\t"
      else
        "REUSE\t\($pr.number)\t\($pr.head.sha // "")"
      end
  end
  # END_SELECT_PR_JQ
' "${TMP_DIR}/open_pulls.json")"

IFS=$'\t' read -r PR_ACTION PR EXISTING_PR_SHA <<< "${PR_SELECT_OUT}"
case "${PR_ACTION}" in
  FAIL)
    echo "Cannot reuse open PR: ${PR}" >&2
    exit 1
    ;;
  REUSE)
    PR_EVENT_TYPE="synchronize"
    ;;
  CREATE)
    PR=""
    EXISTING_PR_SHA=""
    PR_EVENT_TYPE="opened"
    ;;
  *)
    echo "Unexpected PR selection result: ${PR_SELECT_OUT}" >&2
    exit 1
    ;;
esac

discover_expected_pr_workflows "${PR_EVENT_TYPE}" > "${TMP_DIR}/expected.json.tmp" || exit 1
mv -f "${TMP_DIR}/expected.json.tmp" "${TMP_DIR}/expected.json" || exit 1
EXPECTED_SUMMARY="$(jq -c '[.workflows[] | "\(.path):[\(.required_jobs | join(","))]"]' "${TMP_DIR}/expected.json")"

REMOTE_BRANCH_SHA=""
if [ -n "${EXISTING_PR_SHA}" ]; then
  REMOTE_BRANCH_SHA="${EXISTING_PR_SHA}"
else
  LS_REMOTE_OUT="$(git ls-remote --heads origin "refs/heads/${BRANCH}")"
  if [ -n "${LS_REMOTE_OUT}" ]; then
    REMOTE_BRANCH_SHA="$(awk 'NR==1 {print $1}' <<< "${LS_REMOTE_OUT}")"
  fi
fi

if [ -n "${REMOTE_BRANCH_SHA}" ]; then
  git push --force-with-lease="refs/heads/${BRANCH}:${REMOTE_BRANCH_SHA}" origin "HEAD:refs/heads/${BRANCH}"
else
  git push --force-with-lease="refs/heads/${BRANCH}:" origin "HEAD:refs/heads/${BRANCH}"
fi

PREV_REMOTE_SHA="${EXISTING_PR_SHA}"
SYNC_WAIT_REMAINING=6
if [ -z "${PR}" ]; then
  PR="$(gh api -X POST "repos/${REPO}/pulls" \
    -f "title=${TITLE}" \
    -f "head=${BRANCH}" \
    -f "base=${BASE_BRANCH}" \
    -f "body=Automated publish. All applicable pull request workflow checks and configured mandatory head checks must pass before merge." \
    --jq '.number')"
  PREV_REMOTE_SHA=""
  SYNC_WAIT_REMAINING=0
fi
echo "Gated publish: PR #${PR} on ${BRANCH} @ ${EXPECTED_SHA:0:12} onto ${BASE_BRANCH}@${BASE_SHA:0:12} (expected PR workflows: ${EXPECTED_SUMMARY})"

deadline=$((SECONDS + DEADLINE_SECONDS))
merge_failures=0
approve_failures=0
behind_updates=0

while [ "${SECONDS}" -lt "${deadline}" ]; do
  PULL_RC=0
  gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull.json" 2>/dev/null || PULL_RC=$?
  POLL_DECISION="$(evaluate_poll_pr_state "${PULL_RC}" "${TMP_DIR}/pull.json" "${EXPECTED_SHA}" "${PREV_REMOTE_SHA}" "${SYNC_WAIT_REMAINING}" "${BASE_BRANCH}" "${BRANCH}" "${REPO}")"
  IFS=$'\t' read -r POLL_ACTION NEXT_SYNC_WAIT POLL_REASON <<< "${POLL_DECISION}"
  SYNC_WAIT_REMAINING="${NEXT_SYNC_WAIT:-0}"

  case "${POLL_ACTION}" in
    PROCEED)
      ;;
    RETRY_POLL)
      sleep "${POLL_SECONDS}"
      continue
      ;;
    WAIT_SYNC)
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
    BEHIND)
      rebase_behind_pr_branch
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
    ABORT|*)
      echo "PR #${PR} cannot be promoted: ${POLL_REASON:-unexpected poll state}" >&2
      exit 1
      ;;
  esac

  if ! gh api --paginate "repos/${REPO}/actions/runs?head_sha=${EXPECTED_SHA}&event=pull_request&per_page=100" 2>/dev/null \
      | jq -e -s 'if all(.[]; (type == "object") and ((.workflow_runs | type) == "array")) then {workflow_runs: (map(.workflow_runs) | add)} else error("invalid workflow_runs page") end' > "${TMP_DIR}/runs.json.tmp" 2>/dev/null; then
    rm -f "${TMP_DIR}/runs.json.tmp"
    sleep "${POLL_SECONDS}"
    continue
  fi
  mv -f "${TMP_DIR}/runs.json.tmp" "${TMP_DIR}/runs.json"

  APPROVE_PLAN="$(jq -rn \
    --arg head_sha "${EXPECTED_SHA}" \
    --arg repo "${REPO}" \
    --arg branch "${BRANCH}" \
    --arg base "${BASE_BRANCH}" \
    --arg pr_num "${PR}" \
    --slurpfile expected "${TMP_DIR}/expected.json" \
    --slurpfile runs "${TMP_DIR}/runs.json" '
    # BEGIN_APPROVE_FILTER_JQ
    ($pr_num | tonumber) as $prn
    | (($expected[0].workflows // []) | map(.path)) as $exp_paths
    | ($runs[0].workflow_runs // []) as $all_runs
    | def matches_repo_ref($r):
        (($r.full_name // "") == $repo) or (($r.url // "") == "https://api.github.com/repos/\($repo)");
      def belongs_to_our_pr_or_branch($w):
        (($w.head_branch // "") == $branch and ($w.repository.full_name // "") == $repo and ($w.head_repository.full_name // "") == $repo)
        or (($w.pull_requests // []) | any(.number == $prn));
      def strictly_authorised($w):
        ($w.event == "pull_request")
        and (($w.head_sha // "") == $head_sha)
        and (($w.head_branch // "") == $branch)
        and (($w.repository.full_name // "") == $repo)
        and (($w.head_repository.full_name // "") == $repo)
        and (($exp_paths | index($w.path)) != null)
        and (($w.pull_requests // []) | any(
          .number == $prn
          and (.base.ref // "") == $base
          and (.head.ref // "") == $branch
          and (.head.sha // "") == $head_sha
          and matches_repo_ref(.head.repo // {})
          and matches_repo_ref(.base.repo // {})
        ));

      [ $all_runs[]
        | select(belongs_to_our_pr_or_branch(.))
      ]
      | group_by(.workflow_id // .path)
      | map(sort_by(.id) | last)
      | map(select(.status == "action_required" or .conclusion == "action_required"))
      | .[]
      | if strictly_authorised(.) then
          "APPROVE\t\(.id)\t\(.path)"
        else
          "UNTRUSTED\t\(.id)\t\(.path // "unknown")"
        end
    # END_APPROVE_FILTER_JQ
  ')"

  if [ -n "${APPROVE_PLAN}" ]; then
    if [ ! -f "${TMP_DIR}/workflow_diff.txt" ] || [ -s "${TMP_DIR}/workflow_diff.txt" ]; then
      echo "Refusing to auto-approve action_required runs because .github/workflows/ diff is missing or modified relative to origin/${BASE_BRANCH}" >&2
      exit 1
    fi
    attempted_now=0
    approved_now=0
    failed_now=0
    while IFS=$'\t' read -r KIND RUN_ID WF_PATH; do
      [ -z "${KIND}" ] && continue
      if [ "${KIND}" != "APPROVE" ]; then
        echo "Refusing to auto-approve untrusted or unbound action_required run ${RUN_ID} (${WF_PATH}); not promoting" >&2
        exit 1
      fi
      if is_approval_cooling_down "${RUN_ID}" "${SECONDS}"; then
        continue
      fi
      attempted_now=$((attempted_now + 1))
      if gh api -X POST "repos/${REPO}/actions/runs/${RUN_ID}/approve" >/dev/null 2>&1; then
        echo "Approved pull_request workflow run ${RUN_ID} (${WF_PATH}) on ${EXPECTED_SHA:0:12}."
        record_approval_cooldown "${RUN_ID}" "$((SECONDS + APPROVE_COOLDOWN_SECONDS))"
        approved_now=$((approved_now + 1))
      else
        echo "Warning: failed to approve workflow run ${RUN_ID} (${WF_PATH}) on ${EXPECTED_SHA:0:12}." >&2
        failed_now=$((failed_now + 1))
      fi
    done <<< "${APPROVE_PLAN}"
    if [ "${attempted_now}" -gt 0 ]; then
      if [ "${failed_now}" -gt 0 ] && [ "${approved_now}" -eq 0 ]; then
        approve_failures=$((approve_failures + 1))
        if [ "${approve_failures}" -ge 3 ]; then
          echo "Repeatedly failed to approve action_required runs on PR #${PR}; not promoting" >&2
          exit 1
        fi
      else
        approve_failures=0
      fi
    fi
    sleep "${POLL_SECONDS}"
    continue
  fi

  if ! gh api --paginate "repos/${REPO}/commits/${EXPECTED_SHA}/check-runs?filter=latest&per_page=100" 2>/dev/null \
      | jq -e -s 'if all(.[]; (type == "object") and ((.check_runs | type) == "array")) then {check_runs: (map(.check_runs) | add)} else error("invalid check_runs page") end' > "${TMP_DIR}/checks.json.tmp" 2>/dev/null; then
    rm -f "${TMP_DIR}/checks.json.tmp"
    sleep "${POLL_SECONDS}"
    continue
  fi
  mv -f "${TMP_DIR}/checks.json.tmp" "${TMP_DIR}/checks.json"

  if ! gh api --paginate "repos/${REPO}/commits/${EXPECTED_SHA}/statuses?per_page=100" 2>/dev/null \
      | jq -e -s 'if all(.[]; (type == "array") or ((type == "object") and ((.statuses | type) == "array"))) then {statuses: (map(if type == "array" then . else .statuses end) | add)} else error("invalid statuses page") end' > "${TMP_DIR}/statuses.json.tmp" 2>/dev/null; then
    rm -f "${TMP_DIR}/statuses.json.tmp"
    sleep "${POLL_SECONDS}"
    continue
  fi
  mv -f "${TMP_DIR}/statuses.json.tmp" "${TMP_DIR}/statuses.json"

  EVAL_OUT="$(jq -rn \
    --arg head_sha "${EXPECTED_SHA}" \
    --arg repo "${REPO}" \
    --arg branch "${BRANCH}" \
    --arg base "${BASE_BRANCH}" \
    --arg pr_num "${PR}" \
    --slurpfile expected "${TMP_DIR}/expected.json" \
    --slurpfile runs "${TMP_DIR}/runs.json" \
    --slurpfile checks "${TMP_DIR}/checks.json" \
    --slurpfile statuses "${TMP_DIR}/statuses.json" '
    # BEGIN_GATE_JQ
    ($pr_num | tonumber) as $prn
    | ($expected[0] // null) as $exp_doc
    | ($runs[0] // null) as $rdoc
    | ($checks[0] // null) as $cdoc
    | ($statuses[0] // null) as $sdoc
    | if ($exp_doc | type) != "object"
         or (($exp_doc.workflows | type) != "array")
         or (($exp_doc.workflows | length) == 0)
         or any($exp_doc.workflows[]; (type != "object") or ((.path // "") == "") or ((.required_jobs | type) != "array") or ((.required_jobs | length) == 0) or any(.required_jobs[]; (type != "string") or (. == "")))
         or ((($exp_doc.allowed_skip_workflow_jobs // []) | type) != "array")
         or ((($exp_doc.allowed_skip_external_checks // []) | type) != "array")
         or ((($exp_doc.required_external_checks // []) | type) != "array")
         or ((($exp_doc.required_status_contexts // []) | type) != "array") then
        "FAIL\tinvalid or empty expected workflow inventory"
      elif ($rdoc | type) != "object" or (($rdoc.workflow_runs | type) != "array") then
        "FAIL\tmalformed workflow_runs payload"
      elif ($cdoc | type) != "object" or (($cdoc.check_runs | type) != "array") then
        "FAIL\tmalformed check_runs payload"
      elif ($sdoc | type) != "object" or (($sdoc.statuses | type) != "array") then
        "FAIL\tmalformed commit statuses payload"
      elif any($cdoc.check_runs[]; ((.id | type) != "number") or ((.name // "") == "") or ((.status // "") == "")) then
        "FAIL\tmalformed check-run record missing numeric id, name, or status"
      elif any(($cdoc.check_runs | group_by(.id))[]; (([.[].name] | unique | length) > 1) or (([.[].app.slug // ""] | unique | length) > 1) or (([.[].check_suite.id // -1] | unique | length) > 1) or (([.[] | select(.status == "completed") | (.conclusion // "")] | unique | length) > 1)) then
        "FAIL\tcontradictory check-run records sharing numeric id"
      elif any($sdoc.statuses[]; ((.id | type) != "number") or ((.context // "") == "") or ((.state // "") == "")) then
        "FAIL\tmalformed commit status record missing numeric id, context, or state"
      elif any(($sdoc.statuses | group_by(.id))[]; (([.[].context] | unique | length) > 1) or (([.[].state] | unique | length) > 1)) then
        "FAIL\tcontradictory commit status records sharing numeric id"
      else
        ($exp_doc.workflows) as $exp_wfs
        | ($exp_wfs | map(.path)) as $exp_paths
        | ($exp_doc.allowed_skip_workflow_jobs // []) as $allow_wf_skips
        | ($exp_doc.allowed_skip_external_checks // []) as $allow_ext_skips
        | ($exp_doc.required_external_checks // []) as $req_ext_checks
        | ($exp_doc.required_status_contexts // []) as $req_status_ctxs
        | ([
            $exp_wfs[] as $sp
            | (($sp.required_jobs // []) | group_by(.) | map(select(length > 1) | .[0])) as $dups
            | select(($dups | length) > 0)
            | "\($sp.path): \($dups | join(", "))"
          ]) as $ambiguous_specs
        | def is_allowed_wf_job_skip($wf_path; $job_name):
            ($wf_path != ".github/workflows/release-gate.yml" or $job_name != "release-gate")
            and (($allow_wf_skips | index("\($wf_path)#\($job_name)")) != null);
          def is_allowed_ext_skip($c):
            any($allow_ext_skips[]; .name == ($c.name // "") and .app == ($c.app.slug // ""));
          def is_required_ext_check($c):
            any($req_ext_checks[]; .name == ($c.name // "") and .app == ($c.app.slug // ""));
          def matching_pr_runs:
            [($rdoc.workflow_runs)[] | select(
              .event == "pull_request"
              and (.head_sha // "") == $head_sha
              and (.head_branch // "") == $branch
              and (.repository.full_name // "") == $repo
              and (.head_repository.full_name // "") == $repo
              and (
                if $prn > 0 then
                  ((.pull_requests // []) | any(
                    .number == $prn
                    and (.base.ref // "") == $base
                    and (.head.ref // "") == $branch
                    and (.head.sha // "") == $head_sha
                  ))
                else true end
              )
            )];
          def pr_bound_runs($mruns):
            $mruns
            | group_by(.workflow_id // .path)
            | map(sort_by(.id) | last);
          def superseded_suite_ids($mruns; $latest):
            ($latest | map(.check_suite_id // -1)) as $active_sids
            | [
                $mruns[]
                | (.check_suite_id // -1) as $sid
                | select($sid >= 0 and (($active_sids | index($sid)) == null))
                | $sid
              ]
            | unique;
          def wf_all_jobs_skip_allowed($wf_path):
            ([$exp_wfs[] | select(.path == $wf_path)] | .[0]) as $sp
            | ($sp != null) and (($sp.required_jobs | length) > 0)
              and ($sp.required_jobs | all(. as $jn | is_allowed_wf_job_skip($wf_path; $jn)));
          def all_active_checks($superseded):
            [ ($cdoc.check_runs)[]
              | select((.check_suite.id // -1) as $sid | ($superseded | index($sid)) == null)
            ]
            | group_by(.id)
            | map(last);
          def suite_checks($all_ch; $sid):
            [ $all_ch[] | select((.check_suite.id // -1) == $sid) ];
          def all_latest_statuses:
            ($sdoc.statuses)
            | group_by(.context)
            | map(sort_by(.id) | last);

          matching_pr_runs as $mruns
          | if any($mruns[]; ((.id | type) != "number") or ((.path // "") == "") or ((.check_suite_id | type) != "number")) then
              "FAIL\tmalformed workflow_run record missing numeric id, path, or check_suite_id"
            else
              (pr_bound_runs($mruns)) as $lr
              | if (($lr | map(.check_suite_id) | length) != ($lr | map(.check_suite_id) | unique | length)) then
                  "FAIL\tambiguous shared check_suite_id across active PR workflow runs"
                else
                  (superseded_suite_ids($mruns; $lr)) as $sup_sids
                  | (all_active_checks($sup_sids)) as $all_checks
                  | all_latest_statuses as $all_statuses
                  | (reduce $lr[] as $w ({}; . + {("\($w.check_suite_id)"): $w.path})) as $suite_to_path
                  | ([ $all_checks[] | select(($suite_to_path["\(.check_suite.id // -99)"] // null) == null) ]) as $ext_checks
                  | def check_skip_permitted($c):
                      ($suite_to_path["\($c.check_suite.id // -99)"] // null) as $wf_path
                      | if $wf_path != null then
                          is_allowed_wf_job_skip($wf_path; ($c.name // ""))
                        else
                          (is_required_ext_check($c) | not) and is_allowed_ext_skip($c)
                        end;

                  ([ $all_checks[] | select(
                      .status == "completed"
                      and .conclusion != "success"
                      and ((check_skip_permitted(.) and .conclusion == "skipped") | not)
                    ) ]) as $failed_any_checks
                  | ([ $all_statuses[] | select([.state] | inside(["failure", "error"])) ]) as $failed_statuses
                  | ([
                      $req_ext_checks[] as $req
                      | ([ $ext_checks[] | select((.app.slug // "") == $req.app and (.name // "") == $req.name) ]) as $mc
                      | select(($mc | length) > 1)
                      | "\($req.app)#\($req.name) (\($mc | length) check-runs)"
                    ]) as $dup_req_ext
                  | ($lr | map(.path)) as $present_paths
                  | [ $exp_paths[] | . as $p | select(($present_paths | index($p)) == null) ] as $missing_wfs
                  | ([ $lr[] | select(.status == "completed" and .conclusion != "success" and ((.conclusion == "skipped" and wf_all_jobs_skip_allowed(.path)) | not)) ]) as $failed_wfs
                  | ([ $lr[] | select(.status != "completed") ]) as $incomplete_wfs
                  | if ($ambiguous_specs | length) > 0 then
                      "FAIL\tambiguous duplicate required job names in expected inventory (\($ambiguous_specs | join("; ")))"
                    elif ($failed_wfs | length) > 0 then
                      ($failed_wfs[0]) as $f
                      | "FAIL\tPR workflow \($f.name) (\($f.path)) finished with \($f.status)/\($f.conclusion // "none") (\($f.html_url // "no-url"))"
                    elif ($failed_any_checks | length) > 0 then
                      ($failed_any_checks[0]) as $fc
                      | "FAIL\thead check-run \u0027\($fc.name)\u0027 (app: \($fc.app.slug // "unknown")) finished with \($fc.status)/\($fc.conclusion // "none"); mandatory checks must conclude success"
                    elif ($failed_statuses | length) > 0 then
                      ($failed_statuses[0]) as $fs
                      | "FAIL\tcommit status \u0027\($fs.context)\u0027 reported \($fs.state)"
                    elif ($dup_req_ext | length) > 0 then
                      "FAIL\tambiguous duplicate mandatory external check-runs: \($dup_req_ext | join(", "))"
                    elif ($lr | length) == 0 or ($missing_wfs | length) > 0 then
                      "PENDING\twaiting for PR workflows to register: \($missing_wfs | join(", "))"
                    elif ($incomplete_wfs | length) > 0 then
                      "PENDING\twaiting for PR workflows to finish: \($incomplete_wfs | map("\(.name):\(.status)") | join(", "))"
                    else
                      ([
                        $exp_wfs[] as $spec
                        | ($lr | map(select(.path == $spec.path)) | .[0]) as $wf
                        | (suite_checks($all_checks; $wf.check_suite_id)) as $sc
                        | ([
                            ($spec.required_jobs | unique)[] as $jn
                            | ([ $spec.required_jobs[] | select(. == $jn) ] | length) as $need
                            | ([ $sc[] | select(.name == $jn) ] | length) as $have
                            | select($have < $need)
                            | if $need == 1 then $jn else "\($jn) (expected \($need), observed \($have))" end
                          ]) as $missing_jobs
                        | ([
                            ($sc | group_by(.name)[])
                            | select(length > 1)
                            | "\(.[0].name) (\(length) check-runs)"
                          ]) as $dup_obs_jobs
                        | if ($sc | any(.status != "completed")) then
                            {kind: "pending_jobs", msg: "waiting for job check-runs in \($wf.name)"}
                          elif ($missing_jobs | length) > 0 then
                            {kind: "missing_jobs", msg: "PR workflow \($wf.name) (\($spec.path)) completed without required job check-runs: \($missing_jobs | join(", "))"}
                          elif ($dup_obs_jobs | length) > 0 then
                            {kind: "ambiguous_jobs", msg: "PR workflow \($wf.name) (\($spec.path)) reported duplicate same-named check-runs in suite \($wf.check_suite_id): \($dup_obs_jobs | join(", "))"}
                          else
                            empty
                          end
                      ] + [
                        $lr[] | . as $extra_wf | select(($exp_paths | index($extra_wf.path)) == null)
                        | (suite_checks($all_checks; $extra_wf.check_suite_id)) as $esc
                        | ([ ($esc | group_by(.name)[]) | select(length > 1) | "\(.[0].name) (\(length) check-runs)" ]) as $edup
                        | if ($esc | length) == 0 then
                            {kind: "missing_jobs", msg: "PR workflow \($extra_wf.name) (\($extra_wf.path)) completed without starting any job check-runs"}
                          elif ($esc | any(.status != "completed")) then
                            {kind: "pending_jobs", msg: "waiting for job check-runs in \($extra_wf.name)"}
                          elif ($edup | length) > 0 then
                            {kind: "ambiguous_jobs", msg: "PR workflow \($extra_wf.name) (\($extra_wf.path)) reported duplicate same-named check-runs: \($edup | join(", "))"}
                          else
                            empty
                          end
                      ]) as $suite_issues
                      | ([
                          $req_ext_checks[] as $req
                          | select(([ $ext_checks[] | select((.app.slug // "") == $req.app and (.name // "") == $req.name) ] | length) == 0)
                          | "\($req.app)#\($req.name)"
                        ]) as $missing_req_ext
                      | ([
                          $req_status_ctxs[] as $ctx
                          | select(([ $all_statuses[] | select(.context == $ctx) ] | length) == 0)
                          | $ctx
                        ]) as $missing_req_ctx
                      | ([ $all_checks[] | select(.status != "completed") ]) as $pending_any_checks
                      | ([ $all_statuses[] | select(.state != "success") ]) as $pending_statuses
                      | ($lr | map(select(.path == ".github/workflows/release-gate.yml")) | .[0]) as $gate_wf
                      | (if $gate_wf == null then [] else [ (suite_checks($all_checks; $gate_wf.check_suite_id))[] | select(.name == "release-gate" and (.app.slug // "") == "github-actions") ] end) as $gate_checks
                      | if ($suite_issues | any(.kind == "missing_jobs")) then
                          "FAIL\t\(($suite_issues | map(select(.kind == "missing_jobs")) | .[0].msg))"
                        elif ($suite_issues | any(.kind == "ambiguous_jobs")) then
                          "FAIL\t\(($suite_issues | map(select(.kind == "ambiguous_jobs")) | .[0].msg))"
                        elif ($suite_issues | any(.kind == "pending_jobs")) then
                          "PENDING\t\(($suite_issues | map(select(.kind == "pending_jobs")) | .[0].msg))"
                        elif ($missing_req_ext | length) > 0 then
                          "PENDING\twaiting for mandatory external check-runs to register: \($missing_req_ext | join(", "))"
                        elif ($missing_req_ctx | length) > 0 then
                          "PENDING\twaiting for mandatory commit status contexts to register: \($missing_req_ctx | join(", "))"
                        elif ($pending_any_checks | length) > 0 then
                          "PENDING\twaiting for head check-runs to finish: \($pending_any_checks | map("\(.name):\(.status)") | join(", "))"
                        elif ($pending_statuses | length) > 0 then
                          "PENDING\twaiting for commit statuses to finish: \($pending_statuses | map("\(.context):\(.state)") | join(", "))"
                        elif ($gate_checks | length) != 1 or $gate_checks[0].status != "completed" or $gate_checks[0].conclusion != "success" then
                          "FAIL\trelease-gate check-run missing, ambiguous, or unsuccessful in release-gate workflow suite"
                        else
                          "PASS\tall \($lr | length) PR workflows (\($all_checks | length) check-runs, \($all_statuses | length) commit statuses) passed"
                        end
                    end
                end
            end
      end
    # END_GATE_JQ
  ')"

  DECISION="${EVAL_OUT%%	*}"
  DETAIL="${EVAL_OUT#*	}"

  case "${DECISION}" in
    PASS)
      echo "Checks verified on ${EXPECTED_SHA:0:12}: ${DETAIL}"
      ;;
    FAIL)
      echo "${DETAIL}; not promoting" >&2
      exit 1
      ;;
    *)
      sleep "${POLL_SECONDS}"
      continue
      ;;
  esac

  PRE_PULL_RC=0
  gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull_pre_merge.json" 2>/dev/null || PRE_PULL_RC=$?
  PRE_MERGE_DECISION="$(evaluate_pre_merge_state "${PRE_PULL_RC}" "${TMP_DIR}/pull_pre_merge.json" "${EXPECTED_SHA}" "${BASE_BRANCH}" "${BRANCH}" "${REPO}")"
  IFS=$'\t' read -r PRE_ACTION PRE_REASON <<< "${PRE_MERGE_DECISION}"

  case "${PRE_ACTION}" in
    MERGE)
      ;;
    RETRY_POLL)
      sleep "${POLL_SECONDS}"
      continue
      ;;
    RETRY_SYNC)
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
    BEHIND)
      rebase_behind_pr_branch
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
    ABORT|*)
      echo "${PRE_REASON:-Pre-merge PR state invalid} on PR #${PR}; not promoting" >&2
      exit 1
      ;;
  esac

  if gh api -X PUT "repos/${REPO}/pulls/${PR}/merge" \
      -f merge_method=squash \
      -f "sha=${EXPECTED_SHA}" \
      --jq '.merged' 2>/dev/null | grep -qx true; then
    echo "Published via PR #${PR} (squash merge of ${EXPECTED_SHA:0:12})."
    exit 0
  fi
  merge_failures=$((merge_failures + 1))
  if [ "${merge_failures}" -ge 10 ]; then
    echo "Merge of PR #${PR} refused repeatedly; not promoting" >&2
    exit 1
  fi
  sleep "${POLL_SECONDS}"
done
echo "Timed out waiting for gated publish of PR #${PR}" >&2
exit 1
