#!/usr/bin/env bash
# bin/fm-agy-model-census.sh: daily model catalog census across pool accounts
# with stubbed agy, atomic cache writes, summary/log output, failure
# preservation, live-query lock contention, and email-free output.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CENSUS="$ROOT/bin/fm-agy-model-census.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-model-census)

mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/state" "$TMP_ROOT/fqd-state"

cat > "$TMP_ROOT/bin/agy-stub" <<'EOF'
#!/usr/bin/env bash
user="${FM_STUB_USER:-unknown}"
if [[ "${1:-}" != "models" ]]; then
  echo "unexpected args: $*" >&2
  exit 2
fi
case "$user" in
  acct1)
    printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
    printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\n'
    ;;
  acct2)
    printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
    printf 'gemini-4-neon-high\tGemini 4 Neon (High)\n'
    ;;
  acctfail)
    echo "Error: auth failed for secret-user@example.com" >&2
    exit 1
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/agy-stub"

cat > "$TMP_ROOT/bin/sudo" <<'EOF'
#!/usr/bin/env bash
user=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|-H) shift ;;
    -u) user="${2:-}"; shift 2 ;;
    *) break ;;
  esac
done
FM_STUB_USER="$user" exec "$@"
EOF
chmod +x "$TMP_ROOT/bin/sudo"

run_census() {
  PATH="$TMP_ROOT/bin:$PATH" \
    AGY_BIN="$TMP_ROOT/bin/agy-stub" \
    FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_AGY_FQD_LOCK_CONF="$TMP_ROOT/no-fqd.conf" \
    FM_AGY_PACING_SEC=0 \
    FM_AGY_LIVE_TIMEOUT=10 \
    FM_AGY_LIVE_LOCK_WAIT=2 \
    bash "$CENSUS"
}

test_help_documents_crontab() {
  local out rc
  out=$(bash "$CENSUS" --help 2>&1); rc=$?
  [[ $rc -eq 0 ]] || { fail "--help failed (rc=$rc)"; return; }
  grep -q "fm-agy-model-census.sh" <<<"$out" || { fail "--help missing script name"; return; }
  grep -q "# fm-agy-model-census" <<<"$out" || { fail "--help missing documented cron tag"; return; }
  pass "--help exits 0 and documents the crontab line"
}

test_census_updates_caches_writes_summary_and_preserves_failed_cache() {
  rm -rf "$TMP_ROOT/state" && mkdir -p "$TMP_ROOT/state"
  cat > "$TMP_ROOT/pool.conf" <<'EOF'
# comment
acct1
acct2
acctfail
EOF
  printf '{"user":"acctfail","fetched_at":12345,"models":["old-model"]}\n' > "$TMP_ROOT/state/acctfail.models.json"

  local out rc
  out=$(POOL_CONF="$TMP_ROOT/pool.conf" run_census 2>&1); rc=$?
  [[ $rc -eq 1 ]] || { fail "expected exit 1 when one account fails, got $rc: $out"; return; }

  # Verify caches for acct1 and acct2 in fm-agy-pool.sh format.
  jq -e '.user == "acct1" and (.fetched_at | type == "number") and .models == ["gemini-3.8-flash-high","gemini-4-hydrogen-high"]' \
    "$TMP_ROOT/state/acct1.models.json" >/dev/null || { fail "acct1.models.json format mismatch"; return; }
  jq -e '.user == "acct2" and (.fetched_at | type == "number") and .models == ["gemini-3.8-flash-high","gemini-4-neon-high"]' \
    "$TMP_ROOT/state/acct2.models.json" >/dev/null || { fail "acct2.models.json format mismatch"; return; }

  # Verify failed account kept its prior cache untouched.
  jq -e '.user == "acctfail" and .fetched_at == 12345 and .models == ["old-model"]' \
    "$TMP_ROOT/state/acctfail.models.json" >/dev/null || { fail "acctfail.models.json was altered or removed"; return; }

  # Verify summary file.
  local sum="$TMP_ROOT/state/model-census.txt"
  [[ -f "$sum" ]] || { fail "summary file missing"; return; }
  grep -Eq '^acct1[[:space:]]+no[[:space:]]+ok[[:space:]]+gemini-3\.8-flash-high, gemini-4-hydrogen-high$' "$sum" \
    || { fail "acct1 row missing/wrong in summary: $(cat "$sum")"; return; }
  grep -Eq '^acct2[[:space:]]+yes[[:space:]]+ok[[:space:]]+gemini-3\.8-flash-high, gemini-4-neon-high$' "$sum" \
    || { fail "acct2 row missing/wrong in summary: $(cat "$sum")"; return; }
  grep -Eq '^acctfail[[:space:]]+unknown[[:space:]]+failed[[:space:]]+\(kept-prior-cache\)$' "$sum" \
    || { fail "acctfail row missing/wrong in summary: $(cat "$sum")"; return; }

  # Verify dated log lines and no email leakage anywhere.
  local log="$TMP_ROOT/state/model-census.log"
  [[ -f "$log" ]] || { fail "log file missing"; return; }
  [[ $(wc -l < "$log") -eq 3 ]] || { fail "expected 3 log lines, got $(wc -l < "$log")"; return; }
  grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] account=acct2 status=ok neon=yes count=2 ' "$log" \
    || { fail "acct2 log line format mismatch: $(cat "$log")"; return; }
  grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] account=acctfail status=failed neon=unknown exit=1 note=kept-prior-cache$' "$log" \
    || { fail "acctfail log line format mismatch: $(cat "$log")"; return; }
  if grep -qi '@' "$sum" "$log" <<<"$out"; then
    fail "email leaked into output/summary/log"
    return
  fi
  if grep -q 'example\.com' "$sum" "$log" || grep -q 'example\.com' <<<"$out"; then
    fail "email leaked into summary/log/stdout"
    return
  fi

  # Verify live-query lock and last-live-query were used.
  [[ -f "$TMP_ROOT/state/live-query.lock" && -f "$TMP_ROOT/state/last-live-query" ]] \
    || { fail "live-query.lock or last-live-query missing"; return; }

  pass "census updates caches, writes summary/log without emails, and preserves failed cache"
}

