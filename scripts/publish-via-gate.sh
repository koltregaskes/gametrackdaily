#!/usr/bin/env bash
# Publish the current HEAD commit to main through the release gate and all PR checks.
#
# main is protected by a required "release-gate" check, so a direct bot push
# is rejected (GH006). Instead this validates any existing open PR targets main,
# rebases onto current origin/main, computes the fail-closed workflow and job
# inventory (including matrix shards and path/branch/type filters), pushes with
# --force-with-lease, approves only trusted action_required runs bound to this
# exact PR/branch/repo/SHA when .github/workflows/ is untouched, verifies every
# workflow job, external check-run, and commit status on HEAD, and squash-merges
# locked to EXPECTED_SHA.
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

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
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
  GATE_CHANGED_FILES_FILE="${TMP_DIR}/changed_files.txt" \
  GATE_BASE_BRANCH="${BASE_BRANCH}" \
  GATE_PR_EVENT_TYPE="${event_type}" \
  GATE_ALLOWED_SKIP_WORKFLOW_JOBS="${ALLOWED_SKIP_WORKFLOW_JOBS}" \
  python3 - <<'PY'
# BEGIN_DISCOVER_PY
import itertools, json, os, re, sys

try:
    import yaml as _pyyaml
except Exception:
    _pyyaml = None

if os.environ.get("GATE_FORCE_STDLIB_YAML") == "1":
    _pyyaml = None

QUOTE_STARTERS = {" ", "\t", ":", "-", "[", "{", ","}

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
        if tok[0] in ('"', "'", "[", "]", "{", "}"):
            raise ValueError(f"malformed scalar or flow token: {tok!r}")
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
                    if not key:
                        raise ValueError(f"empty mapping key in {s!r}")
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
        if cleaned.strip() in ("---", "..."):
            i += 1
            continue
        indent = len(cleaned) - len(cleaned.lstrip(" "))
        content = cleaned.strip()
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
        if has_scalar_val and not (val_candidate in (":",) or val_candidate.startswith(": ")):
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
    i = 0
    n = len(pattern)
    out = ["^"]
    while i < n:
        ch = pattern[i]
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                if i == 0 and i + 2 < n and pattern[i + 2] == "/":
                    out.append("(?:.+/)?")
                    i += 3
                    continue
                if i + 2 == n:
                    out.append(".*")
                    i += 2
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
    if isinstance(val, str):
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
        if not isinstance(job_id, str) or not isinstance(job_cfg, dict):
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
        if raw_name is not None and not isinstance(raw_name, str):
            fail(f"{wf_path} job {job_id} has non-string name")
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
    return required

wf_dir = os.environ.get("GATE_WF_DIR") or os.path.join(".github", "workflows")
if not os.path.isdir(wf_dir):
    fail(f"missing workflow directory: {wf_dir}")

changed_files_path = os.environ.get("GATE_CHANGED_FILES_FILE") or ""
changed_files = None
if changed_files_path:
    try:
        with open(changed_files_path, "r", encoding="utf-8") as cf:
            changed_files = [line.strip() for line in cf if line.strip()]
    except Exception as exc:
        fail(f"cannot read changed files list {changed_files_path}: {exc}")

base_branch = os.environ.get("GATE_BASE_BRANCH") or "main"
pr_event_type = (os.environ.get("GATE_PR_EVENT_TYPE") or "").strip()
raw_allowed_skip = (os.environ.get("GATE_ALLOWED_SKIP_WORKFLOW_JOBS") or "").strip()
allowed_skip_wf_jobs = []
if raw_allowed_skip:
    for token in raw_allowed_skip.split(","):
        tok = token.strip()
        if not tok:
            continue
        if "#" not in tok:
            fail(f"GATE_ALLOWED_SKIP_WORKFLOW_JOBS entry {tok!r} must use '<workflow_path>#<job_name>'")
        allowed_skip_wf_jobs.append(tok)

try:
    entries = sorted(
        e for e in os.listdir(wf_dir)
        if e.endswith(".yml") or e.endswith(".yaml")
    )
except Exception as exc:
    fail(f"cannot list {wf_dir}: {exc}")

if not entries:
    fail(f"no workflow YAML files found in {wf_dir}")

workflows = []
for entry in entries:
    full = os.path.join(wf_dir, entry)
    canonical_path = f".github/workflows/{entry}"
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
    if triggers == "pull_request":
        pr_applies = True
    elif isinstance(triggers, list):
        if not all(isinstance(t, str) for t in triggers):
            fail(f"workflow {full} has non-string items in 'on' list")
        pr_applies = "pull_request" in triggers
    elif isinstance(triggers, dict):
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

