#!/usr/bin/env bash
# fm-agy-pool.sh account-pool launcher guards that run before any account switch.
#
# The wrapper is reached through the bin/agy-pool/agy symlink so the live
# process is named agy; these tests drive that symlink (and the wrapper
# directly) with a stub agy binary and throwaway pool configuration, so no
# sudo, pool account, or real agy is touched:
#   1. A Claude model named with --model through the symlink is refused with
#      exit 2 and agy never runs, because Claude never runs through Antigravity.
#   2. A Claude model named only through FM_AGY_POOL_MODEL (the `agy models`
#      listing path, which cannot pass --model) is refused the same way.
#   3. A Gemini model whose only configured account does not exist finds no
#      eligible account and exits 75 without running agy.
#   4. Single active account refusal (exit 75 if another pool account has live agy).
#   5. No reserved spill (Flash never spills onto reserved accounts).
#   6. Probe skip (Hydrogen/Neon skip probe, Flash keeps probe).
#   7. False positive quota hit fix (exit 42 and tail check vs middle log 429).
#   8. Usage check via agy -p /usage (above floor, below floor switch-and-skip, unparsable).
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_AGY_USER FM_AGY_MIN_PCT
export FM_AGY_QUOTA_SOURCE=live
export FM_AGY_FQD_URL=off

POOL="$ROOT/bin/fm-agy-pool.sh"
LINK="$ROOT/bin/agy-pool/agy"

TMP_ROOT=$(fm_test_tmproot fm-agy-pool)

# Relative UTC ISO-8601 timestamps so quota-reset fixtures never drift into the past.
iso_utc_offset() {  # <seconds-from-now>
  local epoch=$(( $(date +%s) + $1 ))
  date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -r "$epoch" +%Y-%m-%dT%H:%M:%SZ
}
FUTURE_WEEKLY=$(iso_utc_offset 604800)     # +7d
FUTURE_WEEKLY_ALT=$(iso_utc_offset 648000) # +7d12h
FUTURE_5H=$(iso_utc_offset 18000)          # +5h
FUTURE_5H_ALT=$(iso_utc_offset 21600)      # +6h
PAST_CHECK_1=$(iso_utc_offset -300)        # -5m
PAST_CHECK_2=$(iso_utc_offset -60)         # -1m

STUB="$TMP_ROOT/agy-stub"
MARK="$TMP_ROOT/agy-ran"
cat > "$STUB" <<EOF
#!/usr/bin/env bash
: > '$MARK'
EOF
chmod +x "$STUB"

printf '%s\n' fm-test-no-such-account-q7 > "$TMP_ROOT/pool.conf"
printf '%s\n' '*neon* fm-test-no-such-account-q7' > "$TMP_ROOT/models.conf"

run_pool() {  # <entry> <args>... -> sets RC and ERR
  local entry=$1
  shift
  rm -f "$MARK"
  ERR=$(env -u FM_AGY_POOL_MODEL \
    POOL_CONF="$TMP_ROOT/pool.conf" MODELS_CONF="$TMP_ROOT/models.conf" \
    AGY_BIN="$STUB" FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_AGY_USAGE_LOG="$TMP_ROOT/usage.jsonl" \
    ${POOL_MODEL:+FM_AGY_POOL_MODEL="$POOL_MODEL"} \
    "$entry" "$@" 2>&1 >/dev/null </dev/null)
  RC=$?
}

test_symlink_refuses_claude_model() {
  [ -L "$LINK" ] || fail "bin/agy-pool/agy must be a symlink to the pool wrapper"
  POOL_MODEL='' run_pool "$LINK" --model claude-opus-5-5 -p hello
  [ "$RC" -eq 2 ] || fail "Claude --model through the symlink must exit 2, got $RC: $ERR"
  case "$ERR" in *"Claude does not run through Antigravity"*) ;; *) fail "refusal must name the reason: $ERR" ;; esac
  [ ! -e "$MARK" ] || fail "agy must not run for a Claude model"
  pass "Claude model through the agy symlink is refused before agy runs"
}

test_pool_model_env_refuses_claude() {
  POOL_MODEL=claude-sonnet-5-5 run_pool "$POOL" models
  [ "$RC" -eq 2 ] || fail "Claude FM_AGY_POOL_MODEL must exit 2, got $RC: $ERR"
  [ ! -e "$MARK" ] || fail "agy models must not run for a Claude model"
  pass "Claude model named through FM_AGY_POOL_MODEL is refused"
}

test_no_eligible_account_exits_75() {
  POOL_MODEL='' run_pool "$LINK" --model gemini-4-neon-high -p hello
  [ "$RC" -eq 75 ] || fail "a model with no usable account must exit 75, got $RC: $ERR"
  case "$ERR" in *"No eligible account"*) ;; *) fail "exit 75 must say no account is eligible: $ERR" ;; esac
  [ ! -e "$MARK" ] || fail "agy must not run without an eligible account"
  pass "no eligible pool account exits 75 without running agy"
}

test_single_active_account_refusal() {
  local fixture_dir="$TMP_ROOT/single_active"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
gpro2
EOF
  : > "$fixture_dir/models.conf"

  # Stub pgrep to simulate gpro1 is currently running agy
  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"-u gpro1"* ]]; then
  exit 0
fi
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
TARGET_USER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) TARGET_USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$TARGET_USER" exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "Fetching available models...\\n"
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  echo "usage:\${SUDO_TARGET_USER:-unknown}" >> "\${FM_TEST_USAGE_LOG_FILE:-/tmp/agy_test_usage.log}"
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "run:\${SUDO_TARGET_USER:-unknown}" >> "\${FM_TEST_USAGE_LOG_FILE:-/tmp/agy_test_usage.log}"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  local usage_calls="$fixture_dir/usage_calls.log"
  : > "$usage_calls"

  # Refuse starting gpro2 via --user when gpro1 is active under cap=1
  local err rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    FM_AGY_MAX_ACTIVE=1 FM_AGY_PACING_SEC=0 \
    "$POOL" --user gpro2 -p hello 2>&1) || rc=$?

  [ "$rc" -eq 75 ] || fail "starting second account when gpro1 active under cap=1 must exit 75, got $rc"
  assert_contains "$err" "pool accounts already active (gpro1)" "must name active account"
  [ ! -s "$usage_calls" ] || fail "stub agy must NEVER be invoked with /usage on refusal path, got: $(cat "$usage_calls")"

  # Refuse starting gpro2 via FM_AGY_USER when gpro1 is active under cap=1
  rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    FM_AGY_MAX_ACTIVE=1 FM_AGY_PACING_SEC=0 \
    FM_AGY_USER=gpro2 \
    "$POOL" -p hello 2>&1) || rc=$?

  [ "$rc" -eq 75 ] || fail "FM_AGY_USER for second account when gpro1 active under cap=1 must exit 75, got $rc"
  assert_contains "$err" "pool accounts already active (gpro1)" "FM_AGY_USER must name active account"
  [ ! -s "$usage_calls" ] || fail "stub agy must NEVER be invoked with /usage when FM_AGY_USER differs from active, got: $(cat "$usage_calls")"

  # Under default cap=2, starting second account gpro2 is allowed when 1 account (gpro1) is active
  rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    FM_AGY_PACING_SEC=0 \
    "$POOL" --user gpro2 -p hello 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "default cap=2 must allow a second active account, got $rc: $err"
  : > "$usage_calls"
  : > "$fixture_dir/usage.jsonl"

  # Concurrent worker on same active account (gpro1) is allowed and records a
  # live start reading for that same account
  rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    FM_AGY_PACING_SEC=0 \
    "$POOL" --user gpro1 -p hello 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "concurrent run on same active account must succeed, got $rc: $err"
  [ "$(head -n 1 "$usage_calls")" = "usage:gpro1" ] \
    || fail "active account reuse must take one live /usage reading for its own account, got: $(cat "$usage_calls")"
  [ "$(sed -n 2p "$usage_calls")" = "run:gpro1" ] \
    || fail "active account reuse must still run on gpro1 after the reading, got: $(cat "$usage_calls")"
  local start_chk
  start_chk=$(jq -rs '[.[] | select(.event == "usage_check")] | last | .user + "|" + .decision + "|" + (.gemini_min_pct|tostring)' "$fixture_dir/usage.jsonl")
  [ "$start_chk" = "gpro1|start|90" ] \
    || fail "active account reuse must log the live start reading for gpro1, got: $start_chk"
  assert_contains "$err" "(90% remaining" "route line must print the live reading used for the decision"

  pass "single active account refusal works and allows concurrent on same account"
}

test_no_reserved_spill_for_flash() {
  local fixture_dir="$TMP_ROOT/no_spill"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
agy-acct-1
EOF

  cat > "$fixture_dir/models.conf" <<EOF
*hydrogen* agy-acct-1
*neon* agy-acct-1
EOF

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) T="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "Fetching available models...\\n"
  if [[ "\${SUDO_TARGET_USER:-}" == "agy-acct-1" ]]; then
    printf "gemini-4-neon-high\\tGemini 4 Neon (High)\\n"
    printf "gemini-4-hydrogen-high\\tGemini 4 Hydrogen (High)\\n"
    printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  else
    printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
    printf "gemini-4-hydrogen-high\\tGemini 4 Hydrogen (High)\\n"
  fi
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  # 1. With gpro1 healthy, Flash prefers non-reserved gpro1 (even if agy-acct-1 is earlier in pool.conf)
  printf 'agy-acct-1\ngpro1\n' > "$fixture_dir/pool.conf"
  local out rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "Flash must prefer non-reserved gpro1, got $rc: $out"
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro1'" "Flash prefers non-reserved gpro1"

  # 2. When non-reserved gpro1 is exhausted, Flash falls back to reserved agy-acct-1
  cat > "$fixture_dir/state/gpro1.state.json" <<EOF
{"user": "gpro1", "window_start": 1000, "reset_at": 9999999999, "used_sec": 100, "budget_sec": 100, "exhausted": true}
EOF
  rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "Flash must fall back to reserved agy-acct-1 when non-reserved exhausted, got $rc: $out"
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'agy-acct-1'" "Flash falls back to reserved agy-acct-1"

  # 3. When reserved agy-acct-1 is also exhausted, Flash exits 75
  cat > "$fixture_dir/state/agy-acct-1.state.json" <<EOF
{"user": "agy-acct-1", "window_start": 1000, "reset_at": 9999999999, "used_sec": 100, "budget_sec": 100, "exhausted": true}
EOF
  rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1) || rc=$?

  [ "$rc" -eq 75 ] || fail "Flash model must exit 75 when all accounts exhausted, got $rc: $out"
  assert_contains "$out" "No eligible account" "must say no eligible account"

  pass "Flash prefers non-reserved accounts and falls back to reserved only when none can serve"
}

