#!/usr/bin/env bash
# tests/fm-standin-passthrough.test.sh - behavior tests for keeping main awake
# in stand-in mode (fm-supervision-host.sh pass-through, warm-compact, expiry
# notice, and Pi branch dispatch main-only routing).
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/supervision-host-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/supervision-host-helpers.sh"

STANDIN="$ROOT/bin/fm-standin.sh"
DISPATCH_MJS="$ROOT/bin/fm-branch-dispatch.mjs"

write_standin_setup() {
  local home=$1 until_arg=${2:-}
  cat >"$home/config/standin.json" <<'EOF'
{
  "version": 1,
  "dispatch": {
    "role": "standin",
    "fallback_rule_when_contains": "Code review, spec review, or PR review"
  },
  "delegable_classes": ["gate_oversized_diff", "spec_scope_clarification"],
  "limits": {
    "max_concurrent_workers": null,
    "reserve_standin_slot": true,
    "standin_timeout_seconds": 600,
    "max_standin_rounds_per_decision": 1
  },
  "schedule": {
    "default_duration_hours": 8,
    "default_end_local": null,
    "end_behavior": "auto_exit",
    "auto_exit_on_captain_chat": false
  }
}
EOF
  cat >"$home/config/crew-dispatch.json" <<'EOF'
{
  "roles": {
    "standin": [{"harness": "claude", "model": "claude-sonnet-4-6", "effort": "medium"}]
  },
  "rules": []
}
EOF
  if [ -n "$until_arg" ]; then
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$STANDIN" enter --until "$until_arg" >/dev/null
  else
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$STANDIN" enter >/dev/null
  fi
}

seed_branch_eligible_wake() {
  local home=$1
  cat >"$home/state/mate.meta" <<'EOF'
project=demo
window=demo-win
EOF
  cat >"$home/state/mate.status" <<'EOF'
done [at=1700000000]: finished task
EOF
  printf '1700000000\t1\tsignal\tmate.status\tdone [at=1700000000]: finished task\n' >"$home/state/.wake-queue"
}

test_supervision_host_passthrough_while_standin_active() {
  local home
  home=$(make_home standin-passthrough attended)
  write_standin_setup "$home"
  echo handle >"$home/stub-mode"
  start_session "$home"

  park_again "$home"
  append_status "$home" 'ready for review'
  wait_until_deadline 60 host_exited "$home" || fail "standin passthrough: host did not exit to main"

  [ "$(engine_calls "$home")" -eq 0 ] || fail "standin passthrough: stub engine must receive 0 invocations, got $(engine_calls "$home")"
  assert_re '^signal: .*demo\.status' "$home/host.out" "standin passthrough: wake reason line must reach main"
  assert_re '	pass-through	standin	' "$home/state/.supervision-host.log" "standin passthrough: log must record standin pass-through"
  watcher_live "$home" || fail "standin passthrough: successor watcher must be detached and live"
  main_drain_and_ack "$home"
  pass "supervision-host passes wakes straight to main with 0 engine calls while state/.standin is active"
}

test_warm_compact_fires_while_standin_active() {
  local home ended
  home=$(make_home standin-warm attended claude)
  write_standin_setup "$home"
  echo noreport >"$home/stub-mode"
  printf 'idle-seconds=60\nmin-context-tokens=1000\n' >"$home/config/warm-compact"
  mkdir -p "$home/claude/projects/p"
  printf '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":90000,"cache_creation_input_tokens":0}}}\n' \
    >"$home/claude/projects/p/warm-sess.jsonl"

  rm -f "$home/host.rc" "$home/park-clock"
  CLAUDE_CONFIG_DIR="$home/claude" FM_WARM_COMPACT_TICK=1 FM_SUPERVISION_HOST_PARK_SECONDS=3000 \
    FM_TEST_SUPERVISION_HOST_CLOCK="$home/park-clock" start_host "$home"
  wait_until 150 watcher_live "$home" || fail "standin warm-compact: watcher never started"
  seed_idle_engine_record "$home" 600
  ended=$(sed -n 's/^ended=//p' "$home/state/.supervision-host-engine")
  echo 10 >"$home/park-clock"
  wait_until 150 compacted_once "$home" || fail "standin warm-compact: warm_compact_tick did not fire while state/.standin active"
  wait_until 100 grep -qx "compacted=$ended" "$home/state/.supervision-host-engine" || fail "standin warm-compact: compacted marker not recorded"
  stop_home_processes "$home"
  wait_until 100 host_exited "$home" || true
  pass "warm_compact_tick still fires while state/.standin is active"
}

