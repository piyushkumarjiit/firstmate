#!/usr/bin/env bash
# Scenario 6 (adversarial): the same pull request is attributed to two
# projects that configure *different* token files. The observer must refuse the
# ambiguous attribution instead of guessing one project's credential, and it
# must not reach the forge with either token.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
OTHER_TOKEN='ghp_otherproj_classic_7777'
URL='https://github.com/o/r/pull/8'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=0
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

echo '=== scenario 6: ambiguous project attribution refuses instead of guessing a token ==='
: > "$LAB/s6.log"
dir=$LAB/s6-ambiguous
build_home "$dir" baymap >/dev/null
mkdir -p "$dir/projects/otherproj"
git -C "$dir/projects/otherproj" init -q -b main
printf '# otherproj\n' > "$dir/projects/otherproj/README.md"
git -C "$dir/projects/otherproj" add README.md
git -C "$dir/projects/otherproj" -c user.name='fm lab' -c user.email='lab@example.invalid' commit -qm initial
git -C "$dir/projects/otherproj" remote add origin https://github.com/o/r.git
printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
printf '%s\n' "$OTHER_TOKEN" > "$dir/tokens/other.pat"
cat > "$dir/config/project-gh-token" <<EOF
baymap $dir/tokens/baymap.pat
otherproj $dir/tokens/other.pat
EOF
write_meta "$dir" task-baymap baymap
write_meta "$dir" task-other otherproj
cat > "$dir/data/backlog.md" <<EOF
# Backlog

## Queued

- [ ] ship-baymap - Ship $URL (repo: baymap) (kind: ship)
- [ ] ship-other - Ship $URL (repo: otherproj) (kind: ship)
EOF

out=''
(
  home_env "$dir"
  export GH_TOKEN=$GLOBAL_TOKEN
  export FM_CONTRIBUTIONS_NOW=2026-09-16T08:00:00Z
  set +e
  out=$("$ROOT/bin/fm-contributions.sh" poll 2>&1)
  rc=$?
  set -e
  printf 'poll-exit=%s\n' "$rc"
  printf 'poll-output=%s\n' "$(printf '%s' "$out" | grep -v '^●' | grep -v 'WATCHER DOWN' | tr '\n' ' ')"

  printf 'forge-calls-total=%s\n' "$(grep -c '^token=' "$dir/gh.log" 2>/dev/null || echo 0)"
  if grep -qs 'conflicting project GitHub token configurations' "$dir"/data/*/contributions.json; then
    printf 'recorded-conflict=yes\n'
  else
    printf 'recorded-conflict=no\n'
  fi
  if grep -qsE -- "$BAYMAP_TOKEN|$OTHER_TOKEN" "$dir"/data/*/contributions.json; then
    printf 'token-in-record=yes\n'
  else
    printf 'token-in-record=no\n'
  fi
) | tee "$LAB/s6.log"

echo
echo '--- assertions ---'
ok=0
grep -q 'conflicting project GitHub token configurations' "$LAB/s6.log" || { echo 'FAIL: ambiguous attribution was not reported'; ok=1; }
grep -qx 'forge-calls-total=0' "$LAB/s6.log" || { echo 'FAIL: ambiguous attribution still reached the forge with a guessed token'; ok=1; }
grep -qx 'token-in-record=no' "$LAB/s6.log" || { echo 'FAIL: the record embeds a token'; ok=1; }
grep -qx 'recorded-conflict=yes' "$LAB/s6.log" || { echo 'FAIL: the durable record does not explain the ambiguity'; ok=1; }
if [ "$ok" -ne 0 ]; then echo 'SCENARIO 6: FAIL'; exit 1; fi
echo 'SCENARIO 6: PASS'
