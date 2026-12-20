#!/usr/bin/env bash
# fm-wave-gate.sh - deterministic CI-on-main wave gate (unblocks next wave only; never merges).
# Usage: fm-wave-gate.sh <project> <wave-id> --charter <path> --charter-task <hold-id>
#   --job <ci-job-name> --wave-tasks <id[,id...]> --next-tasks <id[,id...]>
#   [--junit <path> | --playwright-json <path>] [--test-paths <p1,p2>]
# Exit: 0 passed, 1 failed, 2 failed twice (next task held), 3 CI pending (retry later; not a failure).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-gh-token-lib.sh
. "$SCRIPT_DIR/fm-gh-token-lib.sh"

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
sha256_text() {
  if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum | awk '{print $1}'
  else printf '%s' "$1" | shasum -a 256 | awk '{print $1}'; fi
}

[ "$#" -ge 2 ] || usage
PROJECT=$1 WAVE_ID=$2; shift 2
CHARTER="" CHARTER_TASK="" JOB_NAME="" WAVE_TASKS="" NEXT_TASKS="" JUNIT_PATH="" PW_JSON_PATH="" TEST_PATHS=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --charter) shift; CHARTER=${1:-} ;; --charter-task) shift; CHARTER_TASK=${1:-} ;;
    --job) shift; JOB_NAME=${1:-} ;; --wave-tasks) shift; WAVE_TASKS=${1:-} ;;
    --next-tasks) shift; NEXT_TASKS=${1:-} ;; --junit) shift; JUNIT_PATH=${1:-} ;;
    --playwright-json) shift; PW_JSON_PATH=${1:-} ;; --test-paths) shift; TEST_PATHS=${1:-} ;;
    -h|--help) usage ;; *) usage ;;
  esac; shift
done
[ -n "$PROJECT" ] && [ -n "$WAVE_ID" ] && [ -n "$CHARTER" ] && [ -n "$CHARTER_TASK" ] \
  && [ -n "$JOB_NAME" ] && [ -n "$WAVE_TASKS" ] && [ -n "$NEXT_TASKS" ] || usage
[ -z "$JUNIT_PATH" ] || [ -z "$PW_JSON_PATH" ] || { printf 'fm-wave-gate: specify at most one of --junit or --playwright-json\n' >&2; exit 2; }

FAIL_FILE="$STATE/wave-gate-${PROJECT}-${WAVE_ID}.failures"
PASS_FILE="$STATE/wave-gate-${PROJECT}-${WAVE_ID}.passed"
mkdir -p "$STATE"

record_failure() {
  local reason=$1 count=0
  printf 'fm-wave-gate: %s\n' "$reason" >&2
  [ ! -f "$FAIL_FILE" ] || count=$(tr -dc '0-9' < "$FAIL_FILE")
  count=$(( ${count:-0} + 1 ))
  printf '%s\n' "$count" > "$FAIL_FILE"
  if [ "$count" -ge 2 ]; then
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" hold "${NEXT_TASKS%%,*}" \
      --reason "Wave gate $PROJECT/$WAVE_ID failed $count times: $reason" >/dev/null 2>&1 || true
    exit 2
  fi
  exit 1
}

[ -f "$CHARTER" ] && [ ! -L "$CHARTER" ] || record_failure "charter file missing or symlink: $CHARTER"
charter_bytes=$(wc -c < "$CHARTER" | tr -d ' ')
[ "$charter_bytes" -le 8192 ] || record_failure "charter exceeds 8192 bytes ($charter_bytes)"
charter_digest=$(sha256_text "$(cat "$CHARTER")")
charter_show=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" show "$CHARTER_TASK" --full 2>/dev/null) \
  || record_failure "cannot read charter task $CHARTER_TASK"