test_standin_expired_notice_fires_once() {
  local home
  home=$(make_home standin-expired attended)
  write_standin_setup "$home" "2020-01-01T00:00:00Z"
  echo handle >"$home/stub-mode"
  start_session "$home"

  park_again "$home"
  append_status "$home" 'first wake after expiry'
  wait_until_deadline 60 host_exited "$home" || fail "standin expired: first wake did not exit to main"
  assert_re '^supervision-host: standin-expired$' "$home/host.out" "standin expired: first wake must emit standin-expired"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "standin expired: engine must not run on first expired wake"
  main_drain_and_ack "$home"

  park_again "$home"
  append_status "$home" 'second wake after expiry'
  wait_until_deadline 60 host_exited "$home" || fail "standin expired: second wake did not exit to main"
  assert_no_re '^supervision-host: standin-expired$' "$home/host.out" "standin expired: second wake must not duplicate standin-expired"
  [ "$(engine_calls "$home")" -eq 0 ] || fail "standin expired: engine must not run on second expired wake"
  main_drain_and_ack "$home"
  pass "standin-expired notice fires once per session on the first wake after end_time"
}

test_standin_expired_notice_fires_again_after_extension() {
  local home
  home=$(make_home standin-extended attended)
  write_standin_setup "$home" "2020-01-01T00:00:00Z"
  echo handle >"$home/stub-mode"
  start_session "$home"

  park_again "$home"
  append_status "$home" 'first wake after expiry'
  wait_until_deadline 60 host_exited "$home" || fail "standin extended: first wake did not exit to main"
  assert_re '^supervision-host: standin-expired$' "$home/host.out" "standin extended: first wake must emit standin-expired"
  main_drain_and_ack "$home"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$STANDIN" update-overrides --until "2020-06-01T00:00:00Z" >/dev/null || fail "standin extended: update-overrides --until failed"

  park_again "$home"
  append_status "$home" 'wake after the extended end time'
  wait_until_deadline 60 host_exited "$home" || fail "standin extended: wake after extension did not exit to main"
  assert_re '^supervision-host: standin-expired$' "$home/host.out" "standin extended: new end time must emit standin-expired again"
  main_drain_and_ack "$home"
  pass "standin-expired notice fires again once an extended end time passes"
}

test_pi_branch_dispatch_main_only_while_standin_active() {
  local home offer_out scope_out
  home=$(make_home standin-pi attended)
  seed_branch_eligible_wake "$home"

  # Baseline: without state/.standin, routine signal wake is branch-eligible.
  offer_out=$(printf 'signal: %s/state/mate.status\n' "$home" | FM_STATE_OVERRIDE="$home/state" node "$DISPATCH_MJS" offer)
  printf '%s\n' "$offer_out" | grep -qx 'eligible=1' || fail "baseline offer should be eligible=1, got: $offer_out"

  # With state/.standin present, offer and scope classify everything as main-only.
  write_standin_setup "$home"
  offer_out=$(printf 'signal: %s/state/mate.status\n' "$home" | FM_STATE_OVERRIDE="$home/state" node "$DISPATCH_MJS" offer)
  printf '%s\n' "$offer_out" | grep -qx 'eligible=0' || fail "standin offer must be eligible=0 (main-only), got: $offer_out"
  printf '%s\n' "$offer_out" | grep -qx 'corrupted=0' || fail "standin offer must not mark queue corrupted, got: $offer_out"

  scope_out=$(FM_STATE_OVERRIDE="$home/state" node "$DISPATCH_MJS" scope --heartbeat)
  printf '%s\n' "$scope_out" | grep -qx 'rows=' || fail "standin scope must claim 0 rows, got: $scope_out"
  pass "Pi branch dispatch classifies wakes as main-only when state/.standin exists"
}

test_normal_behavior_restored_after_standin_exit() {
  local home offer_out
  home=$(make_home standin-restore attended)
  write_standin_setup "$home"
  seed_branch_eligible_wake "$home"

  offer_out=$(printf 'signal: %s/state/mate.status\n' "$home" | FM_STATE_OVERRIDE="$home/state" node "$DISPATCH_MJS" offer)
  printf '%s\n' "$offer_out" | grep -qx 'eligible=0' || fail "expected eligible=0 before exit, got: $offer_out"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$STANDIN" exit >/dev/null
  [ ! -e "$home/state/.standin" ] || fail "state/.standin must be archived after exit"

  offer_out=$(printf 'signal: %s/state/mate.status\n' "$home" | FM_STATE_OVERRIDE="$home/state" node "$DISPATCH_MJS" offer)
  printf '%s\n' "$offer_out" | grep -qx 'eligible=1' || fail "expected eligible=1 restored after exit, got: $offer_out"

  rm -f "$home/state/.wake-queue" "$home/state/mate.meta" "$home/state/mate.status"
  echo handle >"$home/stub-mode"
  start_session "$home"
  park_again "$home"
  append_status "$home" 'handled after standin exit'
  wait_until 250 handled_at_least "$home" 1 || fail "normal attended dispatch did not resume after standin exit: $(cat "$home/host.out")"
  host_exited "$home" && fail "attended handled wake after standin exit should not exit to main"
  pass "normal host and Pi branch dispatch restored after fm-standin.sh exit"
}

test_supervision_host_passthrough_while_standin_active
test_warm_compact_fires_while_standin_active
test_standin_expired_notice_fires_once
test_standin_expired_notice_fires_again_after_extension
test_pi_branch_dispatch_main_only_while_standin_active
test_normal_behavior_restored_after_standin_exit
