#!/usr/bin/env bash
# Scenario 5: the contributions observer resolves each observed pull request to
# its own project - from the backlog's repo field for one, and from the
# project clone's git remote for the other - and every forge read issued for
# that URL carries that project's token. The armed contributions.check.sh
# watcher does the same, and no token reaches the published script or the
# durable observation record.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
OTHER_TOKEN='ghp_otherproj_classic_7777'
NOW='2026-09-16T08:00:00Z'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=0
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

echo '=== scenario 5: contributions observer resolves per-project tokens ==='
: > "$LAB/s5.log"
dir=$LAB/s5-contrib
build_home "$dir" baymap >/dev/null
git -C "$dir/projects/baymap" remote set-url origin https://github.com/o/r.git
mkdir -p "$dir/projects/otherproj"
git -C "$dir/projects/otherproj" init -q -b main
printf '# otherproj\n' > "$dir/projects/otherproj/README.md"
git -C "$dir/projects/otherproj" add README.md
git -C "$dir/projects/otherproj" -c user.name='fm lab' -c user.email='lab@example.invalid' commit -qm initial
git -C "$dir/projects/otherproj" remote add origin git@github.com:o/other.git
printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
printf '%s\n' "$OTHER_TOKEN" > "$dir/tokens/other.pat"
cat > "$dir/config/project-gh-token" <<EOF
baymap $dir/tokens/baymap.pat
otherproj $dir/tokens/other.pat
EOF
# pull/8 names its project explicitly; pull/7 has no repo field, so the
# observer must fall back to the clone's git remote to find otherproj.
cat > "$dir/data/backlog.md" <<EOF
# Backlog

## Queued

- [ ] ship-baymap - Ship https://github.com/o/r/pull/8 (repo: baymap) (kind: ship)
- [ ] ship-other - Ship https://github.com/o/other/pull/7 (kind: ship)
EOF

observe_once() { # <label>
  local label=$1 out rc=0
  : > "$dir/gh.log"
  (
    home_env "$dir"
    export GH_TOKEN=$GLOBAL_TOKEN
    export FM_CONTRIBUTIONS_NOW="$NOW"
    set +e
    out=$("$ROOT/bin/fm-contributions.sh" poll 2>&1)
    rc=$?
    set -e
    printf 'poll-exit=%s\n' "$rc"
    printf 'poll-diagnostics=%s\n' "$(printf '%s' "$out" | grep -v '^●' | grep -v 'WATCHER DOWN' | tr '\n' '|')"
    r8=$(grep '^token=' "$dir/gh.log" | grep -c 'pulls/8' || true)
    w8=$(grep '^token=' "$dir/gh.log" | grep 'pulls/8' | grep -c "^token=$BAYMAP_TOKEN " || true)
    r7=$(grep '^token=' "$dir/gh.log" | grep -c 'pulls/7' || true)
    w7=$(grep '^token=' "$dir/gh.log" | grep 'pulls/7' | grep -c "^token=$OTHER_TOKEN " || true)
    printf 'pr8-reads=%s\n' "$r8"
    printf 'pr8-with-baymap-token=%s\n' "$w8"
    printf 'pr7-reads=%s\n' "$r7"
    printf 'pr7-with-other-token=%s\n' "$w7"
    if [ "$r8" -gt 0 ] && [ "$r8" = "$w8" ]; then printf 'pr8-ok=yes\n'; else printf 'pr8-ok=no\n'; fi
    if [ "$r7" -gt 0 ] && [ "$r7" = "$w7" ]; then printf 'pr7-ok=yes\n'; else printf 'pr7-ok=no\n'; fi
    printf 'any-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN " "$dir/gh.log" || true)"
  ) | sed "s/^/[$label] /" | tee -a "$LAB/s5.log" >/dev/null
}

observe_once 'poll'