recorded_digest=$(printf '%s\n' "$charter_show" | python3 -I -c '
import json, re, sys
txt = sys.stdin.read()
for line in txt.splitlines():
    s = line.lstrip()
    if s.startswith("body:") and s[5:].strip().startswith("\""):
        try: txt += "\n" + json.loads(s[5:].strip())
        except Exception: pass
        break
m = re.search(r"^[ \t]*Decision digest:[ \t]*(\S+)", txt, re.M)
print(m.group(1) if m else "")
' 2>/dev/null || true)
[ -n "$recorded_digest" ] || record_failure "charter task $CHARTER_TASK has no Decision digest"
[ "$charter_digest" = "$recorded_digest" ] || record_failure "charter digest mismatch"

PR_RECORDS=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-wave-prs.XXXXXX")
trap 'rm -f -- "$PR_RECORDS"' EXIT
IFS=',' read -r -a wave_arr <<< "$WAVE_TASKS"
for tid in "${wave_arr[@]}"; do
  [ -n "$tid" ] || continue
  pr_url=""
  [ ! -f "$STATE/$tid.meta" ] || pr_url=$(sed -n 's/^pr=//p' "$STATE/$tid.meta" | head -1)
  [ -n "$pr_url" ] || pr_url=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" show "$tid" --full 2>/dev/null | grep -oE 'https://[^ )]+/pull/[0-9]+' | head -1 || true)
  [[ "$pr_url" =~ ^https?://[^/]+/([^/]+/[^/]+)/pull/([0-9]+) ]] || record_failure "missing or invalid PR URL for $tid"
  repo_slug="${BASH_REMATCH[1]}" pr_num="${BASH_REMATCH[2]}"
  pr_json=$(fm_gh_exec "$CONFIG" "$PROJECT" gh api "repos/$repo_slug/pulls/$pr_num" 2>/dev/null) \
    || record_failure "failed to query PR $repo_slug#$pr_num"
  pr_row=$(printf '%s' "$pr_json" | python3 -I -c 'import json,sys; d=json.load(sys.stdin)
assert d.get("merged") is True
m, mt, b = d.get("merge_commit_sha") or "", d.get("merged_at") or "", (d.get("base") or {}).get("sha") or ""
assert m and mt and b; print(f"{mt}\t{b}\t{m}\t{sys.argv[1]}")' "$repo_slug" 2>/dev/null) \
    || record_failure "PR $repo_slug#$pr_num is not merged or missing merge metadata"
  printf '%s\n' "$pr_row" >> "$PR_RECORDS"
done

[ -s "$PR_RECORDS" ] || record_failure "no merged PRs resolved for --wave-tasks"
first_base_sha=$(LC_ALL=C sort "$PR_RECORDS" | head -1 | cut -f2)
last_line=$(LC_ALL=C sort "$PR_RECORDS" | tail -1)
last_merge_sha=$(printf '%s' "$last_line" | cut -f3)
target_repo=$(printf '%s' "$last_line" | cut -f4)

JSON_PAGES_PY='import json,sys
def pages(s):
    dec, i = json.JSONDecoder(), 0
    while True:
        while i < len(s) and s[i].isspace(): i += 1
        if i >= len(s): return
        d, i = dec.raw_decode(s, i); yield d
'
runs_json=$(fm_gh_exec "$CONFIG" "$PROJECT" gh api --paginate "repos/$target_repo/actions/runs?head_sha=$last_merge_sha&per_page=100" 2>/dev/null) \
  || record_failure "failed to query Actions runs for $last_merge_sha"
runs=$(printf '%s' "$runs_json" | python3 -I -c "$JSON_PAGES_PY"'
for p in pages(sys.stdin.read()):
    for r in p.get("workflow_runs") or []:
        if r.get("id") is not None: print(r["id"], r.get("status") or "")' 2>/dev/null || true)
ci_pending() { printf 'fm-wave-gate: waiting: %s; retry later\n' "$1" >&2; exit 3; }
[ -n "$runs" ] || ci_pending "no Actions runs yet for head_sha=$last_merge_sha"

any_failed=0 any_success=0 any_pending=0
while read -r rid run_status <&3; do
  [ "$run_status" = completed ] || any_pending=1
  jobs_json=$(fm_gh_exec "$CONFIG" "$PROJECT" gh api --paginate "repos/$target_repo/actions/runs/$rid/jobs?per_page=100" 2>/dev/null) \
    || { any_pending=1; continue; }
  run_job=$(printf '%s' "$jobs_json" | python3 -I -c "$JSON_PAGES_PY"'
js = [j for p in pages(sys.stdin.read()) for j in p.get("jobs") or [] if j.get("name") == sys.argv[1]]
print(" ".join({"pending" if j.get("status") != "completed" else "success" if j.get("conclusion") == "success" else "failed" for j in js}))' "$JOB_NAME" 2>/dev/null) || { any_pending=1; continue; }
  case " $run_job " in *" failed "*) any_failed=1 ;; esac
  case " $run_job " in *" success "*) any_success=1 ;; esac
  case " $run_job " in *" pending "*) any_pending=1 ;; esac
done 3<<< "$runs"
[ "$any_failed" -eq 0 ] || record_failure "CI job '$JOB_NAME' did not succeed on $last_merge_sha"
if [ "$any_success" -eq 0 ]; then
  [ "$any_pending" -eq 0 ] || ci_pending "CI job '$JOB_NAME' has not completed on $last_merge_sha"
  record_failure "CI job '$JOB_NAME' not found in any completed run on $last_merge_sha"
fi

if [ -n "$TEST_PATHS" ]; then
  cmp_json=$(fm_gh_exec "$CONFIG" "$PROJECT" gh api "repos/$target_repo/compare/${first_base_sha}...${last_merge_sha}" 2>/dev/null) \
    || record_failure "failed to query compare ${first_base_sha}...${last_merge_sha}"
  violation=$(printf '%s' "$cmp_json" | python3 -I -c 'import fnmatch,json,sys
pats = [p.strip() for p in sys.argv[1].split(",") if p.strip()]
for f in json.load(sys.stdin).get("files") or []:
    fn = f.get("filename") or ""
    if any(fn == p or fn.startswith(p.rstrip("/") + "/") or fnmatch.fnmatch(fn, p) for p in pats):
        print(fn); sys.exit(0)' "$TEST_PATHS" 2>/dev/null || true)
  [ -z "$violation" ] || record_failure "freeze-violation: protected test path modified ($violation)"
fi

if [ -n "$JUNIT_PATH" ]; then
  [ -f "$JUNIT_PATH" ] || record_failure "JUnit report missing: $JUNIT_PATH"
  python3 -I -c 'import sys,xml.etree.ElementTree as ET
r = ET.parse(sys.argv[1]).getroot()
ss = [r] if r.tag == "testsuite" else r.findall(".//testsuite")
t, f, e, s = [sum(int(x.attrib.get(k, 0)) for x in ss) for k in ("tests","failures","errors","skipped")]
assert t > 0 and f == 0 and e == 0 and s == 0' "$JUNIT_PATH" 2>/dev/null \
    || record_failure "non-vacuity check failed for JUnit $JUNIT_PATH"
elif [ -n "$PW_JSON_PATH" ]; then
  [ -f "$PW_JSON_PATH" ] || record_failure "Playwright JSON missing: $PW_JSON_PATH"
  python3 -I -c 'import json,sys; st=json.load(open(sys.argv[1])).get("stats") or {}
assert int(st.get("expected",0)) > 0 and int(st.get("unexpected",0)) == 0 and int(st.get("skipped",0)) == 0 and int(st.get("flaky",0)) == 0' "$PW_JSON_PATH" 2>/dev/null \
    || record_failure "non-vacuity check failed for Playwright JSON $PW_JSON_PATH"
fi

printf '0\n' > "$FAIL_FILE"
printf 'passed_at=%s\nproject=%s\nwave=%s\nlast_merge_sha=%s\njob=%s\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$PROJECT" "$WAVE_ID" "$last_merge_sha" "$JOB_NAME" > "$PASS_FILE"
IFS=',' read -r -a next_arr <<< "$NEXT_TASKS"
for nid in "${next_arr[@]}"; do
  [ -n "$nid" ] || continue
  for blocker in "$WAVE_ID" "$CHARTER_TASK" "${wave_arr[@]}"; do
    [ -z "$blocker" ] || FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" unblock "$nid" --by "$blocker" >/dev/null 2>&1 || true
  done
done
printf 'passed: %s/%s (%s)\n' "$PROJECT" "$WAVE_ID" "$last_merge_sha"
