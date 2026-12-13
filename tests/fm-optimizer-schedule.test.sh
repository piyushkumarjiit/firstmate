#!/usr/bin/env bash
# Behavioral tests for bin/fm-optimizer.sh and bin/fm-bootstrap.sh optimizer
# auto-arm/disarm and config validation.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$ROOT/bin/fm-check-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-optimizer-schedule)
OPT="$ROOT/bin/fm-optimizer.sh"
# Keep the no-mistakes state.sqlite source off the operator's real
# ~/.no-mistakes database; these fixtures only seed drive.log data.
export NM_HOME="$TMP_ROOT/no-mistakes-absent"

make_home() {
  local h=$TMP_ROOT/$1
  mkdir -p "$h/config" "$h/data" "$h/state"
  printf '%s\n' manual > "$h/config/backlog-backend"
  printf '%s\n' "$h"
}

run_opt() {
  local h=$1; shift
  FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" FM_CONFIG_OVERRIDE="$h/config" \
    "$OPT" "$@"
}

seed_actionable_drivelogs() {
  local h=$1 i
  for i in 1 2 3; do
    mkdir -p "$h/data/t$i"
    fm_write_meta "$h/state/t$i.meta" "project=/tmp/repos/alpha"
    cat > "$h/data/t$i/drive.log" <<LOG
[fm-deliver] Parked at gate 'review', appended needs-decision to state/t$i.status
[fm-deliver] Running respond in /tmp/wt$i: no-mistakes axi respond --step review --action approve
LOG
  done
}

make_stub_bin() {
  local dir=$TMP_ROOT/bin-$1
  cp -R "$ROOT/bin" "$dir"
  cat > "$dir/fm-optimizer-digest.sh" <<'STUB'
#!/usr/bin/env bash
mode_file="$FM_STATE_OVERRIDE/stub-mode"
printf 'x\n' >> "$FM_STATE_OVERRIDE/stub-calls"
mode=$(cat "$mode_file" 2>/dev/null || echo ok)
case "$mode" in
  fail:*) printf 'fm-optimizer-digest: %s\n' "${mode#fail:}" >&2; exit 1 ;;
  hang) printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/stub-pid"; exec sleep 30 ;;
  *) printf 'status=NO_ACTIONABLE_CLUSTERS actionable=0 top_score=0\n' ;;
esac
STUB
  chmod 755 "$dir/fm-optimizer-digest.sh"
  printf '%s\n' "$dir"
}

run_stub() {
  local bin=$1 h=$2; shift 2
  FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" FM_CONFIG_OVERRIDE="$h/config" \
    "$bin/fm-optimizer.sh" "$@"
}

stub_calls() { if [ -f "$1/state/stub-calls" ]; then wc -l < "$1/state/stub-calls" | tr -d ' '; else echo 0; fi; }

state_get() {
  python3 - "$1/state/optimizer-state.json" "$2" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))
PY
}

age_failure() {
  python3 - "$1/state/optimizer-state.json" <<'PY'
import json, sys, time
p = sys.argv[1]
d = json.load(open(p))
d["last_failed_at"] = int(time.time()) - 3601
json.dump(d, open(p, "w"))
PY
}

test_arm_and_disarm() {
  local h
  h=$(make_home arm)
  if run_opt "$h" arm >/dev/null 2>&1; then
    fail "arm must fail when config/optimizer.json is absent"
  fi
  printf '{"enabled": false}\n' > "$h/config/optimizer.json"
  if run_opt "$h" arm >/dev/null 2>&1; then
    fail "arm must fail when enabled=false"
  fi
  printf '{"enabled": true}\n' > "$h/config/optimizer.json"
  run_opt "$h" arm >/dev/null || fail "arm should succeed when enabled=true"
  [ -x "$h/state/optimizer.check.sh" ] || fail "missing state/optimizer.check.sh"
  [ -f "$h/state/optimizer.check-trust" ] || fail "missing state/optimizer.check-trust"
  fm_custom_check_registered "$h/state" optimizer || fail "optimizer check not registered"

  run_opt "$h" disarm >/dev/null || fail "disarm should succeed"
  [ ! -e "$h/state/optimizer.check.sh" ] || fail "disarm did not remove optimizer.check.sh"
  [ ! -e "$h/state/optimizer.check-trust" ] || fail "disarm did not remove optimizer.check-trust"
  run_opt "$h" disarm >/dev/null || fail "disarm should be idempotent"
  pass "arm/disarm manage trust-bound state/optimizer.check.sh"
}

