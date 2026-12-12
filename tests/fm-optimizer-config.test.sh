#!/usr/bin/env bash
# Behavioral tests for bin/fm-optimizer-config-lib.sh.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-optimizer-config-lib.sh
. "$ROOT/bin/fm-optimizer-config-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-optimizer-config)

assert_eq() {
  local got="$1" want="$2" msg="$3"
  [ "$got" = "$want" ] || fail "$msg (got='$got', want='$want')"
}

assert_invalid() {
  local home="$1" expected_substr="$2" label="$3" err err_file="$TMP_ROOT/invalid.err" rc=0
  FM_HOME="$home" fm_optimizer_config_load 2>"$err_file" || rc=$?
  err=$(cat "$err_file")
  [ "$rc" -ne 0 ] || fail "$label: expected nonzero exit"
  assert_eq "$FM_OPTIMIZER_CONFIG_ERROR" "$err" "$label: FM_OPTIMIZER_CONFIG_ERROR matches stderr"
  case "$err" in
    "OPTIMIZER: invalid config/optimizer.json - "*) ;;
    *) fail "$label: unexpected error prefix: $err" ;;
  esac
  case "$err" in
    *"$expected_substr"*) ;;
    *) fail "$label: expected '$expected_substr' in '$err'" ;;
  esac
  assert_eq "$FM_OPTIMIZER_ENABLED" "false" "$label: enabled stays false on error"
}

test_absent_config_defaults_off() {
  local home="$TMP_ROOT/absent"
  mkdir -p "$home/config"
  FM_HOME="$home" fm_optimizer_config_load || fail "absent config should exit 0"
  assert_eq "$FM_OPTIMIZER_CONFIG_PRESENT" "false" "absent config present flag"
  assert_eq "$FM_OPTIMIZER_ENABLED" "false" "absent config enabled"
  assert_eq "$FM_OPTIMIZER_CADENCE" "weekly" "absent config cadence"
  assert_eq "$FM_OPTIMIZER_CADENCE_SECONDS" "604800" "absent config cadence_seconds"
  assert_eq "$FM_OPTIMIZER_LOOKBACK_DAYS" "7" "absent config lookback_days"
  assert_eq "$FM_OPTIMIZER_MAX_PROPOSALS" "5" "absent config max_proposals"
  ! fm_optimizer_config_is_enabled || fail "absent config must not be enabled"
  pass "absent config/optimizer.json defaults to off"
}

test_explicit_disabled_config() {
  local home="$TMP_ROOT/disabled"
  mkdir -p "$home/config"
  printf '{"enabled": false}\n' > "$home/config/optimizer.json"
  FM_HOME="$home" fm_optimizer_config_load || fail "disabled config should exit 0"
  assert_eq "$FM_OPTIMIZER_CONFIG_PRESENT" "true" "disabled config present flag"
  assert_eq "$FM_OPTIMIZER_ENABLED" "false" "disabled config enabled"
  ! fm_optimizer_config_is_enabled || fail "disabled config must not be enabled"
  pass "valid enabled=false stays off"
}

test_weekly_minimal_defaults() {
  local home="$TMP_ROOT/weekly"
  mkdir -p "$home/config"
  printf '{"enabled": true}\n' > "$home/config/optimizer.json"
  FM_HOME="$home" fm_optimizer_config_load || fail "weekly minimal should exit 0"
  fm_optimizer_config_is_enabled || fail "weekly minimal should be enabled"
  assert_eq "$(fm_optimizer_config_get cadence)" "weekly" "default cadence"
  assert_eq "$(fm_optimizer_config_get cadence_seconds)" "604800" "weekly seconds"
  assert_eq "$(fm_optimizer_config_get lookback_days)" "7" "weekly lookback_days"
  assert_eq "$(fm_optimizer_config_get max_proposals)" "5" "default max_proposals"
  assert_eq "$(fm_optimizer_config_get min_occurrences)" "3" "default min_occurrences"
  assert_eq "$(fm_optimizer_config_get min_manual_approvals)" "2" "default min_manual_approvals"
  assert_eq "$(fm_optimizer_config_get min_failed_minutes)" "60" "default min_failed_minutes"
  assert_eq "$(fm_optimizer_config_get dispatch_hint)" "" "default dispatch_hint"
  assert_eq "$(fm_optimizer_config_get sources.drive_logs)" "true" "default drive_logs"
  assert_eq "$(fm_optimizer_config_get sources.pipeline_spend)" "true" "default pipeline_spend"
  assert_eq "$(fm_optimizer_config_get sources.no_mistakes_db)" "true" "default no_mistakes_db"
  assert_eq "$(fm_optimizer_config_get sources.fleet_ledger)" "true" "default fleet_ledger"
  pass "weekly minimal config populates all defaults"
}

