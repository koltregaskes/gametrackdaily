#!/usr/bin/env bash
# Publish the current HEAD commit to main through the release gate and all PR checks.
#
# main is protected by a required "release-gate" check, so a direct bot push
# is rejected (GH006). Instead this pushes HEAD to a dedicated bot branch,
# opens or reuses a pull request, approves every action_required pull_request
# workflow run on the PR head, waits for every expected pull_request workflow
# to materialise real job check-runs and succeed, keeps the branch current when
# it falls behind, and squash-merges locked to the verified head SHA.
#
# Usage: publish-via-gate.sh "<pr title>" <branch-slug>
# Requires: git, gh (GH_TOKEN), jq, GITHUB_REPOSITORY, GITHUB_REPOSITORY_OWNER.
set -euo pipefail

TITLE="${1:?usage: publish-via-gate.sh <title> <branch-slug>}"
SLUG="${2:?usage: publish-via-gate.sh <title> <branch-slug>}"
BRANCH="bot/publish-${SLUG}"
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
OWNER="${GITHUB_REPOSITORY_OWNER:-${REPO%%/*}}"
DEADLINE_SECONDS="${PUBLISH_GATE_TIMEOUT_SECONDS:-1800}"
POLL_SECONDS="${PUBLISH_GATE_POLL_SECONDS:-20}"
SYNC_POLL_SECONDS="${PUBLISH_GATE_SYNC_POLL_SECONDS:-5}"
APPROVE_COOLDOWN_SECONDS="${PUBLISH_GATE_APPROVE_COOLDOWN_SECONDS:-60}"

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

git config user.name "github-actions[bot]" 2>/dev/null || true
git config user.email "41898282+github-actions[bot]@users.noreply.github.com" 2>/dev/null || true

# Rebase onto current main so the pull request carries only this publish.
git fetch --no-tags origin main
git rebase origin/main

EXPECTED_SHA="$(git rev-parse HEAD)"
if [ "${EXPECTED_SHA}" = "$(git rev-parse origin/main)" ]; then
  echo "No new commits to publish."
  exit 0
fi

discover_expected_pr_workflows() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - <<'PY'
# BEGIN_DISCOVER_PY
import json, os, re

try:
    import yaml
except ImportError:
    yaml = None

def has_unfiltered_pr_stdlib(text):
    lines = text.splitlines()
    in_on = False
    on_indent = 0
    in_pr = False
    pr_indent = 0
    saw_pr = False
    filtered = False
    for raw in lines:
        stripped = raw.split("#", 1)[0].rstrip()
        if not stripped.strip():
            continue
        indent = len(stripped) - len(stripped.lstrip(" "))
        tok = stripped.strip()
        if not in_on:
            m = re.match(r"^(?:on|'on'|\"on\")\s*:(.*)$", tok)
            if indent == 0 and m:
                rest = m.group(1).strip()
                if rest == "pull_request":
                    return True
                if rest.startswith("[") and re.search(r"\bpull_request\b", rest):
                    return True
                in_on = True
                on_indent = indent
            continue
        if indent <= on_indent:
            break
        if in_pr and indent <= pr_indent:
            in_pr = False
        if not in_pr:
            if re.match(r"^-\s*pull_request\s*$", tok):
                return True
            m = re.match(r"^pull_request\s*:(.*)$", tok)
            if m:
                saw_pr = True
                in_pr = True
                pr_indent = indent
        else:
            if re.match(r"^(?:paths|paths-ignore|branches-ignore)\s*:", tok):
                filtered = True
    return saw_pr and not filtered