test_poll_disabled_and_not_due() {
  local h out now
  h=$(make_home notdue)
  out=$(run_opt "$h" poll)
  [ -z "$out" ] || fail "poll when absent should be silent: $out"

  printf '{"enabled": false}\n' > "$h/config/optimizer.json"
  out=$(run_opt "$h" poll)
  [ -z "$out" ] || fail "poll when disabled should be silent: $out"

  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  now=$(date +%s)
  printf '{"version":1,"last_run_at":%s,"last_digest_date":"2026-01-01","last_digest_md":"data/optimizer-digests/2026-01-01.md","last_status":"NO_ACTIONABLE_CLUSTERS","last_actionable_count":0,"last_wake_digest":""}\n' \
    "$((now - 60))" > "$h/state/optimizer-state.json"
  out=$(run_opt "$h" poll)
  [ -z "$out" ] || fail "poll when not due should be silent: $out"
  [ ! -d "$h/data/optimizer-digests" ] || fail "poll when not due must not run digest"
  pass "poll is silent no-op when disabled or not due"
}

test_poll_due_quiet_and_actionable_wake_dedup() {
  local h out out2 today
  h=$(make_home poll)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"

  out=$(run_opt "$h" poll)
  [ -z "$out" ] || fail "poll with no actionable clusters should print nothing: $out"
  [ -f "$h/state/optimizer-state.json" ] || fail "poll did not write state/optimizer-state.json"
  grep -q '"last_status": "NO_ACTIONABLE_CLUSTERS"' "$h/state/optimizer-state.json" \
    || fail "state missing NO_ACTIONABLE_CLUSTERS"

  # Make it due again and seed actionable clusters
  seed_actionable_drivelogs "$h"
  python3 - "$h/state/optimizer-state.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["last_run_at"] = 0
json.dump(d, open(p, "w"))
PY
  out=$(run_opt "$h" poll)
  today=$(TZ=UTC0 date -u +%Y-%m-%d 2>/dev/null || TZ=UTC0 date +%Y-%m-%d)
  case "$out" in
    "optimizer-due digest=data/optimizer-digests/${today}.md clusters=1 top_score="*) ;;
    *) fail "unexpected actionable poll output: $out" ;;
  esac

  # Second poll on same day even with last_run_at=0 must not duplicate wake
  python3 - "$h/state/optimizer-state.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["last_run_at"] = 0
json.dump(d, open(p, "w"))
PY
  out2=$(run_opt "$h" poll)
  [ -z "$out2" ] || fail "second poll on same day duplicated wake: $out2"
  pass "poll updates state, gates quiet runs, and deduplicates same-day wakes"
}

test_run_force_and_status() {
  local h out st
  h=$(make_home runforce)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  seed_actionable_drivelogs "$h"
  out=$(run_opt "$h" run)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "initial run failed: $out"

  out=$(run_opt "$h" run)
  printf '%s\n' "$out" | grep -q 'status=SKIPPED_NOT_DUE' || fail "non-forced run should skip when not due: $out"

  out=$(run_opt "$h" run --force)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "run --force should bypass cadence: $out"

  st=$(run_opt "$h" status)
  printf '%s\n' "$st" | grep -q '^enabled=true$' || fail "status missing enabled=true: $st"
  printf '%s\n' "$st" | grep -q '^cadence=weekly$' || fail "status missing cadence=weekly: $st"
  printf '%s\n' "$st" | grep -q '^armed=false$' || fail "status missing armed=false: $st"
  pass "run --force bypasses cadence and status reports state"
}