test_monthly_cadence_default_lookback() {
  local home="$TMP_ROOT/monthly"
  mkdir -p "$home/config"
  printf '{"enabled": true, "cadence": "monthly"}\n' > "$home/config/optimizer.json"
  FM_HOME="$home" fm_optimizer_config_load || fail "monthly should exit 0"
  assert_eq "$FM_OPTIMIZER_CADENCE" "monthly" "monthly cadence"
  assert_eq "$FM_OPTIMIZER_CADENCE_SECONDS" "2592000" "monthly seconds"
  assert_eq "$FM_OPTIMIZER_LOOKBACK_DAYS" "30" "monthly lookback_days"
  pass "monthly cadence defaults lookback_days to 30"
}

test_custom_overrides_and_digest_flags() {
  local home="$TMP_ROOT/custom" override="$TMP_ROOT/override-cfg" flags_out
  mkdir -p "$home/config" "$override"
  cat > "$override/optimizer.json" <<'JSON'
{
  "enabled": true,
  "cadence": "weekly",
  "lookback_days": 14,
  "max_proposals": 3,
  "thresholds": {
    "min_occurrences": 4,
    "min_manual_approvals": 5,
    "min_failed_minutes": 90
  },
  "dispatch_hint": "recurring failure optimization review",
  "sources": {
    "pipeline_spend": false,
    "fleet_ledger": false
  }
}
JSON
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$override" fm_optimizer_config_load || fail "custom config should exit 0"
  assert_eq "$FM_OPTIMIZER_LOOKBACK_DAYS" "14" "custom lookback_days"
  assert_eq "$FM_OPTIMIZER_MAX_PROPOSALS" "3" "custom max_proposals"
  assert_eq "$FM_OPTIMIZER_MIN_OCCURRENCES" "4" "custom min_occurrences"
  assert_eq "$FM_OPTIMIZER_MIN_MANUAL_APPROVALS" "5" "custom min_manual_approvals"
  assert_eq "$FM_OPTIMIZER_MIN_FAILED_MINUTES" "90" "custom min_failed_minutes"
  assert_eq "$FM_OPTIMIZER_DISPATCH_HINT" "recurring failure optimization review" "custom dispatch_hint"
  assert_eq "$FM_OPTIMIZER_SRC_DRIVE_LOGS" "true" "partial sources drive_logs"
  assert_eq "$FM_OPTIMIZER_SRC_PIPELINE_SPEND" "false" "partial sources pipeline_spend"
  assert_eq "$FM_OPTIMIZER_SRC_NO_MISTAKES_DB" "true" "partial sources no_mistakes_db"
  assert_eq "$FM_OPTIMIZER_SRC_FLEET_LEDGER" "false" "partial sources fleet_ledger"
  flags_out=$(fm_optimizer_config_digest_flags)
  case "$flags_out" in
    *"--days"$'\n'"14"*"--max-proposals"$'\n'"3"*"--no-pipeline-spend"*) ;;
    *) fail "unexpected digest flags output: $flags_out" ;;
  esac
  pass "custom thresholds, dispatch_hint, partial sources, and digest flags"
}