print(json.dumps({
    "workflows": workflows,
    "allowed_skip_workflow_jobs": sorted(set(allowed_skip_wf_jobs)),
    "allowed_skip_external_checks": ALLOWED_SKIP_EXTERNAL_CHECKS,
}))
# END_DISCOVER_PY
PY
}

refresh_local_head_and_diff() {
  git fetch --no-tags origin "${BASE_BRANCH}"
  git rebase "origin/${BASE_BRANCH}"
  EXPECTED_SHA="$(git rev-parse HEAD)"
  BASE_SHA="$(git rev-parse "origin/${BASE_BRANCH}")"
  if [ "${EXPECTED_SHA}" = "${BASE_SHA}" ]; then
    return 1
  fi
  git diff --name-only "${BASE_SHA}...${EXPECTED_SHA}" > "${TMP_DIR}/changed_files.txt"
  git diff --name-only "${BASE_SHA}...${EXPECTED_SHA}" -- '.github/workflows' > "${TMP_DIR}/workflow_diff.txt"
  return 0
}

git config user.name "github-actions[bot]" 2>/dev/null || true
git config user.email "41898282+github-actions[bot]@users.noreply.github.com" 2>/dev/null || true

if ! refresh_local_head_and_diff; then
  echo "No new commits to publish."
  exit 0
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

discover_expected_pr_workflows "${PR_EVENT_TYPE}" > "${TMP_DIR}/expected.json"
EXPECTED_SUMMARY="$(jq -c '[.workflows[] | "\(.path):[\(.required_jobs | join(","))]"]' "${TMP_DIR}/expected.json")"

REMOTE_BRANCH_SHA=""
if [ -n "${EXISTING_PR_SHA}" ]; then
  REMOTE_BRANCH_SHA="${EXISTING_PR_SHA}"
elif git fetch --no-tags origin "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" >/dev/null 2>&1; then
  REMOTE_BRANCH_SHA="$(git rev-parse --verify "refs/remotes/origin/${BRANCH}" 2>/dev/null || true)"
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
    -f "body=Automated publish. All pull request checks (including release-gate) must pass before merge." \
    --jq '.number')"
  PREV_REMOTE_SHA=""
  SYNC_WAIT_REMAINING=0
fi
echo "Gated publish: PR #${PR} on ${BRANCH} @ ${EXPECTED_SHA:0:12} (expected PR workflows: ${EXPECTED_SUMMARY})"

deadline=$((SECONDS + DEADLINE_SECONDS))
merge_failures=0
approve_failures=0
behind_updates=0