test_poll_lock_contention_and_malformed_dedup() {
  local h out out2
  h=$(make_home lock)
  printf '{"enabled": true}\n' > "$h/config/optimizer.json"
  seed_actionable_drivelogs "$h"
  fm_lock_try_acquire "$h/state/.optimizer.lock" || fail "test could not acquire lock"
  out=$(run_opt "$h" poll)
  fm_lock_release "$h/state/.optimizer.lock" || true
  [ -z "$out" ] || fail "poll under lock contention should exit 0 silently: $out"
  [ ! -e "$h/state/optimizer-state.json" ] || fail "poll under lock contention must not write state"
  [ ! -e "$h/data/optimizer-digests" ] || fail "poll under lock contention must not run the digest"
  out=$(run_opt "$h" poll)
  case "$out" in
    optimizer-due\ *) ;;
    *) fail "poll after lock release should run the due digest: $out" ;;
  esac

  printf '{"enabled": "not-a-bool"}\n' > "$h/config/optimizer.json"
  out=$(run_opt "$h" poll)
  printf '%s\n' "$out" | grep -q '^optimizer-config-error: ' || fail "expected optimizer-config-error: $out"
  out2=$(run_opt "$h" poll)
  [ -z "$out2" ] || fail "repeated poll with unchanged malformed config should not repeat error: $out2"
  pass "poll exits silently on lock contention and deduplicates config error"
}

test_poll_digest_failure_records_and_wakes_once() {
  local h bin out st
  h=$(make_home digestfail)
  bin=$(make_stub_bin digestfail)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  printf 'fail:ledger row 7 is malformed\n' > "$h/state/stub-mode"

  out=$(run_stub "$bin" "$h" poll) || fail "poll must exit 0 after a digest failure"
  [ "$out" = "optimizer-error: fm-optimizer-digest: ledger row 7 is malformed" ] \
    || fail "failing digest should emit one optimizer-error line: $out"
  [ "$(state_get "$h" last_status)" = failed ] || fail "state must record last_status=failed"
  [ -n "$(state_get "$h" last_failed_at)" ] || fail "state must record last_failed_at"
  [ -z "$(state_get "$h" last_run_at)" ] || fail "failure must not advance last_run_at"
  st=$(run_stub "$bin" "$h" status)
  printf '%s\n' "$st" | grep -qx 'last_status=failed' || fail "status must show the failure: $st"
  printf '%s\n' "$st" | grep -qx 'last_error=fm-optimizer-digest: ledger row 7 is malformed' \
    || fail "status must show the failure reason: $st"
  printf '%s\n' "$st" | grep -qx 'next_due_at=0' || fail "failure must keep the cadence due date: $st"
  pass "failing digest is recorded, shown in status, and wakes once"
}

test_poll_timed_out_digest_is_recorded() {
  local h bin out st
  h=$(make_home digesthang)
  bin=$(make_stub_bin digesthang)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  printf 'hang\n' > "$h/state/stub-mode"

  timeout -k 1 2 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" \
    FM_CONFIG_OVERRIDE="$h/config" "$bin/fm-optimizer.sh" poll >/dev/null 2>&1 && fail "hung poll should be cut"
  kill "$(cat "$h/state/stub-pid")" 2>/dev/null || true
  [ "$(state_get "$h" last_status)" = failed ] || fail "cut digest must leave last_status=failed"
  [ "$(state_get "$h" last_error)" = "digest did not complete (timed out or interrupted)" ] \
    || fail "cut digest must record why: $(state_get "$h" last_error)"
  st=$(run_stub "$bin" "$h" status)
  printf '%s\n' "$st" | grep -qx 'last_status=failed' || fail "status must show the cut digest: $st"

  out=$(run_stub "$bin" "$h" poll)
  [ -z "$out" ] || fail "poll right after a cut digest must back off silently: $out"
  [ "$(stub_calls "$h")" = 1 ] || fail "poll right after a cut digest must not rerun it"
  pass "timed-out digest is recorded and backs off"
}