wf_dir = os.path.join(".github", "workflows")
expected = []
if os.path.isdir(wf_dir):
    for entry in sorted(os.listdir(wf_dir)):
        if not (entry.endswith(".yml") or entry.endswith(".yaml")):
            continue
        full = os.path.join(wf_dir, entry)
        try:
            with open(full, "r", encoding="utf-8") as f:
                raw_text = f.read()
        except Exception:
            continue
        unfiltered = False
        if yaml is not None:
            try:
                doc = yaml.safe_load(raw_text)
            except Exception:
                doc = None
            if isinstance(doc, dict):
                triggers = doc.get("on") if "on" in doc else doc.get(True)
                if triggers == "pull_request":
                    unfiltered = True
                elif isinstance(triggers, list) and "pull_request" in triggers:
                    unfiltered = True
                elif isinstance(triggers, dict) and "pull_request" in triggers:
                    cfg = triggers["pull_request"]
                    if cfg is None:
                        unfiltered = True
                    elif isinstance(cfg, dict) and not any(k in cfg for k in ("paths", "paths-ignore", "branches-ignore")):
                        branches = cfg.get("branches")
                        if isinstance(branches, str):
                            branches = [branches]
                        types = cfg.get("types")
                        if isinstance(types, str):
                            types = [types]
                        branches_ok = branches is None or (isinstance(branches, list) and any(b in branches for b in ("main", "*", "**")))
                        types_ok = types is None or (isinstance(types, list) and ("opened" in types and "synchronize" in types))
                        if branches_ok and types_ok:
                            unfiltered = True
        else:
            unfiltered = has_unfiltered_pr_stdlib(raw_text)
        if unfiltered:
            expected.append(f".github/workflows/{entry}")
if ".github/workflows/release-gate.yml" not in expected and os.path.isfile(".github/workflows/release-gate.yml"):
    expected.append(".github/workflows/release-gate.yml")
print(json.dumps(sorted(set(expected))))
# END_DISCOVER_PY
PY
  else
    printf '[".github/workflows/release-gate.yml"]\n'
  fi
}

discover_expected_pr_workflows > "${TMP_DIR}/expected.json"
EXPECTED_SUMMARY="$(jq -c '.' "${TMP_DIR}/expected.json")"

git push --force origin "HEAD:refs/heads/${BRANCH}"

PR="$(gh api "repos/${REPO}/pulls?head=${OWNER}:${BRANCH}&state=open" --jq '.[0].number // empty')"
if [ -z "${PR}" ]; then
  PR="$(gh api -X POST "repos/${REPO}/pulls" \
    -f "title=${TITLE}" \
    -f "head=${BRANCH}" \
    -f "base=main" \
    -f "body=Automated publish. All pull request checks (including release-gate) must pass before merge." \
    --jq '.number')"
fi
echo "Gated publish: PR #${PR} on ${BRANCH} (expected PR workflows: ${EXPECTED_SUMMARY})"

deadline=$((SECONDS + DEADLINE_SECONDS))
merge_failures=0
approve_failures=0
STALE_SHA=""