while [ "${SECONDS}" -lt "${deadline}" ]; do
  if ! gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull.json" 2>/dev/null; then
    sleep "${POLL_SECONDS}"
    continue
  fi
  HEAD_SHA="$(jq -r '.head.sha // empty' "${TMP_DIR}/pull.json")"
  PR_BASE_REF="$(jq -r '.base.ref // empty' "${TMP_DIR}/pull.json")"
  PR_STATE_OPEN="$(jq -r '.state // empty' "${TMP_DIR}/pull.json")"
  PR_IS_DRAFT="$(jq -r '.draft // false' "${TMP_DIR}/pull.json")"
  STATE="$(jq -r '.mergeable_state // "unknown"' "${TMP_DIR}/pull.json")"

  if [ "${PR_STATE_OPEN}" != "open" ] || [ "${PR_BASE_REF}" != "${BASE_BRANCH}" ] || [ "${PR_IS_DRAFT}" = "true" ]; then
    echo "PR #${PR} state invalid (state=${PR_STATE_OPEN}, base=${PR_BASE_REF}, draft=${PR_IS_DRAFT}); not promoting" >&2
    exit 1
  fi

  if [ "${HEAD_SHA}" = "${EXPECTED_SHA}" ]; then
    SYNC_WAIT_REMAINING=0
  elif [ "${SYNC_WAIT_REMAINING}" -gt 0 ] && [ -n "${PREV_REMOTE_SHA}" ] && [ "${HEAD_SHA}" = "${PREV_REMOTE_SHA}" ]; then
    SYNC_WAIT_REMAINING=$((SYNC_WAIT_REMAINING - 1))
    sleep "${SYNC_POLL_SECONDS}"
    continue
  else
    echo "PR #${PR} head SHA changed unexpectedly to ${HEAD_SHA:-empty} (expected ${EXPECTED_SHA}); not promoting" >&2
    exit 1
  fi

  case "${STATE}" in
    dirty)
      echo "PR #${PR} has merge conflicts; not promoting" >&2
      exit 1
      ;;
    behind)
      behind_updates=$((behind_updates + 1))
      if [ "${behind_updates}" -gt 3 ]; then
        echo "PR #${PR} fell behind ${BASE_BRANCH} repeatedly; not promoting" >&2
        exit 1
      fi
      OLD_EXPECTED_SHA="${EXPECTED_SHA}"
      if ! refresh_local_head_and_diff; then
        echo "No remaining commits to publish after rebasing onto origin/${BASE_BRANCH}."
        exit 0
      fi
      discover_expected_pr_workflows "synchronize" > "${TMP_DIR}/expected.json"
      git push --force-with-lease="refs/heads/${BRANCH}:${OLD_EXPECTED_SHA}" origin "HEAD:refs/heads/${BRANCH}"
      PREV_REMOTE_SHA="${OLD_EXPECTED_SHA}"
      SYNC_WAIT_REMAINING=6
      : > "${COOLDOWN_FILE}"
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
  esac

  if ! gh api --paginate "repos/${REPO}/actions/runs?head_sha=${EXPECTED_SHA}&event=pull_request&per_page=100" 2>/dev/null \
      | jq -s '{workflow_runs: (map(.workflow_runs // []) | add)}' > "${TMP_DIR}/runs.json"; then
    sleep "${POLL_SECONDS}"
    continue
  fi

  # Evaluate action_required runs with strict PR, branch, repo, base, SHA, and trusted-workflow authorisation.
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
        | select(.event == "pull_request" and belongs_to_our_pr_or_branch(.))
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
    if [ -s "${TMP_DIR}/workflow_diff.txt" ]; then
      echo "Refusing to auto-approve action_required runs because .github/workflows/ changed relative to origin/${BASE_BRANCH}" >&2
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

  if ! gh api --paginate "repos/${REPO}/commits/${EXPECTED_SHA}/check-runs?per_page=100" 2>/dev/null \
      | jq -s '{check_runs: (map(.check_runs // []) | add)}' > "${TMP_DIR}/checks.json"; then
    sleep "${POLL_SECONDS}"
    continue
  fi

  if ! gh api --paginate "repos/${REPO}/commits/${EXPECTED_SHA}/statuses?per_page=100" 2>/dev/null \
      | jq -s '{statuses: (map(if type == "array" then . else (.statuses // []) end) | add // [])}' > "${TMP_DIR}/statuses.json"; then
    sleep "${POLL_SECONDS}"
    continue
  fi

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
    | ($expected[0] // {}) as $exp_doc
    | ($runs[0] // {}) as $rdoc
    | ($checks[0] // {}) as $cdoc
    | ($statuses[0] // {}) as $sdoc
    | if ($exp_doc | type) != "object" or (($exp_doc.workflows // []) | length) == 0 then
        "FAIL\tinvalid or empty expected workflow inventory"
      else
        ($exp_doc.workflows) as $exp_wfs
        | ($exp_wfs | map(.path)) as $exp_paths
        | ($exp_doc.allowed_skip_workflow_jobs // []) as $allow_wf_skips
        | ($exp_doc.allowed_skip_external_checks // []) as $allow_ext_skips
        | def is_allowed_wf_job_skip($wf_path; $job_name):
            ($allow_wf_skips | index("\($wf_path)#\($job_name)")) != null;
          def is_allowed_ext_skip($c):
            any($allow_ext_skips[]; .name == ($c.name // "") and .app == ($c.app.slug // ""));
          def matching_pr_runs:
            [($rdoc.workflow_runs // [])[] | select(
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
          def pr_bound_runs:
            matching_pr_runs
            | group_by(.workflow_id // .path)
            | map(sort_by(.id) | last);
          def superseded_suite_ids($latest):
            ($latest | map(.check_suite_id // -1)) as $active_sids
            | [ matching_pr_runs[] | (.check_suite_id // -1) | select(. >= 0 and (($active_sids | index(.)) == null)) ];
          def wf_all_jobs_skip_allowed($wf_path):
            ([$exp_wfs[] | select(.path == $wf_path)] | .[0]) as $sp
            | ($sp != null) and (($sp.required_jobs | length) > 0)
              and ($sp.required_jobs | all(. as $jn | is_allowed_wf_job_skip($wf_path; $jn)));
          def latest_checks_for_suite($sid):
            [($cdoc.check_runs // [])[] | select((.check_suite.id // -1) == $sid)]
            | group_by(.name)
            | map(sort_by(.id) | last);
          def all_latest_checks($superseded):
            [($cdoc.check_runs // [])[] | select((.check_suite.id // -1) as $sid | ($superseded | index($sid)) == null)]
            | group_by([(.check_suite.id // -1), (.app.slug // ""), (.name // "")])
            | map(sort_by(.id) | last);
          def all_latest_statuses:
            [($sdoc.statuses // [])[]]
            | group_by(.context // "")
            | map(sort_by(.id // 0) | last);

          pr_bound_runs as $lr
          | (superseded_suite_ids($lr)) as $sup_sids
          | all_latest_checks($sup_sids) as $all_checks
          | all_latest_statuses as $all_statuses
          | (reduce $lr[] as $w ({}; . + {("\($w.check_suite_id // -99)"): $w.path})) as $suite_to_path
          | def check_skip_permitted($c):
              ($suite_to_path["\($c.check_suite.id // -99)"] // null) as $wf_path
              | if $wf_path != null then
                  is_allowed_wf_job_skip($wf_path; ($c.name // ""))
                else
                  is_allowed_ext_skip($c)
                end;

          # Check any already-failed head check-runs or commit statuses first (including outside workflow suites)
          ([ $all_checks[] | select(
              .status == "completed"
              and .conclusion != "success"
              and ((check_skip_permitted(.) and .conclusion == "skipped") | not)
            ) ]) as $failed_any_checks
          | ([ $all_statuses[] | select([.state] | inside(["failure", "error"])) ]) as $failed_statuses
          | ($lr | map(.path)) as $present_paths
          | [ $exp_paths[] | . as $p | select(($present_paths | index($p)) == null) ] as $missing_wfs
          | ([ $lr[] | select(.status == "completed" and .conclusion != "success" and ((.conclusion == "skipped" and wf_all_jobs_skip_allowed(.path)) | not)) ]) as $failed_wfs
          | ([ $lr[] | select(.status != "completed") ]) as $incomplete_wfs
          | if ($failed_wfs | length) > 0 then
              ($failed_wfs[0]) as $f
              | "FAIL\tPR workflow \($f.name) (\($f.path)) finished with \($f.status)/\($f.conclusion // "none") (\($f.html_url // "no-url"))"
            elif ($failed_any_checks | length) > 0 then
              ($failed_any_checks[0]) as $fc
              | "FAIL\thead check-run \u0027\($fc.name)\u0027 (app: \($fc.app.slug // "unknown")) finished with \($fc.status)/\($fc.conclusion // "none"); mandatory checks must conclude success"
            elif ($failed_statuses | length) > 0 then
              ($failed_statuses[0]) as $fs
              | "FAIL\tcommit status \u0027\($fs.context)\u0027 reported \($fs.state)"
            elif ($lr | length) == 0 or ($missing_wfs | length) > 0 then
              "PENDING\twaiting for PR workflows to register: \($missing_wfs | join(", "))"
            elif ($incomplete_wfs | length) > 0 then
              "PENDING\twaiting for PR workflows to finish: \($incomplete_wfs | map("\(.name):\(.status)") | join(", "))"
            else
              # Every PR workflow completed with conclusion == success. Verify exact required_jobs inventory per workflow.
              ([
                $exp_wfs[] as $spec
                | ($lr | map(select(.path == $spec.path)) | .[0]) as $wf
                | (latest_checks_for_suite($wf.check_suite_id)) as $sc
                | ($sc | map(.name)) as $sc_names
                | [ $spec.required_jobs[] | . as $rj | select(($sc_names | index($rj)) == null) ] as $missing_jobs
                | if ($sc | any(.status != "completed")) then
                    {kind: "pending_jobs", msg: "waiting for job check-runs in \($wf.name)"}
                  elif ($missing_jobs | length) > 0 then
                    {kind: "missing_jobs", msg: "PR workflow \($wf.name) (\($spec.path)) completed without required job check-runs: \($missing_jobs | join(", "))"}
                  else
                    empty
                  end
              ] + [
                $lr[] | . as $extra_wf | select(($exp_paths | index($extra_wf.path)) == null)
                | (latest_checks_for_suite($extra_wf.check_suite_id)) as $esc
                | if ($esc | length) == 0 then
                    {kind: "missing_jobs", msg: "PR workflow \($extra_wf.name) (\($extra_wf.path)) completed without starting any job check-runs"}
                  elif ($esc | any(.status != "completed")) then
                    {kind: "pending_jobs", msg: "waiting for job check-runs in \($extra_wf.name)"}
                  else
                    empty
                  end
              ]) as $suite_issues
              | ([ $all_checks[] | select(.status != "completed") ]) as $pending_any_checks
              | ([ $all_statuses[] | select(.state != "success") ]) as $pending_statuses
              | ([ $all_checks[] | select(.name == "release-gate") ] | sort_by(.started_at // "", .id) | last) as $gc
              | if ($suite_issues | any(.kind == "missing_jobs")) then
                  "FAIL\t\(($suite_issues | map(select(.kind == "missing_jobs")) | .[0].msg))"
                elif ($suite_issues | any(.kind == "pending_jobs")) then
                  "PENDING\t\(($suite_issues | map(select(.kind == "pending_jobs")) | .[0].msg))"
                elif ($pending_any_checks | length) > 0 then
                  "PENDING\twaiting for head check-runs to finish: \($pending_any_checks | map("\(.name):\(.status)") | join(", "))"
                elif ($pending_statuses | length) > 0 then
                  "PENDING\twaiting for commit statuses to finish: \($pending_statuses | map("\(.context):\(.state)") | join(", "))"
                elif $gc == null or $gc.status != "completed" or $gc.conclusion != "success" then
                  "FAIL\trelease-gate check-run missing or unsuccessful"
                else
                  "PASS\tall \($lr | length) PR workflows (\($all_checks | length) check-runs, \($all_statuses | length) commit statuses) passed"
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

  if ! gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull_pre_merge.json" 2>/dev/null; then
    sleep "${POLL_SECONDS}"
    continue
  fi

  CURRENT_SHA="$(jq -r '.head.sha // empty' "${TMP_DIR}/pull_pre_merge.json")"
  CURRENT_BASE="$(jq -r '.base.ref // empty' "${TMP_DIR}/pull_pre_merge.json")"
  CURRENT_OPEN="$(jq -r '.state // empty' "${TMP_DIR}/pull_pre_merge.json")"
  CURRENT_DRAFT="$(jq -r '.draft // false' "${TMP_DIR}/pull_pre_merge.json")"
  PRE_MERGE_STATE="$(jq -r '.mergeable_state // empty' "${TMP_DIR}/pull_pre_merge.json")"

  if [ "${CURRENT_SHA}" != "${EXPECTED_SHA}" ] || [ "${CURRENT_BASE}" != "${BASE_BRANCH}" ] || [ "${CURRENT_OPEN}" != "open" ] || [ "${CURRENT_DRAFT}" = "true" ]; then
    echo "Pre-merge PR state mismatch on PR #${PR} (head=${CURRENT_SHA:-empty}, expected=${EXPECTED_SHA}, base=${CURRENT_BASE}, state=${CURRENT_OPEN}, draft=${CURRENT_DRAFT}); not promoting" >&2
    exit 1
  fi

  case "${PRE_MERGE_STATE}" in
    dirty)
      echo "PR #${PR} has merge conflicts; not promoting" >&2
      exit 1
      ;;
    behind)
      behind_updates=$((behind_updates + 1))
      if [ "${behind_updates}" -gt 3 ]; then
        echo "PR #${PR} fell behind ${BASE_BRANCH} repeatedly; not promoting" >&2
        exit 1
      fi
      OLD_EXPECTED_SHA="${EXPECTED_SHA}"
      if ! refresh_local_head_and_diff; then
        echo "No remaining commits to publish after rebasing onto origin/${BASE_BRANCH}."
        exit 0
      fi
      discover_expected_pr_workflows "synchronize" > "${TMP_DIR}/expected.json"
      git push --force-with-lease="refs/heads/${BRANCH}:${OLD_EXPECTED_SHA}" origin "HEAD:refs/heads/${BRANCH}"
      PREV_REMOTE_SHA="${OLD_EXPECTED_SHA}"
      SYNC_WAIT_REMAINING=6
      : > "${COOLDOWN_FILE}"
      sleep "${SYNC_POLL_SECONDS}"
      continue
      ;;
    ""|unknown)
      sleep "${SYNC_POLL_SECONDS}"
      continue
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