test_poll_bounds_slow_digest_below_watcher_cut() {
  local h bin out
  h=$(make_home digestslow)
  bin=$(make_stub_bin digestslow)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  printf 'hang\n' > "$h/state/stub-mode"

  out=$(FM_CHECK_TIMEOUT=7 timeout 6 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" \
    FM_CONFIG_OVERRIDE="$h/config" "$bin/fm-optimizer.sh" poll) || fail "slow digest poll must finish before the watcher cut"
  [ "$out" = "optimizer-error: digest timed out after 2s" ] || fail "slow digest should emit one optimizer-error line: $out"
  [ "$(state_get "$h" last_status)" = failed ] || fail "slow digest must record last_status=failed"

  age_failure "$h"
  out=$(FM_CHECK_TIMEOUT=7 run_stub "$bin" "$h" poll)
  [ "$(stub_calls "$h")" = 2 ] || fail "poll after the backoff hour must retry the slow digest"
  [ -z "$out" ] || fail "same-day repeat timeout must not wake again: $out"
  pass "poll bounds a slow digest below the watcher cut and wakes once per day"
}

test_poll_failure_backoff_and_dedup() {
  local h bin out
  h=$(make_home digestbackoff)
  bin=$(make_stub_bin digestbackoff)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  printf 'fail:boom\n' > "$h/state/stub-mode"

  out=$(run_stub "$bin" "$h" poll)
  [ "$out" = "optimizer-error: fm-optimizer-digest: boom" ] || fail "first failure should wake: $out"
  out=$(run_stub "$bin" "$h" poll)
  [ -z "$out" ] || fail "poll inside the backoff hour must be silent: $out"
  [ "$(stub_calls "$h")" = 1 ] || fail "poll inside the backoff hour must not rerun the digest"

  age_failure "$h"
  out=$(run_stub "$bin" "$h" poll)
  [ "$(stub_calls "$h")" = 2 ] || fail "poll after the backoff hour must retry the digest"
  [ -z "$out" ] || fail "same failure on the same day must not wake again: $out"

  printf 'fail:other error\n' > "$h/state/stub-mode"
  age_failure "$h"
  out=$(run_stub "$bin" "$h" poll)
  [ "$out" = "optimizer-error: fm-optimizer-digest: other error" ] || fail "distinct failure should wake: $out"

  printf 'ok\n' > "$h/state/stub-mode"
  age_failure "$h"
  out=$(run_stub "$bin" "$h" poll)
  [ -z "$out" ] || fail "recovered quiet digest should print nothing: $out"
  [ "$(state_get "$h" last_status)" = NO_ACTIONABLE_CLUSTERS ] || fail "recovery must record digest status"
  [ -n "$(state_get "$h" last_run_at)" ] || fail "recovery must advance last_run_at"
  [ -z "$(state_get "$h" last_error)" ] || fail "recovery must clear last_error"
  pass "digest failure backs off hourly and wakes once per distinct error per day"
}

test_poll_failure_dedup_ignores_temp_suffix() {
  local h bin out
  h=$(make_home digesttmpsuffix)
  bin=$(make_stub_bin digesttmpsuffix)
  printf '{"enabled": true, "cadence": "weekly"}\n' > "$h/config/optimizer.json"
  # Python tempfile.mkstemp(prefix=".<name>.") appends 8 random chars, so the
  # same permission failure carries a different temp filename on every retry.
  printf "fail:[Errno 13] Permission denied: 'data/optimizer-digests/.2026-12-05.json._cdgaw64'\n" > "$h/state/stub-mode"
  out=$(run_stub "$bin" "$h" poll)
  [ "$out" = "optimizer-error: fm-optimizer-digest: [Errno 13] Permission denied: 'data/optimizer-digests/.2026-12-05.json._cdgaw64'" ] \
    || fail "first temp-file failure should wake with the raw error: $out"

  printf "fail:[Errno 13] Permission denied: 'data/optimizer-digests/.2026-12-05.json.k3x9q_7z'\n" > "$h/state/stub-mode"
  age_failure "$h"
  out=$(run_stub "$bin" "$h" poll)
  [ "$(stub_calls "$h")" = 2 ] || fail "poll after the backoff hour must retry the digest"
  [ -z "$out" ] || fail "same error differing only by temp suffix must not wake again: $out"
  case "$(state_get "$h" last_error)" in
    *.2026-12-05.json.k3x9q_7z*) ;;
    *) fail "state must keep the full raw error: $(state_get "$h" last_error)" ;;
  esac
  pass "digest failure dedup ignores random temp-file suffixes"
}