while [ "${SECONDS}" -lt "${deadline}" ]; do
  if ! gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull.json" 2>/dev/null; then
    sleep "${POLL_SECONDS}"
    continue
  fi
  HEAD_SHA="$(jq -r '.head.sha // empty' "${TMP_DIR}/pull.json")"
  STATE="$(jq -r '.mergeable_state // "unknown"' "${TMP_DIR}/pull.json")"

  if [ -z "${HEAD_SHA}" ]; then
    sleep "${SYNC_POLL_SECONDS}"
    continue
  fi
  if [ -n "${STALE_SHA}" ]; then
    if [ "${HEAD_SHA}" = "${STALE_SHA}" ]; then
      sleep "${SYNC_POLL_SECONDS}"
      continue
    fi
    EXPECTED_SHA="${HEAD_SHA}"
    STALE_SHA=""
    : > "${COOLDOWN_FILE}"
  fi
  if [ -n "${EXPECTED_SHA}" ] && [ "${HEAD_SHA}" != "${EXPECTED_SHA}" ]; then
    sleep "${SYNC_POLL_SECONDS}"
    continue
  fi

  case "${STATE}" in
    dirty)
      echo "PR #${PR} has merge conflicts; not promoting" >&2
      exit 1
      ;;
    behind)
      if gh api -X PUT "repos/${REPO}/pulls/${PR}/update-branch" >/dev/null 2>&1; then
        STALE_SHA="${HEAD_SHA}"
        EXPECTED_SHA=""
      fi
      sleep "${POLL_SECONDS}"
      continue
      ;;
  esac

  if ! gh api --paginate "repos/${REPO}/actions/runs?head_sha=${HEAD_SHA}&event=pull_request&per_page=100" 2>/dev/null \
      | jq -s '{workflow_runs: (map(.workflow_runs // []) | add)}' > "${TMP_DIR}/runs.json"; then
    sleep "${POLL_SECONDS}"
    continue
  fi

  # Bot-authored PRs place every pull_request workflow run into action_required
  # with zero jobs until approved. Approve every pull_request run on HEAD_SHA.
  ACTION_REQUIRED_IDS="$(jq -r '
    [(.workflow_runs // [])[] | select(.event == "pull_request")]
    | group_by(.workflow_id // .path)
    | map(sort_by(.id) | last)
    | map(select(.status == "action_required" or .conclusion == "action_required"))
    | map(.id)
    | .[]' "${TMP_DIR}/runs.json")"

  if [ -n "${ACTION_REQUIRED_IDS}" ]; then
    attempted_now=0
    approved_now=0
    failed_now=0
    for RUN_ID in ${ACTION_REQUIRED_IDS}; do
      if is_approval_cooling_down "${RUN_ID}" "${SECONDS}"; then
        continue
      fi
      attempted_now=$((attempted_now + 1))
      if gh api -X POST "repos/${REPO}/actions/runs/${RUN_ID}/approve" >/dev/null 2>&1; then
        echo "Approved pull_request workflow run ${RUN_ID} on ${HEAD_SHA:0:12}."
        record_approval_cooldown "${RUN_ID}" "$((SECONDS + APPROVE_COOLDOWN_SECONDS))"
        approved_now=$((approved_now + 1))
      else
        echo "Warning: failed to approve workflow run ${RUN_ID} on ${HEAD_SHA:0:12}." >&2
        failed_now=$((failed_now + 1))
      fi
    done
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

  if ! gh api --paginate "repos/${REPO}/commits/${HEAD_SHA}/check-runs?per_page=100" 2>/dev/null \
      | jq -s '{check_runs: (map(.check_runs // []) | add)}' > "${TMP_DIR}/checks.json"; then
    sleep "${POLL_SECONDS}"
    continue
  fi

  EVAL_OUT="$(jq -rn \
    --slurpfile expected "${TMP_DIR}/expected.json" \
    --slurpfile runs "${TMP_DIR}/runs.json" \
    --slurpfile checks "${TMP_DIR}/checks.json" '
    # BEGIN_GATE_JQ
    ($expected[0] // []) as $exp
    | ($runs[0] // {}) as $rdoc
    | ($checks[0] // {}) as $cdoc
    | def is_expected($path): ($exp | index($path)) != null;
      def latest_runs:
        [($rdoc.workflow_runs // [])[] | select(.event == "pull_request")]
        | group_by(.workflow_id // .path)
        | map(sort_by(.id) | last);
      def latest_checks_for_suite($sid):
        [($cdoc.check_runs // [])[] | select((.check_suite.id // -1) == $sid)]
        | group_by(.name)
        | map(sort_by(.id) | last);
      def gate_check:
        [($cdoc.check_runs // [])[] | select(.name == "release-gate")]
        | sort_by(.started_at // "", .id)
        | last;

      latest_runs as $lr
      | ($lr | map(.path)) as $present_paths
      | [$exp[] | . as $p | select(($present_paths | index($p)) == null)] as $missing_expected
      | if ($lr | length) == 0 or ($missing_expected | length) > 0 then
          "PENDING\twaiting for PR workflows to register: \($missing_expected | join(", "))"
        else
          ($lr | map(select(.status != "completed"))) as $incomplete
          | ($lr | map(select(
              .status == "completed" and (
                if (is_expected(.path) or (.path | endswith("/release-gate.yml"))) then .conclusion != "success"
                else ([.conclusion] | inside(["success", "skipped", "neutral"]) | not)
                end
              )
            ))) as $failed_wf
          | if ($failed_wf | length) > 0 then
              ($failed_wf[0]) as $f
              | "FAIL\tPR workflow \($f.name) (\($f.path)) finished with \($f.status)/\($f.conclusion // "none") (\($f.html_url // "no-url"))"
            elif ($incomplete | length) > 0 then
              "PENDING\twaiting for PR workflows to finish: \($incomplete | map("\(.name):\(.status)") | join(", "))"
            else
              ([$lr[] | select(is_expected(.path) or .conclusion == "success") | . as $wf |
                (latest_checks_for_suite($wf.check_suite_id)) as $sc |
                if ($sc | length) == 0 then
                  {kind: "no_jobs", wf: $wf}
                elif ($sc | any(.status != "completed")) then
                  {kind: "pending_jobs", wf: $wf}
                elif ($sc | any(([.conclusion] | inside(["success", "skipped", "neutral"]) | not))) then
                  {kind: "failed_jobs", wf: $wf}
                else empty end
              ]) as $suite_issues
              | (gate_check) as $gc
              | if ($suite_issues | any(.kind == "failed_jobs")) then
                  ($suite_issues | map(select(.kind == "failed_jobs")) | .[0].wf) as $f
                  | "FAIL\tjob check-run failed in PR workflow \($f.name) (\($f.path))"
                elif ($suite_issues | any(.kind == "pending_jobs")) then
                  ($suite_issues | map(select(.kind == "pending_jobs")) | .[0].wf) as $p
                  | "PENDING\twaiting for job check-runs in \($p.name)"
                elif ($suite_issues | any(.kind == "no_jobs")) then
                  ($suite_issues | map(select(.kind == "no_jobs")) | .[0].wf) as $z
                  | "FAIL\tPR workflow \($z.name) (\($z.path)) completed without starting any job check-runs"
                elif $gc == null or $gc.status != "completed" then
                  "PENDING\twaiting for release-gate check-run"
                elif $gc.conclusion != "success" then
                  "FAIL\trelease-gate check-run finished with \($gc.status)/\($gc.conclusion // "none")"
                else
                  "PASS\tall \($lr | length) PR workflows started their jobs and passed"
                end
            end
        end
    # END_GATE_JQ
  ')"

  DECISION="${EVAL_OUT%%	*}"
  DETAIL="${EVAL_OUT#*	}"

  case "${DECISION}" in
    PASS)
      echo "Checks verified on ${HEAD_SHA:0:12}: ${DETAIL}"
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

  if gh api "repos/${REPO}/pulls/${PR}" > "${TMP_DIR}/pull_pre_merge.json" 2>/dev/null; then
    CURRENT_SHA="$(jq -r '.head.sha // empty' "${TMP_DIR}/pull_pre_merge.json")"
    STATE="$(jq -r '.mergeable_state // "unknown"' "${TMP_DIR}/pull_pre_merge.json")"
    if [ -n "${CURRENT_SHA}" ] && [ "${CURRENT_SHA}" != "${HEAD_SHA}" ]; then
      EXPECTED_SHA="${CURRENT_SHA}"
      : > "${COOLDOWN_FILE}"
      sleep "${SYNC_POLL_SECONDS}"
      continue
    fi
  else
    STATE="unknown"
  fi

  case "${STATE}" in
    behind)
      if gh api -X PUT "repos/${REPO}/pulls/${PR}/update-branch" >/dev/null 2>&1; then
        STALE_SHA="${HEAD_SHA}"
        EXPECTED_SHA=""
      fi
      sleep "${POLL_SECONDS}"
      continue
      ;;
    dirty)
      echo "PR #${PR} has merge conflicts; not promoting" >&2
      exit 1
      ;;
  esac

  if gh api -X PUT "repos/${REPO}/pulls/${PR}/merge" \
      -f merge_method=squash \
      -f "sha=${HEAD_SHA}" \
      --jq '.merged' 2>/dev/null | grep -qx true; then
    echo "Published via PR #${PR} (squash merge)."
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