test_reject_invalid_configs() {
  local home="$TMP_ROOT/invalid"
  mkdir -p "$home/config"

  printf '{not json\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "malformed JSON" "malformed json"

  printf '{"enabled": true, "extra_key": 1}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "unknown top-level key" "unknown top-level key"

  printf '{"enabled": "yes"}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "must be a boolean" "non-boolean enabled"

  printf '{"enabled": true, "cadence": "daily"}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "weekly" "invalid cadence"

  printf '{"enabled": true, "max_proposals": 6}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "between 1 and 5" "max_proposals > 5"

  printf '{"enabled": true, "max_proposals": 0}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "between 1 and 5" "max_proposals == 0"

  printf '{"enabled": true, "thresholds": {"min_occurrences": 0}}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "min_occurrences" "zero threshold"

  printf '{"enabled": true, "thresholds": {"min_failed_minutes": -5}}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "min_failed_minutes" "negative threshold"

  printf '{"enabled": true, "sources": {"drive_logs": "yes"}}\n' > "$home/config/optimizer.json"
  assert_invalid "$home" "sources.drive_logs" "non-boolean source"

  rm -f "$home/config/optimizer.json"
  ln -s /dev/null "$home/config/optimizer.json"
  assert_invalid "$home" "symlink" "symlinked config"

  pass "rejects malformed JSON, unknown keys, invalid types/bounds, and symlinks"
}

test_missing_home_reports_error() {
  local err_file="$TMP_ROOT/nohome.err" err rc=0
  (
    unset FM_HOME FM_CONFIG_OVERRIDE
    fm_optimizer_config_load 2>"$err_file" || rc=$?
    err=$(cat "$err_file")
    [ "$rc" -ne 0 ] || fail "missing FM_HOME: expected nonzero exit"
    assert_eq "$FM_OPTIMIZER_CONFIG_ERROR" "OPTIMIZER: invalid config/optimizer.json - FM_CONFIG_OVERRIDE or FM_HOME must be set" "missing FM_HOME: error variable set in caller"
    assert_eq "$err" "$FM_OPTIMIZER_CONFIG_ERROR" "missing FM_HOME: stderr matches error variable"
    assert_eq "$FM_OPTIMIZER_ENABLED" "false" "missing FM_HOME: enabled stays false"
    rc=0
    fm_optimizer_config_path 2>/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "missing FM_HOME: path should fail"
  ) || exit 1
  assert_eq "$(FM_HOME=/tmp/fmh fm_optimizer_config_path)" "/tmp/fmh/config/optimizer.json" "path resolves from FM_HOME"
  assert_eq "$(fm_optimizer_config_path /tmp/cfg/)" "/tmp/cfg/optimizer.json" "path resolves from explicit dir"
  pass "missing FM_HOME and FM_CONFIG_OVERRIDE reports error to caller"
}

test_digest_flags_are_accepted_by_the_digest_cli() {
  local home="$TMP_ROOT/cli-accept" out_dir="$TMP_ROOT/cli-accept-out"
  mkdir -p "$home/config" "$home/state" "$home/data" "$out_dir"
  cat > "$home/config/optimizer.json" <<'JSON'
{
  "enabled": true,
  "cadence": "weekly",
  "lookback_days": 14,
  "max_proposals": 3,
  "thresholds": {
    "min_occurrences": 4,
    "min_manual_approvals": 5,
    "min_failed_minutes": 90
  },
  "sources": {
    "drive_logs": true,
    "pipeline_spend": false,
    "no_mistakes_db": true,
    "fleet_ledger": false
  }
}
JSON
  FM_HOME="$home" fm_optimizer_config_load || fail "cli-accept config should load"
  fm_optimizer_config_digest_flags >/dev/null
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-optimizer-digest.sh" --dry-run --out-dir "$out_dir" "${FM_OPTIMIZER_DIGEST_FLAGS[@]}" >/dev/null \
    || fail "digest CLI rejected helper flags: ${FM_OPTIMIZER_DIGEST_FLAGS[*]}"
  pass "digest flags from config helper are accepted by fm-optimizer-digest.sh"
}

fm_test_run \
  test_missing_home_reports_error \
  test_absent_config_defaults_off \
  test_explicit_disabled_config \
  test_weekly_minimal_defaults \
  test_monthly_cadence_default_lookback \
  test_custom_overrides_and_digest_flags \
  test_reject_invalid_configs \
  test_digest_flags_are_accepted_by_the_digest_cli