test_all_ok_run_overwrites_summary_and_appends_log() {
  cat > "$TMP_ROOT/pool-ok.conf" <<'EOF'
acct1
acct2
EOF
  local out rc
  out=$(POOL_CONF="$TMP_ROOT/pool-ok.conf" run_census 2>&1); rc=$?
  [[ $rc -eq 0 ]] || { fail "expected exit 0 when all accounts succeed, got $rc: $out"; return; }
  [[ $(wc -l < "$TMP_ROOT/state/model-census.log") -eq 5 ]] \
    || { fail "expected log to append to 5 lines, got $(wc -l < "$TMP_ROOT/state/model-census.log")"; return; }
  if grep -q 'acctfail' "$TMP_ROOT/state/model-census.txt"; then
    fail "summary should be overwritten per run, not appended"
    return
  fi
  pass "all-ok run exits 0, overwrites summary, and appends to log"
}

test_live_lock_contention_skips_and_preserves_cache() {
  cat > "$TMP_ROOT/pool-lock.conf" <<'EOF'
acct1
EOF
  printf '{"user":"acct1","fetched_at":77777,"models":["cached-model"]}\n' > "$TMP_ROOT/state/acct1.models.json"
  : > "$TMP_ROOT/state/live-query.lock"
  (
    exec 9>>"$TMP_ROOT/state/live-query.lock"
    flock -x 9
    sleep 3
  ) &
  local holder_pid=$!
  sleep 0.2

  local out rc
  out=$(POOL_CONF="$TMP_ROOT/pool-lock.conf" \
    PATH="$TMP_ROOT/bin:$PATH" \
    AGY_BIN="$TMP_ROOT/bin/agy-stub" \
    FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_AGY_FQD_LOCK_CONF="$TMP_ROOT/no-fqd.conf" \
    FM_AGY_PACING_SEC=0 \
    FM_AGY_LIVE_LOCK_WAIT=1 \
    bash "$CENSUS" 2>&1); rc=$?
  wait "$holder_pid" 2>/dev/null || true

  [[ $rc -eq 1 ]] || { fail "expected exit 1 on lock timeout, got $rc: $out"; return; }
  jq -e '.fetched_at == 77777 and .models == ["cached-model"]' "$TMP_ROOT/state/acct1.models.json" >/dev/null \
    || { fail "locked run altered existing cache"; return; }
  pass "live-query.lock contention times out cleanly without altering existing cache"
}

