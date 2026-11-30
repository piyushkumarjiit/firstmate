#!/usr/bin/env bash
# Scenario 1: the armed merge watch reads a failing check rollup.
#   A. ambient global token -> the rollup read is denied 403, so the watch is
#      blind to the failing check (the reported "firstmate has to verify by
#      hand" state).
#   B. config/project-gh-token -> the same watch reports the failing check, and
#      after the token file is rotated the next poll uses the new token without
#      re-arming, proving the token is resolved per command rather than baked
#      into the published poll.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
ROTATED_TOKEN='ghp_baymap_classic_rotated_4242'
URL='https://github.com/o/r/pull/8'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=1
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

arm() { # <home>
  (
    home_env "$1"
    export GH_TOKEN=$GLOBAL_TOKEN
    "$ROOT/bin/fm-pr-check.sh" task-1 "$URL" >/dev/null 2>&1
  )
}

run_poll() { # <home> <label>
  local dir=$1 label=$2
  : > "$dir/denied.log"
  : > "$dir/gh.log"
  (
    home_env "$dir"
    export GH_TOKEN=$GLOBAL_TOKEN
    export FM_TEST_ROLLUP_CONCLUSION=FAILURE
    rc=0
    out=$(bash "$dir/state/task-1.check.sh" 2>&1) || rc=$?
    printf 'poll-exit=%s\n' "$rc"
    printf 'poll-output=%s\n' "${out:-<empty>}"
    printf 'denied-rollup-reads=%s\n' "$(wc -l < "$dir/denied.log" 2>/dev/null || echo 0)"
    printf 'rollup-reads-with-project-token=%s\n' "$(grep -c "^token=$BAYMAP_TOKEN .*statusCheckRollup" "$dir/gh.log" 2>/dev/null || true)"
    printf 'rollup-reads-with-rotated-token=%s\n' "$(grep -c "^token=$ROTATED_TOKEN .*statusCheckRollup" "$dir/gh.log" 2>/dev/null || true)"
    printf 'rollup-reads-with-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN .*statusCheckRollup" "$dir/gh.log" 2>/dev/null || true)"
  ) | sed "s/^/[$label] /" | tee -a "$LAB/s1-watch.log"
}

echo '=== scenario 1: armed merge watch reads a failing check rollup ==='
: > "$LAB/s1-watch.log"

echo '--- case A: no config/project-gh-token (ambient global token) ---'
a=$LAB/s1watch-global
build_home "$a" baymap >/dev/null
write_meta "$a" task-1 baymap
arm "$a"
touch "$a/config/pr-degraded-watch"
run_poll "$a" 'A-global'

echo '--- case B: config/project-gh-token names a project token file ---'
b=$LAB/s1watch-project
build_home "$b" baymap >/dev/null
printf '%s\n' "$BAYMAP_TOKEN" > "$b/tokens/baymap.pat"
printf 'baymap %s\n' "$b/tokens/baymap.pat" > "$b/config/project-gh-token"
write_meta "$b" task-1 baymap
arm "$b"
touch "$b/config/pr-degraded-watch"
run_poll "$b" 'B-project'

echo '--- case C: token file rotated after arming, poll re-run unchanged ---'
printf '%s\n' "$ROTATED_TOKEN" > "$b/tokens/baymap.pat"
run_poll "$b" 'C-rotated'

echo
echo '--- assertions ---'
ok=0
grep -qx '\[A-global\] poll-output=<empty>' "$LAB/s1-watch.log" || { echo 'FAIL: global token should leave the watch blind to the failing rollup'; ok=1; }
grep -qx '\[A-global\] denied-rollup-reads=1' "$LAB/s1-watch.log" || { echo 'FAIL: expected exactly one 403 on the global-token rollup read'; ok=1; }
grep -qx '\[A-global\] rollup-reads-with-global-token=1' "$LAB/s1-watch.log" || { echo 'FAIL: expected the rollup read to be attempted with the ambient global token'; ok=1; }
grep -q '^\[B-project\] poll-output=degraded head=1111111111111111111111111111111111111111 jobs=ci:FAILURE' "$LAB/s1-watch.log" || { echo 'FAIL: project token should let the watch report the failing check'; ok=1; }
grep -qx '\[B-project\] denied-rollup-reads=0' "$LAB/s1-watch.log" || { echo 'FAIL: project-token rollup read was denied'; ok=1; }
grep -qx '\[B-project\] rollup-reads-with-global-token=0' "$LAB/s1-watch.log" || { echo 'FAIL: project-token watch used the global token'; ok=1; }
grep -q '^\[C-rotated\] poll-output=degraded head=1111111111111111111111111111111111111111 jobs=ci:FAILURE' "$LAB/s1-watch.log" || { echo 'FAIL: rotated token watch should still report the failing check'; ok=1; }
grep -qx '\[C-rotated\] rollup-reads-with-rotated-token=1' "$LAB/s1-watch.log" || { echo 'FAIL: poll did not resolve the rotated token at runtime'; ok=1; }
grep -qx '\[C-rotated\] rollup-reads-with-project-token=0' "$LAB/s1-watch.log" || { echo 'FAIL: poll kept using the stale token'; ok=1; }
if [ "$ok" -ne 0 ]; then echo 'SCENARIO 1: FAIL'; exit 1; fi
echo 'SCENARIO 1: PASS'
