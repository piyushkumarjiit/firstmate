#!/usr/bin/env bash
# tests/fm-standin.test.sh - behavior tests for bin/fm-standin.sh and bin/fm-standin-lib.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-standin-lib.sh
. "$ROOT/bin/fm-standin-lib.sh"

STANDIN="$ROOT/bin/fm-standin.sh"
TMP_ROOT=$(fm_test_tmproot fm-standin-tests)

make_home() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state" "$dir/config" "$dir/data"
  printf '%s\n' "$dir"
}

run_standin() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" "$STANDIN" "$@"
}

write_standin_config() {
  local home=$1 classes=${2:-'["gate_oversized_diff","spec_scope_clarification"]'} max_w=${3:-null} reserve=${4:-true}
  cat >"$home/config/standin.json" <<EOF
{
  "version": 1,
  "dispatch": {
    "role": "standin",
    "fallback_rule_when_contains": "Code review, spec review, or PR review"
  },
  "delegable_classes": $classes,
  "limits": {
    "max_concurrent_workers": $max_w,
    "reserve_standin_slot": $reserve,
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
}

write_dispatch_config() {
  local home=$1 with_role=${2:-0}
  if [ "$with_role" -eq 1 ]; then
    cat >"$home/config/crew-dispatch.json" <<'EOF'
{
  "roles": {
    "standin": [{"harness": "claude", "model": "claude-sonnet-4-6", "effort": "medium"}]
  },
  "rules": [
    {"when": "Code review, spec review, or PR review", "use": [{"harness": "agy", "model": "gemini-4-neon-medium"}]}
  ]
}
EOF
  else
    cat >"$home/config/crew-dispatch.json" <<'EOF'
{
  "rules": [
    {"when": "Other rule", "use": [{"harness": "agy", "model": "gemini-4-hydrogen-medium"}]},
    {"when": "Code review, spec review, or PR review (scout)", "use": [{"harness": "agy", "model": "gemini-4-neon-medium"}, {"harness": "claude", "model": "claude-opus-5-5"}]}
  ]
}
EOF
  fi
}

test_reject_absent_config() {
  local home err rc=0
  home=$(make_home t1)
  err=$(run_standin "$home" enter 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "expected nonzero when config/standin.json absent"
  [[ "$err" == *"standin.json"* ]] || fail "expected actionable error naming standin.json, got: $err"
  [ ! -e "$home/state/.standin" ] || fail "state/.standin must not be created"
  pass "rejects absent config/standin.json"
}

test_reject_invalid_classes() {
  local home err rc=0
  home=$(make_home t2)
  write_standin_config "$home" '["red_ci_merge"]'
  err=$(run_standin "$home" validate 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "expected exit 2 for never-delegable class, got $rc"
  [[ "$err" == *"red_ci_merge"* ]] || fail "expected error naming red_ci_merge, got: $err"

  rc=0
  write_standin_config "$home" '["unknown_foo"]'
  err=$(run_standin "$home" validate 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "expected exit 2 for unknown class, got $rc"
  [[ "$err" == *"unknown_foo"* ]] || fail "expected error naming unknown_foo, got: $err"
  pass "rejects unknown and never-delegable classes with exit 2"
}

test_reject_while_away_active() {
  local home rc=0 before after
  home=$(make_home t3)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  cat >"$home/state/.afk-contract" <<'EOF'
version: 2
entered: 2026-12-05T01:00:00Z
entered_epoch: 1796432400
expected_return: -
reach_channels: none
reach_announced: none
spend_max_concurrent_workers: 4
confirmed: 2026-12-05T01:00:00Z
confirmed_epoch: 1796432400
words: -
EOF
  before=$(cat "$home/state/.afk-contract")
  run_standin "$home" enter >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "expected exit 3 while away active, got $rc"
  after=$(cat "$home/state/.afk-contract")
  [ "$before" = "$after" ] || fail "state/.afk-contract was modified"
  [ ! -e "$home/state/.standin" ] || fail "state/.standin created during away conflict"
  pass "rejects entry while away posture is active (exit 3)"
}

test_enter_with_overrides_and_readback() {
  local home cfg_before cfg_after mode status_out ctx_out
  home=$(make_home t4)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  cfg_before=$(cat "$home/config/standin.json")

  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter \
    --max-workers 6 --deny-class spec_scope_clarification \
    --until 2026-12-06T12:00:00Z --note "wave 1 first" >/dev/null || fail "enter failed"

  [ -f "$home/state/.standin" ] || fail "state/.standin not created"
  mode=$(stat -c %a "$home/state/.standin" 2>/dev/null || stat -f %Lp "$home/state/.standin")
  [ "$mode" = "600" ] || fail "expected mode 600, got $mode"

  cfg_after=$(cat "$home/config/standin.json")
  [ "$cfg_before" = "$cfg_after" ] || fail "config/standin.json was modified"

  status_out=$(FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" status)
  ctx_out=$(FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" context)
  [[ "$status_out" == *"max_workers=6"* ]] || fail "status missing max_workers=6: $status_out"
  [[ "$status_out" == *"spec_scope_clarification"* ]] || fail "status missing denied class: $status_out"
  [[ "$ctx_out" == *"wave 1 first"* ]] || fail "context missing note: $ctx_out"

  FM_STANDIN_NOW="2026-12-05T09:00:00Z" fm_standin_active "$home/state" || fail "lib active failed"
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" fm_standin_class_allowed "$home/state" gate_oversized_diff || fail "allowed class rejected"
  ! FM_STANDIN_NOW="2026-12-05T09:00:00Z" fm_standin_class_allowed "$home/state" spec_scope_clarification || fail "denied class still allowed"
  pass "enter with overrides, mode 0600, status and context readback"
}

test_resolve_profile() {
  local home out rc=0
  home=$(make_home t5)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  out=$(run_standin "$home" resolve-profile) || fail "resolve-profile fallback failed"
  [ "$(jq -r '.[0].model' <<<"$out")" = "gemini-4-neon-medium" ] || fail "unexpected fallback model: $out"

  write_dispatch_config "$home" 1
  out=$(run_standin "$home" resolve-profile) || fail "resolve-profile role failed"
  [ "$(jq -r '.[0].model' <<<"$out")" = "claude-sonnet-4-6" ] || fail "unexpected role model: $out"

  printf '{"rules":[]}\n' >"$home/config/crew-dispatch.json"
  run_standin "$home" resolve-profile >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "expected nonzero when no rule or role matches"
  pass "resolve-profile uses roles.standin then fallback rule and fails closed"
}

test_spawn_gate_and_reserved_slot() {
  local home rc=0
  home=$(make_home t6)
  write_standin_config "$home" '["gate_oversized_diff"]' 2 true
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null

  fm_write_meta "$home/state/ship-1.meta" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$home/state/ship-2.meta" "kind=ship" "mode=no-mistakes"

  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] || fail "expected exit 75 for ordinary ship at cap, got $rc"

  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate --standin-scout >/dev/null || fail "expected reserved stand-in scout admitted"

  fm_write_meta "$home/state/scout-1.meta" "kind=scout" "standin_scout=1"
  rc=0
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate --standin-scout >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] || fail "expected exit 75 for second stand-in scout, got $rc"
  pass "spawn-gate defers at cap (75) and admits 1 reserved stand-in scout"
}

test_record_verdict_and_ledger_exit() {
  local home sid jsonl md_out exit_out ledger_file
  home=$(make_home t7)
  printf "arbiter report\n" >"$home/arbiter-report.md"
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null
  sid=$(fm_standin_field "$home/state" session_id)
  jsonl="$home/state/standin-sessions/$sid.jsonl"

  FM_STANDIN_NOW="2026-12-05T08:30:00Z" run_standin "$home" record-verdict \
    --task-id t-1 --repo demo --class gate_oversized_diff \
    --question "tests make diff large" --verdict APPROVE --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" --confidence high \
    --action-taken "responded approve" --evidence "tests=60%" >/dev/null
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" record-verdict \
    --task-id t-2 --repo demo --class spec_scope_clarification \
    --question "new public flag?" --verdict ESCALATE --confidence medium \
    --action-taken "held for captain" >/dev/null

  [ "$(wc -l <"$jsonl" | tr -d ' ')" -eq 2 ] || fail "expected 2 JSONL lines"
  jq -e '.' "$jsonl" >/dev/null || fail "invalid JSONL in ledger"

  md_out=$(run_standin "$home" ledger --markdown)
  [[ "$md_out" == *"t-1"* ]] && [[ "$md_out" == *"t-2"* ]] || fail "markdown ledger missing entries"

  exit_out=$(FM_STANDIN_NOW="2026-12-05T10:00:00Z" run_standin "$home" exit)
  [ ! -e "$home/state/.standin" ] || fail "state/.standin should be archived on exit"
  [ -f "$home/state/standin-sessions/$sid.standin" ] || fail "archived .standin missing"
  ledger_file="$home/data/standin-ledger-2026-12-05-$sid.md"
  [ -f "$ledger_file" ] || fail "morning ledger file missing: $exit_out"
  grep -q "t-1" "$ledger_file" || fail "ledger file missing t-1"
  grep -q "t-2" "$ledger_file" || fail "ledger file missing t-2"
  pass "record-verdict, markdown ledger, and exit archive"
}

test_expiry_detection() {
  local home rc=0
  home=$(make_home t8)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-05T09:00:00Z >/dev/null

  FM_STANDIN_NOW="2026-12-05T10:00:00Z" run_standin "$home" expired || fail "expected expired to exit 0"
  FM_STANDIN_NOW="2026-12-05T10:00:00Z" run_standin "$home" active || rc=$?
  [ "$rc" -eq 1 ] || fail "expected active to exit 1 when expired, got $rc"
  pass "expiry detection via FM_STANDIN_NOW"
}

test_spawn_gate_reserve_disabled_counts_scouts() {
  local home rc=0
  home=$(make_home t9)
  write_standin_config "$home" '["gate_oversized_diff"]' 2 false
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  [ "$(jq -r '.reserve_standin_slot' "$home/state/.standin")" = "false" ] || fail "reserve_standin_slot=false not preserved"

  fm_write_meta "$home/state/ship-1.meta" "kind=ship"
  fm_write_meta "$home/state/scout-1.meta" "kind=scout" "standin_scout=1"
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] || fail "expected ordinary spawn deferred when ship+scout fill cap without reserve, got $rc"
  rc=0
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate --standin-scout >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] || fail "expected scout deferred at cap without reserve, got $rc"
  pass "reserve_standin_slot=false makes scouts share the worker cap"
}

test_spawn_gate_reserve_admits_scout_below_cap() {
  local home
  home=$(make_home t10)
  write_standin_config "$home" '["gate_oversized_diff"]' 6 true
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  fm_write_meta "$home/state/scout-1.meta" "kind=scout" "standin_scout=1"
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" spawn-gate --standin-scout >/dev/null 2>&1 \
    || fail "second scout should be admitted while fleet is well below cap"
  pass "reserved slot does not limit scouts below the builder cap"
}

test_enter_refuses_existing_session() {
  local home rc=0 before
  home=$(make_home t11)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  before=$(cat "$home/state/.standin")
  FM_STANDIN_NOW="2026-12-05T08:05:00Z" run_standin "$home" enter >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "second enter should fail while a session exists"
  [ "$before" = "$(cat "$home/state/.standin")" ] || fail "second enter replaced the active session"
  pass "enter refuses to overwrite an existing session"
}

test_record_verdict_rejects_malformed() {
  local home rc sid jsonl
  home=$(make_home t12)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  sid=$(fm_standin_field "$home/state" session_id)
  jsonl="$home/state/standin-sessions/$sid.jsonl"
  rc=0
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict escalate >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "lowercase verdict should exit 2, got $rc"
  rc=0
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict APPROVE --confidence sure >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "bad confidence should exit 2, got $rc"
  rc=0
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class red_ci_merge --question q --verdict APPROVE >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "never-delegable class approved should exit 2, got $rc"
  rc=0
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class bogus --question q --verdict APPROVE >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "unknown class should exit 2, got $rc"
  [ ! -s "$jsonl" ] || fail "rejected verdicts must not be written to the ledger"
  run_standin "$home" record-verdict --task-id t-2 --repo demo --class red_ci_merge --question q --verdict ESCALATED_BY_POLICY >/dev/null \
    || fail "never-delegable class with ESCALATED_BY_POLICY should be recorded"
  pass "record-verdict rejects malformed verdict, confidence and class"
}

test_update_overrides_allow_after_deny() {
  local home rc=0 status_out
  home=$(make_home t13)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  run_standin "$home" update-overrides --deny-class spec_scope_clarification >/dev/null || fail "deny failed"
  run_standin "$home" update-overrides --allow-class spec_scope_clarification >/dev/null || fail "allow failed"
  status_out=$(FM_STANDIN_NOW="2026-12-05T09:00:00Z" run_standin "$home" status)
  grep -qx 'denied_classes: ' <<<"$status_out" || fail "re-allowed class still reported as denied: $status_out"
  FM_STANDIN_NOW="2026-12-05T09:00:00Z" fm_standin_class_allowed "$home/state" spec_scope_clarification || fail "re-allowed class not delegable"
  run_standin "$home" update-overrides --dispatch-rule foo >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "update-overrides --dispatch-rule should exit 2, got $rc"
  pass "update-overrides allow after deny clears the denial"
}

test_exit_keeps_session_on_corrupt_ledger() {
  local home rc=0 sid
  home=$(make_home t14)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  sid=$(fm_standin_field "$home/state" session_id)
  printf 'not json\n' >"$home/state/standin-sessions/$sid.jsonl"
  FM_STANDIN_NOW="2026-12-05T10:00:00Z" run_standin "$home" exit >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "exit should fail when the ledger cannot be parsed"
  [ -f "$home/state/.standin" ] || fail "session must stay active when ledger render fails"
  [ ! -e "$home/data/standin-ledger-2026-12-05-$sid.md" ] || fail "empty morning ledger written"
  pass "exit leaves session intact when ledger rendering fails"
}

test_ledger_escapes_table_cells() {
  local home md row_count
  home=$(make_home t15)
  printf "arbiter report\n" >"$home/arbiter-report.md"
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff \
    --question "keep flag A | B?"$'\n'"second line" --verdict APPROVE --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" >/dev/null || fail "record failed"
  md=$(run_standin "$home" ledger --markdown)
  row_count=$(grep -c '^| t-1' <<<"$md")
  [ "$row_count" -eq 1 ] || fail "expected one table row for t-1: $md"
  grep -q 'keep flag A \\| B? second line' <<<"$md" || fail "pipe/newline not escaped in ledger row: $md"
  pass "morning ledger escapes pipes and newlines in table cells"
}

test_record_verdict_requires_arbiter_evidence() {
  local home sid jsonl v rc
  home=$(make_home t16)
  write_standin_config "$home"
  write_dispatch_config "$home" 0
  FM_STANDIN_NOW="2026-12-05T08:00:00Z" run_standin "$home" enter --until 2026-12-06T12:00:00Z >/dev/null || fail "enter failed"
  sid=$(fm_standin_field "$home/state" session_id)
  jsonl="$home/state/standin-sessions/$sid.jsonl"
  printf 'arbiter report\n' >"$home/arbiter-report.md"
  for v in APPROVE FIX REJECT; do
    rc=0
    run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict "$v" \
      --report-path "$home/arbiter-report.md" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || fail "$v without --standin-scout-id should exit 2, got $rc"
    rc=0
    run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict "$v" \
      --standin-scout-id arbiter-1 >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || fail "$v without --report-path should exit 2, got $rc"
    rc=0
    run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict "$v" \
      --standin-scout-id arbiter-1 --report-path "$home/missing-report.md" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || fail "$v with a nonexistent --report-path should exit 2, got $rc"
  done
  [ ! -s "$jsonl" ] || fail "refused verdicts must not be written to the ledger"
  run_standin "$home" record-verdict --task-id t-1 --repo demo --class gate_oversized_diff --question q --verdict ESCALATE >/dev/null \
    || fail "ESCALATE needs no arbiter evidence"
  run_standin "$home" record-verdict --task-id t-2 --repo demo --class gate_oversized_diff --question q --verdict APPROVE \
    --standin-scout-id arbiter-1 --report-path "$home/arbiter-report.md" >/dev/null || fail "APPROVE with evidence should record"
  [ "$(wc -l <"$jsonl")" -eq 2 ] || fail "expected exactly the two valid rows"
  pass "record-verdict requires scout id and an existing report for APPROVE, FIX and REJECT"
}

fm_test_run \
  test_reject_absent_config \
  test_reject_invalid_classes \
  test_reject_while_away_active \
  test_enter_with_overrides_and_readback \
  test_resolve_profile \
  test_spawn_gate_and_reserved_slot \
  test_record_verdict_and_ledger_exit \
  test_expiry_detection \
  test_spawn_gate_reserve_disabled_counts_scouts \
  test_spawn_gate_reserve_admits_scout_below_cap \
  test_enter_refuses_existing_session \
  test_record_verdict_rejects_malformed \
  test_update_overrides_allow_after_deny \
  test_exit_keeps_session_on_corrupt_ledger \
  test_ledger_escapes_table_cells \
  test_record_verdict_requires_arbiter_evidence
