#!/usr/bin/env bash
# tests/fm-standin-recovery.test.sh - crash recovery and bearings visibility tests for stand-in mode.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
STANDIN="$ROOT/bin/fm-standin.sh"
TMP_ROOT=$(fm_test_tmproot fm-standin-recovery)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi gh gh-axi no-mistakes treehouse
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  # Session start only prints its next-step guidance once it owns the session
  # lock, which needs a harness in the process ancestry. CI runs this test with
  # no harness above it, so every queried pid reports a live `claude` harness.
  cat >"$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"comm="*) printf '%s\n' '/usr/local/bin/claude'; exit 0 ;;
  *"args="*) printf '%s\n' 'claude'; exit 0 ;;
  *"ppid="*) exit 1 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

seed_standin_home() {
  local home=$1
  cat >"$home/config/standin.json" <<'JSON'
{
  "version": 1,
  "dispatch": {
    "role": "standin",
    "fallback_rule_when_contains": "Code review, spec review, or PR review"
  },
  "delegable_classes": ["gate_oversized_diff", "spec_scope_clarification"],
  "limits": {
    "max_concurrent_workers": 4,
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
JSON
  cat >"$home/config/crew-dispatch.json" <<'JSON'
{
  "roles": {
    "standin": [{"harness": "claude", "model": "claude-sonnet-4-6", "effort": "medium"}]
  }
}
JSON
}

run_standin_at() {
  local home=$1 now=$2
  shift 2
  FM_TEST_SEAM=1 FM_STANDIN_NOW="$now" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$STANDIN" "$@"
}

run_session_start() {
  local root=$1 home=$2 fakebin=$3 now=${4:-}
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    PATH="$fakebin:$PATH" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="$now" \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_SESSION_START_SKIP_NETWORK=1 \
    "$SESSION_START"
}

test_session_start_active_standin() {
  local world root home fakebin sid out
  world=$(new_world t1)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"

  run_standin_at "$home" "2026-12-05T08:00:00Z" enter \
    --max-workers 6 --deny-class spec_scope_clarification \
    --until "2026-12-05T16:00:00Z" --note "wave 1 first" >/dev/null || fail "enter failed"
  sid=$(jq -r '.session_id' "$home/state/.standin")
  printf "arbiter report\n" >"$home/arbiter-report.md"

  run_standin_at "$home" "2026-12-05T08:30:00Z" record-verdict \
    --task-id task-a --repo demo --class gate_oversized_diff \
    --question "allow test-heavy diff?" --verdict APPROVE --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" --action-taken "responded" >/dev/null || fail "record 1 failed"
  run_standin_at "$home" "2026-12-05T09:00:00Z" record-verdict \
    --task-id task-b --repo demo --class spec_scope_clarification \
    --question "new endpoint?" --verdict ESCALATE --action-taken "held" >/dev/null || fail "record 2 failed"

  cat >"$home/state/scout-standin-1.meta" <<'META'
id=scout-standin-1
kind=scout
repo=demo
standin_scout=1
META

  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T10:00:00Z") || fail "session-start failed"
  [[ "$out" == *"STANDIN: active"* ]] || fail "missing STANDIN: active: $out"
  [[ "$out" == *"$sid"* ]] || fail "missing session_id $sid: $out"
  [[ "$out" == *"decisions=2"* ]] || fail "missing decisions=2: $out"
  [[ "$out" == *"max_workers=6"* ]] || fail "missing overrides summary: $out"
  [[ "$out" == *"scout-standin-1"* ]] || fail "missing in-flight standin scout id: $out"
  pass "session-start reports active stand-in, decisions, overrides, and in-flight scouts"
}

test_session_start_active_standin_keeps_xmode_cadence() {
  local world root home fakebin out
  world=$(new_world t1x)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"
  printf 'FMX_PAIRING_TOKEN=tok-standin\n' >"$home/.env"

  run_standin_at "$home" "2026-12-05T08:00:00Z" enter \
    --until "2026-12-05T16:00:00Z" >/dev/null || fail "enter failed"

  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T10:00:00Z") || fail "session-start failed"
  [[ "$out" == *"Stand-in mode is active"* ]] || fail "missing stand-in next step: $out"
  [[ "$out" == *"X mode is active, so the emitted block's cadence instruction applies."* ]] \
    || fail "missing X-mode cadence line during stand-in: $out"
  pass "session-start keeps X-mode cadence line while stand-in is active"
}

test_session_start_shows_allow_override() {
  local world root home fakebin out
  world=$(new_world t1a)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"

  run_standin_at "$home" "2026-12-05T08:00:00Z" enter \
    --deny-class spec_scope_clarification --until "2026-12-05T16:00:00Z" >/dev/null || fail "enter failed"
  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T09:00:00Z") || fail "session-start failed"
  [[ "$out" == *"delegable=gate_oversized_diff,"* || "$out" == *"delegable=gate_oversized_diff)"* ]] \
    || fail "denied class must be absent from delegable summary: $out"

  run_standin_at "$home" "2026-12-05T09:30:00Z" update-overrides \
    --allow-class spec_scope_clarification >/dev/null || fail "update-overrides failed"
  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T10:00:00Z") || fail "session-start failed"
  local line
  line=$(grep '^STANDIN: active' <<<"$out")
  [[ "$line" == *"delegable="*"spec_scope_clarification"* ]] || fail "allow override not visible in STANDIN line: $line"
  [[ "$line" != *"denied="* ]] || fail "allowed class must no longer be listed as denied: $line"
  pass "session-start STANDIN line shows the delegable classes after an allow override"
}

test_session_start_expired_standin() {
  local world root home fakebin out
  world=$(new_world t2)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"

  run_standin_at "$home" "2026-12-05T08:00:00Z" enter \
    --until "2026-12-05T10:00:00Z" >/dev/null || fail "enter failed"

  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T11:00:00Z") || fail "session-start failed"
  [[ "$out" == *"STANDIN: expired"* ]] || fail "missing STANDIN: expired: $out"
  [[ "$out" == *"bin/fm-standin.sh exit"* ]] || fail "missing exit instruction: $out"
  pass "session-start reports expired stand-in and exit instruction"
}

test_session_start_corrupt_standin_not_reported_active() {
  local world root home fakebin out
  world=$(new_world t2c)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"
  printf '{not json\n' >"$home/state/.standin"

  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T10:00:00Z") || fail "session-start failed"
  [[ "$out" == *"STANDIN: present (corrupt or unreadable"* ]] || fail "missing corrupt STANDIN line: $out"
  [[ "$out" != *"Stand-in mode is active"* ]] || fail "NEXT STEP must not call a corrupt record active: $out"
  [[ "$out" != *"Stand-in mode window has expired"* ]] || fail "NEXT STEP must not call a corrupt record expired: $out"
  pass "session-start does not tell the session to resume a corrupt stand-in record"
}

test_session_start_absent_standin() {
  local world root home fakebin out
  world=$(new_world t3)
  IFS='|' read -r root home fakebin <<<"$world"

  out=$(run_session_start "$root" "$home" "$fakebin" "2026-12-05T10:00:00Z") || fail "session-start failed"
  [[ "$out" == *"STANDIN: none"* ]] || fail "missing STANDIN: none: $out"
  [[ "$out" == *$'AFK\n'* ]] || fail "AFK section missing: $out"
  pass "session-start clean when state/.standin is absent"
}

test_bearings_projects_standin_summary() {
  local world root home fakebin sid json_out toon_out rc=0
  world=$(new_world t4)
  IFS='|' read -r root home fakebin <<<"$world"
  seed_standin_home "$home"

  run_standin_at "$home" "2026-12-05T08:00:00Z" enter \
    --until "2026-12-05T16:00:00Z" >/dev/null || fail "enter failed"
  sid=$(jq -r '.session_id' "$home/state/.standin")
  printf "arbiter report\n" >"$home/arbiter-report.md"

  run_standin_at "$home" "2026-12-05T08:30:00Z" record-verdict \
    --task-id t1 --repo demo --class gate_oversized_diff \
    --question "q1" --verdict APPROVE --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" >/dev/null || fail "v1 failed"
  run_standin_at "$home" "2026-12-05T08:45:00Z" record-verdict \
    --task-id t2 --repo demo --class gate_oversized_diff \
    --question "q2" --verdict FIX --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" >/dev/null || fail "v2 failed"
  run_standin_at "$home" "2026-12-05T09:00:00Z" record-verdict \
    --task-id t3 --repo demo --class spec_scope_clarification \
    --question "q3" --verdict ESCALATE >/dev/null || fail "v3 failed"

  json_out=$(PATH="$fakebin:$PATH" FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T10:00:00Z" \
    FM_BEARINGS_NOW="2026-12-05T10:00:00Z" \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_PROJECTS_OVERRIDE="$home/projects" \
    "$BEARINGS" --json) || rc=$?
  [ "$rc" -eq 0 ] || fail "bearings --json failed with rc=$rc"

  printf '%s\n' "$json_out" | jq -e \
    --arg sid "$sid" \
    '.standin.active == true and .standin.expired == false and .standin.session_id == $sid and .standin.settled_count == 2 and .standin.escalated_count == 1 and (.standin.ledger_path | contains($sid))' \
    >/dev/null || fail "unexpected bearings standin json: $json_out"

  toon_out=$(PATH="$fakebin:$PATH" FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T10:00:00Z" \
    FM_BEARINGS_NOW="2026-12-05T10:00:00Z" \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_PROJECTS_OVERRIDE="$home/projects" \
    "$BEARINGS") || fail "bearings TOON failed"
  [[ "$toon_out" == *"standin:"* ]] || fail "TOON missing standin: $toon_out"
  [[ "$toon_out" == *"settled_count: 2"* ]] || fail "TOON missing settled_count: 2: $toon_out"
  pass "bearings snapshot succeeds and projects stand-in summary in JSON and TOON"
}

test_session_start_active_standin
test_session_start_active_standin_keeps_xmode_cadence
test_session_start_shows_allow_override
test_session_start_expired_standin
test_session_start_corrupt_standin_not_reported_active
test_session_start_absent_standin
test_bearings_projects_standin_summary