test_lock_timeout_on_one_account_does_not_skip_later_accounts() {
  rm -rf "$TMP_ROOT/state" && mkdir -p "$TMP_ROOT/state"
  printf 'acct1\nacct2\n' > "$TMP_ROOT/pool-lock2.conf"
  : > "$TMP_ROOT/state/live-query.lock"
  (
    exec 9>>"$TMP_ROOT/state/live-query.lock"
    flock -x 9
    sleep 3
  ) &
  local holder_pid=$!
  sleep 0.2

  local out rc
  out=$(POOL_CONF="$TMP_ROOT/pool-lock2.conf" \
    PATH="$TMP_ROOT/bin:$PATH" \
    AGY_BIN="$TMP_ROOT/bin/agy-stub" \
    FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_AGY_FQD_LOCK_CONF="$TMP_ROOT/no-fqd.conf" \
    FM_AGY_PACING_SEC=0 \
    FM_AGY_LIVE_LOCK_WAIT=2 \
    bash "$CENSUS" 2>&1); rc=$?
  wait "$holder_pid" 2>/dev/null || true

  [[ $rc -eq 1 ]] || { fail "expected exit 1 when one account timed out, got $rc: $out"; return; }
  [[ ! -e "$TMP_ROOT/state/acct1.models.json" ]] || { fail "timed-out account unexpectedly got a cache"; return; }
  jq -e '.models == ["gemini-3.8-flash-high","gemini-4-neon-high"]' "$TMP_ROOT/state/acct2.models.json" >/dev/null \
    || { fail "account after a lock timeout was not queried: $out"; return; }
  grep -q 'account=acct2 status=ok neon=yes' "$TMP_ROOT/state/model-census.log" \
    || { fail "log missing ok line for account after lock timeout"; return; }
  pass "a lock timeout on one account does not skip later accounts"
}

test_pacing_gap_is_not_slept_while_holding_live_lock() {
  rm -rf "$TMP_ROOT/state" && mkdir -p "$TMP_ROOT/state"
  printf 'acct1\n' > "$TMP_ROOT/pool-pace.conf"
  : > "$TMP_ROOT/state/live-query.lock"
  printf '%s\t%s\n' "$(date +%s)" "otheracct" > "$TMP_ROOT/state/last-live-query"

  POOL_CONF="$TMP_ROOT/pool-pace.conf" \
    PATH="$TMP_ROOT/bin:$PATH" \
    AGY_BIN="$TMP_ROOT/bin/agy-stub" \
    FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_AGY_FQD_LOCK_CONF="$TMP_ROOT/no-fqd.conf" \
    FM_AGY_PACING_SEC=3 \
    FM_AGY_LIVE_TIMEOUT=10 \
    bash "$CENSUS" >/dev/null 2>&1 &
  local census_pid=$!
  sleep 1

  local free=0
  if (exec 9>>"$TMP_ROOT/state/live-query.lock"; flock -x -w 0 9); then
    free=1
  fi
  local rc=0
  wait "$census_pid" || rc=$?

  [[ $free -eq 1 ]] || { fail "live-query.lock was held during the pacing gap"; return; }
  [[ $rc -eq 0 ]] || { fail "paced census failed (rc=$rc)"; return; }
  jq -e '.models | index("gemini-4-hydrogen-high") != null' "$TMP_ROOT/state/acct1.models.json" >/dev/null \
    || { fail "paced census did not refresh the cache"; return; }
  pass "pacing gap is slept out before taking live-query.lock"
}

test_empty_pool_conf_exits_zero() {
  : > "$TMP_ROOT/pool-empty.conf"
  local out rc
  out=$(POOL_CONF="$TMP_ROOT/pool-empty.conf" run_census 2>&1); rc=$?
  [[ $rc -eq 0 ]] || { fail "expected exit 0 on empty pool.conf, got $rc: $out"; return; }
  grep -q "skipped: no pool accounts" <<<"$out" || { fail "missing empty-pool notice: $out"; return; }
  pass "empty pool.conf exits 0 cleanly"
}

fm_test_run \
  test_help_documents_crontab \
  test_census_updates_caches_writes_summary_and_preserves_failed_cache \
  test_all_ok_run_overwrites_summary_and_appends_log \
  test_live_lock_contention_skips_and_preserves_cache \
  test_lock_timeout_on_one_account_does_not_skip_later_accounts \
  test_pacing_gap_is_not_slept_while_holding_live_lock \
  test_empty_pool_conf_exits_zero