# Arm the watcher and drive the generated contributions.check.sh unchanged.
(
  cd "$dir"
  home_env "$dir"
  export GH_TOKEN=$GLOBAL_TOKEN
  export FM_CONTRIBUTIONS_NOW="$NOW"
  "$ROOT/bin/fm-contributions.sh" arm >/dev/null 2>&1
) || true
if [ -f "$dir/state/contributions.check.sh" ]; then
  : > "$dir/gh.log"
  (
    home_env "$dir"
    export GH_TOKEN=$GLOBAL_TOKEN
    export FM_CONTRIBUTIONS_NOW="$NOW"
    set +e
    out=$(bash "$dir/state/contributions.check.sh" 2>&1)
    rc=$?
    set -e
    printf 'armed-exit=%s\n' "$rc"
    r8=$(grep '^token=' "$dir/gh.log" | grep -c 'pulls/8' || true)
    w8=$(grep '^token=' "$dir/gh.log" | grep 'pulls/8' | grep -c "^token=$BAYMAP_TOKEN " || true)
    w7=$(grep '^token=' "$dir/gh.log" | grep 'pulls/7' | grep -c "^token=$OTHER_TOKEN " || true)
    printf 'armed-pr8-reads=%s\n' "$r8"
    printf 'armed-pr8-with-baymap-token=%s\n' "$w8"
    printf 'armed-pr7-with-other-token=%s\n' "$w7"
    if [ "$r8" -gt 0 ] && [ "$r8" = "$w8" ]; then printf 'armed-pr8-ok=yes\n'; else printf 'armed-pr8-ok=no\n'; fi
    if [ "$w7" -gt 0 ]; then printf 'armed-pr7-ok=yes\n'; else printf 'armed-pr7-ok=no\n'; fi
    printf 'armed-any-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN " "$dir/gh.log" || true)"
  ) | sed "s/^/[armed] /" | tee -a "$LAB/s5.log" >/dev/null
fi

{
  printf 'armed-check-present=%s\n' "$(test -f "$dir/state/contributions.check.sh" && echo yes || echo no)"
  if grep -qE -- "$BAYMAP_TOKEN|$OTHER_TOKEN" "$dir/state/contributions.check.sh" 2>/dev/null; then printf 'token-in-armed-check=yes\n'; else printf 'token-in-armed-check=no\n'; fi
  if grep -qE -- "$BAYMAP_TOKEN|$OTHER_TOKEN" "$dir/data/delivery/contributions.json" 2>/dev/null; then printf 'token-in-observation-record=yes\n'; else printf 'token-in-observation-record=no\n'; fi
} | tee -a "$LAB/s5.log"

echo
echo '--- assertions ---'
ok=0
grep -qx '\[poll\] poll-exit=0' "$LAB/s5.log" || { echo 'FAIL: contributions poll failed'; ok=1; }
grep -qx '\[poll\] pr8-ok=yes' "$LAB/s5.log" || { echo 'FAIL: pull/8 (backlog repo field) did not use baymap token'; ok=1; }
grep -qx '\[poll\] pr7-ok=yes' "$LAB/s5.log" || { echo 'FAIL: pull/7 (git remote origin) did not use otherproj token'; ok=1; }
grep -qx '\[poll\] pr7-ok=yes' "$LAB/s5.log" >/dev/null || { echo 'FAIL: pull/8 read leaked another credential'; ok=1; }

grep -qx '\[poll\] any-global-token=0' "$LAB/s5.log" || { echo 'FAIL: observer used the ambient global token for a configured project'; ok=1; }
grep -qx 'armed-check-present=yes' "$LAB/s5.log" || { echo 'FAIL: contributions.check.sh was not armed'; ok=1; }
grep -qx '\[armed\] armed-pr8-ok=yes' "$LAB/s5.log" || { echo 'FAIL: armed watcher did not use baymap token for pull/8'; ok=1; }
grep -qx '\[armed\] armed-pr7-ok=yes' "$LAB/s5.log" || { echo 'FAIL: armed watcher did not use otherproj token for pull/7'; ok=1; }
grep -qx '\[armed\] armed-any-global-token=0' "$LAB/s5.log" || { echo 'FAIL: armed watcher used the global token'; ok=1; }
grep -qx 'token-in-armed-check=no' "$LAB/s5.log" || { echo 'FAIL: published watcher embeds a token'; ok=1; }
grep -qx 'token-in-observation-record=no' "$LAB/s5.log" || { echo 'FAIL: observation record embeds a token'; ok=1; }
if [ "$ok" -ne 0 ]; then echo 'SCENARIO 5: FAIL'; exit 1; fi
echo 'SCENARIO 5: PASS'
