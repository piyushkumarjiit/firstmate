#!/usr/bin/env bash
# Scenario 4 (adversarial isolation): one check sweep over two tasks in the
# same home - one project named in config/project-gh-token, one not - must give
# each task only its own credential. The configured task's rollup read carries
# the project token, the unconfigured task keeps the ambient global credential,
# and neither leaks the other's token.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
URL_BAYMAP='https://github.com/o/r/pull/8'
URL_OTHER='https://github.com/o/r/pull/9'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=0
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

echo '=== scenario 4: one sweep, configured and unconfigured projects in one home ==='
: > "$LAB/s4.log"
dir=$LAB/s4-isolation
build_home "$dir" baymap >/dev/null
mkdir -p "$dir/projects/otherproj"
git -C "$dir/projects/otherproj" init -q -b main
printf '# otherproj\n' > "$dir/projects/otherproj/README.md"
git -C "$dir/projects/otherproj" add README.md
git -C "$dir/projects/otherproj" -c user.name='fm lab' -c user.email='lab@example.invalid' commit -qm initial
printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$dir/config/project-gh-token"
write_meta "$dir" task-baymap baymap
write_meta "$dir" task-other otherproj

# Record each task's PR (no degraded watch yet, so no rollup read here).
(
  home_env "$dir"
  export GH_TOKEN=$GLOBAL_TOKEN
  "$ROOT/bin/fm-pr-check.sh" task-baymap "$URL_BAYMAP" >/dev/null 2>&1
  "$ROOT/bin/fm-pr-check.sh" task-other "$URL_OTHER" >/dev/null 2>&1
)
touch "$dir/config/pr-degraded-watch"
: > "$dir/gh.log"

# Bounded sweep: stop after the first completed check sweep.
perl -MPOSIX=WNOHANG -MTime::HiRes=time,sleep -e '
  my ($stop, $left, @cmd) = @ARGV;
  my $pid = fork; die unless defined $pid;
  if (!$pid) { exec @cmd }
  my $last = time;
  while (waitpid($pid, WNOHANG) == 0) {
    my $now = time; $left -= ($now - $last); $last = $now;
    if (-e $stop && $left > 0.2) { $left = 0.2; }
    if ($left <= 0) { kill "TERM", $pid; waitpid $pid, 0; exit 0; }
    sleep 0.02;
  }
' "$dir/state/.last-check" 40 \
  env PATH="$dir/fakebin:$LAB/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
  FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
  FM_PROJECTS_OVERRIDE="$dir/projects" \
  FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
  FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" \
  FM_TEST_GH_DENY_LOG="$dir/denied.log" FM_TEST_HEAD_SHA="$FM_TEST_HEAD_SHA" \
  FM_TEST_ROLLUP_CONCLUSION=SUCCESS \
  "$ROOT/bin/fm-watch.sh" >/dev/null 2>"$dir/watch.err" || true

{
  printf 'sweep-completed=%s\n' "$(test -e "$dir/state/.last-check" && echo yes || echo no)"
  printf 'rollup-reads-with-project-token=%s\n' "$(grep -c "^token=$BAYMAP_TOKEN .*statusCheckRollup" "$dir/gh.log" || true)"
  printf 'rollup-reads-with-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN .*statusCheckRollup" "$dir/gh.log" || true)"
  printf 'rollup-reads-with-any-token=%s\n' "$(grep -c 'statusCheckRollup' "$dir/gh.log" || true)"
  printf 'ambiguous-credential-lines=%s\n' "$(grep -c 'token=<unset> ' "$dir/gh.log" || true)"
  printf 'denied-global-reads=%s\n' "$(test -f "$dir/denied.log" && wc -l < "$dir/denied.log" || echo 0)"
  printf 'contribution-pr8-with-project-token=%s\n' "$(grep -c "^token=$BAYMAP_TOKEN .*pulls/8 " "$dir/gh.log" || true)"
  printf 'contribution-pr9-with-global-token=%s\n' "$(grep -c "^token=$GLOBAL_TOKEN .*pulls/9 " "$dir/gh.log" || true)"
  printf 'token-in-state-files=%s\n' "$(grep -rl -- "$BAYMAP_TOKEN" "$dir/state" 2>/dev/null | wc -l)"
  printf 'token-on-process-cmdline=%s\n' "$(grep '^cmdline=' "$dir/gh.log" | grep -cE -- "$BAYMAP_TOKEN|$GLOBAL_TOKEN" || true)"
  printf '%s\n' '--- rollup reads (token + first 120 chars of argv) ---'
  grep 'statusCheckRollup' "$dir/gh.log" | sed -E 's/(token=[^ ]+ argv=.{0,120}).*/\1/'
} | tee -a "$LAB/s4.log"

echo
echo '--- assertions ---'
ok=0
grep -qx 'sweep-completed=yes' "$LAB/s4.log" || { echo 'FAIL: the bounded sweep did not complete'; ok=1; }
grep -qx 'rollup-reads-with-project-token=1' "$LAB/s4.log" || { echo 'FAIL: configured task did not use its project token'; ok=1; }
grep -qx 'rollup-reads-with-global-token=1' "$LAB/s4.log" || { echo 'FAIL: unconfigured task did not keep the ambient global token'; ok=1; }
grep -qx 'ambiguous-credential-lines=0' "$LAB/s4.log" || { echo 'FAIL: a gh call ran without a credential'; ok=1; }
grep -qx 'contribution-pr8-with-project-token=1' "$LAB/s4.log" || { echo 'FAIL: contributions observer did not read the configured project with its project token'; ok=1; }
grep -qx 'contribution-pr9-with-global-token=1' "$LAB/s4.log" || { echo 'FAIL: contributions observer did not keep the ambient token for the unconfigured project'; ok=1; }
grep -qx 'denied-global-reads=0' "$LAB/s4.log" || { echo 'FAIL: unexpected 403 denials during the sweep'; ok=1; }
grep -qx 'token-on-process-cmdline=0' "$LAB/s4.log" || { echo 'FAIL: a token appeared in a live process command line'; ok=1; }
grep -qx 'token-in-state-files=0' "$LAB/s4.log" || { echo 'FAIL: a token was persisted into state'; ok=1; }
if [ "$ok" -ne 0 ]; then echo 'SCENARIO 4: FAIL'; cat "$dir/watch.err" | tail -5; exit 1; fi
echo 'SCENARIO 4: PASS'
