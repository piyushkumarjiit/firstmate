#!/usr/bin/env bash
# Daily model catalog census across all configured agy pool accounts.
#
# Usage: bin/fm-agy-model-census.sh [--help]
#   Queries `agy models` for every account in POOL_CONF using the pool's
#   live-query lock and pacing (run_live_agy_query), atomically refreshes each
#   account's <account>.models.json cache in FM_AGY_STATE_DIR, writes one
#   human-readable summary per run (with a Neon yes/no column), and appends
#   one dated line per account to the census log.
#   Failed account queries are logged and skipped without removing any existing
#   <account>.models.json cache. Never prints or stores account emails.
#
# Options:
#   -h, --help      Show this help and exit.
#
# Environment overrides:
#   POOL_CONF                     Pool account list (default /etc/firstmate/gpro-pool.conf)
#   AGY_BIN                       Real agy binary (default /usr/local/bin/agy)
#   FM_AGY_STATE_DIR              Pool state directory (default via fm_agy_pool_state_dir)
#   FM_AGY_FQD_LOCK_CONF          FQD shared agy lock config (default /etc/fqd/agy-lock.conf)
#   FM_AGY_PACING_SEC             Minimum seconds between live queries on different accounts (default 60)
#   FM_AGY_LIVE_TIMEOUT           Per-query timeout seconds (default 30)
#   FM_AGY_LIVE_LOCK_WAIT         Seconds to wait on live-query.lock per account before timing out
#                                 (default pacing + query timeout + 30, so waiting behind one paced query cannot time out)
#   FM_AGY_MODEL_CENSUS_SUMMARY   Summary output path (default <state_dir>/model-census.txt)
#   FM_AGY_MODEL_CENSUS_LOG       Append-only log path (default <state_dir>/model-census.log)
#
# Recommended once-a-day user crontab entry (in the style of fm-agy-pool-cache-clean):
#   0 0 * * * FM_HOME=/path/to/firstmate /path/to/firstmate/bin/fm-agy-model-census.sh >> /path/to/firstmate/state/agy-model-census.log 2>&1 # fm-agy-model-census
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-agy-pool-state-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-state-lib.sh"
# shellcheck source=bin/fm-agy-pool-live-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-live-lib.sh"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help|help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: fm-agy-model-census.sh [--help]" >&2; exit 2 ;;
  esac
done

POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
AGY_BIN="${AGY_BIN:-/usr/local/bin/agy}"
FQD_LOCK_CONF="${FM_AGY_FQD_LOCK_CONF:-/etc/fqd/agy-lock.conf}"
PACING_SECONDS="${FM_AGY_PACING_SEC:-60}"
LIVE_TIMEOUT="${FM_AGY_LIVE_TIMEOUT:-30}"
[[ "$PACING_SECONDS" =~ ^[0-9]+$ ]] || PACING_SECONDS=60
[[ "$LIVE_TIMEOUT" =~ ^[0-9]+$ ]] || LIVE_TIMEOUT=30
LIVE_LOCK_WAIT="${FM_AGY_LIVE_LOCK_WAIT:-}"
[[ "$LIVE_LOCK_WAIT" =~ ^[1-9][0-9]*$ ]] || LIVE_LOCK_WAIT=$(( PACING_SECONDS + LIVE_TIMEOUT + 30 ))

STATE_DIR=$(fm_agy_pool_state_dir) || exit 1
umask 0022
if [[ ! -d "$STATE_DIR" ]]; then
  mkdir -p "$STATE_DIR" || exit 1
  chmod 0755 "$STATE_DIR" 2>/dev/null || true
fi

SUMMARY_FILE="${FM_AGY_MODEL_CENSUS_SUMMARY:-$STATE_DIR/model-census.txt}"
LOG_FILE="${FM_AGY_MODEL_CENSUS_LOG:-$STATE_DIR/model-census.log}"

mkdir -p "$(dirname "$SUMMARY_FILE")" "$(dirname "$LOG_FILE")" || exit 1

ts_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

mapfile -t POOL_USERS < <(grep -Ev '^\s*(#|$)' "$POOL_CONF" 2>/dev/null | awk '{print $1}')
if (( ${#POOL_USERS[@]} == 0 )); then
  msg="[$(ts_now)] skipped: no pool accounts in $POOL_CONF"
  printf '%s\n' "$msg"
  exit 0
fi

summary_rows=()
log_lines=()
errors=0
run_ts=$(ts_now)

for u in "${POOL_USERS[@]}"; do
  # Strip any accidental email domain if a malformed config entry was supplied.
  acct_label="${u%%@*}"
  raw_models=""
  rc=0
  raw_models=$(run_live_agy_query "$u" models) || rc=$?
  parsed=()
  if (( rc == 0 )) && [[ -n "$raw_models" ]]; then
    mapfile -t parsed < <(parse_agy_models_output <<<"$raw_models")
  fi

  entry_ts=$(ts_now)
  if (( rc == 0 && ${#parsed[@]} > 0 )); then
    fm_agy_write_models_cache "$u" "$(now_epoch)" "${parsed[@]}"
    neon="no"
    for m in "${parsed[@]}"; do
      if [[ "${m,,}" == *neon* ]]; then
        neon="yes"
        break
      fi
    done
    models_csv=$(IFS=','; printf '%s' "${parsed[*]}")
    models_disp="${models_csv//,/, }"
    summary_rows+=("$(printf '%s\t%s\tok\t%s' "$acct_label" "$neon" "$models_disp")")
    log_lines+=("$(printf '[%s] account=%s status=ok neon=%s count=%d models=%s' "$entry_ts" "$acct_label" "$neon" "${#parsed[@]}" "$models_csv")")
    printf '[%s] %s: ok (%d models, neon=%s)\n' "$entry_ts" "$acct_label" "${#parsed[@]}" "$neon"
  else
    errors=$((errors + 1))
    note="no-prior-cache"
    [[ -f "$STATE_DIR/${u}.models.json" ]] && note="kept-prior-cache"
    summary_rows+=("$(printf '%s\tunknown\tfailed\t(%s)' "$acct_label" "$note")")
    log_lines+=("$(printf '[%s] account=%s status=failed neon=unknown exit=%d note=%s' "$entry_ts" "$acct_label" "$rc" "$note")")
    printf '[%s] %s: failed (exit=%d, %s)\n' "$entry_ts" "$acct_label" "$rc" "$note" >&2
  fi
done

tmp_summary=$(mktemp "$(dirname "$SUMMARY_FILE")/.model-census.XXXXXX" 2>/dev/null || true)
{
  printf '# agy model census: %s\n' "$run_ts"
  printf 'account\tneon\tstatus\tmodels\n'
  printf '%s\n' "${summary_rows[@]}"
} > "${tmp_summary:-$SUMMARY_FILE}"
if [[ -n "$tmp_summary" ]]; then
  chmod 0644 "$tmp_summary" 2>/dev/null || true
  mv -f "$tmp_summary" "$SUMMARY_FILE" 2>/dev/null || { cat "$tmp_summary" > "$SUMMARY_FILE"; rm -f "$tmp_summary"; }
fi
chmod 0644 "$SUMMARY_FILE" 2>/dev/null || true

printf '%s\n' "${log_lines[@]}" >> "$LOG_FILE"
chmod 0644 "$LOG_FILE" 2>/dev/null || true

(( errors == 0 ))
