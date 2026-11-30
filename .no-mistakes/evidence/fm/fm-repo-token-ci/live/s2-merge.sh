#!/usr/bin/env bash
# Scenario 2: the merge path.
#   A. With only the ambient global token, the rollup read the merge performs is
#      denied 403, so fm-pr-merge refuses and a human has to finish the merge by
#      hand (the reported pain).
#   B. With config/project-gh-token, the same merge succeeds and the `gh pr
#      merge` invocation itself carries the project token, not the global one.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
URL='https://github.com/o/r/pull/8'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=1
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

echo '=== scenario 2: fm-pr-merge under global 403 vs project token ==='
: > "$LAB/s2.log"

run_merge() { # <home> <label>
  local dir=$1 label=$2 rc=0 out
  rm -f "$dir/denied.log"; : > "$dir/denied.log"; : > "$dir/gh.log"
  (
    home_env "$dir"
    export GH_TOKEN=$GLOBAL_TOKEN
    set +e
    out=$("$ROOT/bin/fm-pr-merge.sh" task-1 "$URL" 2>&1)
    rc=$?
    set -e
    printf 'merge-exit=%s\n' "$rc"
    printf 'merge-output=%s\n' "$(printf '%s' "$out" | tr '\n' '|')"
    printf 'denied-rollup-reads=%s\n' "$(wc -l < "$dir/denied.log")"
    printf 'pr-merge-calls=%s\n' "$(grep -c ' argv=pr merge ' "$dir/gh.log" || true)"
    printf 'pr-merge-with-project-token=%s\n' "$(grep -c "^token=$BAYMAP_TOKEN  *argv=pr merge " "$dir/gh.log" || true)"
    printf 'pr-merge-with-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN  *argv=pr merge " "$dir/gh.log" || true)"
    printf 'gh-calls-with-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN " "$dir/gh.log" || true)"
  ) | sed "s/^/[$label] /" | tee -a "$LAB/s2.log"
}

echo '--- case A: no config/project-gh-token (ambient global token) ---'
a=$LAB/s2-global
build_home "$a" baymap >/dev/null
write_meta "$a" task-1 baymap
run_merge "$a" 'A-global'

echo '--- case B: config/project-gh-token names a project token file ---'
b=$LAB/s2-project
build_home "$b" baymap >/dev/null
printf '%s\n' "$BAYMAP_TOKEN" > "$b/tokens/baymap.pat"
printf 'baymap %s\n' "$b/tokens/baymap.pat" > "$b/config/project-gh-token"
write_meta "$b" task-1 baymap
run_merge "$b" 'B-project'
printf '[B-project] token-in-output=%s\n' "$(grep -c -- "$BAYMAP_TOKEN" "$LAB/s2.log" || true)" | tee -a "$LAB/s2.log"

echo
echo '--- assertions ---'
ok=0
grep -qx '\[A-global\] merge-exit=1' "$LAB/s2.log" || { echo 'FAIL: global token should refuse the merge on the 403 rollup read'; ok=1; }
grep -q '\[A-global\] merge-output=.*could not read the GitHub pull request state before merging' "$LAB/s2.log" || { echo 'FAIL: expected the refused live-state read'; ok=1; }
grep -qx '\[A-global\] pr-merge-calls=0' "$LAB/s2.log" || { echo 'FAIL: refused merge must not reach gh pr merge'; ok=1; }
grep -qx '\[A-global\] denied-rollup-reads=1' "$LAB/s2.log" || { echo 'FAIL: expected the 403 rollup denial on the global-token merge'; ok=1; }
grep -qx '\[B-project\] merge-exit=0' "$LAB/s2.log" || { echo 'FAIL: configured project should merge'; ok=1; }
grep -q '\[B-project\] merge-output=.*verified: https://github.com/o/r/pull/8 is merged' "$LAB/s2.log" || { echo 'FAIL: configured merge should verify the landed result'; ok=1; }
grep -qx '\[B-project\] denied-rollup-reads=0' "$LAB/s2.log" || { echo 'FAIL: project merge hit the global-token 403 path'; ok=1; }
grep -qx '\[B-project\] pr-merge-with-project-token=1' "$LAB/s2.log" || { echo 'FAIL: gh pr merge did not receive the project token'; ok=1; }
grep -qx '\[B-project\] pr-merge-with-global-token=0' "$LAB/s2.log" || { echo 'FAIL: gh pr merge received the global token'; ok=1; }
grep -qx '\[B-project\] gh-calls-with-global-token=0' "$LAB/s2.log" || { echo 'FAIL: merge run used the global token anywhere'; ok=1; }
grep -qx '\[B-project\] token-in-output=0' "$LAB/s2.log" || { echo 'FAIL: merge output leaked the token'; ok=1; }
if [ "$ok" -ne 0 ]; then echo 'SCENARIO 2: FAIL'; exit 1; fi
echo 'SCENARIO 2: PASS'