test_probe_skip_for_hydrogen_and_neon() {
  local d="$TMP_ROOT/probe" out rc now_ts
  mkdir -p "$d/sd/agy-pool" "$d/state"
  now_ts=$(date +%s)
  printf '#!/usr/bin/env bash\necho ran >> "%s/models-ran"\necho gemini-3.8-flash-high\n' "$d" > "$d/agy"
  chmod +x "$d/agy"
  ln -sf "$POOL" "$d/sd/agy-pool/agy"
  printf 'gpro1\n' > "$d/pool.conf"

  run_validate() {
    rm -f "$d/models-ran"
    out=$(SCRIPT_DIR="$d/sd" POOL_CONF="$d/pool.conf" FM_AGY_STATE_DIR="$d/state" AGY_BIN="$d/agy" bash -c '
      . "'"$ROOT"'/bin/fm-timeout-lib.sh"
      eval "$(sed -n "/^agy_model_validate() {/,/^}/p" "'"$ROOT"'/bin/fm-spawn.sh")"
      agy_model_validate "$1" "$2" "${3:-}"' _ "$1" "$2" "${3:-}" 2>&1); rc=$?
  }

  # Plain agy still runs `agy models` live and refuses unlisted ids
  run_validate "$d/agy" gemini-4-neon-typo
  [ "$rc" -ne 0 ] || fail "plain agy must refuse an unlisted neon id"
  assert_contains "$out" "is not listed by 'agy models'" "plain agy lost its listing check"
  [ -e "$d/models-ran" ] || fail "plain agy must run the listing probe"

  # Pool launcher never runs live `agy models`; missing catalog allows with notice (read-only)
  rm -rf "$d/state"
  run_validate "$d/sd/agy-pool/agy" gemini-4-neon-medium
  [ "$rc" -eq 0 ] || fail "pool launcher must allow unknown catalog with notice (rc=$rc): $out"
  assert_contains "$out" "unknown" "missing catalog must print unknown notice"
  [ ! -e "$d/models-ran" ] || fail "pool launcher probe must never run live agy models"
  [ ! -e "$d/state" ] || fail "pool launcher probe must stay read-only"

  # Fresh catalog on pool launcher allows listed models and refuses unlisted ones (including neon/hydrogen)
  mkdir -p "$d/state"
  printf '{"user":"gpro1","fetched_at":%s,"models":["gemini-3.8-flash-high","gemini-4-hydrogen-high"]}\n' "$now_ts" > "$d/state/gpro1.models.json"
  run_validate "$d/sd/agy-pool/agy" gemini-4-hydrogen-high gpro1
  [ "$rc" -eq 0 ] || fail "fresh catalog listing hydrogen must pass (rc=$rc): $out"
  run_validate "$d/sd/agy-pool/agy" gemini-4-neon-medium gpro1
  [ "$rc" -ne 0 ] || fail "fresh catalog omitting neon must refuse (rc=$rc): $out"
  assert_contains "$out" "is not listed in pool account 'gpro1' cached catalog" "refusal must name missing model"
  [ ! -e "$d/models-ran" ] || fail "pool launcher probe must never run live agy models"

  pass "pool launcher probe validates against cached catalogs read-only with no Hydrogen/Neon skip"
}

test_false_positive_quota_hit_fix() {
  local fixture_dir="$TMP_ROOT/false_positive"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
EOF
  : > "$fixture_dir/models.conf"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  # Middle of log has 429, but last 50 lines are clean and exit code is 0
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "HTTP 429 Too Many Requests in commit message"
for i in {1..60}; do
  echo "line \$i: normal test output"
done
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello >/dev/null 2>&1

  local exh
  exh=$(jq -r '.exhausted' "$fixture_dir/state/gpro1.state.json")
  [ "$exh" = "false" ] || fail "middle-of-log 429 must not mark account exhausted"

  # Exit 42 logs quota_hit as suspicion in usage log, but must not mark account exhausted in state file
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "rate limit error"
exit 42
EOF
  chmod +x "$fixture_dir/bin/agy"

  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello >/dev/null 2>&1 || true

  exh=$(jq -r '.exhausted' "$fixture_dir/state/gpro1.state.json")
  [ "$exh" = "false" ] || fail "end-of-session exit 42 must not mark account exhausted in state file"
  local last_quota_hit
  last_quota_hit=$(jq -s '[.[] | select(has("quota_hit"))] | last | .quota_hit' "$fixture_dir/usage.jsonl")
  [ "$last_quota_hit" = "true" ] || fail "end-of-session exit 42 must record quota_hit: true in usage log"

  # A successful answer whose final lines discuss quota errors (a review of rate
  # limiting, for example) must not lock the account or rerun the same prompt.
  cat > "$fixture_dir/pool.conf" <<EOF

gpro1

gpro2
EOF
  : > "$fixture_dir/models.conf"
  local run_log="$fixture_dir/success-runs.log"
  : > "$run_log"
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
printf '%s\n' "\${SUDO_TARGET_USER:-unknown}" >> "$run_log"
echo "review findings follow"
echo "  - the retry loop treats a bare 429 and Individual quota reached as exhaustion"
echo "  - RESOURCE_EXHAUSTED is only a label here"
echo "verdict: changes requested; no quota error occurred"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  local rc=0
  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello >/dev/null 2>&1 || rc=$?

  [ "$rc" -eq 0 ] || fail "successful run whose findings mention quota errors must exit 0, got $rc"
  [ "$(wc -l < "$run_log")" -eq 1 ] \
    || fail "quota words in a successful answer must not rerun the prompt: $(cat "$run_log")"
  exh=$(jq -r '.exhausted' "$fixture_dir/state/gpro1.state.json")
  [ "$exh" = "false" ] \
    || fail "quota words in a successful answer must not mark the account exhausted"

  pass "quota-hit false positive fix logs suspicion without setting exhausted"
}

test_usage_check_scenarios() {
  local fixture_dir="$TMP_ROOT/usage_scenarios"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
gpro2
EOF
  : > "$fixture_dir/models.conf"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  # Case A: Above floor (96% weekly, 89% 5-hour) -> selects gpro1
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t96%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t89%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "agy ran for \$USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  local out
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1)
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro1'" "above floor routes to gpro1"
  assert_contains "$out" "(89% remaining" "route line must print the live reading used for the decision"

  # Verify usage_check logged "start" for gpro1
  local start_count
  start_count=$(jq -s '[.[] | select(.event == "usage_check" and .decision == "start" and .user == "gpro1")] | length' "$fixture_dir/usage.jsonl")
  [ "$start_count" -ge 1 ] || fail "usage log must record usage_check start event for gpro1"

  # Case B: Below floor on gpro1 (10% 5-hour), normal on gpro2 (89%) -> gpro1 marked exhausted, switches to gpro2
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  if [[ "\$USER" == "gpro1" ]]; then
    printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
    printf "Gemini Models\\tFive Hour Limit Remaining\\t10%%\\t$FUTURE_5H_ALT\\n"
  else
    printf "Gemini Models\\tWeekly Limit Remaining\\t96%%\\t$FUTURE_WEEKLY\\n"
    printf "Gemini Models\\tFive Hour Limit Remaining\\t89%%\\t$FUTURE_WEEKLY\\n"
  fi
  exit 0
fi
echo "agy ran for \$USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1)
  assert_contains "$out" "exhausted until $FUTURE_5H_ALT; skipping to next account" "must log skip"
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro2'" "switches to gpro2"

  local exh
  exh=$(jq -r '.exhausted' "$fixture_dir/state/gpro1.state.json")
  [ "$exh" = "true" ] || fail "gpro1 must be marked exhausted"

  # Verify usage_check logged "skip" for gpro1 and "start" for gpro2
  local skip_count
  skip_count=$(jq -s '[.[] | select(.event == "usage_check" and .decision == "skip" and .user == "gpro1")] | length' "$fixture_dir/usage.jsonl")
  [ "$skip_count" -ge 1 ] || fail "usage log must record usage_check skip event for gpro1"

  # Case C: Switch-and-skip: on subsequent task, gpro1 is already exhausted so it is skipped immediately
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  if [[ "\$USER" == "gpro1" ]]; then
    echo "gpro1 /usage should not be called!" >&2
    exit 1
  fi
  printf "Gemini Models\\tWeekly Limit Remaining\\t96%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t89%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "agy ran for \$USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1)
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro2'" "subsequent run directly selects gpro2"

  # Case D: Unparsable /usage output -> treated as unknown, starts on account
  rm -f "$fixture_dir/state"/*.json "$fixture_dir/state/last-active"
  : > "$fixture_dir/usage.jsonl"
  cat > "$fixture_dir/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  exit 0
fi
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  echo "Random unparsable output error 500"
  exit 1
fi
echo "agy ran for $USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1)
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro1'" "unparsable usage treated as unknown and starts on gpro1"
  assert_contains "$out" "(unknown remaining" "route line must say unknown when the live read gave no reading"

  # Verify usage_check logged "unknown" for gpro1
  local unk_count
  unk_count=$(jq -s '[.[] | select(.event == "usage_check" and .decision == "unknown" and .user == "gpro1")] | length' "$fixture_dir/usage.jsonl")
  [ "$unk_count" -ge 1 ] || fail "usage log must record usage_check unknown event for gpro1"

  pass "usage check covers above floor, below floor switch-and-skip, and unparsable fallback"
}

test_usage_subcommand_behavior() {
  local fixture_dir="$TMP_ROOT/usage_subcommand"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
gpro2
EOF
  : > "$fixture_dir/models.conf"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"-u gpro1"* ]]; then
  exit 0
fi
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
TARGET_USER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) TARGET_USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$TARGET_USER" exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  echo "\${SUDO_TARGET_USER:-unknown}" >> "\${FM_TEST_USAGE_LOG_FILE:-/tmp/agy_usage_test.log}"
  printf "Gemini Models\\tWeekly Limit Remaining\\t95%%\\t$FUTURE_WEEKLY_ALT\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t88%%\\t$FUTURE_5H_ALT\\n"
  exit 0
fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  local usage_calls="$fixture_dir/usage_calls.log"
  : > "$usage_calls"

  # 1. Missing argument: fails with exit 1
  local err rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    "$POOL" --usage 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "--usage without account argument must exit 1, got $rc: $err"
  assert_contains "$err" "--usage requires an account argument" "must explain missing account argument"

  # 2. Refusal when another account is active: gpro1 is active, so checking gpro2 exits 75
  rc=0
  err=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_MAX_ACTIVE=1 \
    "$POOL" --usage gpro2 2>&1) || rc=$?
  [ "$rc" -eq 75 ] || fail "--usage gpro2 when gpro1 is active must exit 75, got $rc: $err"
  assert_contains "$err" "Another pool account ('gpro1') is currently active" "must name active account on refusal"
  [ ! -s "$usage_calls" ] || fail "agy must not be queried when refusal happens"

  # 3. Success when querying active account
  rc=0
  local out
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    "$POOL" --usage gpro1 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "--usage gpro1 on active account must succeed, got $rc: $out"
  assert_contains "$out" "Weekly Limit Remaining	95%" "must print raw Gemini lines"
  assert_contains "$out" "88 $FUTURE_5H_ALT" "must print parsed min pct and reset"
  [ "$(cat "$usage_calls")" = "gpro1" ] || fail "agy must be queried for gpro1"

  # Check usage log has manual decision entry
  local manual_entry
  manual_entry=$(jq -s '[.[] | select(.event == "usage_check" and .decision == "manual" and .user == "gpro1")] | last' "$fixture_dir/usage.jsonl")
  [ -n "$manual_entry" ] || fail "usage log must record usage_check with decision=manual"
  local logged_pct logged_reset
  logged_pct=$(jq -r '.gemini_min_pct' <<<"$manual_entry")
  logged_reset=$(jq -r '.reset' <<<"$manual_entry")
  [ "$logged_pct" = "88" ] || fail "logged min pct must be 88, got $logged_pct"
  [ "$logged_reset" = "$FUTURE_5H_ALT" ] || fail "logged reset must match, got $logged_reset"

  # 4. Also test --usage=<account> syntax
  : > "$usage_calls"
  rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_TEST_USAGE_LOG_FILE="$usage_calls" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" \
    "$POOL" --usage=gpro1 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "--usage=gpro1 must succeed, got $rc: $out"

  pass "--usage subcommand behavior: validates args, enforces single active account, prints Gemini usage and logs manual check"
}

test_status_subcommand_reads_log_without_network() {
  local fixture_dir="$TMP_ROOT/status_subcommand"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
gpro2
agy-acct-1
EOF
  cat > "$fixture_dir/models.conf" <<EOF
*hydrogen* agy-acct-1
*neon* agy-acct-1
EOF

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  # Stub sudo: allows test -s for token check, but if anything calls network or agy, fail
  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
echo "sudo ran unexpected command: $*" >&2
exit 99
EOF
  chmod +x "$fixture_dir/bin/sudo"

  # Stub agy: should NEVER be executed by --status
  cat > "$fixture_dir/bin/agy" <<'EOF'
#!/usr/bin/env bash
echo "FATAL: agy should never be called by --status" >&2
exit 99
EOF
  chmod +x "$fixture_dir/bin/agy"

  # Pre-populate usage.jsonl with known check entries and cached catalogs
  local now_ts
  now_ts=$(date +%s)
  printf '{"user":"gpro1","fetched_at":%s,"models":["gemini-3.8-flash-high","gemini-4-hydrogen-high"]}\n' "$now_ts" > "$fixture_dir/state/gpro1.models.json"
  printf '{"user":"agy-acct-1","fetched_at":%s,"models":["gemini-4-neon-high","gemini-4-hydrogen-high"]}\n' "$now_ts" > "$fixture_dir/state/agy-acct-1.models.json"
  cat > "$fixture_dir/usage.jsonl" <<EOF
{"ts":"$PAST_CHECK_1","event":"usage_check","user":"gpro1","decision":"manual","reset":"$FUTURE_WEEKLY","gemini_min_pct":89}
{"ts":"$PAST_CHECK_2","event":"usage_check","user":"gpro2","decision":"skip","reset":"$FUTURE_5H","gemini_min_pct":10}
EOF

  local out rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    "$POOL" --status 2>&1) || rc=$?

  [ "$rc" -eq 0 ] || fail "--status must exit 0, got $rc: $out"

  # Verify table output formatting and content
  assert_contains "$out" "ACCOUNT" "header must contain ACCOUNT"
  assert_contains "$out" "REMAINING" "header must contain REMAINING"
  assert_contains "$out" "RESET_AT" "header must contain RESET_AT"
  assert_contains "$out" "CHECKED_AT" "header must contain CHECKED_AT"

  # gpro1: 89%, $FUTURE_WEEKLY, $PAST_CHECK_1, standard
  local gpro1_line
  gpro1_line=$(grep '^gpro1 ' <<<"$out")
  [ -n "$gpro1_line" ] || fail "missing gpro1 row in --status output: $out"
  assert_contains "$gpro1_line" "89%" "gpro1 must show 89%"
  assert_contains "$gpro1_line" "$FUTURE_WEEKLY" "gpro1 must show reset"
  assert_contains "$gpro1_line" "$PAST_CHECK_1" "gpro1 must show checked_at"
  assert_contains "$gpro1_line" "standard" "non-reserved cached account must show standard"

  # gpro2: 10% (skip), $FUTURE_5H, $PAST_CHECK_2
  local gpro2_line
  gpro2_line=$(grep '^gpro2 ' <<<"$out")
  [ -n "$gpro2_line" ] || fail "missing gpro2 row in --status output: $out"
  assert_contains "$gpro2_line" "10% (skip)" "gpro2 must show (skip)"
  assert_contains "$gpro2_line" "$FUTURE_5H" "gpro2 must show reset"
  assert_contains "$gpro2_line" "$PAST_CHECK_2" "gpro2 must show checked_at"

  # agy-acct-1: unknown usage, reserved (neon) catalog
  local acct1_line
  acct1_line=$(grep '^agy-acct-1 ' <<<"$out")
  [ -n "$acct1_line" ] || fail "missing agy-acct-1 row in --status output: $out"
  assert_contains "$acct1_line" "unknown" "unprobed account must show unknown"
  assert_contains "$acct1_line" "reserved (neon)" "agy-acct-1 must show reserved (neon) from catalog"

  pass "--status subcommand reads usage log without network or agy invocation"
}

test_queued_messages_setting() {
  local fixture_dir="$TMP_ROOT/queued_messages"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
EOF
  : > "$fixture_dir/models.conf"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  local argv_log="$fixture_dir/agy_argv.log"
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t95%%\t$FUTURE_WEEKLY_ALT\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t88%%\t$FUTURE_5H_ALT\n"
  exit 0
fi
printf '%s\n' "\$*" >> "$argv_log"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  # 1. Interactive launch gets the --settings pair
  : > "$argv_log"
  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high --prompt-interactive "start" >/dev/null 2>&1
  local recorded
  recorded=$(cat "$argv_log")
  assert_contains "$recorded" '--settings {"queuedMessages":"send-immediately","showFeedbackSurvey":false}' "interactive launch gets queuedMessages=send-immediately and the feedback survey off"

  # 2. -p / print launch does not get --settings
  : > "$argv_log"
  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p "print only" >/dev/null 2>&1
  recorded=$(cat "$argv_log")
  case "$recorded" in
    *"queuedMessages"*) fail "-p launch must not get queuedMessages setting, got: $recorded" ;;
  esac

  # 3. Explicit --settings is left alone
  : > "$argv_log"
  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -i "start" --settings '{"custom":true}' >/dev/null 2>&1
  recorded=$(cat "$argv_log")
  assert_contains "$recorded" '--settings {"custom":true}' "explicit --settings must be preserved"
  case "$recorded" in
    *"queuedMessages"*) fail "explicit --settings must not be overwritten with queuedMessages, got: $recorded" ;;
  esac

  # 4. FM_AGY_QUEUED_MESSAGES=queue adds nothing
  : > "$argv_log"
  env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    FM_AGY_QUEUED_MESSAGES=queue \
    "$POOL" --model gemini-3.8-flash-high -i "start" >/dev/null 2>&1
  recorded=$(cat "$argv_log")
  case "$recorded" in
    *"queuedMessages"*) fail "FM_AGY_QUEUED_MESSAGES=queue must not add queuedMessages, got: $recorded" ;;
  esac
  assert_contains "$recorded" '--settings {"showFeedbackSurvey":false}' "queue mode still switches the feedback survey off"

  pass "add_queued_messages_setting adds queuedMessages=send-immediately on interactive launches only"
}

test_large_used_sec_without_exhausted_never_skips() {
  local fixture_dir="$TMP_ROOT/used_sec_never_skips"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
EOF
  : > "$fixture_dir/models.conf"

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "agy ran for \$USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  # used_sec is huge (999999 > budget_sec 100), but exhausted is false
  cat > "$fixture_dir/state/gpro1.state.json" <<EOF
{"user": "gpro1", "window_start": 1000, "reset_at": 9999999999, "used_sec": 999999, "budget_sec": 100, "exhausted": false}
EOF

  local out
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1)
  assert_contains "$out" "Routing model 'gemini-3.8-flash-high' to 'gpro1'" \
    "large used_sec without exhausted must not skip account"

  pass "large used_sec without exhausted never skips an account when FM_AGY_LOCAL_ESTIMATE is off"
}

test_individual_quota_exhaustion_and_model_allowlist_failover() {
  local fixture_dir="$TMP_ROOT/individual_quota"
  mkdir -p "$fixture_dir/bin" "$fixture_dir/state"

  cat > "$fixture_dir/pool.conf" <<EOF
gpro1
agy-acct-1
agy-acct-2
EOF
  # Space-separated allowlist for hydrogen, comma-separated for neon
  cat > "$fixture_dir/models.conf" <<EOF
*hydrogen* agy-acct-1 agy-acct-2
*neon* agy-acct-1,agy-acct-2
EOF

  cat > "$fixture_dir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  chmod +x "$fixture_dir/bin/id"

  cat > "$fixture_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
TARGET_USER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) TARGET_USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$TARGET_USER" exec "$@"
EOF
  chmod +x "$fixture_dir/bin/sudo"

  cat > "$fixture_dir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$fixture_dir/bin/fake-pgrep"

  # agy-acct-1 fails with Individual quota reached + stated reset duration; agy-acct-2 succeeds.
  # gpro1 only lists Flash in this fixture so Hydrogen failover exercises agy-acct-1 -> agy-acct-2.
  local calls_log="$fixture_dir/calls.log"
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  if [[ "\${SUDO_TARGET_USER:-}" == "gpro1" ]]; then
    printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  else
    printf "gemini-4-neon-high\tGemini 4 Neon (High)\n"
    printf "gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n"
  fi
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
printf '%s\n' "\${SUDO_TARGET_USER:-unknown}" >> "$calls_log"
if [[ "\${SUDO_TARGET_USER:-}" == "agy-acct-1" ]]; then
  echo "antigravity reported error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 2h48m0s." >&2
  exit 1
fi
echo "success on \$SUDO_TARGET_USER"
exit 0
EOF
  chmod +x "$fixture_dir/bin/agy"

  local before_ts out rc=0
  before_ts=$(date +%s)
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-4-hydrogen-high -p hello 2>&1) || rc=$?

  [ "$rc" -eq 0 ] || fail "pool must rotate from exhausted agy-acct-1 to agy-acct-2 and succeed, got $rc: $out"
  assert_contains "$out" "success on agy-acct-2" "second allowed account must run and succeed"
  [ "$(cat "$calls_log")" = $'agy-acct-1\nagy-acct-2' ] || fail "expected agy-acct-1 then agy-acct-2, got: $(cat "$calls_log")"

  # Check agy-acct-1 state: exhausted=true and reset_at ~ before_ts + 10080 (2h48m0s)
  local exh reset_at expected_min
  exh=$(jq -r '.exhausted' "$fixture_dir/state/agy-acct-1.state.json")
  reset_at=$(jq -r '.reset_at' "$fixture_dir/state/agy-acct-1.state.json")
  [ "$exh" = "true" ] || fail "agy-acct-1 must be marked exhausted=true"
  expected_min=$(( before_ts + 10070 ))
  (( reset_at >= expected_min && reset_at <= before_ts + 10200 )) \
    || fail "reset_at ($reset_at) should be ~2h48m from $before_ts"

  # Flash must not spill onto reserved accounts whose catalog omits Flash when gpro1 is exhausted
  cat > "$fixture_dir/state/gpro1.state.json" <<EOF
{"user": "gpro1", "window_start": 1000, "reset_at": 9999999999, "used_sec": 0, "budget_sec": 5400, "exhausted": true}
EOF
  rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-3.8-flash-high -p hello 2>&1) || rc=$?
  [ "$rc" -eq 75 ] || fail "flash must exit 75 when no eligible account supports it, got $rc: $out"

  # When all neon accounts also hit 429/RESOURCE_EXHAUSTED, pool exits 75
  cat > "$fixture_dir/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-high\\tGemini 4 Neon (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
echo "RESOURCE_EXHAUSTED: 429 quota exceeded" >&2
exit 1
EOF
  chmod +x "$fixture_dir/bin/agy"
  rc=0
  out=$(env PATH="$fixture_dir/bin:$PATH" \
    POOL_CONF="$fixture_dir/pool.conf" MODELS_CONF="$fixture_dir/models.conf" \
    AGY_BIN="$fixture_dir/bin/agy" FM_AGY_STATE_DIR="$fixture_dir/state" \
    FM_AGY_USAGE_LOG="$fixture_dir/usage.jsonl" \
    FM_AGY_PGREP="$fixture_dir/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-4-neon-high -p hello 2>&1) || rc=$?
  [ "$rc" -eq 75 ] || fail "exhausting all allowed accounts must exit 75, got $rc: $out"
  assert_contains "$out" "All eligible accounts for model 'gemini-4-neon-high' are exhausted" \
    "must report all accounts exhausted"

  pass "Individual quota reached marks account until stated reset time and rotates across space/comma allowlists"
}

test_conversation_affinity_pins_owner_account() {
  local fx="$TMP_ROOT/conv"
  rm -rf "$fx"
  mkdir -p "$fx/bin" "$fx/state" "$fx/home/agy-acct-2/.gemini/antigravity-cli/conversations" "$fx/home/agy-acct-1/.gemini/antigravity-cli/conversations"
  printf 'agy-acct-1\nagy-acct-2\n' > "$fx/pool.conf"
  printf '*neon* agy-acct-1 agy-acct-2\n' > "$fx/models.conf"
  : > "$fx/home/agy-acct-2/.gemini/antigravity-cli/conversations/conv-abc-123.pb"
  cat > "$fx/bin/id" <<'EOF2'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF2
  cat > "$fx/bin/sudo" <<'EOF2'
#!/usr/bin/env bash
TARGET_USER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) TARGET_USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$TARGET_USER" exec "$@"
EOF2
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
printf '%s\n' "\${SUDO_TARGET_USER:-unknown}" >> "$fx/calls.log"
echo '{"event":"result","result":{"conversation_id":"fresh-conv-777","status":"SUCCESS"}}'
exit 0
EOF2
  chmod +x "$fx"/bin/*
  conv_run() {
    env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
      AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
      FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_HOME_BASE="$fx/home" FM_AGY_PACING_SEC=0 \
      "$POOL" "$@" 2>&1
  }
  local out rc=0
  out=$(conv_run --model gemini-4-neon-medium --conversation conv-abc-123 -p hi) || rc=$?
  [ "$rc" -eq 0 ] || fail "resumed call must run on the owning account, got $rc: $out"
  [ "$(cat "$fx/calls.log")" = agy-acct-2 ] || fail "conversation owner is agy-acct-2, ran on: $(cat "$fx/calls.log")"

  rm -f "$fx/calls.log"
  out=$(conv_run --model gemini-4-neon-medium --conversation=conv-abc-123 --account agy-acct-1 -p hi) || rc=$?
  [ "$(cat "$fx/calls.log")" = agy-acct-2 ] || fail "--conversation=<id> must also pin the owner over a requested account"

  # a conversation created through the pool is recorded and then pinned
  rm -f "$fx/calls.log"
  conv_run --model gemini-4-neon-medium -p first >/dev/null || true
  first_user=$(cat "$fx/calls.log")
  rm -f "$fx/calls.log"
  conv_run --model gemini-4-neon-medium --conversation fresh-conv-777 -p again >/dev/null || true
  [ "$(cat "$fx/calls.log")" = "$first_user" ] || fail "recorded conversation must route back to $first_user"

  # owner exhausted: exit 75 cleanly, never run on the other account
  rm -f "$fx/calls.log"
  printf '{"user":"agy-acct-2","window_start":1,"reset_at":9999999999,"used_sec":0,"budget_sec":5400,"exhausted":true}\n' > "$fx/state/agy-acct-2.state.json"
  rc=0
  out=$(conv_run --model gemini-4-neon-medium --conversation conv-abc-123 -p hi) || rc=$?
  [ "$rc" -eq 75 ] || fail "exhausted conversation owner must exit 75, got $rc: $out"
  [ ! -e "$fx/calls.log" ] || fail "call must not run on another account: $(cat "$fx/calls.log")"
  assert_contains "$out" "conv-abc-123" "refusal names the conversation"

  # unknown conversation keeps today's routing
  rm -f "$fx/calls.log"
  rc=0
  out=$(conv_run --model gemini-4-neon-medium --conversation never-seen -p hi) || rc=$?
  [ "$rc" -eq 0 ] || fail "unknown conversation must route as before, got $rc: $out"
  pass "--conversation pins the call to the owning account and exits 75 when that account is exhausted"
}

test_stdin_prompt_survives_quota_rotation() {
  local fx="$TMP_ROOT/stdin_rotate"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 gpro2 > "$fx/pool.conf"
  printf '%s\n' '*neon* gpro1,gpro2' > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) T="$2"; shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-high\tGemini 4 Neon (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
cat > "$fx/stdin.\${SUDO_TARGET_USER}"
if [[ "\${SUDO_TARGET_USER}" == "gpro1" ]]; then
  echo "antigravity reported error: Individual quota reached. Resets in 1h0m0s." >&2
  exit 1
fi
exit 0
EOF
  chmod +x "$fx/bin/"*
  local prompt='{"event":"user","message":{"role":"user","content":[{"type":"text","text":"review this diff"}]}}'
  local rc=0 out
  out=$(printf '%s\n' "$prompt" | env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-4-neon-high --print= --input-format stream-json --output-format stream-json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "rotation must succeed on the second account, got $rc: $out"
  [ "$(cat "$fx/stdin.gpro1")" = "$prompt" ] || fail "first account must get the prompt: $(cat "$fx/stdin.gpro1")"
  [ "$(cat "$fx/stdin.gpro2")" = "$prompt" ] || fail "retried account must get the same stdin prompt, got: $(cat "$fx/stdin.gpro2" 2>/dev/null)"
  pass "stdin prompt is replayed to the next account after a quota rotation"
}

test_launch_waits_for_cache_cleanup_lock() {
  local fx="$TMP_ROOT/cache_clean_lock"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 > "$fx/pool.conf"
  printf '%s\n' '*neon* gpro1' > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
exec "$@"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  local lock="$fx/state/cache-clean.gpro1.lock"
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-high\tGemini 4 Neon (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
[[ -e "$fx/clean-done" ]] && echo cleanup-finished >> "$fx/agy-saw"
flock -x -n "$lock" true || echo lock-held >> "$fx/agy-saw"
exit 0
EOF
  chmod +x "$fx/bin/"*
  : > "$lock"
  # Hold the cleanup lock until the launcher reports it is waiting (bounded),
  # rather than for a fixed time the launcher may not reach the lock within.
  : > "$fx/out"
  flock -x "$lock" bash -c ": > '$fx/ready'; for _ in \$(seq 1200); do grep -q 'Waiting for cache cleanup' '$fx/out' 2>/dev/null && break; sleep 0.1; done; : > '$fx/clean-done'" &
  local holder=$! i=0
  while [[ ! -e "$fx/ready" ]] && (( i < 50 )); do sleep 0.1; i=$((i + 1)); done
  local rc=0 out
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 \
    "$POOL" --model gemini-4-neon-high -p hello > "$fx/out" 2>&1 </dev/null || rc=$?
  out=$(cat "$fx/out")
  wait "$holder" 2>/dev/null
  [ "$rc" -eq 0 ] || { fail "launch must succeed after cleanup releases the account, got $rc: $out"; return; }
  case "$out" in *"Waiting for cache cleanup on 'gpro1'"*) ;; *) fail "launch must report waiting for cleanup: $out"; return ;; esac
  grep -qx cleanup-finished "$fx/agy-saw" 2>/dev/null || { fail "agy ran before the cleanup lock was released: $(cat "$fx/agy-saw" 2>/dev/null)"; return; }
  grep -qx lock-held "$fx/agy-saw" 2>/dev/null || { fail "launcher must hold the account lock while agy runs: $(cat "$fx/agy-saw" 2>/dev/null)"; return; }
  pass "launch waits for an account's cache cleanup and holds the account lock while agy runs"
}

test_configured_order_wins_over_active_account_until_cap() {
  local fx="$TMP_ROOT/order_first"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 gpro2 > "$fx/pool.conf"
  printf '%s\n' '*neon* gpro1,gpro2' > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) T="$2"; shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
  printf '#!/usr/bin/env bash\n[[ "$*" == *"-u gpro2"* ]] && exit 0\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-high\tGemini 4 Neon (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
echo "\${SUDO_TARGET_USER}" >> "$fx/calls.log"
exit 0
EOF
  chmod +x "$fx/bin/"*
  local rc=0 out
  out=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 "$POOL" --model gemini-4-neon-high -p hi 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "neon call must succeed, got $rc: $out"
  [ "$(cat "$fx/calls.log")" = gpro1 ] || fail "idle first eligible account must win over active gpro2, got: $(cat "$fx/calls.log")"

  : > "$fx/calls.log"
  rc=0
  out=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_MAX_ACTIVE=1 FM_AGY_PACING_SEC=0 "$POOL" --model gemini-4-neon-high -p hi 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "at the cap an active fitting account must be reused, got $rc: $out"
  [ "$(cat "$fx/calls.log")" = gpro2 ] || fail "at the cap the active account must be reused, got: $(cat "$fx/calls.log")"
  pass "configured account order wins over an active account until the active cap is reached"
}

test_no_pool_config_has_no_placeholder_accounts() {
  local rc=0 out
  out=$(env -u GPRO_POOL_USERS POOL_CONF="$TMP_ROOT/missing-pool.conf" MODELS_CONF="$TMP_ROOT/missing-models.conf" \
    AGY_BIN="$STUB" FM_AGY_STATE_DIR="$TMP_ROOT/state-np" FM_AGY_USAGE_LOG="$TMP_ROOT/np.jsonl" \
    "$POOL" --model gemini-4-neon-high -p hi 2>&1 </dev/null) || rc=$?
  [ "$rc" -eq 75 ] || fail "no pool config must exit 75, got $rc: $out"
  case "$out" in *gpro1*|*gpro2*) fail "placeholder accounts must not appear: $out" ;; esac
  pass "a missing pool config yields no eligible account instead of placeholder accounts"
}

test_cap_reuse_follows_model_order() {
  local fx="$TMP_ROOT/cap_order"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 gpro2 > "$fx/pool.conf"
  : > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) T="$2"; shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-high\tGemini 4 Neon (High)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
echo "\${SUDO_TARGET_USER}" >> "$fx/calls.log"
exit 0
EOF
  chmod +x "$fx/bin/"*
  local now_ts
  now_ts=$(date +%s)
  printf '{"user":"gpro1","fetched_at":%s,"models":["gemini-4-neon-high"]}\n' "$now_ts" > "$fx/state/gpro1.models.json"
  printf '{"user":"gpro2","fetched_at":%s,"models":["gemini-4-neon-high"]}\n' "$now_ts" > "$fx/state/gpro2.models.json"
  printf '{"user":"gpro1","window_start":1,"reset_at":0,"used_sec":0,"budget_sec":5400,"exhausted":false,"quota":{"Gemini Models":{"min_pct":45,"reset_at":0}}}\n' > "$fx/state/gpro1.state.json"
  printf '{"user":"gpro2","window_start":1,"reset_at":0,"used_sec":0,"budget_sec":5400,"exhausted":false,"quota":{"Gemini Models":{"min_pct":92,"reset_at":0}}}\n' > "$fx/state/gpro2.state.json"
  local rc=0 out
  out=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 "$POOL" --model gemini-4-neon-high -p hi 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "capped neon call must succeed, got $rc: $out"
  [ "$(cat "$fx/calls.log")" = gpro2 ] || fail "at the cap the higher-quota active account must win, got: $(cat "$fx/calls.log")"
  local at_cap_start
  at_cap_start=$(jq -rs '[.[] | select(.event == "usage_check")] | last | .user + "|" + .decision + "|" + (.gemini_min_pct|tostring)' "$fx/usage.jsonl")
  [ "$at_cap_start" = "gpro2|start|90" ] \
    || fail "at-cap reuse must take a live start reading on the reused account, got: $at_cap_start"
  pass "at the active cap reuse follows quota-ordered account priority and records its live start reading"
}

test_active_account_reuse_allows_uncertain_catalog() {
  local fx="$TMP_ROOT/active_uncertain"
  make_discovery_fixture "$fx" gpro1
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$fx/models.default"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/fake-pgrep"
  chmod +x "$fx/bin/fake-pgrep"
  printf '{"user":"gpro1","fetched_at":1,"models":["gemini-4-hydrogen-high"]}\n' > "$fx/state/gpro1.models.json"
  : > "$fx/fail_models"

  discovery_run "$fx" FM_AGY_MAX_ACTIVE=1 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "at the cap an active account with an uncertain catalog must be reused, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log" 2>/dev/null)" = gpro1 ] || fail "at the cap the active account must run, got: $(cat "$fx/run_calls.log" 2>/dev/null)"
  assert_contains "$OUT" "uncertain" "uncertain catalog must be reported"

  : > "$fx/run_calls.log"
  discovery_run "$fx" FM_AGY_MAX_ACTIVE=1 -- --user gpro1 --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "an explicit active account with an uncertain catalog must be reused, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log" 2>/dev/null)" = gpro1 ] || fail "the explicit active account must run, got: $(cat "$fx/run_calls.log" 2>/dev/null)"

  pass "active-account reuse allows an uncertain catalog instead of exiting at the cap"
}

test_usage_follows_active_cap() {
  local fx="$TMP_ROOT/usage_cap"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 gpro2 gpro3 > "$fx/pool.conf"
  : > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) T="$2"; shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t95%%\\t$FUTURE_WEEKLY_ALT\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t88%%\\t$FUTURE_5H_ALT\\n"
fi
exit 0
EOF
  chmod +x "$fx/bin/"*
  local rc out
  run_usage() {  # <active csv> <target>
    # shellcheck disable=SC2016 # single quotes are intentional: the fixture script expands at run time
    printf '#!/usr/bin/env bash\nfor u in %s; do [[ "$*" == *"-u $u"* ]] && exit 0; done\nexit 1\n' "$(printf '%s' "$1" | tr ',' ' ')" > "$fx/bin/fake-pgrep"
    chmod +x "$fx/bin/fake-pgrep"
    rc=0
    out=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
      AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
      FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 "$POOL" --usage "$2" 2>&1) || rc=$?
  }
  run_usage gpro1,gpro2 gpro1
  [ "$rc" -eq 0 ] || fail "--usage on an active target must succeed at the cap, got $rc: $out"
  run_usage gpro1 gpro2
  [ "$rc" -eq 0 ] || fail "--usage on an inactive target under the cap must succeed, got $rc: $out"
  run_usage gpro1,gpro2 gpro3
  [ "$rc" -eq 75 ] || fail "--usage on an inactive target at the cap must exit 75, got $rc: $out"
  assert_contains "$out" "FM_AGY_MAX_ACTIVE" "refusal must name the cap"
  pass "--usage follows FM_AGY_MAX_ACTIVE: allowed for an active target or under the cap, refused otherwise"
}

test_forged_conversation_record_is_not_trusted() {
  local fx="$TMP_ROOT/conv_forged"
  mkdir -p "$fx/bin" "$fx/state" "$fx/home"
  printf 'agy-acct-1\nagy-acct-2\nother\n' > "$fx/pool.conf"
  printf '*neon* agy-acct-1 agy-acct-2\n' > "$fx/models.conf"
  printf 'conv-forged-1\tevil\nconv-forged-2\tother\n' > "$fx/state/conversations.tsv"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<'EOF2'
#!/usr/bin/env bash
T=""
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) T="$2"; shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF2
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  if [[ "\${SUDO_TARGET_USER:-}" == "other" ]]; then
    printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  else
    printf "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
  fi
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
echo "\${SUDO_TARGET_USER}" >> "$fx/calls.log"
exit 0
EOF
  chmod +x "$fx"/bin/*
  local c rc
  for c in conv-forged-1 conv-forged-2; do
    rc=0
    env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
      AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
      FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_HOME_BASE="$fx/home" FM_AGY_PACING_SEC=0 \
      "$POOL" --model gemini-4-neon-medium --conversation "$c" -p hi >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || fail "$c must route normally, got $rc"
  done
  [ "$(sort -u "$fx/calls.log" | tr '\n' ' ')" = "agy-acct-1 " ] \
    || fail "forged owners must be ignored; calls went to: $(cat "$fx/calls.log")"
  pass "conversation records naming a non-pool or model-disallowed account are not trusted"
}

# Fixture for the account-naming and task-data checks: a fake id, a sudo that
# reports a pool account signed in unless the account is listed in
# $fx/unauth, a setfacl that logs its arguments, and a stub agy.
make_named_account_fixture() {
  local fx=$1 now_ts
  rm -rf "$fx"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' gpro1 gpro2 gpro3 > "$fx/pool.conf"
  printf '%s\n' '*neon* gpro2,gpro3' > "$fx/models.conf"
  now_ts=$(date +%s)
  printf '{"user":"gpro1","fetched_at":%s,"models":["gemini-3.8-flash-low","gemini-3.8-flash-high","gemini-4-hydrogen-high"]}\n' "$now_ts" > "$fx/state/gpro1.models.json"
  printf '{"user":"gpro2","fetched_at":%s,"models":["gemini-3.8-flash-low","gemini-3.8-flash-high","gemini-4-hydrogen-high","gemini-4-neon-medium"]}\n' "$now_ts" > "$fx/state/gpro2.models.json"
  printf '{"user":"gpro3","fetched_at":%s,"models":["gemini-3.8-flash-low","gemini-3.8-flash-high","gemini-4-hydrogen-high","gemini-4-neon-medium"]}\n' "$now_ts" > "$fx/state/gpro3.models.json"
  : > "$fx/unauth"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<EOF2
#!/usr/bin/env bash
T=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in -n|-H) shift ;; -u) T="\$2"; shift 2 ;; *) break ;; esac
done
if [[ "\${1:-}" == "test" ]]; then ! grep -qx "\$T" "$fx/unauth"; exit \$?; fi
SUDO_TARGET_USER="\$T" exec "\$@"
EOF2
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/setfacl.log"\n' "$fx" > "$fx/bin/setfacl"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-low\\tGemini 3.8 Flash (Low)\\n"
  printf "gemini-4-neon-medium\\tGemini 4 Neon (Medium)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
exit 0
EOF2
  chmod +x "$fx"/bin/*
}

named_account_run() {  # <fx> <args>...  -> sets RC and OUT
  local fx=$1; shift
  RC=0
  OUT=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 "$POOL" "$@" 2>&1) || RC=$?
}

test_check_account_validates_a_named_account() {
  local fx="$TMP_ROOT/check_account"
  make_named_account_fixture "$fx"
  named_account_run "$fx" --check-account gpro2 gemini-4-neon-medium
  [ "$RC" -eq 0 ] && [ "$OUT" = gpro2 ] || fail "listed, signed-in, allowed account must pass and print itself: rc=$RC $OUT"
  named_account_run "$fx" --check-account nobody gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "unknown account must refuse, rc=$RC"
  assert_contains "$OUT" "'nobody' is not an account in" "unknown account refusal names the account"
  named_account_run "$fx" --check-account gpro1 gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "account whose fresh catalog omits model must refuse, rc=$RC"
  assert_contains "$OUT" "does not list model 'gemini-4-neon-medium'" "model refusal names the model"
  named_account_run "$fx" --check-account gpro1 gemini-3.8-flash-high
  [ "$RC" -eq 0 ] || fail "unreserved account is allowed for flash, rc=$RC $OUT"
  printf 'gpro3\n' > "$fx/unauth"
  named_account_run "$fx" --check-account gpro3 gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "unauthenticated account must refuse, rc=$RC"
  assert_contains "$OUT" "not authenticated" "unauthenticated refusal"
  printf '{"user":"gpro2","window_start":1,"reset_at":9999999999,"used_sec":0,"budget_sec":5400,"exhausted":true}\n' > "$fx/state/gpro2.state.json"
  named_account_run "$fx" --check-account gpro2 gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "exhausted account must refuse, rc=$RC"
  assert_contains "$OUT" "marked exhausted" "exhausted refusal"
  named_account_run "$fx" --check-account
  [ "$RC" -eq 1 ] || fail "missing account argument must refuse"
  pass "--check-account accepts only a listed, signed-in, catalog-allowed, non-exhausted account and never substitutes another"
}

test_task_data_acl_is_scoped_to_the_selected_account_and_task() {
  local fx="$TMP_ROOT/task_data" home="$TMP_ROOT/task_data/home"
  make_named_account_fixture "$fx"
  mkdir -p "$home/data/scout-1" "$home/data/other-task" "$home/state"
  RC=0
  OUT=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_USER=gpro3 FM_HOME="$home" FM_TASK_ID=scout-1 \
    "$POOL" --model gemini-4-neon-medium -p hi 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "named-account run failed rc=$RC: $OUT"
  assert_contains "$OUT" "Routing model 'gemini-4-neon-medium' to 'gpro3'" "FM_AGY_USER account is the one used"
  assert_contains "$(cat "$fx/setfacl.log")" "u:gpro3:rwX -m d:u:gpro3:rwX $home/data/scout-1" "scout data dir granted to the selected account"
  assert_not_contains "$(cat "$fx/setfacl.log")" "other-task" "no other task's data is granted"
  assert_not_contains "$(cat "$fx/setfacl.log")" "u:gpro2" "no other pool account is granted"
  pass "the per-task data ACL covers only the selected account and that one task"
}

test_named_unavailable_account_never_falls_back() {
  local fx="$TMP_ROOT/no_fallback"
  make_named_account_fixture "$fx"
  printf 'gpro3\n' > "$fx/unauth"
  named_account_run "$fx" --account gpro3 --model gemini-4-neon-medium -p hi
  [ "$RC" -eq 75 ] || fail "unusable named account must exit 75, got $RC: $OUT"
  assert_not_contains "$OUT" "to 'gpro2'" "must not run on another account"
  pass "a named account that cannot run is refused rather than replaced"
}

test_spawn_gates_are_read_only_and_capacity_aware() {
  local fx="$TMP_ROOT/gates"
  make_named_account_fixture "$fx"
  rm -rf "$fx/state"
  named_account_run "$fx" --check-account gpro2 gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "check-account failed rc=$RC $OUT"
  [ ! -e "$fx/state" ] || fail "--check-account must not create the pool state dir"
  printf '#!/usr/bin/env bash\necho 3\n' > "$fx/bin/fake-pgrep"
  named_account_run "$fx" --check-capacity
  [ "$RC" -eq 75 ] || fail "all accounts active and cap 2 must exit 75, got $RC: $OUT"
  assert_contains "$OUT" "cap is 2" "capacity refusal names the cap"
  [ ! -e "$fx/state" ] || fail "--check-capacity must not create the pool state dir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/fake-pgrep"
  # pgrep succeeding for every account means every account is active; a named
  # active account fits, and a raised cap fits.
  named_account_run "$fx" --check-capacity gpro1
  [ "$RC" -eq 0 ] || fail "a named account that is already active fits: $RC $OUT"
  RC=0
  OUT=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" FM_AGY_STATE_DIR="$fx/state" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_MAX_ACTIVE=9 "$POOL" --check-capacity 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "under a raised cap there is room: $RC $OUT"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  named_account_run "$fx" --check-capacity
  [ "$RC" -eq 0 ] || fail "no active account leaves room: $RC $OUT"
  pass "--check-account and --check-capacity are read-only; capacity exits 75 at the cap"
}

test_gh_config_forwards_only_to_direct_pr_and_local_only_workers() {
  local fx="$TMP_ROOT/gh_scope" home="$TMP_ROOT/gh_scope/home" gh="$TMP_ROOT/gh_scope/xdg/gh"
  make_named_account_fixture "$fx"
  mkdir -p "$home/state" "$gh"
  cat > "$fx/bin/agy" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
printf '%s\n' "\${GH_CONFIG_DIR:-unset}" >> "$fx/gh.log"
exit 0
EOF2
  chmod +x "$fx/bin/agy"
  gh_case() {  # <kind> <mode> <interactive|print>
    : > "$fx/gh.log"
    printf 'kind=%s\nmode=%s\n' "$1" "$2" > "$home/state/t1.meta"
    local flag=-p; [ "$3" = interactive ] && flag=--prompt-interactive
    env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
      AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
      FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_HOME="$home" FM_TASK_ID=t1 XDG_CONFIG_HOME="$TMP_ROOT/gh_scope/xdg" \
      FM_AGY_PACING_SEC=0 \
      "$POOL" --model gemini-4-neon-medium "$flag" hi >/dev/null 2>&1 </dev/null || true
    cat "$fx/gh.log"
  }
  [ "$(gh_case ship direct-PR interactive)" = unset ] || fail "direct-PR worker must not receive gh config"
  [ "$(gh_case ship local-only interactive)" = "$gh" ] || fail "local-only worker must receive gh config"
  [ "$(gh_case ship no-mistakes interactive)" = unset ] || fail "no-mistakes builder must not receive gh config"
  [ "$(gh_case scout '' interactive)" = unset ] || fail "scout must not receive gh config"
  [ "$(gh_case ship local-only print)" = unset ] || fail "non-interactive calls must not receive gh config"
  pass "GH_CONFIG_DIR reaches only interactive local-only ship workers"
}

test_check_account_refuses_unserveable_model_on_recorded_account() {
  # Covers only the --check-account contract that fm-control relaunch and
  # fm-spawn --relaunch call on the recorded account; neither relaunch command
  # is driven here (fm-spawn tmux relaunch refuses an endpoint it cannot prove
  # absent).
  local fx="$TMP_ROOT/relaunch_gate"
  make_named_account_fixture "$fx"
  named_account_run "$fx" --check-account gpro1 gemini-3.8-flash-low
  [ "$RC" -eq 0 ] || fail "the recorded account serves its own model: $RC $OUT"
  named_account_run "$fx" --check-account gpro1 gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "switching --model to one the recorded account cannot serve must refuse, got $RC: $OUT"
  assert_contains "$OUT" "does not list model 'gemini-4-neon-medium'" "refusal names the model"
  named_account_run "$fx" --check-account gpro2 gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "relaunch --account <other> is the recovery path: $RC $OUT"
  pass "relaunch gate refuses an unserveable model on the recorded account and passes on an explicit other account"
}

# Shared fixture helper for model-discovery, pacing, catalog-gate, and start/end
# quota tests: builds fake id, sudo (honoring $fx/unauth), fake-pgrep, data-driven
# agy (reading $fx/models.<user>|default, $fx/usage.<user>[.after]|default,
# $fx/fail_models, $fx/check_serial), and optional fake date/sleep clock.
make_discovery_fixture() {  # <fx> [--clock <epoch>] <user1> [user2...]
  local fx=$1 clock=""
  shift
  if [[ "${1:-}" == "--clock" ]]; then
    clock=$2
    shift 2
  fi
  rm -rf "$fx"
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' "$@" > "$fx/pool.conf"
  : > "$fx/models.conf"
  : > "$fx/unauth"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  cat > "$fx/bin/sudo" <<EOF
#!/usr/bin/env bash
T=""
while [[ \$# -gt 0 ]]; do case "\$1" in -n|-H) shift ;; -u) T="\$2"; shift 2 ;; *) break ;; esac; done
if [[ "\${1:-}" == "test" ]]; then ! grep -qx "\$T" "$fx/unauth"; exit \$?; fi
SUDO_TARGET_USER="\$T" exec "\$@"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  if [[ -n "$clock" ]]; then
    printf '%s\n' "$clock" > "$fx/clock"
    cat > "$fx/bin/date" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "+%s" ]]; then cat "$fx/clock"; exit 0; fi
exec /usr/bin/date "\$@"
EOF
    cat > "$fx/bin/sleep" <<EOF
#!/usr/bin/env bash
sec="\${1:-0}"
if [[ "\$sec" =~ ^[0-9]+$ ]]; then
  cur=\$(cat "$fx/clock")
  echo \$(( cur + sec )) > "$fx/clock"
  printf '%s\n' "\$sec" >> "$fx/sleeps.log"
fi
EOF
  fi
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
u="\${SUDO_TARGET_USER:-unknown}"
printf '%s|%s\n' "\$u" "\$*" >> "$fx/live.log"
if [[ "\${1:-}" == "models" || ( "\${1:-}" == "-p" && "\${2:-}" == "/usage" ) ]]; then
  if [[ -f "$fx/check_serial" ]]; then
    [[ -f "$fx/live_inflight" ]] && echo "PARALLEL_LIVE_QUERY" >> "$fx/parallel_error.log"
    : > "$fx/live_inflight"; /usr/bin/sleep 0.15; rm -f "$fx/live_inflight"
  fi
fi
if [[ "\${1:-}" == "models" ]]; then
  printf '%s\n' "\$u" >> "$fx/models_calls.log"
  if [[ -f "$fx/fail_models" ]]; then echo "network error" >&2; exit 1; fi
  if [[ -f "$fx/models.\$u" ]]; then cat "$fx/models.\$u"; else cat "$fx/models.default"; fi
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf '%s\n' "\$u" >> "$fx/usage_calls.log"
  if [[ -f "$fx/started" && -f "$fx/usage.\$u.after" ]]; then cat "$fx/usage.\$u.after"
  elif [[ -f "$fx/started" && -f "$fx/usage.after" ]]; then cat "$fx/usage.after"
  elif [[ -f "$fx/usage.\$u" ]]; then cat "$fx/usage.\$u"
  elif [[ -f "$fx/usage.default" ]]; then cat "$fx/usage.default"
  else
    printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
    printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  fi
  if [[ -f "$fx/usage_rc" ]]; then exit "\$(cat "$fx/usage_rc")"; fi
  exit 0
fi
printf '%s\n' "\$u" >> "$fx/run_calls.log"
: > "$fx/started"
if [[ -f "$fx/hold_sec" ]]; then
  : > "$fx/running.\$u.\$\$"
  /usr/bin/sleep "\$(cat "$fx/hold_sec")"
  rm -f "$fx/running.\$u.\$\$"
fi
exit 0
EOF
  chmod +x "$fx/bin/"*
}

discovery_run() {  # <fx> [KEY=VAL ...] -- <pool args...>  -> sets RC and OUT
  local fx=$1
  shift
  local -a extra_env=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    extra_env+=("$1")
    shift
  done
  [[ "${1:-}" == "--" ]] && shift
  RC=0
  OUT=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 ${extra_env[@]+"${extra_env[@]}"} \
    "$POOL" "$@" 2>&1) || RC=$?
}

test_catalog_cache_parse_ttl_and_failure_uncertainty() {
  local fx="$TMP_ROOT/catalog_ttl"
  make_discovery_fixture "$fx" gpro1 gpro2
  printf 'Fetching available models...\r\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\r\ngemini-3.8-flash-high\tGemini 3.8 Flash (High)\r\n' > "$fx/models.default"

  # 1. Cold start refreshes only the selected account (gpro1), parsing <id>\t<label> after Fetching line
  discovery_run "$fx" FM_AGY_MODELS_TTL=86400 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "cold catalog discovery must succeed, got $RC: $OUT"
  [ "$(cat "$fx/models_calls.log")" = "gpro1" ] || fail "must refresh only gpro1, got: $(cat "$fx/models_calls.log")"
  [ ! -e "$fx/state/gpro2.models.json" ] || fail "must not refresh gpro2 when gpro1 succeeds"
  jq -e '(.models | index("gemini-4-hydrogen-high") != null) and (.models | index("Fetching") == null)' "$fx/state/gpro1.models.json" >/dev/null \
    || fail "cached catalog must hold parsed model ids only: $(cat "$fx/state/gpro1.models.json")"

  # 2. Fresh cache reuses without calling agy models again
  : > "$fx/models_calls.log"
  discovery_run "$fx" FM_AGY_MODELS_TTL=86400 -- --model gemini-4-hydrogen-high -p hi
  [ ! -s "$fx/models_calls.log" ] || fail "fresh cache must not invoke agy models: $(cat "$fx/models_calls.log")"

  # 3. Stale cache (old fetched_at) + failed fetch keeps previous cache and reports uncertainty, never support
  printf '{"user":"gpro1","fetched_at":1,"models":["gemini-4-hydrogen-high","gemini-3.8-flash-high"]}\n' > "$fx/state/gpro1.models.json"
  printf '{"user":"gpro2","fetched_at":%s,"models":["gemini-4-hydrogen-high"]}\n' "$(date +%s)" > "$fx/state/gpro2.models.json"
  : > "$fx/models_calls.log"
  : > "$fx/fail_models"
  discovery_run "$fx" FM_AGY_MODELS_TTL=3600 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "selection must fall back to fresh gpro2 when gpro1 fetch fails, got $RC: $OUT"
  assert_contains "$OUT" "uncertain" "failed fetch must be reported as uncertainty"
  assert_contains "$OUT" "Routing model 'gemini-4-hydrogen-high' to 'gpro2'" "failed fetch on gpro1 must not be treated as support"
  [ "$(jq -r '.fetched_at' "$fx/state/gpro1.models.json")" = "1" ] || fail "failed fetch must preserve previous gpro1 cache"

  pass "per-account catalog cache parses models, honors TTL for one account, and keeps prior cache as uncertainty on failure"
}

test_selection_sticky_quota_order_and_single_query() {
  local fx="$TMP_ROOT/selection_order" now_ts u
  make_discovery_fixture "$fx" gpro1 gpro2 gpro3 gpro4
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\ngpt-oss-120b-medium\tGPT-OSS 120B (Medium)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t10%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t10%%\t$FUTURE_WEEKLY\nClaude and GPT models\tWeekly Limit Remaining\t95%%\t$FUTURE_WEEKLY\nClaude and GPT models\tFive Hour Limit Remaining\t90%%\t$FUTURE_WEEKLY\n" > "$fx/usage.gpro2"
  printf "Gemini Models\tWeekly Limit Remaining\t92%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t88%%\t$FUTURE_WEEKLY\nClaude and GPT models\tWeekly Limit Remaining\t95%%\t$FUTURE_WEEKLY\nClaude and GPT models\tFive Hour Limit Remaining\t90%%\t$FUTURE_WEEKLY\n" > "$fx/usage.gpro3"
  printf "Gemini Models\tWeekly Limit Remaining\t60%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t60%%\t$FUTURE_WEEKLY\nClaude and GPT models\tWeekly Limit Remaining\t95%%\t$FUTURE_WEEKLY\nClaude and GPT models\tFive Hour Limit Remaining\t90%%\t$FUTURE_WEEKLY\n" > "$fx/usage.default"

  now_ts=$(date +%s)
  for u in gpro1 gpro2 gpro3 gpro4; do
    printf '{"user":"%s","fetched_at":%s,"models":["gemini-4-hydrogen-high","gpt-oss-120b-medium"]}\n' "$u" "$now_ts" > "$fx/state/${u}.models.json"
  done
  # Sticky is gpro2 (live check will return 10% <= floor); gpro1=40%, gpro3=85%, gpro4=5% (below floor until future reset)
  printf 'gpro2\n' > "$fx/state/last-active"
  printf '{"user":"gpro1","window_start":1,"reset_at":0,"used_sec":0,"budget_sec":5400,"exhausted":false,"quota":{"Gemini Models":{"min_pct":40,"reset_at":0}}}\n' > "$fx/state/gpro1.state.json"
  printf '{"user":"gpro3","window_start":1,"reset_at":0,"used_sec":0,"budget_sec":5400,"exhausted":false,"quota":{"Gemini Models":{"min_pct":85,"reset_at":0}}}\n' > "$fx/state/gpro3.state.json"
  printf '{"user":"gpro4","window_start":1,"reset_at":9999999999,"used_sec":0,"budget_sec":5400,"exhausted":true,"quota":{"Gemini Models":{"min_pct":5,"reset_at":9999999999}}}\n' > "$fx/state/gpro4.state.json"

  discovery_run "$fx" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "selection must succeed on gpro3, got $RC: $OUT"
  assert_contains "$OUT" "Routing model 'gemini-4-hydrogen-high' to 'gpro3'" "must route to highest remaining gpro3 after sticky gpro2 fails"
  # usage_calls.log has start checks (gpro2, gpro3) and end check (gpro3)
  [ "$(head -n 2 "$fx/usage_calls.log")" = $'gpro2\ngpro3' ] || fail "must check sticky gpro2 first then highest-quota gpro3 (skipping gpro4, never checking gpro1 or gpro2 twice): $(cat "$fx/usage_calls.log")"

  # gpt-* model routes using "Claude and GPT models" group even when Gemini Models is low
  : > "$fx/usage_calls.log"
  printf 'gpro2\n' > "$fx/state/last-active"
  printf '{"user":"gpro2","window_start":1,"reset_at":0,"used_sec":0,"budget_sec":5400,"exhausted":false,"quota":{"Gemini Models":{"min_pct":10,"reset_at":9999999999}}}\n' > "$fx/state/gpro2.state.json"
  discovery_run "$fx" -- --model gpt-oss-120b-medium -p hi
  [ "$RC" -eq 0 ] || fail "gpt model must use Claude and GPT models group quota on sticky gpro2, got $RC: $OUT"
  assert_contains "$OUT" "Routing model 'gpt-oss-120b-medium' to 'gpro2'" "gpt model stays on gpro2 via Claude and GPT models group"

  pass "selection tries sticky first, orders remaining by last quota descending, skips below-floor until reset, and maps model group"
}

test_reservation_from_catalog_and_hydrogen_unrestricted() {
  local fx="$TMP_ROOT/reservation_catalog"
  # Put reserved agy-acct-1 FIRST in pool.conf AND put stale *hydrogen* restriction in models.conf
  make_discovery_fixture "$fx" agy-acct-1 gpro1
  printf '*hydrogen* agy-acct-1\n*neon* agy-acct-1\n' > "$fx/models.conf"
  printf 'gemini-4-neon-medium\tGemini 4 Neon (Medium)\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$fx/models.agy-acct-1"
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\ngemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"

  # 1. Even with sticky=agy-acct-1 and stale models.conf *hydrogen* agy-acct-1, Hydrogen prefers non-reserved gpro1!
  printf 'agy-acct-1\n' > "$fx/state/last-active"
  discovery_run "$fx" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "Hydrogen must prefer non-reserved gpro1, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log")" = "gpro1" ] || fail "Hydrogen must route to non-reserved gpro1 despite stale models.conf and sticky agy-acct-1: $(cat "$fx/run_calls.log")"

  # 2. Neon routes ONLY to catalog-capable agy-acct-1
  : > "$fx/run_calls.log"
  discovery_run "$fx" -- --model gemini-4-neon-medium -p hi
  [ "$RC" -eq 0 ] || fail "Neon must route to agy-acct-1, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log")" = "agy-acct-1" ] || fail "Neon must run on agy-acct-1: $(cat "$fx/run_calls.log")"

  pass "Neon-capable catalog reserves account, Hydrogen/Flash ignore stale gpro-models.conf and prefer non-reserved accounts"
}

test_live_query_pacing_and_lock() {
  local fx="$TMP_ROOT/pacing_lock"
  make_discovery_fixture "$fx" --clock 1000 gpro1 gpro2
  : > "$fx/check_serial"
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t10%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t10%%\t$FUTURE_WEEKLY\n" > "$fx/usage.gpro1"

  # 1. Cold start on gpro1 (models + /usage -> same account, NO gap!) -> gpro1 10% skip -> gpro2 (different account -> 60s gap!) -> gpro2 /usage (same account -> NO gap!) -> end /usage (same account gpro2 -> NO gap!)
  discovery_run "$fx" FM_AGY_PACING_SEC=60 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi
  [ "$RC" -eq 0 ] || fail "paced selection must succeed on gpro2, got $RC: $OUT"
  [ "$(cat "$fx/sleeps.log")" = "60" ] || fail "expected exactly one 60s sleep between gpro1 and gpro2 only, got: $(cat "$fx/sleeps.log")"

  # 2. Two parallel invocations serialize under live-query.lock without parallel live queries
  : > "$fx/parallel_error.log"
  discovery_run "$fx" FM_AGY_PACING_SEC=60 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi &
  local p1=$!
  discovery_run "$fx" FM_AGY_PACING_SEC=60 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi &
  local p2=$!
  wait "$p1" "$p2"
  [ ! -s "$fx/parallel_error.log" ] || fail "live queries must never run in parallel: $(cat "$fx/parallel_error.log")"

  pass "machine-wide lock serializes live queries and paces different accounts without gapping same-account queries"
}

test_check_account_and_spawn_probe_cache_gates() {
  local fx="$TMP_ROOT/check_gates_cache" now_ts
  make_discovery_fixture "$fx" gpro1 gpro2 gpro3
  rm -rf "$fx/state"

  # 1. Missing catalog -> --check-account allows with notice and stays read-only
  discovery_run "$fx" -- --check-account gpro1 gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "missing catalog must allow with notice, got $RC: $OUT"
  assert_contains "$OUT" "unknown (missing)" "missing catalog notice"
  [ ! -e "$fx/state" ] || fail "--check-account must stay read-only"
  [ ! -e "$fx/live.log" ] || fail "--check-account must never query live"

  # 2. Stale catalog -> --check-account and --check-model allow with notice
  mkdir -p "$fx/state"
  printf '{"user":"gpro1","fetched_at":1,"models":["gemini-3.8-flash-high"]}\n' > "$fx/state/gpro1.models.json"
  discovery_run "$fx" -- --check-account gpro1 gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "stale catalog must allow with notice, got $RC: $OUT"
  assert_contains "$OUT" "unknown (stale)" "stale catalog notice"
  discovery_run "$fx" -- --check-model gemini-4-neon-medium gpro1
  [ "$RC" -eq 0 ] || fail "stale catalog --check-model must allow with notice, got $RC: $OUT"
  [ ! -e "$fx/live.log" ] || fail "--check-model must never query live"

  # 3. Fresh catalog omitting model refuses; fresh catalog listing model passes
  now_ts=$(date +%s)
  printf '{"user":"gpro1","fetched_at":%s,"models":["gemini-3.8-flash-high"]}\n' "$now_ts" > "$fx/state/gpro1.models.json"
  printf '{"user":"gpro2","fetched_at":%s,"models":["gemini-3.8-flash-high"]}\n' "$now_ts" > "$fx/state/gpro2.models.json"
  printf '{"user":"gpro3","fetched_at":%s,"models":["gemini-3.8-flash-high"]}\n' "$now_ts" > "$fx/state/gpro3.models.json"
  discovery_run "$fx" -- --check-model gemini-4-neon-medium
  [ "$RC" -eq 1 ] || fail "all-fresh pool omitting model must refuse --check-model, got $RC: $OUT"
  printf '{"user":"gpro2","fetched_at":%s,"models":["gemini-3.8-flash-high","gemini-4-neon-medium"]}\n' "$now_ts" > "$fx/state/gpro2.models.json"
  discovery_run "$fx" -- --check-model gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "pool with a fresh catalog listing model must pass --check-model, got $RC: $OUT"

  pass "--check-account and --check-model enforce fresh catalogs read-only and allow unknown catalogs with a notice"
}

test_start_and_end_quota_records() {
  local fx="$TMP_ROOT/start_end_records"
  make_discovery_fixture "$fx" gpro1
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t80%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t95%%\t$FUTURE_5H\n" > "$fx/usage.default"
  printf "Gemini Models\tWeekly Limit Remaining\t78%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t85%%\t$FUTURE_5H\n" > "$fx/usage.after"

  discovery_run "$fx" FM_TASK_ID="task-fqd-1" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "run must exit 0, got $RC"

  local start_rec end_rec sum_rec
  start_rec=$(jq -sc '[.[] | select(.event == "usage_check" and .decision == "start")] | last' "$fx/usage.jsonl")
  end_rec=$(jq -sc '[.[] | select(.event == "quota_end")] | last' "$fx/usage.jsonl")
  sum_rec=$(jq -sc '[.[] | select(has("duration_sec"))] | last' "$fx/usage.jsonl")

  [ "$(jq -r '.task + "|" + .user + "|" + .model + "|" + .group + "|" + (.weekly_pct|tostring) + "|" + .weekly_reset + "|" + (.five_hour_pct|tostring) + "|" + .five_hour_reset' <<<"$start_rec")" = "task-fqd-1|gpro1|gemini-4-hydrogen-high|Gemini Models|80|$FUTURE_WEEKLY|95|$FUTURE_5H" ] \
    || fail "start usage_check record mismatch: $start_rec"
  [ "$(jq -r '.task + "|" + .user + "|" + .model + "|" + .group + "|" + (.weekly_pct|tostring) + "|" + .weekly_reset + "|" + (.five_hour_pct|tostring) + "|" + .five_hour_reset' <<<"$end_rec")" = "task-fqd-1|gpro1|gemini-4-hydrogen-high|Gemini Models|78|$FUTURE_WEEKLY|85|$FUTURE_5H" ] \
    || fail "quota_end record mismatch: $end_rec"
  [ "$(jq -r '.task + "|" + .user + "|" + (.exit_code|tostring)' <<<"$sum_rec")" = "task-fqd-1|gpro1|0" ] \
    || fail "backward-compatible run summary mismatch: $sum_rec"

  pass "usage log records both group windows at start (usage_check) and end (quota_end) while keeping run summary"
}

test_active_account_start_reading_at_or_below_floor() {
  local fx="$TMP_ROOT/active_low_quota"
  make_discovery_fixture "$fx" gpro1 gpro2
  hydrogen_catalogs "$fx" gpro1 gpro2
  use_load_files "$fx"
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.gpro1"
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.gpro2"
  echo 30 > "$fx/hold_sec"
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" AGY_BIN="$fx/bin/agy" \
    FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_AGY_MAX_ACTIVE=2 \
    "$POOL" --model gemini-4-hydrogen-high -p warmup1 >/dev/null 2>&1 &
  local w1=$!
  local _i=0
  while (( _i < 50 )) && ! compgen -G "$fx/running.gpro1.*" >/dev/null; do
    sleep 0.1
    _i=$(( _i + 1 ))
  done
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" AGY_BIN="$fx/bin/agy" \
    FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_AGY_MAX_ACTIVE=2 \
    "$POOL" --model gemini-4-hydrogen-high -p warmup2 >/dev/null 2>&1 &
  local w2=$!
  _i=0
  while (( _i < 50 )) && ! compgen -G "$fx/running.gpro2.*" >/dev/null; do
    sleep 0.1
    _i=$(( _i + 1 ))
  done
  rm -f "$fx/hold_sec" "$fx/run_calls.log" "$fx/usage_calls.log" "$fx/usage.jsonl" "$fx/started"
  printf "Gemini Models\tWeekly Limit Remaining\t5%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t5%%\t$FUTURE_5H\n" > "$fx/usage.gpro1"
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.gpro2"

  # 1. An already-active account whose fake /usage is below floor is not chosen.
  #    A non-active account with quota is chosen instead, and the low account gets a skip record and no second query.
  discovery_run "$fx" FM_AGY_MAX_ACTIVE=2 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "case 1 must succeed with non-active account, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log" 2>/dev/null)" = "gpro2" ] || fail "non-active gpro2 must run, got: $(cat "$fx/run_calls.log" 2>/dev/null)"
  local gpro1_dec gpro1_calls
  gpro1_dec=$(jq -r 'select(.user == "gpro1" and .event == "usage_check") | .decision' "$fx/usage.jsonl")
  [ "$gpro1_dec" = "skip" ] || fail "low active account must get skip decision, got: $gpro1_dec"
  gpro1_calls=$(grep -c '^gpro1$' "$fx/usage_calls.log" || true)
  [ "$gpro1_calls" -eq 1 ] || fail "low active account must receive no second query, got $gpro1_calls calls"
  local marker busy_pid
  for marker in "$fx"/running.*; do
    [[ -e "$marker" ]] || continue
    busy_pid=${marker##*.}
    pkill -P "$busy_pid" 2>/dev/null || true
    kill "$busy_pid" 2>/dev/null || true
  done
  kill "$w1" "$w2" 2>/dev/null || true
  wait "$w1" "$w2" 2>/dev/null || true

  # 2. At the cap with the only active account low, the result is exit 75 with the new message.
  local fx2="$TMP_ROOT/active_low_cap"
  make_discovery_fixture "$fx2" gpro1
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$fx2/models.default"
  cat > "$fx2/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"-u gpro1"* ]] && exit 0
exit 1
EOF
  chmod +x "$fx2/bin/fake-pgrep"
  printf "Gemini Models\tWeekly Limit Remaining\t5%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t5%%\t$FUTURE_5H\n" > "$fx2/usage.gpro1"

  discovery_run "$fx2" FM_AGY_MAX_ACTIVE=1 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 75 ] || fail "at cap with only active account low must exit 75, got $RC: $OUT"
  assert_contains "$OUT" "active account(s) are at or below the quota floor" "must report active account(s) at or below quota floor"
  assert_contains "$OUT" "FM_AGY_MAX_ACTIVE" "must name cap variable"
  [ ! -f "$fx2/run_calls.log" ] || fail "low account must not run at cap"
  local fx2_dec
  fx2_dec=$(jq -r 'select(.user == "gpro1" and .event == "usage_check") | .decision' "$fx2/usage.jsonl")
  [ "$fx2_dec" = "skip" ] || fail "low active account at cap must log skip, got: $fx2_dec"

  # 3. The healthy reuse case still records start.
  local fx3="$TMP_ROOT/active_healthy_reuse"
  make_discovery_fixture "$fx3" gpro1
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n' > "$fx3/models.default"
  cat > "$fx3/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"-u gpro1"* ]] && exit 0
exit 1
EOF
  chmod +x "$fx3/bin/fake-pgrep"
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx3/usage.gpro1"

  discovery_run "$fx3" FM_AGY_MAX_ACTIVE=1 -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "healthy reuse must succeed, got $RC: $OUT"
  [ "$(cat "$fx3/run_calls.log" 2>/dev/null)" = "gpro1" ] || fail "healthy active account must run, got: $(cat "$fx3/run_calls.log" 2>/dev/null)"
  local fx3_dec
  fx3_dec=$(jq -r 'select(.user == "gpro1" and .event == "usage_check") | .decision' "$fx3/usage.jsonl")
  [ "$fx3_dec" = "start" ] || fail "healthy reuse must record start decision, got: $fx3_dec"

  pass "do not launch on an active account whose start reading is at or below the quota floor"
}

use_load_files() {
  local fx=$1
  cat > "$fx/bin/fake-pgrep" <<EOF
#!/usr/bin/env bash
u=""
while [[ \$# -gt 0 ]]; do case "\$1" in -u) u="\$2"; shift 2 ;; *) shift ;; esac; done
base=0
[[ -n "\$u" && -f "$fx/load.\$u" ]] && base=\$(cat "$fx/load.\$u")
shopt -s nullglob
markers=("$fx/running.\$u."*)
total=\$(( base + \${#markers[@]} ))
echo "\$total"
(( total > 0 ))
EOF
  chmod +x "$fx/bin/fake-pgrep"
}

hydrogen_catalogs() {
  local fx=$1 now u
  shift
  now=$(date +%s)
  for u in "$@"; do
    printf '{"fetched_at":%s,"models":["gemini-4-hydrogen-high"]}\n' "$now" > "$fx/state/${u}.models.json"
  done
}

test_choice_spreads_to_an_idle_account_before_packing() {
  local fx="$TMP_ROOT/spread"
  make_discovery_fixture "$fx" gpro1 gpro2 gpro3
  hydrogen_catalogs "$fx" gpro1 gpro2 gpro3
  use_load_files "$fx"
  echo 1 > "$fx/load.gpro1"
  echo gpro1 > "$fx/state/last-active"

  discovery_run "$fx" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "spread launch must succeed, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log")" = "gpro2" ] || fail "idle gpro2 must win over sticky busy gpro1, got: $(cat "$fx/run_calls.log")"

  echo 1 > "$fx/load.gpro2"
  : > "$fx/run_calls.log"
  discovery_run "$fx" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 0 ] || fail "reuse launch at hydrogen limit 2 must succeed, got $RC: $OUT"
  local picked
  picked=$(cat "$fx/run_calls.log")
  [[ "$picked" == "gpro1" || "$picked" == "gpro2" ]] || fail "must reuse gpro1 or gpro2, never idle gpro3, got: $picked"
  pass "choice spreads to idle accounts first until family limit, then reuses active accounts"
}

test_agents_per_account_limit_refuses_a_fourth_agent() {
  local fx="$TMP_ROOT/agents_cap"
  make_discovery_fixture "$fx" gpro1 gpro2
  hydrogen_catalogs "$fx" gpro1 gpro2
  use_load_files "$fx"
  echo 3 > "$fx/load.gpro1"
  echo 3 > "$fx/load.gpro2"

  discovery_run "$fx" -- --check-capacity gpro1
  [ "$RC" -eq 75 ] || fail "named full account must exit 75, got $RC: $OUT"
  assert_contains "$OUT" "gpro1=3/3" "named refusal reports per-account load"

  discovery_run "$fx" -- --check-capacity
  [ "$RC" -eq 75 ] || fail "unnamed check with all accounts at 3/3 must exit 75, got $RC: $OUT"

  discovery_run "$fx" -- --user gpro1 --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 75 ] || fail "explicit --user on full account must exit 75, got $RC: $OUT"
  [ ! -s "$fx/run_calls.log" ] || fail "full account must not start a run"

  echo 2 > "$fx/load.gpro1"
  discovery_run "$fx" -- --check-capacity gpro1
  [ "$RC" -eq 0 ] || fail "2/3 account must have room, got $RC: $OUT"
  pass "agents_per_account limit refuses a 4th agent on named and unnamed paths"
}

test_neon_and_hydrogen_limits_are_separate_and_neon_stays_neon() {
  local fx="$TMP_ROOT/family_split" now
  make_discovery_fixture "$fx" gpro1 gpro2 neon1 neon2
  hydrogen_catalogs "$fx" gpro1 gpro2
  now=$(date +%s)
  printf '{"fetched_at":%s,"models":["gemini-4-neon-medium","gemini-4-hydrogen-high"]}\n' "$now" > "$fx/state/neon1.models.json"
  printf '{"fetched_at":%s,"models":["gemini-4-neon-medium","gemini-4-hydrogen-high"]}\n' "$now" > "$fx/state/neon2.models.json"
  use_load_files "$fx"
  echo 3 > "$fx/load.gpro1"
  echo 3 > "$fx/load.gpro2"

  discovery_run "$fx" -- --model gemini-4-neon-medium -p hi
  [ "$RC" -eq 0 ] || fail "neon launch must succeed when hydrogen is full, got $RC: $OUT"
  [ "$(cat "$fx/run_calls.log")" = "neon1" ] || fail "neon launch must run on neon1, got: $(cat "$fx/run_calls.log")"

  : > "$fx/run_calls.log"
  discovery_run "$fx" -- --model gemini-4-hydrogen-high -p hi
  [ "$RC" -eq 75 ] || fail "hydrogen launch must exit 75 when hydrogen is full, got $RC: $OUT"
  [ ! -s "$fx/run_calls.log" ] || fail "hydrogen must never spill to neon for capacity, got: $(cat "$fx/run_calls.log")"

  echo 1 > "$fx/load.neon1"
  echo 1 > "$fx/load.neon2"
  discovery_run "$fx" -- --check-capacity "" gemini-4-neon-medium
  [ "$RC" -eq 0 ] || fail "neon accounts at 1/3 must have room, got $RC: $OUT"
  pass "neon and hydrogen limits are separate and hydrogen never spills onto neon for capacity"
}

test_limits_file_and_overrides() {
  local fx="$TMP_ROOT/limits_conf"
  make_discovery_fixture "$fx" gpro1 gpro2
  hydrogen_catalogs "$fx" gpro1 gpro2
  use_load_files "$fx"
  cat > "$fx/gpro-limits.conf" <<'EOF'
hydrogen_accounts = 1
agents_per_account=2
neon_accounts=zero
EOF
  echo 2 > "$fx/load.gpro1"

  discovery_run "$fx" -- --status
  [ "$RC" -eq 0 ] || fail "--status failed: $RC $OUT"
  assert_contains "$OUT" "limits: 1 hydrogen and 2 neon accounts in use at once, 2 agents per account" "status prints parsed limits"
  assert_contains "$OUT" "2/2" "status prints per-account agent count"

  discovery_run "$fx" -- --check-capacity
  [ "$RC" -eq 75 ] || fail "file limits (1 hydrogen, 2 agents) must refuse, got $RC: $OUT"

  discovery_run "$fx" FM_AGY_MAX_ACTIVE=2 -- --check-capacity
  [ "$RC" -eq 0 ] || fail "FM_AGY_MAX_ACTIVE=2 must override file, got $RC: $OUT"

  discovery_run "$fx" FM_AGY_AGENTS_PER_ACCOUNT=3 -- --check-capacity
  [ "$RC" -eq 0 ] || fail "FM_AGY_AGENTS_PER_ACCOUNT=3 must override file, got $RC: $OUT"
  pass "gpro-limits.conf and env overrides control limits cleanly and ignore invalid values"
}

test_concurrent_launches_cannot_overfill_an_account() {
  local fx="$TMP_ROOT/concurrent"
  make_discovery_fixture "$fx" gpro1
  hydrogen_catalogs "$fx" gpro1
  use_load_files "$fx"
  echo 5 > "$fx/hold_sec"

  local rc1=0 rc2=0
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" AGY_BIN="$fx/bin/agy" \
    FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_AGY_AGENTS_PER_ACCOUNT=1 \
    "$POOL" --model gemini-4-hydrogen-high -p one >/dev/null 2>&1 &
  local p1=$!
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" AGY_BIN="$fx/bin/agy" \
    FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_AGY_AGENTS_PER_ACCOUNT=1 \
    "$POOL" --model gemini-4-hydrogen-high -p two >/dev/null 2>&1 &
  local p2=$!
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?

  local sorted
  sorted=$(printf '%s\n%s\n' "$rc1" "$rc2" | sort -n | tr '\n' ' ')
  [ "$sorted" = "0 75 " ] || fail "concurrent launches must exit 0 and 75, got: $rc1 $rc2"
  local runs
  runs=$(wc -l < "$fx/run_calls.log")
  [ "$runs" -eq 1 ] || fail "concurrent launches must start exactly 1 run, got $runs"
  pass "select.lock hand-off prevents concurrent launches from overfilling an account"
}

test_release_ends_only_the_named_task_agy() {
  local fx="$TMP_ROOT/release-fx"
  mkdir -p "$fx/bin" "$fx/fakebin" "$fx/state"
  local me
  me=$(id -un)
  printf '%s\n' "$me" > "$fx/pool.conf"

  cat > "$fx/fakebin/sudo" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in
    -n) shift ;;
    -u) shift 2 ;;
    *) break ;;
  esac
done
exec "$@"
EOF
  chmod +x "$fx/fakebin/sudo"

  # Direct /bin/bash shebang keeps /proc/<pid>/comm as "agy".
  cat > "$fx/bin/agy" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "child" ]; then
  trap 'kill "$!" 2>/dev/null; exit 0' TERM
  sleep 300 &
  wait "$!"
  exit 0
fi
env -u FM_TASK_ID -u FM_AGY_TASK "$0" child &
cpid=$!
printf '%s\n' "$cpid" > "$2"
trap 'kill "$cpid" 2>/dev/null; exit 0' TERM
wait "$cpid"
EOF
  chmod +x "$fx/bin/agy"

  local pid_a pid_b
  FM_TASK_ID=task-a "$fx/bin/agy" parent "$fx/pid_a" &
  local root_a=$!
  FM_AGY_TASK=task-b "$fx/bin/agy" parent "$fx/pid_b" &
  local root_b=$!

  local i=0
  while [ ! -s "$fx/pid_a" ] || [ ! -s "$fx/pid_b" ]; do
    i=$((i + 1))
    [ "$i" -lt 40 ] || { kill -KILL "$root_a" "$root_b" 2>/dev/null || true; fail "release: child pid files did not appear"; }
    sleep 0.1
  done
  pid_a=$(cat "$fx/pid_a")
  pid_b=$(cat "$fx/pid_b")

  local out rc=0
  out=$(PATH="$fx/fakebin:$PATH" POOL_CONF="$fx/pool.conf" FM_AGY_STATE_DIR="$fx/state" \
    "$LINK" --release task-a 2>&1) || rc=$?

  kill -0 "$root_a" 2>/dev/null && kill -KILL "$root_a" 2>/dev/null || true
  kill -0 "$root_b" 2>/dev/null && kill -KILL "$root_b" 2>/dev/null || true

  [ "$rc" -eq 0 ] || { kill -KILL "$pid_a" "$pid_b" 2>/dev/null || true; fail "release exited $rc: $out"; }
  assert_contains "$out" "released task-a: 1 agy process(es)" "release output must report 1 ended process"

  if kill -0 "$pid_a" 2>/dev/null; then
    kill -KILL "$pid_a" 2>/dev/null || true
    kill -KILL "$pid_b" 2>/dev/null || true
    fail "release: task-a child agy survived"
  fi
  if ! kill -0 "$pid_b" 2>/dev/null; then
    fail "release: task-b child agy was ended when releasing task-a"
  fi
  kill -KILL "$pid_b" 2>/dev/null || true

  pass "--release ends only the named task's pool agy processes"
}

make_argv_pool_fixture() {  # <name> -> prints fixture_dir
  local fdir="$TMP_ROOT/$1"
  mkdir -p "$fdir/bin" "$fdir/state" "$fdir/tmp"
  printf '%s\n%s\n' gpro1 gpro2 > "$fdir/pool.conf"
  printf '%s\n' "$fdir"
  cat > "$fdir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
  cat > "$fdir/bin/fake-pgrep" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  cat > "$fdir/bin/setfacl" <<'EOF'
#!/usr/bin/env bash
if [[ "${FM_TEST_SETFACL_FAIL:-0}" == "1" ]]; then exit 1; fi
exit 0
EOF
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
TARGET_USER=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) TARGET_USER="$2"; shift 2 ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
if [[ -n "${FM_TEST_SUDO_LOG:-}" ]]; then
  for a in "$@"; do
    printf '%d\t%s\n' "$(LC_ALL=C printf '%s' "$a" | wc -c | tr -d ' ')" "${a:0:120}" >> "$FM_TEST_SUDO_LOG"
    if [[ "$a" == FM_AGY_ARGV_DIR=* ]]; then
      printf '%s\n' "${a#FM_AGY_ARGV_DIR=}" > "${FM_TEST_SUDO_LOG}.argvdir"
    fi
  done
  printf -- '---\n' >> "$FM_TEST_SUDO_LOG"
fi
SUDO_TARGET_USER="$TARGET_USER" exec "$@"
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n"
  exit 0
fi
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t2026-11-29T00:00:00Z\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t2026-11-22T20:00:00Z\n"
  exit 0
fi
if [[ -n "${FM_TEST_AGY_CALLS:-}" ]]; then
  n=0
  [[ -f "$FM_TEST_AGY_CALLS" ]] && n=$(cat "$FM_TEST_AGY_CALLS")
  n=$((n + 1))
  printf '%s\n' "$n" > "$FM_TEST_AGY_CALLS"
  if [[ -n "${FM_TEST_AGY_OUT_PREFIX:-}" ]]; then
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == "--prompt-interactive" || "$1" == "-p" ]]; then
        printf '%s' "${2:-}" > "${FM_TEST_AGY_OUT_PREFIX}.${n}"
        break
      fi
      shift
    done
  fi
  if [[ "${FM_TEST_AGY_QUOTA_FIRST:-0}" == "1" && "$n" -eq 1 ]]; then
    echo "Error: RESOURCE_EXHAUSTED. Your quota will reset in 10s." >&2
    exit 1
  fi
fi
exit 0
EOF
  chmod +x "$fdir/bin/id" "$fdir/bin/fake-pgrep" "$fdir/bin/setfacl" "$fdir/bin/sudo" "$fdir/bin/agy"
}

test_pool_launch_keeps_long_args_off_sudo_argv() {
  local fdir prompt_file prompt argv_dir max_len
  fdir=$(make_argv_pool_fixture argv_long)
  prompt_file="$fdir/expected-prompt"
  python3 - "$prompt_file" <<'PY'
import sys
body = ('alpha "quoted" $VAR \\path\nline2\n' * 650) + '\u2063tail\n\n'
open(sys.argv[1], 'wb').write(body.encode('utf-8'))
PY
  prompt=$(cat "$prompt_file")
  # Command substitution strips trailing newlines; append them back for exact bytes.
  prompt+=$'\n\n'
  TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_TEST_SUDO_LOG="$fdir/sudo.log" FM_TEST_AGY_CALLS="$fdir/calls" \
    FM_TEST_AGY_OUT_PREFIX="$fdir/got" \
    bash "$POOL" --model gemini-3.8-flash-high --prompt-interactive "$prompt" >/dev/null 2>&1 \
    || fail "pool launch with 20KB prompt failed"
  max_len=$(awk -F'\t' '/^[0-9]+\t/{if($1>m)m=$1} END{print m+0}' "$fdir/sudo.log")
  [ "$max_len" -le 512 ] || fail "sudo argv element exceeded 512 bytes: max=$max_len"
  cmp -s "$prompt_file" "$fdir/got.1" || fail "agy did not receive byte-identical prompt"
  [ -f "$fdir/sudo.log.argvdir" ] || fail "expected FM_AGY_ARGV_DIR to be passed"
  argv_dir=$(cat "$fdir/sudo.log.argvdir")
  [ ! -e "$argv_dir" ] || fail "argv dir was not cleaned up on exit: $argv_dir"
  pass "pool launch keeps long arguments off sudo argv and delivers exact bytes"
}

test_pool_launch_retry_after_quota_reuses_argv_files() {
  local fdir prompt_file prompt
  fdir=$(make_argv_pool_fixture argv_retry)
  prompt_file="$fdir/expected-prompt"
  python3 - "$prompt_file" <<'PY'
import sys
body = ('retry-payload $X "q"\n' * 60) + 'end\n\n'
open(sys.argv[1], 'wb').write(body.encode('utf-8'))
PY
  prompt=$(cat "$prompt_file")
  prompt+=$'\n\n'
  TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_TEST_SUDO_LOG="$fdir/sudo.log" FM_TEST_AGY_CALLS="$fdir/calls" \
    FM_TEST_AGY_OUT_PREFIX="$fdir/got" FM_TEST_AGY_QUOTA_FIRST=1 \
    bash "$POOL" --model gemini-3.8-flash-high -p "$prompt" >/dev/null 2>&1 \
    || fail "pool launch retry after quota failed"
  [ "$(cat "$fdir/calls")" = "2" ] || fail "expected 2 agy calls on quota rotation, got $(cat "$fdir/calls")"
  cmp -s "$prompt_file" "$fdir/got.1" || fail "call 1 did not receive byte-identical prompt"
  cmp -s "$prompt_file" "$fdir/got.2" || fail "call 2 did not receive byte-identical prompt"
  pass "pool launch retry after quota exhaustion reuses argv files with exact bytes"
}

test_pool_launch_short_args_unchanged() {
  local fdir
  fdir=$(make_argv_pool_fixture argv_short)
  TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_TEST_SUDO_LOG="$fdir/sudo.log" FM_TEST_AGY_CALLS="$fdir/calls" \
    bash "$POOL" --model gemini-3.8-flash-high --prompt-interactive "short prompt" >/dev/null 2>&1 \
    || fail "pool launch with short args failed"
  grep -q 'FM_AGY_ARGV_DIR=' "$fdir/sudo.log" && fail "short args must not use argv files"
  grep -q "short prompt" "$fdir/sudo.log" || fail "short args must pass directly on sudo argv"
  pass "pool launch with only short args keeps direct sudo argv"
}

test_pool_launch_falls_back_when_setfacl_fails() {
  local fdir prompt_file prompt stderr_out
  fdir=$(make_argv_pool_fixture argv_fallback)
  prompt_file="$fdir/expected-prompt"
  python3 - "$prompt_file" <<'PY'
import sys
open(sys.argv[1], 'wb').write(('fallback-' * 80).encode('utf-8'))
PY
  prompt=$(cat "$prompt_file")
  stderr_out=$(TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_TEST_SUDO_LOG="$fdir/sudo.log" FM_TEST_AGY_CALLS="$fdir/calls" \
    FM_TEST_AGY_OUT_PREFIX="$fdir/got" FM_TEST_SETFACL_FAIL=1 \
    bash "$POOL" --model gemini-3.8-flash-high --prompt-interactive "$prompt" 2>&1 >/dev/null) \
    || fail "pool launch must fall back when setfacl fails: $stderr_out"
  cmp -s "$prompt_file" "$fdir/got.1" || fail "fallback launch did not pass exact bytes"
  printf '%s\n' "$stderr_out" | grep -q 'setfacl failed' || fail "expected stderr fallback notice: $stderr_out"
  pass "pool launch falls back to direct argv when setfacl fails"
}

make_fqd_pool_fixture() {  # <name> <accounts_csv>
  local name="$1" accounts_csv="$2"
  local fdir="$TMP_ROOT/$name"
  rm -rf "$fdir"
  mkdir -p "$fdir/bin" "$fdir/state" "$fdir/tmp"
  local -a accts=()
  IFS=',' read -r -a accts <<<"$accounts_csv"
  printf '%s\n' "${accts[@]}" > "$fdir/pool.conf"
  : > "$fdir/models.conf"

  cat > "$fdir/bin/id" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$fdir/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FM_TEST_PGREP_ACTIVE_USERS:-}" ]]; then
  for u in ${FM_TEST_PGREP_ACTIVE_USERS//,/ }; do
    if [[ "$*" == *"-u $u"* ]]; then
      echo 99999
      exit 0
    fi
  done
fi
if [[ -n "${FM_TEST_PID_DIR:-}" ]]; then
  for f in "$FM_TEST_PID_DIR"/*.pid; do
    [[ -f "$f" ]] || continue
    u=$(basename "$f" .pid)
    if [[ "$*" == *"-u $u"* ]]; then
      cat "$f"
      exit 0
    fi
  done
fi
exit 1
EOF
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
user=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) user="$2"; shift 2 ;;
    -n|-H) shift ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" && "${2:-}" == "-s" ]]; then
  exit 0
fi
if [[ "${1:-}" == "/usr/bin/env" ]]; then
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -u) shift 2 ;;
      *=*) shift ;;
      *) break ;;
    esac
  done
fi
FM_TEST_SUDO_USER="$user" exec "$@"
EOF
  cat > "$fdir/bin/curl" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FM_TEST_CURL_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$FM_TEST_CURL_LOG"
fi
if [[ "${FM_TEST_CURL_FAIL:-0}" -eq 1 ]]; then
  exit 28
fi
cat "${FM_TEST_FQD_JSON:?}"
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
user="${FM_TEST_SUDO_USER:-unknown}"
if [[ "${1:-}" == "models" ]]; then
  if [[ -n "${FM_TEST_MODELS_LOG:-}" ]]; then
    printf '%s\n' "$user" >> "$FM_TEST_MODELS_LOG"
  fi
  printf 'gemini-4-hydrogen-high\ngemini-4-hydrogen-medium\ngemini-3.8-flash-high\ngpt-5\n'
  exit 0
fi
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  if [[ -n "${FM_TEST_USAGE_LOG:-}" ]]; then
    printf '%s\n' "$user" >> "$FM_TEST_USAGE_LOG"
  fi
  pct_var="FM_TEST_USAGE_PCT_${user}"
  pct="${!pct_var:-80}"
  printf 'Gemini Models\tWeekly\t%s%%\t%s\nGemini Models\tFive-Hour\t85%%\t%s\n' "$pct" "${FM_TEST_FUTURE_WEEKLY:-2030-01-01T00:00:00Z}" "${FM_TEST_FUTURE_5H:-2030-01-01T05:00:00Z}"
  exit 0
fi
if [[ -n "${FM_TEST_AGY_LOG:-}" ]]; then
  printf '%s\t%s\n' "$user" "$*" >> "$FM_TEST_AGY_LOG"
fi
if [[ -n "${FM_TEST_PID_DIR:-}" ]]; then
  printf '%s\n' "$$" > "$FM_TEST_PID_DIR/${user}.pid"
  if [[ -n "${FM_TEST_HOLD_SEC:-}" ]]; then
    sleep "$FM_TEST_HOLD_SEC"
  fi
  rm -f "$FM_TEST_PID_DIR/${user}.pid"
fi
exit 0
EOF
  chmod +x "$fdir/bin/id" "$fdir/bin/pgrep" "$fdir/bin/sudo" "$fdir/bin/curl" "$fdir/bin/agy"
  printf '%s\n' "$fdir"
}

run_fqd_pool() {  # <fdir> <fqd_json> <args...>
  local fdir="$1" fqd_json="$2"
  shift 2
  FQD_ERR=$(TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
    AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" \
    FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE="${FQD_SOURCE_OVERRIDE:-auto}" \
    FM_AGY_FQD_URL="https://fqd.test.invalid" \
    FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" \
    FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fqd_json" \
    FM_TEST_USAGE_LOG="$fdir/usage_calls.log" \
    FM_TEST_MODELS_LOG="$fdir/models_calls.log" \
    FM_TEST_AGY_LOG="$fdir/agy_calls.log" \
    FM_TEST_CURL_LOG="$fdir/curl_calls.log" \
    FM_TEST_FUTURE_WEEKLY="$FUTURE_WEEKLY" \
    FM_TEST_FUTURE_5H="$FUTURE_5H" \
    bash "$POOL" "$@" 2>&1 >/dev/null </dev/null)
  FQD_RC=$?
}

test_fqd_happy_path_zero_live_calls() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_happy "gpro1,gpro2")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 60, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 45, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_5h", "remainingPct": 80, "resetsAt": "$FUTURE_5H", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high", "remainingPct": null, "resetsAt": null}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 60, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 82, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_5h", "remainingPct": 90, "resetsAt": "$FUTURE_5H", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high", "remainingPct": null, "resetsAt": null}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD happy path failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro2 (82%) to be picked: $(cat "$fdir/agy_calls.log")"
  [ ! -s "$fdir/usage_calls.log" ] || fail "expected 0 live /usage calls, got: $(cat "$fdir/usage_calls.log")"
  [ ! -e "$fdir/state/live-query.lock" ] || fail "live-query.lock must not be touched on FQD path"
  ! grep -q '"quota_end"' "$fdir/usage.jsonl" 2>/dev/null || fail "quota_end must not be recorded on FQD path"
  pass "FQD happy-path selects highest quota with zero live /usage calls and no live-query.lock"
}

test_fqd_pool_list_and_host_filtering() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_filter "gpro1,gpro2")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "agentic", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 100, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.999", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 100, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 55, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD filter test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro2 (ignoring agentic and other linuxHost): $(cat "$fdir/agy_calls.log")"
  pass "FQD filters to pool.conf accounts and matching linuxHost (ignoring agentic)"
}

test_fqd_model_group_mapping_and_neon_reservation() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_groups "gpro1,gpro2")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 80, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_5h", "remainingPct": 70, "resetsAt": "$FUTURE_5H", "exhausted": false}, {"id": "3p_weekly", "remainingPct": 20, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "3p_5h", "remainingPct": 90, "resetsAt": "$FUTURE_5H", "exhausted": false}], "availableModels": [{"id": "gemini-4-neon-medium"}, {"id": "gemini-4-hydrogen-medium"}, {"id": "gpt-5"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 60, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_5h", "remainingPct": 65, "resetsAt": "$FUTURE_5H", "exhausted": false}, {"id": "3p_weekly", "remainingPct": 85, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "3p_5h", "remainingPct": 80, "resetsAt": "$FUTURE_5H", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-medium"}, {"id": "gpt-5"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-medium -p hello
  [ "$FQD_RC" -eq 0 ] || fail "Hydrogen run failed: $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "Hydrogen must prefer non-reserved gpro2"

  : > "$fdir/agy_calls.log"
  rm -f "$fdir/state/last-active"
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gpt-5 -p hello
  [ "$FQD_RC" -eq 0 ] || fail "GPT run failed: $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "GPT must pick gpro2 (80% 3p)"
  printf '%s\n' "$FQD_ERR" | grep -q "(80% remaining" || fail "expected 80% 3p remaining in stderr: $FQD_ERR"

  : > "$fdir/agy_calls.log"
  rm -f "$fdir/state/last-active"
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-neon-medium -p hello
  [ "$FQD_RC" -eq 0 ] || fail "Neon run failed: $FQD_ERR"
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "Neon must pick gpro1"
  printf '%s\n' "$FQD_ERR" | grep -q "(70% remaining" || fail "expected 70% gemini_5h remaining in stderr: $FQD_ERR"
  pass "FQD maps Gemini vs 3P windows and preserves Neon reservation"
}

test_fqd_floor_and_expired_reset_handling() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_floor "gpro1,gpro2")
  printf 'gpro1\n' > "$fdir/state/last-active"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 15, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 65, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_5h", "remainingPct": 5, "resetsAt": "$PAST_CHECK_1", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD floor/expired test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro2 (expired 5h ignored, 65% weekly): $(cat "$fdir/agy_calls.log")"
  printf '%s\n' "$FQD_ERR" | grep -q "(65% remaining" || fail "expected 65% remaining for gpro2: $FQD_ERR"
  jq -e '.exhausted == true' "$fdir/state/gpro1.state.json" >/dev/null || fail "expected gpro1 marked exhausted at <= 15%"
  pass "FQD enforces 15% floor and ignores windows with past resetsAt"
}

test_fqd_non_operational_hold_cooldown_exclusion() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_inelig "gpro1,gpro2,gpro3,gpro4,gpro5")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": false, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "error", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro3", "status": "ok", "operational": true, "hold": "manual", "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro4", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": "$FUTURE_5H", "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro5", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 50, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD exclusion test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro5[[:space:]]' "$fdir/agy_calls.log" || fail "expected only gpro5 to be picked: $(cat "$fdir/agy_calls.log")"
  pass "FQD excludes non-operational, non-ok, hold, and advisoryCooldown accounts"
}

test_fqd_stale_and_missing_accounts() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_stale_missing "gpro1,gpro2")
  jq -n --argjson ts "$(date +%s)" '{user: "gpro1", fetched_at: $ts, models: ["gemini-4-hydrogen-high"]}' > "$fdir/state/gpro1.models.json"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 720000, "fetchedAt": "2026-12-01T00:00:00Z", "windows": [{"id": "gemini_weekly", "remainingPct": 75, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD stale account test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected stale gpro2 (75%) to rank above unknown gpro1"
  [ ! -s "$fdir/usage_calls.log" ] || fail "stale/missing must not call live /usage"

  : > "$fdir/agy_calls.log"
  rm -f "$fdir/state/last-active"
  cat > "$fdir/fqd_only_missing.json" <<'EOF'
{"accounts": []}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd_only_missing.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD-missing account test failed ($FQD_RC): $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -q "Notice: FQD unavailable; falling back to paced live /usage checks." || fail "empty FQD account list must count as FQD unavailable: $FQD_ERR"
  [ -s "$fdir/usage_calls.log" ] || fail "empty FQD account list must fall back to live /usage checks"
  pass "FQD ranks stale-but-known accounts first and treats an empty account list as unavailable"
}

test_fqd_local_exhaustion_overrides_lagging_fqd() {
  local fdir future_ep
  fdir=$(make_fqd_pool_fixture fqd_local_exh "gpro1,gpro2")
  future_ep=$(( $(date +%s) + 3600 ))
  jq -n --argjson ra "$future_ep" '{user: "gpro1", window_start: 1000, reset_at: $ra, used_sec: 100, budget_sec: 5400, exhausted: true}' > "$fdir/state/gpro1.state.json"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 80, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 40, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD local exhaustion override failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro2 when gpro1 is locally exhausted"
  pass "local state.json exhausted=true overrides lagging FQD reading"
}

test_fqd_antiloop_checked_at_preservation() {
  local fdir ca
  fdir=$(make_fqd_pool_fixture fqd_antiloop "gpro1")
  jq -n --arg mr "$FUTURE_WEEKLY" --argjson ra "$(( $(date +%s) + 3600 ))" \
    '{user: "gpro1", window_start: 1000, reset_at: 0, used_sec: 100, budget_sec: 5400, exhausted: false, quota: {"Gemini Models": {min_pct: 60, reset: $mr, reset_at: $ra, checked_at: 1000}}}' \
    > "$fdir/state/gpro1.state.json"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 85, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD antiloop test failed ($FQD_RC): $FQD_ERR"
  ca=$(jq -r '.quota["Gemini Models"].checked_at // 0' "$fdir/state/gpro1.state.json")
  [ "$ca" -eq 1000 ] || fail "FQD selection must not bump checked_at to now (got $ca)"
  pass "FQD selection preserves state.json checked_at (anti-loop)"
}

test_fqd_available_models_catalog_seeding() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_catalog "gpro1")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 85, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high", "remainingPct": null, "resetsAt": null}, {"id": "gemini-3.8-flash-high", "remainingPct": null, "resetsAt": null}]}
  ]
}
EOF
  [ ! -e "$fdir/state/gpro1.models.json" ] || fail "precondition: models.json must be absent"
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD catalog seeding failed ($FQD_RC): $FQD_ERR"
  [ -f "$fdir/state/gpro1.models.json" ] || fail "expected gpro1.models.json to be seeded from FQD"
  jq -e '.models | index("gemini-4-hydrogen-high") != null' "$fdir/state/gpro1.models.json" >/dev/null || fail "seeded models.json missing model"
  [ ! -s "$fdir/models_calls.log" ] || fail "agy models must not be called when FQD provides availableModels"
  pass "FQD availableModels seeds missing models.json without calling agy models"
}

test_fqd_unreachable_fallback() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_unreachable "gpro1")
  FM_TEST_CURL_FAIL=1 run_fqd_pool "$fdir" "/dev/null" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD unreachable fallback failed ($FQD_RC): $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -q "Notice: FQD unavailable; falling back to paced live /usage checks." || fail "expected FQD fallback notice: $FQD_ERR"
  [ -s "$fdir/usage_calls.log" ] || fail "expected live /usage fallback calls"
  grep -q '"quota_end"' "$fdir/usage.jsonl" || fail "expected quota_end in fallback mode"
  pass "FQD unreachable emits notice and falls back to live /usage start and end"
}

test_fqd_unmatched_host_snapshot_falls_back_to_live() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_host_mismatch "gpro1")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "10.0.0.9", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD host-mismatch fallback failed ($FQD_RC): $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -q "Notice: FQD unavailable; falling back to paced live /usage checks." || fail "expected fallback notice when no FQD account maps to this host: $FQD_ERR"
  grep -qx 'gpro1' "$fdir/usage_calls.log" || fail "expected live /usage check for gpro1 when FQD snapshot matched no pool account"
  pass "FQD snapshot matching no pool account on this host falls back to live quota checks"
}

test_fqd_ineligible_explicit_account_not_persisted_exhausted() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_inelig_persist "gpro1")
  cat > "$fdir/fqd_err.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "error", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  FM_AGY_USER=gpro1 run_fqd_pool "$fdir" "$fdir/fqd_err.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -ne 0 ] || fail "FQD-ineligible explicit account must not be routed: $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -qF "Requested user 'gpro1' is ineligible per FQD" || fail "FQD-ineligible explicit account must report FQD ineligibility: $FQD_ERR"
  ! printf '%s\n' "$FQD_ERR" | grep -qF "floor=" || fail "FQD-ineligible explicit account must not be reported as a quota-floor skip: $FQD_ERR"
  [ ! -s "$fdir/agy_calls.log" ] || fail "FQD-ineligible account must not run agy: $(cat "$fdir/agy_calls.log")"
  if [ -f "$fdir/state/gpro1.state.json" ]; then
    [ "$(jq -r '.exhausted // false' "$fdir/state/gpro1.state.json")" = false ] \
      || fail "FQD non-quota ineligibility must not persist exhaustion: $(cat "$fdir/state/gpro1.state.json")"
  fi

  sed -e 's/"status": "error"/"status": "ok"/' "$fdir/fqd_err.json" > "$fdir/fqd_ok.json"
  FM_AGY_USER=gpro1 run_fqd_pool "$fdir" "$fdir/fqd_ok.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "account must be usable once FQD reports it ok again ($FQD_RC): $FQD_ERR"
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro1 routed after FQD recovery"
  pass "FQD non-quota ineligibility skips the account without persisting exhaustion"
}

test_fqd_missing_account_uses_cached_floor_or_live_check() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_missing_floor "gpro1,gpro2")
  jq -n --arg mr "$FUTURE_WEEKLY" --argjson ra "$(( $(date +%s) + 3600 ))" --argjson ca "$(date +%s)" \
    '{user: "gpro1", window_start: 1000, reset_at: 0, used_sec: 0, budget_sec: 5400, exhausted: false, quota: {"Gemini Models": {min_pct: 5, reset: $mr, reset_at: $ra, checked_at: $ca}}}' \
    > "$fdir/state/gpro1.state.json"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 3, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  FM_AGY_USER=gpro1 run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -ne 0 ] || fail "FQD-missing account with cached 5% must not be routed below the 15% floor: $FQD_ERR"
  [ ! -s "$fdir/agy_calls.log" ] || fail "FQD-missing account below floor must not run agy: $(cat "$fdir/agy_calls.log")"
  [ ! -s "$fdir/usage_calls.log" ] || fail "cached reading must be used before a live check"

  rm -f "$fdir/state/gpro1.state.json"
  FM_AGY_USER=gpro1 run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD-missing account with no cached reading must get a live check and route ($FQD_RC): $FQD_ERR"
  if ! [ -s "$fdir/usage_calls.log" ] || grep -qvx gpro1 "$fdir/usage_calls.log"; then
    fail "expected live /usage checks for gpro1 only: $(cat "$fdir/usage_calls.log")"
  fi
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro1 routed after live check above floor"
  pass "FQD-missing account is floor-checked from cache, else checked live before routing"
}

test_fqd_missing_account_ranks_after_known_quota() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_missing_rank "gpro1,gpro2")
  printf 'gpro1\n' > "$fdir/state/last-active"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 40, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD ranking test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "expected FQD-known gpro2 ahead of FQD-missing sticky gpro1: $(cat "$fdir/agy_calls.log")"
  [ ! -s "$fdir/usage_calls.log" ] || fail "FQD-known account must be picked without a live check"
  pass "FQD-missing account ranks after accounts with known FQD quota"
}

test_quota_source_fqd_mode_is_not_special() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_mode_removed "gpro1")
  FQD_ERR=$(TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
    AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=fqd FM_AGY_FQD_URL=off FM_AGY_FQD_CONF=/nonexistent \
    FM_TEST_USAGE_LOG="$fdir/usage_calls.log" FM_TEST_AGY_LOG="$fdir/agy_calls.log" \
    FM_TEST_FUTURE_WEEKLY="$FUTURE_WEEKLY" FM_TEST_FUTURE_5H="$FUTURE_5H" \
    bash "$POOL" --model gemini-4-hydrogen-high -p hello 2>&1 >/dev/null </dev/null) || fail "pool run failed: $FQD_ERR"
  ! printf '%s\n' "$FQD_ERR" | grep -q "FQD unavailable" || fail "FQD_URL=off is a deliberate opt-out and must not print the unavailable notice: $FQD_ERR"
  grep -q '"quota_end"' "$fdir/usage.jsonl" || fail "usage log must still record quota_end with direct appends"
  pass "FM_AGY_QUOTA_SOURCE has only auto and live modes; FQD_URL=off opts out quietly"
}

test_fqd_fallback_marker_printed_before_select_lock_wait() {
  local fdir holder pool_pid i seen=0
  command -v script >/dev/null 2>&1 || { pass "SKIP: script(1) unavailable for pty marker test"; return 0; }
  fdir=$(make_fqd_pool_fixture fqd_marker_lock "gpro1")
  cat > "$fdir/run.sh" <<EOF
#!/usr/bin/env bash
export TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH"
export POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf"
export AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl"
export FM_AGY_QUOTA_SOURCE=auto FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162"
export FM_AGY_FQD_CONF=/nonexistent FM_AGY_FQD_CACERT=/nonexistent FM_TEST_CURL_FAIL=1
export FM_TEST_FUTURE_WEEKLY="$FUTURE_WEEKLY" FM_TEST_FUTURE_5H="$FUTURE_5H"
exec bash "$POOL" --model gemini-4-hydrogen-high -p hello
EOF
  chmod +x "$fdir/run.sh"
  : > "$fdir/state/select.lock"
  flock -x "$fdir/state/select.lock" sleep 4 &
  holder=$!
  sleep 0.3
  script -qefc "$fdir/run.sh" "$fdir/pane.txt" </dev/null >/dev/null 2>&1 &
  pool_pid=$!
  for i in $(seq 1 25); do
    if grep -qF "Waiting for account selection (FQD fallback, paced live quota checks)" "$fdir/pane.txt" 2>/dev/null; then
      seen=1
      break
    fi
    sleep 0.1
  done
  kill -0 "$holder" 2>/dev/null || fail "select.lock holder ended before the marker check; test is not observing the lock wait"
  wait "$holder" 2>/dev/null || true
  wait "$pool_pid" 2>/dev/null || true
  [ "$seen" -eq 1 ] || fail "fallback marker must appear while waiting on select.lock: $(cat "$fdir/pane.txt" 2>/dev/null)"
  pass "FQD fallback marker is printed before blocking on select.lock"
}

test_fqd_present_without_group_reading_is_not_routed_unchecked() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_no_group_window "gpro1,gpro2")
  printf 'gpro1\n' > "$fdir/state/last-active"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "3p_weekly", "remainingPct": 90, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}, {"id": "gemini_weekly", "remainingPct": null, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 40, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "FQD no-group-window test failed ($FQD_RC): $FQD_ERR"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "account with no Gemini reading must not be routed unchecked ahead of FQD-known gpro2: $(cat "$fdir/agy_calls.log")"
  [ ! -s "$fdir/usage_calls.log" ] || fail "FQD-known gpro2 must be picked without live /usage calls"
  pass "FQD-listed account without a usable reading for the group is treated as missing"
}

test_fqd_missing_without_cache_uses_whole_selection_live_fallback() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_missing_nocache "gpro1,gpro2")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 3, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "whole-selection live fallback must route gpro1 ($FQD_RC): $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -q "Notice: FQD unavailable; falling back to paced live /usage checks." || fail "missing-without-cache account must trigger the whole-selection live fallback: $FQD_ERR"
  grep -qx gpro1 "$fdir/usage_calls.log" || fail "expected a live /usage check for gpro1 in the fallback: $(cat "$fdir/usage_calls.log" 2>/dev/null)"
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro1 routed after live fallback: $(cat "$fdir/agy_calls.log" 2>/dev/null)"
  ! grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "gpro2 at 3% must not be routed"
  pass "FQD-missing account without cache is not eligible; empty FQD selection falls back to live for the whole selection"
}

write_neon_reserved_fqd() {  # <path>: gpro2 Neon-reserved at 80%, gpro1 absent
  cat > "$1" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 80, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-neon-high"}, {"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
}

test_fqd_unknown_non_reserved_account_keeps_neon_reservation() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_neon_resv_ok "gpro1,gpro2")
  write_neon_reserved_fqd "$fdir/fqd.json"
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "Hydrogen run with unknown gpro1 failed ($FQD_RC): $FQD_ERR"
  printf '%s\n' "$FQD_ERR" | grep -q "Notice: FQD unavailable; falling back to paced live /usage checks." || fail "unknown non-reserved account must trigger the live fallback before using a Neon-reserved account: $FQD_ERR"
  grep -qx gpro1 "$fdir/usage_calls.log" || fail "expected live /usage check for gpro1: $(cat "$fdir/usage_calls.log" 2>/dev/null)"
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "expected Hydrogen routed to non-reserved gpro1: $(cat "$fdir/agy_calls.log" 2>/dev/null)"
  ! grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "Neon-reserved gpro2 must not take Hydrogen work while gpro1 can serve it"

  fdir=$(make_fqd_pool_fixture fqd_neon_resv_last "gpro1,gpro2")
  write_neon_reserved_fqd "$fdir/fqd.json"
  FM_TEST_USAGE_PCT_gpro1=10 run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "Hydrogen run with gpro1 below floor failed ($FQD_RC): $FQD_ERR"
  grep -qx gpro1 "$fdir/usage_calls.log" || fail "expected live /usage check for gpro1: $(cat "$fdir/usage_calls.log" 2>/dev/null)"
  ! grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "gpro1 at 10% must not be routed below the 15% floor"
  grep -q '^gpro2[[:space:]]' "$fdir/agy_calls.log" || fail "Neon-reserved gpro2 must be used as last resort: $(cat "$fdir/agy_calls.log" 2>/dev/null)"
  pass "unknown non-reserved account triggers live fallback before Neon-reserved spill; Neon is last resort"
}

test_select_lock_waiter_prints_marker_with_fqd_reachable() {
  local fdir holder pool_pid i seen=0 prc=0
  command -v script >/dev/null 2>&1 || { pass "SKIP: script(1) unavailable for pty marker test"; return 0; }
  fdir=$(make_fqd_pool_fixture fqd_lock_waiter "gpro1")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 80, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  cat > "$fdir/run.sh" <<EOF
#!/usr/bin/env bash
export TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH"
export POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf"
export AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl"
export FM_AGY_QUOTA_SOURCE=auto FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162"
export FM_AGY_FQD_CONF=/nonexistent FM_AGY_FQD_CACERT=/nonexistent FM_TEST_FQD_JSON="$fdir/fqd.json"
export FM_AGY_LOCK_MARKER_WAIT=1 FM_TEST_AGY_LOG="$fdir/agy_calls.log"
export FM_TEST_FUTURE_WEEKLY="$FUTURE_WEEKLY" FM_TEST_FUTURE_5H="$FUTURE_5H"
exec bash "$POOL" --model gemini-4-hydrogen-high -p hello
EOF
  chmod +x "$fdir/run.sh"
  : > "$fdir/state/select.lock"
  flock -x "$fdir/state/select.lock" sleep 5 &
  holder=$!
  sleep 0.3
  script -qefc "$fdir/run.sh" "$fdir/pane.txt" </dev/null >/dev/null 2>&1 &
  pool_pid=$!
  for i in $(seq 1 40); do
    if grep -qF "Waiting for account selection (FQD fallback, paced live quota checks)" "$fdir/pane.txt" 2>/dev/null; then
      seen=1
      break
    fi
    sleep 0.1
  done
  kill -0 "$holder" 2>/dev/null || fail "select.lock holder ended before the marker check; test is not observing the lock wait"
  [ ! -s "$fdir/agy_calls.log" ] || fail "pool must not run while select.lock is held"
  wait "$holder" 2>/dev/null || true
  wait "$pool_pid" || prc=$?
  [ "$seen" -eq 1 ] || fail "waiting marker must appear while select.lock is held with FQD reachable: $(cat "$fdir/pane.txt" 2>/dev/null)"
  [ "$prc" -eq 0 ] || fail "selection must complete cleanly after select.lock is released (rc=$prc): $(cat "$fdir/pane.txt" 2>/dev/null)"
  grep -q '^gpro1[[:space:]]' "$fdir/agy_calls.log" || fail "expected gpro1 routed after select.lock release"
  pass "select.lock waiter prints the waiting marker even when FQD is reachable"
}

test_fqd_concurrent_launches() {
  local fdir rc1=0 rc2=0
  fdir=$(make_fqd_pool_fixture fqd_concurrent "gpro1,gpro2")
  mkdir -p "$fdir/pids"
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 75, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]},
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro2", "status": "ok", "operational": true, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 10, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  (
    TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
      POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
      AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" \
      FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
      FM_AGY_QUOTA_SOURCE=auto FM_AGY_AGENTS_PER_ACCOUNT=1 \
      FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162" \
      FM_AGY_FQD_CONF="/nonexistent" FM_AGY_FQD_CACERT="/nonexistent" \
      FM_TEST_FQD_JSON="$fdir/fqd.json" FM_TEST_PID_DIR="$fdir/pids" FM_TEST_HOLD_SEC=2 \
      FM_TEST_AGY_LOG="$fdir/agy_calls.log" \
      bash "$POOL" --model gemini-4-hydrogen-high -p hello >/dev/null 2>&1
  ) &
  local p1=$!
  sleep 0.4
  (
    TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
      POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
      AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" \
      FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
      FM_AGY_QUOTA_SOURCE=auto FM_AGY_AGENTS_PER_ACCOUNT=1 \
      FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162" \
      FM_AGY_FQD_CONF="/nonexistent" FM_AGY_FQD_CACERT="/nonexistent" \
      FM_TEST_FQD_JSON="$fdir/fqd.json" FM_TEST_PID_DIR="$fdir/pids" FM_TEST_HOLD_SEC=2 \
      FM_TEST_AGY_LOG="$fdir/agy_calls.log" \
      bash "$POOL" --model gemini-4-hydrogen-high -p hello >/dev/null 2>&1
  ) &
  local p2=$!
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  if ! { (( rc1 == 0 && rc2 == 75 )) || (( rc2 == 0 && rc1 == 75 )); }; then
    fail "expected one 0 and one 75 for concurrent FQD launches, got rc1=$rc1 rc2=$rc2"
  fi
  pass "concurrent FQD launches serialize via select.lock hand-off without overfilling"
}

test_shared_state_dir_resolver_consistent_and_operator_only_mode() {
  local fdir sys_dir legacy_dir out rc f entry
  fdir="$TMP_ROOT/shared_state_resolver"
  sys_dir="$fdir/var-lib-agy-pool"
  legacy_dir="$fdir/legacy-tmp"
  mkdir -p "$sys_dir" "$legacy_dir" "$fdir/bin"
  printf 'gpro1\n' > "$fdir/pool.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fdir/bin/agy"
  chmod +x "$fdir/bin/agy"
  local -a envs=(env -u FM_AGY_STATE_DIR FM_AGY_SYSTEM_STATE_DIR="$sys_dir" FM_AGY_LEGACY_STATE_DIR="$legacy_dir"
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" FM_AGY_USAGE_LOG="$fdir/usage.jsonl")

  printf '{"user":"gpro1","exhausted":true}\n' > "$legacy_dir/gpro1.state.json"
  printf '{"user":"gpro1","models":["gemini-3.8-flash-high"]}\n' > "$legacy_dir/gpro1.models.json"
  printf 'c1\tgpro1\n' > "$legacy_dir/conversations.tsv"
  printf 'gpro1\n' > "$legacy_dir/last-active"
  chmod 0666 "$legacy_dir/gpro1.state.json" "$legacy_dir/last-active"

  # The pool entry point resolves the system dir and migrates legacy /tmp state into it with 0644
  rc=0; out=$("${envs[@]}" bash "$POOL" --status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "pool --status failed ($rc): $out"
  for f in gpro1.state.json gpro1.models.json conversations.tsv last-active; do
    [ -f "$sys_dir/$f" ] || fail "expected migrated file $sys_dir/$f"
    [ "$(stat -c %a "$sys_dir/$f")" = "644" ] || fail "expected 644 on $sys_dir/$f, got $(stat -c %a "$sys_dir/$f")"
  done

  # The migration is one-time: a reset is not undone by the next invocation
  rc=0; out=$("${envs[@]}" bash "$POOL" --reset gpro1 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "pool --reset failed ($rc): $out"
  "${envs[@]}" bash "$POOL" --status >/dev/null 2>&1
  [ ! -e "$sys_dir/gpro1.state.json" ] || fail "legacy state was re-migrated after --reset: $(cat "$sys_dir/gpro1.state.json")"

  # The setup entry point resolves the same system dir
  out=$("${envs[@]}" bash "$ROOT/bin/fm-agy-pool-setup.sh" check 2>&1)
  grep -qF "pool state readable: $sys_dir" <<<"$out" || fail "setup check did not use $sys_dir: $out"

  # Every entry point fails closed (never falls back to /tmp) when the system dir is unwritable
  chmod 0555 "$sys_dir"
  for entry in "$POOL --status" "$ROOT/bin/fm-agy-pool-setup.sh check" "$ROOT/bin/fm-deliver.sh --help"; do
    rc=0
    # shellcheck disable=SC2086
    out=$("${envs[@]}" bash $entry 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$entry must fail closed on an unwritable system state dir"
    grep -qF "Pool state directory '$sys_dir' exists but is not writable" <<<"$out" || fail "$entry: expected fail-closed error naming $sys_dir: $out"
    grep -q "fm-agy-pool-provision.sh" <<<"$out" || fail "$entry: expected setup hint on unwritable state dir: $out"
  done
  chmod 0755 "$sys_dir"
  out=$("${envs[@]}" bash "$ROOT/bin/fm-deliver.sh" --help 2>&1)
  grep -q '^Usage: ' <<<"$out" || fail "fm-deliver must start against a writable system state dir: $out"
  ! grep -q 'Pool state directory' <<<"$out" || fail "fm-deliver refused a writable system state dir: $out"

  # Pool writes state/models files with 0644 (never 0666)
  local fx
  fx=$(make_fqd_pool_fixture state_perm "gpro1")
  rm -rf "$fx/state"
  mkdir -p "$fx/state"
  cat > "$fx/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  run_fqd_pool "$fx" "$fx/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 0 ] || fail "pool run failed ($FQD_RC): $FQD_ERR"
  [ "$(stat -c %a "$fx/state/gpro1.state.json")" = "644" ] || fail "state.json must be 0644, got $(stat -c %a "$fx/state/gpro1.state.json")"
  [ "$(stat -c %a "$fx/state/gpro1.models.json")" = "644" ] || fail "models.json must be 0644, got $(stat -c %a "$fx/state/gpro1.models.json")"
  pass "shared state-dir resolver is consistent, fails closed when unwritable, migrates legacy state, and writes 0644"
}

test_fqd_max_age_treats_unknown_age_as_missing_and_holds_floor() {
  local fdir max_age
  for max_age in 300 0; do
    fdir=$(make_fqd_pool_fixture "fqd_unknown_age_$max_age" "gpro1,gpro2")
    cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"windows":[{"id":"gemini_weekly","remainingPct":90,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]},
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro2","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":"unknown","fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":90,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}
  ]
}
EOF
    FM_TEST_USAGE_PCT_gpro1=10 FM_TEST_USAGE_PCT_gpro2=10 \
      FM_AGY_FQD_MAX_AGE=$max_age run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
    if [ "$max_age" -gt 0 ]; then
      [ "$FQD_RC" -eq 75 ] || fail "FQD readings of unknown age must count as missing under a max age (exit 75), got $FQD_RC: $FQD_ERR"
      [ ! -s "$fdir/agy_calls.log" ] || fail "no agy call should run when unknown-age FQD readings fall back to live <=15%"
    else
      [ "$FQD_RC" -eq 0 ] || fail "with max age off, the FQD reading routes as before, got $FQD_RC: $FQD_ERR"
    fi
  done
  pass "fm-agy-fqd-max-age treats FQD readings of unknown age as missing so the 15% floor holds"
}

test_noninteractive_prompt_without_input_format_does_not_block_on_open_stdin() {
  local fdir rc=0 writer
  fdir=$(make_fqd_pool_fixture open_stdin "gpro1")
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  mkfifo "$fdir/stdin.fifo"
  sleep 30 > "$fdir/stdin.fifo" &
  writer=$!
  (cd "$fdir" && TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
    AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" \
    FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=auto \
    FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fdir/fqd.json" FM_TEST_AGY_LOG="$fdir/agy_calls.log" \
    timeout 15 bash "$POOL" --model gemini-4-hydrogen-high -p hello <"$fdir/stdin.fifo" >"$fdir/out.log" 2>&1) || rc=$?
  kill "$writer" 2>/dev/null || true
  [ "$rc" -ne 124 ] || fail "a -p call without --input-format blocked on an open stdin: $(cat "$fdir/out.log")"
  [ -s "$fdir/agy_calls.log" ] || fail "agy did not start for a -p call with an open stdin (rc=$rc)"
  pass "a non-interactive -p call without --input-format does not buffer or block on an open stdin"
}

test_usage_log_readers_tolerate_truncated_jsonl_line() {
  local fdir out rc=0
  fdir=$(make_fqd_pool_fixture torn_usage "gpro1,gpro2")
  cat > "$fdir/usage.jsonl" <<'EOF'
{"ts":"2026-12-17T01:00:00+00:00","provider":"google-ai-pro-direct","user":"gpro1","model":"gemini-4-hydrogen-high","task":"t1","event":"usage_check","group":"Gemini Models","gemini_min_pct":75,"reset":"2026-12-20T00:00:00Z","decision":"start"}
{"ts":"2026-12-17T01:02:03+00:00","user":"gpro1"
{"ts":"2026-12-17T02:00:00+00:00","provider":"google-ai-pro-direct","user":"gpro2","model":"gemini-4-hydrogen-high","task":"t2","event":"quota_end","group":"Gemini Models","gemini_min_pct":62,"reset":"2026-12-20T00:00:00Z"}
EOF
  out=$(TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    bash "$POOL" --status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "--status must tolerate truncated JSONL line, got $rc: $out"
  grep -E 'gpro1[[:space:]].*75%' <<<"$out" || fail "expected gpro1 75% despite torn line: $out"
  grep -E 'gpro2[[:space:]].*62%' <<<"$out" || fail "expected gpro2 62% after torn line: $out"
  pass "usage log readers tolerate truncated JSONL lines without aborting"
}

test_catalog_drift_rotates_noninteractive_call_and_filters_fqd_and_live_catalogs() {
  local fdir rc=0 out status_out
  fdir=$(make_fqd_pool_fixture drift_test "gpro1,gpro2")
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
user=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) user="$2"; shift 2 ;;
    -n|-H) shift ;;
    --) shift; break ;;
    *) break ;;
  esac
done
if [[ "${1:-}" == "test" ]]; then
  exit 0
fi
if [[ "${1:-}" == "/usr/bin/env" ]]; then
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -u) shift 2 ;;
      *=*) shift ;;
      *) break ;;
    esac
  done
fi
case "${1:-}" in
  *agy) shift ;;
  *) exit 0 ;;
esac
if [[ "${1:-}" == "models" ]]; then
  printf 'gemini-4-neon-medium\ngemini-3.8-flash-high\n'
  exit 0
fi
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  printf 'Gemini Models\tWeekly\t80%%\t2099-01-01T00:00:00Z\n'
  exit 0
fi
stdin_data=$(timeout 2 cat 2>/dev/null || true)
printf '%s\t%s\n' "$user" "$stdin_data" >> "$FM_TEST_DRIFT_LOG"
if [[ "$user" == "gpro1" && "${FM_TEST_DRIFT_FAIL_GPRO1:-1}" == "1" ]]; then
  echo 'invalid model selection (--model "gemini-4-neon-medium" --effort ""): model "gemini-4-neon-medium" not recognized' >&2
  exit 1
fi
exit 0
EOF
  chmod +x "$fdir/bin/sudo"

  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":90,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-neon-medium"}]},
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro2","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-neon-medium"}]}
  ]
}
EOF

  # 1. Non-interactive unpinned call rotates once from gpro1 to gpro2 with stdin preserved
  out=$(printf 'review prompt payload\n' | TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=auto FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fdir/fqd.json" FM_TEST_DRIFT_LOG="$fdir/drift_calls.log" \
    FM_AGY_DRIFT_COOLDOWN_SEC=7200 \
    bash "$POOL" --model gemini-4-neon-medium --input-format stream-json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "drift rotation must succeed on gpro2, got $rc: $out"
  grep -q '^gpro1[[:space:]]review prompt payload' "$fdir/drift_calls.log" || fail "gpro1 call missing stdin"
  grep -q '^gpro2[[:space:]]review prompt payload' "$fdir/drift_calls.log" || fail "gpro2 rotated call missing stdin"
  [ -f "$fdir/state/gpro1.drift.json" ] || fail "expected gpro1.drift.json"
  [ "$(stat -c %a "$fdir/state/gpro1.drift.json")" = "644" ] || fail "drift.json must be 0644"
  jq -e '(.models // []) | index("gemini-4-neon-medium") != null' "$fdir/state/gpro1.models.json" >/dev/null || fail "models.json must never be mutated"
  grep -q '"event":"catalog_drift"' "$fdir/usage.jsonl" || fail "expected catalog_drift event in usage.jsonl"

  # 2. --status displays active drift cooldown
  status_out=$(TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    bash "$POOL" --status 2>&1)
  grep -E 'gpro1[[:space:]].*gemini-4-neon-medium\(' <<<"$status_out" || fail "--status must show drift cooldown: $status_out"

  # 3. Drifted gpro1 is skipped on subsequent FQD AND live-catalog calls
  : > "$fdir/drift_calls.log"
  TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=live FM_AGY_PACING_SEC=0 \
    FM_TEST_DRIFT_LOG="$fdir/drift_calls.log" \
    timeout 15 bash "$POOL" --model gemini-4-neon-medium -p check </dev/null >/dev/null 2>&1 || fail "live catalog call must skip drifted gpro1 and pick gpro2"
  grep -q '^gpro1[[:space:]]' "$fdir/drift_calls.log" && fail "drifted gpro1 must be skipped under live catalog"
  grep -q '^gpro2[[:space:]]' "$fdir/drift_calls.log" || fail "gpro2 must be picked under live catalog"

  # 4. --user pinned call exits with original code and does not rotate
  rm -f "$fdir/state/gpro1.drift.json"
  : > "$fdir/drift_calls.log"
  rc=0
  TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" AGY_BIN="$fdir/bin/agy" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=auto FM_AGY_FQD_URL="https://fqd.test.invalid" FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fdir/fqd.json" FM_TEST_DRIFT_LOG="$fdir/drift_calls.log" \
    timeout 15 bash "$POOL" --user gpro1 --model gemini-4-neon-medium -p pinned </dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "pinned --user call must exit with original code 1, got $rc"
  [ "$(wc -l < "$fdir/drift_calls.log")" -eq 1 ] || fail "pinned --user call must not rotate (got $(wc -l < "$fdir/drift_calls.log") lines: $(cat "$fdir/drift_calls.log"))"
  [ -f "$fdir/state/gpro1.drift.json" ] || fail "pinned --user call must still record drift cooldown"
  pass "catalog drift rotates non-interactive calls, filters FQD and live catalogs, shows in --status, and never rotates pinned calls"
}

test_is_authenticated_uses_home_base_override() {
  local fdir rc=0
  fdir="$TMP_ROOT/home_base_auth"
  mkdir -p "$fdir/home/gpro1/.gemini/antigravity-cli" "$fdir/bin" "$fdir/state"
  printf 'gpro1\n' > "$fdir/pool.conf"
  printf 'tok\n' > "$fdir/home/gpro1/.gemini/antigravity-cli/antigravity-oauth-token"
  cat > "$fdir/bin/id" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) shift 2 ;;
    *) break ;;
  esac
done
"$@"
EOF
  chmod +x "$fdir/bin/id" "$fdir/bin/sudo"
  PATH="$fdir/bin:$PATH" POOL_CONF="$fdir/pool.conf" FM_AGY_HOME_BASE="$fdir/home" FM_AGY_STATE_DIR="$fdir/state" \
    bash "$POOL" --check-account gpro1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "is_authenticated must honor FM_AGY_HOME_BASE (got rc=$rc)"
  pass "is_authenticated uses pool_user_home with FM_AGY_HOME_BASE override"
}

test_fqd_max_age_treats_stale_reading_as_missing_and_holds_floor() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_max_age "gpro1,gpro2")
  # gpro1 has stale ageSeconds=400 (>300) at 90%; gpro2 has fresh ageSeconds=10 at 10% (<=15% floor).
  # Live fallback for gpro1 reports 10% (<=15% floor), so neither should be routed!
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":400,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":90,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]},
    {"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro2","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":10,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}
  ]
}
EOF
  FM_TEST_USAGE_PCT_gpro1=10 FM_TEST_USAGE_PCT_gpro2=10 \
    FM_AGY_FQD_MAX_AGE=300 run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  [ "$FQD_RC" -eq 75 ] || fail "stale FQD reading (>max_age) must fall back to live and respect 15% floor (exit 75), got $FQD_RC: $FQD_ERR"
  [ ! -s "$fdir/agy_calls.log" ] || fail "no agy call should run when stale FQD falls back to live <=15%"
  pass "fm-agy-fqd-max-age treats stale FQD readings as missing so the 15% floor holds"
}

test_fqd_lock_conf_uses_fqd_lock_without_changing_mode() {
  local fx="$TMP_ROOT/fqd_lock_conf"
  make_discovery_fixture "$fx" --clock 1000 gpro1
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t80%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.default"

  mkdir -p "$fx/fqd-lock-dir"
  : > "$fx/fqd-lock-dir/live-query.lock"
  : > "$fx/fqd-lock-dir/last-live-query"
  chmod 0660 "$fx/fqd-lock-dir/live-query.lock" "$fx/fqd-lock-dir/last-live-query"
  printf 'FQD_AGY_STATE_DIR=%s\n' "$fx/fqd-lock-dir" > "$fx/agy-lock.conf"

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_PACING_SEC=0 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi
  [ "$RC" -eq 0 ] || fail "live query with FQD lock config must succeed, got $RC: $OUT"
  [ "$(stat -c %a "$fx/fqd-lock-dir/live-query.lock")" = "660" ] || fail "FQD live-query.lock mode must stay 0660, got $(stat -c %a "$fx/fqd-lock-dir/live-query.lock")"
  [ "$(stat -c %a "$fx/fqd-lock-dir/last-live-query")" = "660" ] || fail "FQD last-live-query mode must stay 0660, got $(stat -c %a "$fx/fqd-lock-dir/last-live-query")"
  assert_contains "$(cat "$fx/fqd-lock-dir/last-live-query")" "gpro1" "FQD last-live-query updated"
  [ ! -e "$fx/state/live-query.lock" ] || fail "pool live-query.lock must not be created when FQD lock config is active"
  [ ! -e "$fx/state/last-live-query" ] || fail "pool last-live-query must not be created when FQD lock config is active"

  pass "uses FQD lock when agy-lock.conf exists without changing its mode"
}

test_fqd_lock_conf_absent_and_malformed_fallback() {
  local fx="$TMP_ROOT/fqd_lock_fallback"
  make_discovery_fixture "$fx" --clock 1000 gpro1
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t80%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.default"

  # 1. Absent config falls back to pool's own lock with 0644
  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/nonexistent.conf" FM_AGY_PACING_SEC=0 FM_AGY_LIVE_TIMEOUT=0 -- --usage gpro1
  [ "$RC" -eq 0 ] || fail "absent FQD lock config must succeed, got $RC: $OUT"
  [ "$(stat -c %a "$fx/state/live-query.lock")" = "644" ] || fail "pool live-query.lock must be 0644 on fallback, got $(stat -c %a "$fx/state/live-query.lock")"
  [ "$(stat -c %a "$fx/state/last-live-query")" = "644" ] || fail "pool last-live-query must be 0644 on fallback, got $(stat -c %a "$fx/state/last-live-query")"

  # 2. Malformed config is reported, never sourced, and falls back safely
  rm -f "$fx/state/live-query.lock" "$fx/state/last-live-query"
  printf '%s(touch "%s/pwned")\nOTHER_KEY=/tmp\n' '$' "$fx" > "$fx/malformed.conf"
  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/malformed.conf" FM_AGY_PACING_SEC=0 FM_AGY_LIVE_TIMEOUT=0 -- --usage gpro1
  [ "$RC" -eq 0 ] || fail "malformed FQD lock config must fall back safely, got $RC: $OUT"
  [ ! -e "$fx/pwned" ] || fail "FQD lock config must never be sourced"
  assert_contains "$OUT" "malformed" "malformed FQD lock config notice"
  [ -e "$fx/state/live-query.lock" ] || fail "malformed config must fall back to pool live-query.lock"

  pass "absent and malformed agy-lock.conf fall back safely without sourcing"
}

test_fqd_lock_dir_missing_last_file_falls_back_to_pool_lock() {
  local fx="$TMP_ROOT/fqd_lock_no_last"
  make_discovery_fixture "$fx" --clock 1000 gpro1
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t80%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.default"

  mkdir -p "$fx/fqd-lock-dir"
  : > "$fx/fqd-lock-dir/live-query.lock"
  chmod 0660 "$fx/fqd-lock-dir/live-query.lock"
  printf 'FQD_AGY_STATE_DIR=%s\n' "$fx/fqd-lock-dir" > "$fx/agy-lock.conf"

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_PACING_SEC=0 FM_AGY_LIVE_TIMEOUT=0 -- --usage gpro1
  [ "$RC" -eq 0 ] || fail "FQD dir without last-live-query must fall back and succeed, got $RC: $OUT"
  assert_contains "$OUT" "falling back" "fallback notice when FQD last-live-query is missing"
  assert_contains "$(cat "$fx/state/last-live-query" 2>/dev/null)" "gpro1" "pool last-live-query records the query on fallback"
  [ ! -e "$fx/fqd-lock-dir/last-live-query" ] || fail "pool must not create FQD last-live-query"

  pass "FQD lock dir without last-live-query falls back to the pool lock so pacing is kept"
}

test_live_lock_timeout_waits_once_per_selection() {
  local fx="$TMP_ROOT/live_lock_once"
  make_discovery_fixture "$fx" --clock 1000 gpro1 gpro2
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"

  mkdir -p "$fx/fqd-lock-dir"
  : > "$fx/fqd-lock-dir/live-query.lock"
  : > "$fx/fqd-lock-dir/last-live-query"
  printf 'FQD_AGY_STATE_DIR=%s\n' "$fx/fqd-lock-dir" > "$fx/agy-lock.conf"

  ( exec 9>"$fx/fqd-lock-dir/live-query.lock"; flock -x 9; exec sleep 60 ) &
  local holder=$!
  sleep 0.2

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=1 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi
  local sel_out="$OUT"

  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$(grep -c 'timed out after' <<<"$sel_out")" -eq 1 ] || fail "selection must wait on a stuck live-query.lock only once: $sel_out"
  assert_contains "$sel_out" "already timed out" "later live queries skip without waiting again"
  [ ! -s "$fx/live.log" ] || fail "agy must not be queried while live-query.lock is stuck: $(cat "$fx/live.log")"
  [ -z "$(ls "$fx"/state/live-lock-timeout.* 2>/dev/null)" ] || fail "live-lock timeout marker must be removed when the run ends"

  pass "a stuck live-query.lock costs one bounded wait per selection, not one per account"
}

test_usage_nonzero_exit_still_parses_printed_quota() {
  local fx="$TMP_ROOT/usage_nonzero_rc"
  make_discovery_fixture "$fx" --clock 1000 gpro1
  printf "Gemini Models\tWeekly Limit Remaining\t42%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t37%%\t$FUTURE_5H\n" > "$fx/usage.default"
  echo 124 > "$fx/usage_rc"

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/nonexistent.conf" FM_AGY_PACING_SEC=0 FM_AGY_LIVE_TIMEOUT=0 -- --usage gpro1
  [ "$RC" -eq 0 ] || fail "--usage must parse quota agy printed before a non-zero exit, got $RC: $OUT"
  assert_contains "$OUT" "37" "five-hour quota printed before the non-zero exit is reported"

  pass "--usage keeps quota output when agy exits non-zero after printing it"
}

test_live_query_lock_timeout_returns_error() {
  local fx="$TMP_ROOT/live_lock_timeout"
  make_discovery_fixture "$fx" --clock 1000 gpro1
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n' > "$fx/models.default"
  printf "Gemini Models\tWeekly Limit Remaining\t80%%\t$FUTURE_WEEKLY\nGemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n" > "$fx/usage.default"

  mkdir -p "$fx/fqd-lock-dir"
  : > "$fx/fqd-lock-dir/live-query.lock"
  : > "$fx/fqd-lock-dir/last-live-query"
  chmod 0660 "$fx/fqd-lock-dir/live-query.lock" "$fx/fqd-lock-dir/last-live-query"
  printf 'FQD_AGY_STATE_DIR=%s\n' "$fx/fqd-lock-dir" > "$fx/agy-lock.conf"

  ( exec 9>"$fx/fqd-lock-dir/live-query.lock"; flock -x 9; exec sleep 60 ) &
  local holder=$!
  sleep 0.2

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=1 FM_AGY_LIVE_TIMEOUT=0 -- --usage gpro1
  local usage_rc="$RC" usage_out="$OUT"

  discovery_run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=1 FM_AGY_LIVE_TIMEOUT=0 -- --model gemini-3.8-flash-high -p hi
  local sel_out="$OUT"

  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$usage_rc" -ne 0 ] || fail "lock timeout must return an error on --usage, got rc=0: $usage_out"
  assert_contains "$usage_out" "timed out" "lock timeout notice on --usage"
  assert_contains "$sel_out" "timed out" "lock timeout notice on selection"
  [ ! -s "$fx/live.log" ] || fail "agy must not be queried when live-query.lock times out: $(cat "$fx/live.log")"

  pass "lock timeout returns an error without querying agy"
}

make_stub_fqd_reporter() {  # <fdir>
  local fdir="$1"
  cat > "$fdir/reporter-stub.mjs" <<'EOF'
import fs from 'node:fs';
const logPath = process.env.FM_TEST_REPORTER_LOG;
const exitCode = Number(process.env.FM_TEST_REPORTER_EXIT || '0');
let stdin = '';
if (process.argv.includes('--message-stdin')) {
  stdin = fs.readFileSync(0, 'utf8');
}
fs.appendFileSync(logPath, JSON.stringify({ argv: process.argv.slice(2), stdin }) + '\n');
process.exit(exitCode);
EOF
}

test_start_failures_cool_an_account_down_and_rotate_off_it() {
  local fx="$TMP_ROOT/start_cooldown"
  make_named_account_fixture "$fx"
  named_account_run "$fx" --model gemini-3.8-flash-high -p hi
  assert_contains "$OUT" "Routing model 'gemini-3.8-flash-high' to 'gpro1'" "baseline routes to the first account"
  named_account_run "$fx" --record-start-failure gpro1
  [ "$(jq -r '.start_fail_count' "$fx/state/gpro1.state.json")" = 1 ] || fail "first failure is counted"
  [ "$(jq -r '.start_cooldown_until // 0' "$fx/state/gpro1.state.json")" = 0 ] || fail "one failure must not cool the account down"
  named_account_run "$fx" --record-start-failure gpro1
  local until_ts now
  until_ts=$(jq -r '.start_cooldown_until' "$fx/state/gpro1.state.json")
  now=$(date +%s)
  [ "$until_ts" -gt $(( now + 1800 )) ] && [ "$until_ts" -le $(( now + 3600 )) ] || fail "cooldown must be bounded to 30-60 minutes, got $(( until_ts - now ))s"
  named_account_run "$fx" --model gemini-3.8-flash-high -p hi
  assert_contains "$OUT" "Routing model 'gemini-3.8-flash-high' to 'gpro2'" "a cooled-down account is rotated off"
  # A task id resolves through its recorded pool account.
  printf 'gpro3\n' > "$fx/state/task-some-task.user"
  named_account_run "$fx" --record-start-failure some-task
  [ "$(jq -r '.start_fail_count' "$fx/state/gpro3.state.json")" = 1 ] || fail "task id must resolve to its recorded account"
  # Failures outside the window restart the count instead of accumulating.
  jq '.start_fail_first = 1' "$fx/state/gpro3.state.json" > "$fx/s.json" && mv "$fx/s.json" "$fx/state/gpro3.state.json"
  named_account_run "$fx" --record-start-failure gpro3
  [ "$(jq -r '.start_fail_count' "$fx/state/gpro3.state.json")" = 1 ] || fail "stale failures must not count toward the cooldown"
  named_account_run "$fx" --clear-exhausted gpro1
  [ "$(jq -r '.start_cooldown_until // 0' "$fx/state/gpro1.state.json")" = 0 ] || fail "explicit clear removes the cooldown"
  pass "repeated start failures cool an account down for a bounded time and rotate the pool off it"
}

make_quota_stop_fixture() {  # <fx>: gpro1's prompt run behaves per FM_TEST_AGY_MODE
  local fx=$1
  make_named_account_fixture "$fx"
  make_stub_fqd_reporter "$fx"
  cat > "$fx/bin/agy" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-3.8-flash-high\\tGemini 3.8 Flash (High)\\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\\tWeekly Limit Remaining\\t90%%\\t$FUTURE_WEEKLY\\n"
  printf "Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t$FUTURE_5H\\n"
  exit 0
fi
[[ "\${SUDO_TARGET_USER:-}" == gpro1 ]] || { echo "success on \${SUDO_TARGET_USER:-}"; exit 0; }
if [[ "\${FM_TEST_AGY_MODE:-}" == tool429 ]]; then
  printf '%s\n' "curl -i https://api.example.test" "429 Too Many Requests" "rate limit exceeded, retrying" "error: RESOURCE_EXHAUSTED from upstream test server"
  exit 0
fi
echo "secret-plan-line from the worker conversation"
printf '\033[?25l\033[?2004hantigravity reported error: Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 2h30m0s.\033[?25h\n'
case "\${FM_TEST_AGY_MODE:-}" in
  fail) exit 1 ;;
  stop) touch "$fx/ready"; sleep 10; exit 0 ;;
  *) exit 0 ;;
esac
EOF2
  chmod +x "$fx/bin/agy"
}

quota_stop_env() {  # <fx> <mode> <cmd>...
  local fx=$1 mode=$2; shift 2
  env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_TEST_AGY_MODE="$mode" \
    FM_AGY_FQD_REPORTER="$fx/reporter-stub.mjs" FM_TEST_REPORTER_LOG="$fx/reporter.log" "$@"
}

assert_quota_stop_recorded() {  # <fx> <before_ts> <label>
  local fx=$1 before=$2 label=$3 after
  [ "$(jq -r '.exhausted' "$fx/state/gpro1.state.json")" = true ] || fail "$label must mark gpro1 exhausted: $(cat "$fx/state/gpro1.state.json")"
  after=$(jq -r '.reset_at' "$fx/state/gpro1.state.json")
  [ "$after" -ge $(( before + 9000 - 5 )) ] && [ "$after" -le $(( before + 9000 + 60 )) ] || fail "$label: reset must be the parsed 2h30m, got $(( after - before ))s"
  jq -se 'map(select((.argv | index("--report-error") != null) and (.argv | index("gpro1") != null) and (.stdin | contains("Individual quota reached")))) | length >= 1' "$fx/reporter.log" >/dev/null \
    || fail "$label must report the quota line to FQD: $(cat "$fx/reporter.log" 2>/dev/null)"
  if jq -se 'map(.stdin) | join("") | contains("secret-plan-line")' "$fx/reporter.log" | grep -qx true; then
    fail "$label must send only the quota lines to FQD: $(cat "$fx/reporter.log")"
  fi
}

test_quota_exit_marks_exhaustion_with_reset_and_reports_to_fqd() {
  local fx="$TMP_ROOT/quota_exit" before out rc=0
  make_quota_stop_fixture "$fx"
  before=$(date +%s)
  out=$(quota_stop_env "$fx" fail "$POOL" --model gemini-3.8-flash-high -p hi 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "the pool must rotate off the quota-hit account: rc=$rc $out"
  assert_contains "$out" "success on gpro2" "the next account serves the task"
  assert_quota_stop_recorded "$fx" "$before" "a failed run with a quota message"
  pass "a run that fails on agy's quota message records the parsed reset and reports only the quota line to FQD"
}

test_quota_signal_stop_marks_exhaustion_with_reset_and_reports_to_fqd() {
  local fx="$TMP_ROOT/quota_signal" before pool_pid wait_i=0 term_rc=0
  make_quota_stop_fixture "$fx"
  before=$(date +%s)
  ( exec env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_PACING_SEC=0 FM_TEST_AGY_MODE=stop \
    FM_AGY_FQD_REPORTER="$fx/reporter-stub.mjs" FM_TEST_REPORTER_LOG="$fx/reporter.log" \
    bash "$POOL" --model gemini-3.8-flash-high -p hi >"$fx/pool.out" 2>"$fx/pool.err" </dev/null ) &
  pool_pid=$!
  while [[ ! -e "$fx/ready" ]] && (( wait_i < 200 )); do sleep 0.1; wait_i=$(( wait_i + 1 )); done
  [ -e "$fx/ready" ] || { kill -TERM "$pool_pid" 2>/dev/null; fail "the worker run did not start: $(cat "$fx/pool.err")"; }
  sleep 0.2
  kill -TERM "$pool_pid" 2>/dev/null || true
  pkill -TERM -P "$pool_pid" 2>/dev/null || true
  wait "$pool_pid" 2>/dev/null || term_rc=$?
  [ "$term_rc" -eq 143 ] || fail "expected exit 143 on SIGTERM, got $term_rc: $(cat "$fx/pool.err")"
  assert_quota_stop_recorded "$fx" "$before" "a stopped worker showing a quota message"
  pass "stopping a worker after agy's quota message records the parsed reset and reports it to FQD"
}

test_quota_text_on_a_clean_exit_changes_nothing() {
  local fx="$TMP_ROOT/quota_clean_exit" rc=0
  make_quota_stop_fixture "$fx"
  quota_stop_env "$fx" clean "$POOL" --model gemini-3.8-flash-high -p hi >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "a clean run must succeed, got $rc"
  [ "$(jq -r '.exhausted // false' "$fx/state/gpro1.state.json")" = false ] || fail "a clean exit must not mark exhaustion"
  if [ -e "$fx/reporter.log" ] && grep -q 'Individual quota reached' "$fx/reporter.log"; then
    fail "a clean exit must not report quota to FQD: $(cat "$fx/reporter.log")"
  fi
  pass "quota text in a run that exits cleanly does not mark the account or report to FQD"
}

test_interactive_quit_after_quota_marks_exhaustion_and_reports_to_fqd() {
  local fx="$TMP_ROOT/quota_interactive_quit" before rc=0
  make_quota_stop_fixture "$fx"
  before=$(date +%s)
  quota_stop_env "$fx" clean "$POOL" --model gemini-3.8-flash-high --prompt-interactive hi >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "a /quit stop of an interactive worker exits 0, got $rc"
  assert_quota_stop_recorded "$fx" "$before" "an interactive worker quit with exit 0 after agy's quota message"
  pass "an interactive worker quit with exit 0 after agy's escape-wrapped quota message records the parsed reset and reports it to FQD"
}

test_generic_429_tool_output_on_a_clean_exit_changes_nothing() {
  local fx="$TMP_ROOT/quota_tool429" rc=0
  make_quota_stop_fixture "$fx"
  quota_stop_env "$fx" tool429 "$POOL" --model gemini-3.8-flash-high -p hi >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "a clean run must succeed, got $rc"
  [ "$(jq -r '.exhausted // false' "$fx/state/gpro1.state.json")" = false ] || fail "generic 429/rate-limit tool output must not mark exhaustion"
  if [ -e "$fx/reporter.log" ] && grep -q '429' "$fx/reporter.log"; then
    fail "generic 429 tool output must not be reported to FQD: $(cat "$fx/reporter.log")"
  fi
  pass "generic 429/rate-limit/RESOURCE_EXHAUSTED tool output in a clean run does not mark the account or report to FQD"
}

test_verification_block_survives_the_rolling_window_until_cleared() {
  local fx="$TMP_ROOT/verification_block"
  make_named_account_fixture "$fx"
  named_account_run "$fx" --mark-exhausted gpro1 --verification
  [ "$RC" -eq 0 ] || fail "mark must succeed: $OUT"
  # Age the rolling window past its reset, as the 5-hour expiry did.
  jq '.reset_at = 1000 | .window_start = 500' "$fx/state/gpro1.state.json" > "$fx/s.json" && mv "$fx/s.json" "$fx/state/gpro1.state.json"
  named_account_run "$fx" --check-account gpro1
  [ "$RC" -eq 1 ] || fail "a verification block must outlive the window reset: $OUT"
  named_account_run "$fx" --model gemini-3.8-flash-high -p hi
  assert_not_contains "$OUT" "to 'gpro1'" "a verification-blocked account is not routed to"
  [ "$(jq -r '.exhausted' "$fx/state/gpro1.state.json")" = true ] || fail "block flag must persist through selection"
  named_account_run "$fx" --mark-exhausted gpro2
  [ "$RC" -eq 1 ] || fail "a mark without --verification must be refused: $OUT"
  named_account_run "$fx" --mark-exhausted gpro2 --verification --until 99999999999
  [ "$RC" -eq 1 ] || fail "--until is not accepted: $OUT"
  printf 'gpro3\n' > "$fx/state/task-some-task.user"
  named_account_run "$fx" --mark-exhausted some-task --verification
  [ "$RC" -eq 1 ] || fail "mark takes an account, not a task id: $OUT"
  # An ordinary quota mark still rolls off with its window.
  printf '{"user":"gpro2","window_start":500,"reset_at":1000,"used_sec":0,"budget_sec":5400,"exhausted":true}\n' > "$fx/state/gpro2.state.json"
  named_account_run "$fx" --check-account gpro2
  [ "$RC" -eq 0 ] || fail "an ordinary quota mark must still expire: $OUT"
  named_account_run "$fx" --clear-exhausted gpro1
  named_account_run "$fx" --check-account gpro1
  [ "$RC" -eq 0 ] || fail "an explicit clear must lift the block: $OUT"
  [ "$(jq -r '.verification_block // false' "$fx/state/gpro1.state.json")" = false ] || fail "clear removes the flag"
  pass "a verification-block mark survives the rolling window and lifts only on an explicit clear"
}

test_fqd_worker_exit_callout_and_fail_open() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_callout_basic "gpro1")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
echo 'Error: VALIDATION_REQUIRED https://accounts.google.com/v3/signin/continue?plt=tok123'
exit 1
EOF
  chmod +x "$fdir/bin/agy"

  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
  FM_TEST_REPORTER_EXIT=1 \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ "$FQD_RC" -eq 1 ] || fail "pool must preserve agy exit 1 even when reporter fails (got $FQD_RC)"
  [ -s "$fdir/reporter.log" ] || fail "reporter --report-error must be called on non-zero agy exit"
  jq -e '.argv | index("--report-error") != null and index("--interactive") == null and index("gpro1") != null' "$fdir/reporter.log" >/dev/null \
    || fail "unexpected reporter argv: $(cat "$fdir/reporter.log")"
  grep -q 'VALIDATION_REQUIRED' "$fdir/reporter.log" || fail "reporter stdin missing refusal: $(cat "$fdir/reporter.log")"
  [ ! -e "$fdir/state/live-query.lock" ] || fail "worker-exit callout must not touch live-query.lock"

  pass "worker-exit callout invokes --report-error fail-open without touching live-query.lock"
}

test_fqd_short_noninteractive_multiline_and_redaction() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_multiline_short "gpro1")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'Error: Eligibility check failed\n'
printf 'Alternatively, try signing in with another account.\n'
printf 'Please verify your account to continue.\n'
printf 'https://accounts.google.com/v3/signin/continue?plt=secret_tok_999&email=worker@example.com\n'
exit 1
EOF
  chmod +x "$fdir/bin/agy"

  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
  FM_AGY_SHORT_FAIL_SEC=15 \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ "$FQD_RC" -eq 1 ] || fail "expected exit 1, got $FQD_RC"
  [ -s "$fdir/reporter.log" ] || fail "expected reporter call on short multiline failure"
  jq -e '.stdin | contains("Eligibility check failed") and contains("Please verify your account to continue.") and (contains("\nError:") | not)' "$fdir/reporter.log" >/dev/null \
    || fail "expected unwrapped single-line refusal for short failure: $(cat "$fdir/reporter.log")"

  local sample
  sample=$(find "$fdir/agy-short-failures" -type f 2>/dev/null | head -n 1 || true)
  [ -n "$sample" ] || fail "expected redacted tail sample in $fdir/agy-short-failures"
  grep -q '<redacted-token>' "$sample" || fail "expected token redaction in sample: $(cat "$sample")"
  grep -q '<redacted-email>' "$sample" || fail "expected email redaction in sample: $(cat "$sample")"
  ! grep -q 'secret_tok_999' "$sample" || fail "raw token leaked into sample"
  ! grep -q 'worker@example.com' "$sample" || fail "raw email leaked into sample"
  local mode
  mode=$(stat -c '%a' "$sample")
  [ "$mode" = 640 ] || fail "expected short-failure sample mode 640, got $mode"

  local i
  for i in $(seq -w 1 25); do
    printf 'old\n' > "$fdir/agy-short-failures/20000101T0000${i}Z-old-$i.log"
  done
  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
  FM_AGY_SHORT_FAIL_SEC=15 \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  local kept
  kept=$(find "$fdir/agy-short-failures" -type f | wc -l)
  [ "$kept" -eq 20 ] || fail "expected short-failure samples pruned to newest 20, found $kept"
  [ -e "$sample" ] || fail "pruning removed a recent sample: $sample"
  [ ! -e "$fdir/agy-short-failures/20000101T000001Z-old-01.log" ] || fail "pruning kept the oldest sample"
  [ ! -e "$fdir/agy-short-failures/20000101T000007Z-old-07.log" ] || fail "pruning kept the 7th-oldest sample"
  [ -e "$fdir/agy-short-failures/20000101T000008Z-old-08.log" ] || fail "pruning removed a sample within the newest 20"

  # Long-run guard: FM_AGY_SHORT_FAIL_SEC=0 means DURATION >= 1 is not short -> no unwrap, no sample saved
  rm -rf "$fdir/agy-short-failures" "$fdir/reporter.log"
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'Here is the fixture:\nError: Eligibility check failed\nAlternatively, try signing in...\nPlease verify your account to continue.\nhttps://accounts.google.com/v3/signin/continue?plt=tok1\nDone.\n'
exit 1
EOF
  chmod +x "$fdir/bin/agy"

  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
  FM_AGY_SHORT_FAIL_SEC=0 \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ ! -d "$fdir/agy-short-failures" ] || fail "non-short failure must not save short-failure sample"
  jq -e '.stdin | contains("Done.")' "$fdir/reporter.log" >/dev/null \
    || fail "non-short failure must not unwrap prose tail: $(cat "$fdir/reporter.log")"

  pass "short non-interactive failure normalizes multiline refusal and saves redacted tail; long run preserves prose"
}

test_fqd_short_fail_window_excludes_prelaunch_wait() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_short_prelaunch "gpro1")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'Error: Eligibility check failed\n'
printf 'Alternatively, try signing in with another account.\n'
printf 'Please verify your account to continue.\n'
printf 'https://accounts.google.com/v3/signin/continue?plt=tok_wait\n'
exit 1
EOF
  chmod +x "$fdir/bin/agy"

  local lock="$fdir/state/cache-clean.gpro1.lock"
  : > "$lock"
  flock -x "$lock" sleep 4 &
  local holder=$!
  sleep 0.3

  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
  FM_AGY_SHORT_FAIL_SEC=2 \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello
  wait "$holder" 2>/dev/null || true

  [ "$FQD_RC" -eq 1 ] || fail "expected exit 1, got $FQD_RC"
  grep -q 'Waiting for cache cleanup' <<<"$FQD_ERR" || fail "expected pre-launch cache-lock wait: $FQD_ERR"
  [ -s "$fdir/reporter.log" ] || fail "expected reporter call after pre-launch wait"
  jq -e '.stdin | contains("Eligibility check failed") and contains("Please verify your account to continue.") and (contains("\nError:") | not)' "$fdir/reporter.log" >/dev/null \
    || fail "pre-launch wait must not disqualify a quick refusal from unwrap: $(cat "$fdir/reporter.log")"

  pass "short-failure window is measured from worker launch, not from routing start"
}

test_fqd_term_trap_after_quota_rotation_reports_refusal() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_term_after_quota "gpro1,gpro2")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[
{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":90,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]},
{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro2","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}
]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [[ ! -e "${FM_TEST_FIRST_DONE:?}" ]]; then
  touch "$FM_TEST_FIRST_DONE"
  printf 'RESOURCE_EXHAUSTED: Individual quota reached\n'
  exit 1
fi
printf 'Error: VALIDATION_REQUIRED https://accounts.google.com/v3/signin/continue?plt=tok_rot\n'
touch "${FM_TEST_READY_FILE:?}"
sleep 10
EOF
  chmod +x "$fdir/bin/agy"

  ( cd "$fdir" && exec env TMPDIR="$fdir/tmp" PATH="$fdir/bin:$PATH" \
    POOL_CONF="$fdir/pool.conf" MODELS_CONF="$fdir/models.conf" \
    AGY_BIN="$fdir/bin/agy" FM_AGY_STATE_DIR="$fdir/state" \
    FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=auto \
    FM_AGY_PACING_SEC=0 \
    FM_AGY_FQD_URL="https://fqd.test.invalid" \
    FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" \
    FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fdir/fqd.json" \
    FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
    FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
    FM_TEST_FIRST_DONE="$fdir/first-done" \
    FM_TEST_READY_FILE="$fdir/ready" \
    bash "$POOL" --model gemini-4-hydrogen-high -p hello >"$fdir/pool.out" 2>"$fdir/pool.err" </dev/null ) &
  local pool_pid=$!
  local wait_i=0
  while [[ ! -e "$fdir/ready" ]] && (( wait_i < 200 )); do
    sleep 0.1
    wait_i=$(( wait_i + 1 ))
  done
  [ -e "$fdir/ready" ] || { kill -TERM "$pool_pid" 2>/dev/null; fail "second attempt did not start: $(cat "$fdir/pool.err" 2>/dev/null || true)"; }
  sleep 0.2
  kill -TERM "$pool_pid" 2>/dev/null || true
  pkill -TERM -P "$pool_pid" 2>/dev/null || true
  local term_rc=0
  wait "$pool_pid" 2>/dev/null || term_rc=$?

  [ "$term_rc" -eq 143 ] || fail "expected exit 143 on SIGTERM, got $term_rc"
  grep -q 'VALIDATION_REQUIRED' "$fdir/reporter.log" 2>/dev/null \
    || fail "TERM during the attempt after a quota rotation must report the refusal: $(cat "$fdir/reporter.log" 2>/dev/null; cat "$fdir/pool.err")"

  pass "SIGTERM after a quota-exhaustion rotation still reports the new attempt's refusal"
}

test_fqd_interactive_exit0_and_term_trap_callout() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_inter_trap "gpro1")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf '⚠ Eligibility Check\nError: Eligibility check failed\nPlease verify your account to continue.\nhttps://accounts.google.com/v3/signin/continue?plt=tok_inter\n'
exit 0
EOF
  chmod +x "$fdir/bin/agy"

  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high --prompt-interactive hello

  [ "$FQD_RC" -eq 0 ] || fail "expected exit 0 for interactive stub, got $FQD_RC"
  [ -s "$fdir/reporter.log" ] || fail "expected --report-error call on interactive exit 0"
  jq -e '.argv | index("--interactive") != null and index("--report-error") != null' "$fdir/reporter.log" >/dev/null \
    || fail "expected --interactive flag on reporter call: $(cat "$fdir/reporter.log")"

  # TERM trap callout (fresh fixture so prior run's background load-waiter does not hold select.lock)
  local fdir2
  fdir2=$(make_fqd_pool_fixture fqd_term_trap "gpro1")
  make_stub_fqd_reporter "$fdir2"
  cp "$fdir/fqd.json" "$fdir2/fqd.json"
  cat > "$fdir2/bin/agy" <<'EOF'
#!/usr/bin/env bash
printf 'Error: VALIDATION_REQUIRED https://accounts.google.com/v3/signin/continue?plt=tok_term\n'
touch "${FM_TEST_READY_FILE:?}"
sleep 10
EOF
  chmod +x "$fdir2/bin/agy"

  TMPDIR="$fdir2/tmp" PATH="$fdir2/bin:$PATH" \
    POOL_CONF="$fdir2/pool.conf" MODELS_CONF="$fdir2/models.conf" \
    AGY_BIN="$fdir2/bin/agy" FM_AGY_STATE_DIR="$fdir2/state" \
    FM_AGY_USAGE_LOG="$fdir2/usage.jsonl" \
    FM_AGY_QUOTA_SOURCE=auto \
    FM_AGY_FQD_URL="https://fqd.test.invalid" \
    FM_AGY_FQD_HOST="192.168.2.162" \
    FM_AGY_FQD_CONF="/nonexistent" \
    FM_AGY_FQD_CACERT="/nonexistent" \
    FM_TEST_FQD_JSON="$fdir2/fqd.json" \
    FM_AGY_FQD_REPORTER="$fdir2/reporter-stub.mjs" \
    FM_TEST_REPORTER_LOG="$fdir2/reporter.log" \
    FM_TEST_READY_FILE="$fdir2/ready" \
    bash "$POOL" --model gemini-4-hydrogen-high -p hello >"$fdir2/pool.out" 2>"$fdir2/pool.err" </dev/null &
  local pool_pid=$!
  local wait_i=0
  while [[ ! -e "$fdir2/ready" ]] && (( wait_i < 50 )); do
    sleep 0.1
    wait_i=$(( wait_i + 1 ))
  done
  [ -e "$fdir2/ready" ] || fail "agy stub did not become ready: $(cat "$fdir2/pool.err" 2>/dev/null || true)"
  sleep 0.2
  kill -TERM "$pool_pid" 2>/dev/null || true
  pkill -TERM -P "$pool_pid" 2>/dev/null || true
  local term_rc=0
  wait "$pool_pid" 2>/dev/null || term_rc=$?

  [ "$term_rc" -eq 143 ] || fail "expected exit 143 on SIGTERM, got $term_rc"
  [ -s "$fdir2/reporter.log" ] || fail "expected --report-error call on SIGTERM trap"
  grep -q 'VALIDATION_REQUIRED' "$fdir2/reporter.log" || fail "TERM trap reporter stdin missing refusal: $(cat "$fdir2/reporter.log")"

  pass "interactive exit-0 and SIGTERM trap invoke --report-error"
}

test_fqd_fallback_preserves_locked_account_exclusion() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_fallback_locked "gpro1,gpro2")
  cat > "$fdir/fqd.json" <<EOF
{
  "accounts": [
    {"provider": "antigravity", "source": "local_linux", "linuxHost": "192.168.2.162", "linuxUser": "gpro1", "status": "needs_verification", "operational": false, "hold": null, "advisoryCooldown": null, "ageSeconds": 10, "fetchedAt": "$PAST_CHECK_1", "windows": [{"id": "gemini_weekly", "remainingPct": 95, "resetsAt": "$FUTURE_WEEKLY", "exhausted": false}], "availableModels": [{"id": "gemini-4-hydrogen-high"}]}
  ]
}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ "$FQD_RC" -eq 0 ] || fail "expected gpro2 to succeed in live fallback, got $FQD_RC: $FQD_ERR"
  assert_contains "$FQD_ERR" "Routing model 'gemini-4-hydrogen-high' to 'gpro2'" "must route to gpro2"
  ! grep -q '^gpro1$' "$fdir/models_calls.log" 2>/dev/null || fail "known-locked gpro1 must not be queried with agy models during fallback"
  ! grep -q '^gpro1$' "$fdir/usage_calls.log" 2>/dev/null || fail "known-locked gpro1 must not be queried with /usage during fallback"

  pass "fqd_fall_back_to_live keeps known-locked accounts excluded"
}

test_fqd_model_copy_preserves_original_fetched_at() {
  local fdir expected_epoch
  fdir=$(make_fqd_pool_fixture fqd_fetched_at "gpro1")
  expected_epoch=$(date -u -d "$PAST_CHECK_1" +%s)
  cat > "$fdir/fqd.json" <<EOF
{"accounts":[{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"gpro1","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"$PAST_CHECK_1","windows":[{"id":"gemini_weekly","remainingPct":80,"resetsAt":"$FUTURE_WEEKLY","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}]}
EOF
  run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ "$FQD_RC" -eq 0 ] || fail "expected exit 0, got $FQD_RC: $FQD_ERR"
  local actual_epoch
  actual_epoch=$(jq -r '.fetched_at' "$fdir/state/gpro1.models.json")
  [ "$actual_epoch" = "$expected_epoch" ] || fail "expected fetched_at=$expected_epoch (original FQD fetchedAt), got $actual_epoch"

  pass "ensure_account_catalog preserves original FQD fetchedAt"
}

test_live_query_stderr_verification_callout_and_cleanup() {
  local fdir
  fdir=$(make_fqd_pool_fixture fqd_live_stderr "gpro1,gpro2")
  make_stub_fqd_reporter "$fdir"
  cat > "$fdir/fqd.json" <<'EOF'
{"accounts":[]}
EOF
  cat > "$fdir/bin/agy" <<'EOF'
#!/usr/bin/env bash
user="${FM_TEST_SUDO_USER:-unknown}"
if [[ "${1:-}" == "models" ]]; then
  if [[ "$user" == "gpro1" ]]; then
    echo 'Error: VALIDATION_REQUIRED https://accounts.google.com/v3/signin/continue?plt=live_tok' >&2
    exit 1
  fi
  printf 'gemini-4-hydrogen-high\n'
  exit 0
fi
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  printf 'Gemini Models\tWeekly\t80%%\t%s\nGemini Models\tFive-Hour\t85%%\t%s\n' "${FM_TEST_FUTURE_WEEKLY:-2030-01-01T00:00:00Z}" "${FM_TEST_FUTURE_5H:-2030-01-01T05:00:00Z}"
  exit 0
fi
exit 0
EOF
  chmod +x "$fdir/bin/agy"

  FQD_SOURCE_OVERRIDE=live \
  FM_AGY_PACING_SEC=0 \
  FM_AGY_FQD_REPORTER="$fdir/reporter-stub.mjs" \
  FM_TEST_REPORTER_LOG="$fdir/reporter.log" \
    run_fqd_pool "$fdir" "$fdir/fqd.json" --model gemini-4-hydrogen-high -p hello

  [ "$FQD_RC" -eq 0 ] || fail "expected gpro2 to succeed after gpro1 live query failed, got $FQD_RC: $FQD_ERR"
  [ -s "$fdir/reporter.log" ] || fail "expected --report-error call from run_live_agy_query stderr"
  jq -e '.argv | index("gpro1") != null and index("--report-error") != null' "$fdir/reporter.log" >/dev/null \
    || fail "unexpected reporter argv for live query: $(cat "$fdir/reporter.log")"
  grep -q 'VALIDATION_REQUIRED' "$fdir/reporter.log" || fail "live query reporter stdin missing refusal: $(cat "$fdir/reporter.log")"
  local leftover
  leftover=$(find "$fdir/tmp" -name 'fm-agy-live-err.*' 2>/dev/null || true)
  [ -z "$leftover" ] || fail "live query stderr temp buffer was not cleaned up: $leftover"

  pass "run_live_agy_query captures verification stderr, calls --report-error, and cleans up temp buffer"
}

test_shared_uv_and_hf_cache_env_forwarding() {
  local fx="$TMP_ROOT/shared_cache" home="$TMP_ROOT/shared_cache/home"
  local uv_dir="$TMP_ROOT/shared_cache/uv" hf_dir="$TMP_ROOT/shared_cache/hf"
  make_named_account_fixture "$fx"
  mkdir -p "$home/config" "$uv_dir" "$hf_dir"
  : > "$fx/unusable"
  cat > "$fx/bin/sudo" <<EOF2
#!/usr/bin/env bash
T=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in -n|-H) shift ;; -u) T="\$2"; shift 2 ;; *) break ;; esac
done
if [[ "\${1:-}" == "test" ]]; then
  if [[ "\$*" == *"antigravity-oauth-token"* ]]; then
    ! grep -qx "\$T" "$fx/unauth"
    exit \$?
  fi
  if [[ -f "$fx/unusable" ]] && grep -qx "\$T:\${3:-}" "$fx/unusable"; then
    exit 1
  fi
  shift
  exec /usr/bin/test "\$@"
fi
SUDO_TARGET_USER="\$T" exec "\$@"
EOF2
  chmod +x "$fx/bin/sudo"
  cat > "$fx/bin/agy" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-}" == "models" ]]; then
  printf "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
  exit 0
fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t$FUTURE_WEEKLY\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t$FUTURE_5H\n"
  exit 0
fi
printf '%s|%s|%s\n' "\${UV_CACHE_DIR:-unset}" "\${UV_LINK_MODE:-unset}" "\${HF_HOME:-unset}" > "$fx/cache_env.log"
exit 0
EOF2
  chmod +x "$fx/bin/agy"

  run_cache_env() {
    : > "$fx/cache_env.log"
    env -u FM_AGY_SHARED_UV_CACHE -u FM_AGY_SHARED_HF_HOME -u FM_AGY_POOL_CACHE_CONF \
      -u UV_CACHE_DIR -u UV_LINK_MODE -u HF_HOME \
      PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
      AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
      FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_HOME="$home" FM_AGY_PACING_SEC=0 \
      "$@" "$POOL" --user gpro2 --model gemini-4-neon-medium -p hi >/dev/null 2>&1 </dev/null
    cat "$fx/cache_env.log"
  }

  # 1. Unset: account's own cache left untouched.
  [ "$(run_cache_env)" = "unset|unset|unset" ] \
    || fail "unset shared cache knobs must leave UV_CACHE_DIR, UV_LINK_MODE, and HF_HOME unset"

  # 2. Enabled via env: both exported, with UV_LINK_MODE=copy.
  [ "$(run_cache_env env "FM_AGY_SHARED_UV_CACHE=$uv_dir" "FM_AGY_SHARED_HF_HOME=$hf_dir")" = "$uv_dir|copy|$hf_dir" ] \
    || fail "enabled shared cache env knobs must export UV_CACHE_DIR, UV_LINK_MODE=copy, and HF_HOME"

  # 3. Configured via config/agy-pool-cache, and empty env var disables only that cache.
  cat > "$home/config/agy-pool-cache" <<EOF2
shared_uv_cache=$uv_dir
shared_hf_home=$hf_dir
EOF2
  [ "$(run_cache_env)" = "$uv_dir|copy|$hf_dir" ] \
    || fail "config/agy-pool-cache shared_uv_cache/shared_hf_home must export UV_CACHE_DIR, UV_LINK_MODE=copy, and HF_HOME"
  [ "$(run_cache_env env FM_AGY_SHARED_UV_CACHE=)" = "unset|unset|$hf_dir" ] \
    || fail "empty FM_AGY_SHARED_UV_CACHE override must leave UV_CACHE_DIR and UV_LINK_MODE unset"
  rm -f "$home/config/agy-pool-cache"

  # 4. Unusable dirs: missing, non-directory, relative path, or account-denied.
  [ "$(run_cache_env env "FM_AGY_SHARED_UV_CACHE=$fx/missing" "FM_AGY_SHARED_HF_HOME=$hf_dir")" = "unset|unset|$hf_dir" ] \
    || fail "missing shared uv dir must leave UV_CACHE_DIR and UV_LINK_MODE unset"

  printf 'not-a-dir\n' > "$fx/notdir"
  [ "$(run_cache_env env "FM_AGY_SHARED_UV_CACHE=$uv_dir" "FM_AGY_SHARED_HF_HOME=$fx/notdir")" = "$uv_dir|copy|unset" ] \
    || fail "non-directory shared hf path must leave HF_HOME unset"

  [ "$(run_cache_env env "FM_AGY_SHARED_UV_CACHE=relative/uv" "FM_AGY_SHARED_HF_HOME=$hf_dir")" = "unset|unset|$hf_dir" ] \
    || fail "relative shared uv path must leave UV_CACHE_DIR and UV_LINK_MODE unset"

  printf 'gpro2:%s\n' "$uv_dir" > "$fx/unusable"
  [ "$(run_cache_env env "FM_AGY_SHARED_UV_CACHE=$uv_dir" "FM_AGY_SHARED_HF_HOME=$hf_dir")" = "unset|unset|$hf_dir" ] \
    || fail "account-unusable shared uv dir must leave UV_CACHE_DIR and UV_LINK_MODE unset"

  pass "shared UV_CACHE_DIR (with UV_LINK_MODE=copy) and HF_HOME forward only when configured and usable"
}

fm_test_run \
  test_symlink_refuses_claude_model \
  test_pool_model_env_refuses_claude \
  test_no_eligible_account_exits_75 \
  test_single_active_account_refusal \
  test_no_reserved_spill_for_flash \
  test_probe_skip_for_hydrogen_and_neon \
  test_false_positive_quota_hit_fix \
  test_usage_check_scenarios \
  test_usage_subcommand_behavior \
  test_status_subcommand_reads_log_without_network \
  test_queued_messages_setting \
  test_large_used_sec_without_exhausted_never_skips \
  test_individual_quota_exhaustion_and_model_allowlist_failover \
  test_conversation_affinity_pins_owner_account \
  test_stdin_prompt_survives_quota_rotation \
  test_launch_waits_for_cache_cleanup_lock \
  test_configured_order_wins_over_active_account_until_cap \
  test_no_pool_config_has_no_placeholder_accounts \
  test_cap_reuse_follows_model_order \
  test_active_account_reuse_allows_uncertain_catalog \
  test_usage_follows_active_cap \
  test_forged_conversation_record_is_not_trusted \
  test_check_account_validates_a_named_account \
  test_task_data_acl_is_scoped_to_the_selected_account_and_task \
  test_named_unavailable_account_never_falls_back \
  test_spawn_gates_are_read_only_and_capacity_aware \
  test_gh_config_forwards_only_to_direct_pr_and_local_only_workers \
  test_check_account_refuses_unserveable_model_on_recorded_account \
  test_catalog_cache_parse_ttl_and_failure_uncertainty \
  test_selection_sticky_quota_order_and_single_query \
  test_reservation_from_catalog_and_hydrogen_unrestricted \
  test_live_query_pacing_and_lock \
  test_check_account_and_spawn_probe_cache_gates \
  test_start_and_end_quota_records \
  test_active_account_start_reading_at_or_below_floor \
  test_choice_spreads_to_an_idle_account_before_packing \
  test_agents_per_account_limit_refuses_a_fourth_agent \
  test_neon_and_hydrogen_limits_are_separate_and_neon_stays_neon \
  test_limits_file_and_overrides \
  test_concurrent_launches_cannot_overfill_an_account \
  test_release_ends_only_the_named_task_agy \
  test_pool_launch_keeps_long_args_off_sudo_argv \
  test_pool_launch_retry_after_quota_reuses_argv_files \
  test_pool_launch_short_args_unchanged \
  test_pool_launch_falls_back_when_setfacl_fails \
  test_fqd_happy_path_zero_live_calls \
  test_fqd_pool_list_and_host_filtering \
  test_fqd_model_group_mapping_and_neon_reservation \
  test_fqd_floor_and_expired_reset_handling \
  test_fqd_non_operational_hold_cooldown_exclusion \
  test_fqd_stale_and_missing_accounts \
  test_fqd_local_exhaustion_overrides_lagging_fqd \
  test_fqd_antiloop_checked_at_preservation \
  test_fqd_available_models_catalog_seeding \
  test_fqd_unreachable_fallback \
  test_fqd_unmatched_host_snapshot_falls_back_to_live \
  test_fqd_ineligible_explicit_account_not_persisted_exhausted \
  test_fqd_missing_account_uses_cached_floor_or_live_check \
  test_fqd_missing_account_ranks_after_known_quota \
  test_quota_source_fqd_mode_is_not_special \
  test_fqd_fallback_marker_printed_before_select_lock_wait \
  test_fqd_present_without_group_reading_is_not_routed_unchecked \
  test_fqd_missing_without_cache_uses_whole_selection_live_fallback \
  test_fqd_unknown_non_reserved_account_keeps_neon_reservation \
  test_select_lock_waiter_prints_marker_with_fqd_reachable \
  test_fqd_concurrent_launches \
  test_shared_state_dir_resolver_consistent_and_operator_only_mode \
  test_usage_log_readers_tolerate_truncated_jsonl_line \
  test_catalog_drift_rotates_noninteractive_call_and_filters_fqd_and_live_catalogs \
  test_is_authenticated_uses_home_base_override \
  test_fqd_max_age_treats_stale_reading_as_missing_and_holds_floor \
  test_fqd_max_age_treats_unknown_age_as_missing_and_holds_floor \
  test_noninteractive_prompt_without_input_format_does_not_block_on_open_stdin \
  test_fqd_lock_conf_uses_fqd_lock_without_changing_mode \
  test_fqd_lock_conf_absent_and_malformed_fallback \
  test_live_query_lock_timeout_returns_error \
  test_fqd_lock_dir_missing_last_file_falls_back_to_pool_lock \
  test_usage_nonzero_exit_still_parses_printed_quota \
  test_live_lock_timeout_waits_once_per_selection \
  test_fqd_worker_exit_callout_and_fail_open \
  test_fqd_short_noninteractive_multiline_and_redaction \
  test_fqd_short_fail_window_excludes_prelaunch_wait \
  test_fqd_term_trap_after_quota_rotation_reports_refusal \
  test_fqd_interactive_exit0_and_term_trap_callout \
  test_fqd_fallback_preserves_locked_account_exclusion \
  test_fqd_model_copy_preserves_original_fetched_at \
  test_live_query_stderr_verification_callout_and_cleanup \
  test_start_failures_cool_an_account_down_and_rotate_off_it \
  test_quota_exit_marks_exhaustion_with_reset_and_reports_to_fqd \
  test_quota_signal_stop_marks_exhaustion_with_reset_and_reports_to_fqd \
  test_quota_text_on_a_clean_exit_changes_nothing \
  test_interactive_quit_after_quota_marks_exhaustion_and_reports_to_fqd \
  test_generic_429_tool_output_on_a_clean_exit_changes_nothing \
  test_verification_block_survives_the_rolling_window_until_cleared \
  test_shared_uv_and_hf_cache_env_forwarding