test_bootstrap_integration() {
  local h out
  h=$(make_home boot)
  printf '{"enabled": true}\n' > "$h/config/optimizer.json"
  out=$(FM_HOME="$h" FM_ROOT_OVERRIDE="$h" "$ROOT/bin/fm-bootstrap.sh" --local-only)
  fm_custom_check_registered "$h/state" optimizer || fail "bootstrap did not arm optimizer when enabled (out=$out)"

  printf '{"enabled": false}\n' > "$h/config/optimizer.json"
  out=$(FM_HOME="$h" FM_ROOT_OVERRIDE="$h" "$ROOT/bin/fm-bootstrap.sh" --local-only)
  [ ! -e "$h/state/optimizer.check.sh" ] || fail "bootstrap did not disarm optimizer when disabled"

  printf '{bad json\n' > "$h/config/optimizer.json"
  out=$(FM_HOME="$h" FM_ROOT_OVERRIDE="$h" "$ROOT/bin/fm-bootstrap.sh" --local-only)
  printf '%s\n' "$out" | grep -q '^OPTIMIZER: invalid config/optimizer.json - ' \
    || fail "bootstrap did not emit OPTIMIZER: invalid diagnostic: $out"
  pass "fm-bootstrap.sh validates config and auto-arms/disarms optimizer"
}

test_optimizer_run_passes_helper_flags() {
  local h dir argv
  h=$(make_home helperflags)
  dir=$TMP_ROOT/bin-helperflags
  cp -R "$ROOT/bin" "$dir"
  cat > "$dir/fm-optimizer-digest.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_STATE_OVERRIDE/stub-argv"
printf 'status=NO_ACTIONABLE_CLUSTERS actionable=0 top_score=0\n'
STUB
  chmod 755 "$dir/fm-optimizer-digest.sh"
  printf '{"enabled": true, "cadence": "weekly", "lookback_days": 10, "sources": {"fleet_ledger": false}}\n' > "$h/config/optimizer.json"
  run_stub "$dir" "$h" run >/dev/null || fail "optimizer run with helper flags failed"
  argv=$(tr '\n' ' ' < "$h/state/stub-argv")
  case "$argv" in
    "--date "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]" --days 10 "*"--no-fleet-ledger"*) ;;
    *) fail "unexpected argv passed to digest: $argv" ;;
  esac
  pass "fm-optimizer.sh passes helper flags to digest CLI"
}

test_arm_and_disarm
test_poll_disabled_and_not_due
test_poll_due_quiet_and_actionable_wake_dedup
test_run_force_and_status
test_poll_lock_contention_and_malformed_dedup
test_poll_digest_failure_records_and_wakes_once
test_poll_timed_out_digest_is_recorded
test_poll_bounds_slow_digest_below_watcher_cut
test_poll_failure_backoff_and_dedup
test_poll_failure_dedup_ignores_temp_suffix
test_bootstrap_integration
test_optimizer_run_passes_helper_flags
