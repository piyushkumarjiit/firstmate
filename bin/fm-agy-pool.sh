#!/bin/bash
set -euo pipefail
# The shebang is a direct /bin/bash on purpose: firstmate launches this wrapper
# through the bin/agy-pool/agy symlink, and with a single exec the kernel names
# the process after that path ("agy"). Herdr and firstmate identify a live agy
# worker by that process name; an /usr/bin/env hop would rename it to bash.

# ==============================================================================
# fm-agy-pool.sh
# Model-aware sticky quota router + live Google quota + local fallback telemetry
# Long launch arguments travel through an operator-owned file that only the
# selected account can read, so sudo's log never holds the brief.
#
# Environment variables:
#   POOL_CONF             Pool account list (default /etc/firstmate/gpro-pool.conf)
#   FM_AGY_LIMITS_CONF    Pool limits file (default gpro-limits.conf beside POOL_CONF):
#                         hydrogen_accounts=2, neon_accounts=2, agents_per_account=3
#   AGY_BIN               Real agy binary (default /usr/local/bin/agy)
#   FM_AGY_STATE_DIR      Shared pool state dir (default /var/lib/firstmate/agy-pool when provisioned, else /tmp/fm-agy-pool)
#   FM_AGY_USAGE_LOG      JSONL usage log (default /var/log/firstmate/agy-usage.jsonl)
#   FM_AGY_MIN_PCT        Minimum remaining pct floor (default 15)
#   FM_AGY_QUOTA_SOURCE   Quota source mode: auto|live (default auto)
#   FM_AGY_FQD_CONF       FQD reporter env file (default /etc/fqd/reporter.env)
#   FM_AGY_FQD_URL        FQD base URL override (or "off" to disable)
#   FM_AGY_FQD_HOST       FQD linuxHost filter override
#   FM_AGY_FQD_CACERT     FQD TLS CA cert path (default /etc/fqd/caddy-root.crt)
#   FM_AGY_FQD_TIMEOUT    FQD GET timeout seconds (default 3)
#   FM_AGY_FQD_MAX_AGE    Max age in seconds for FQD readings before treating as missing;
#                         a reading of unknown age then also counts as missing (default 0, disabled; recommended 300)
#   FM_AGY_FQD_REPORTER   FQD reporter used for --report-error worker and
#                         live-query refusal reports (default /usr/local/bin/fqd-quota-reporter.mjs)
#   FM_AGY_SHORT_FAIL_SEC Seconds after launch within which a non-interactive
#                         non-zero exit counts as a short failure (default 15)
#   FM_AGY_SHORT_FAIL_DIR Redacted short-failure tail samples, newest 20 kept
#                         (default agy-short-failures/ beside FM_AGY_USAGE_LOG)
#   FM_AGY_LOCK_MARKER_WAIT Seconds to wait on select.lock before printing the
#                         selection waiting marker (default 10)
#   FM_AGY_WINDOW_SEC     Fallback reset window seconds (default 18000)
#   FM_AGY_BUDGET_SEC     Fallback budget seconds (default 5400)
#   FM_AGY_MODELS_TTL     Model catalog cache TTL seconds (default 86400)
#   FM_AGY_DRIFT_COOLDOWN_SEC
#                         Catalog-drift per-(account, model) cooldown seconds (default 7200)
#   FM_AGY_START_FAIL_COUNT Worker start failures on one account that trigger a
#                         start cooldown (default 2)
#   FM_AGY_START_FAIL_WINDOW_SEC
#                         Seconds within which those start failures must fall (default 600)
#   FM_AGY_START_COOLDOWN_SEC
#                         Start-failure cooldown seconds (default 2700)
#   FM_AGY_FQD_LOCK_CONF  FQD shared agy lock config (default /etc/fqd/agy-lock.conf)
#   FM_AGY_PACING_SEC     Minimum seconds between live queries on different
#                         accounts under live-query.lock (default 60)
#   FM_AGY_LIVE_TIMEOUT   Seconds bound per live agy query (default 30)
#   FM_AGY_LIVE_LOCK_WAIT Seconds to wait on live-query.lock before timing out
#                         with an error (default 30)
#   FM_AGY_MAX_ACTIVE     Override both family account limits (hydrogen_accounts
#                         and neon_accounts)
#   FM_AGY_NM_REPOS       no-mistakes pipeline store root that scoped per-run
#                         store grants apply under (default ~/.no-mistakes/repos)
#   FM_AGY_AGENTS_PER_ACCOUNT
#                         Override agents per account limit (default 3; any agy
#                         process owned by an account counts as one agent)
#   FM_AGY_SHARED_UV_CACHE
#                         Optional shared root-SSD uv cache directory exported as
#                         UV_CACHE_DIR (with UV_LINK_MODE=copy) when usable by
#                         the selected pool account
#   FM_AGY_SHARED_HF_HOME
#                         Optional shared root-SSD Hugging Face cache directory
#                         exported as HF_HOME when usable by the selected pool
#                         account
#
# JSONL usage log records (FM_AGY_USAGE_LOG; for FQD ingest without live calls):
#   1. event="usage_check" (selection start/skip/unknown and --usage manual):
#      {ts, provider, user, model, task, event, group, gemini_min_pct, reset,
#       weekly_pct, weekly_reset, five_hour_pct, five_hour_reset, decision,
#       source?} where source is "fqd" or "fqd_missing" when not a live reading
#   2. event="quota_end" (live /usage reading after task completion; written
#      only when selection fell back to live checks, not while FQD is active):
#      {ts, provider, user, model, task, event, group, gemini_min_pct, reset,
#       weekly_pct, weekly_reset, five_hour_pct, five_hour_reset}
#   3. Run summary (no event field; backward compatible):
#      {ts, provider, user, model, task, duration_sec, exit_code,
#       est_remaining_pct, quota_hit}
#   4. event="catalog_drift" (invalid model selection error on non-zero exit):
#      {ts, provider, user, model, task, event}
# ==============================================================================

POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
AGY_BIN="${AGY_BIN:-/usr/local/bin/agy}"
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=bin/fm-agy-pool-state-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-state-lib.sh"
# shellcheck source=bin/fm-agy-pool-cache-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-cache-lib.sh"
STATE_DIR=$(fm_agy_pool_state_dir) || exit 1
USAGE_LOG="${FM_AGY_USAGE_LOG:-/var/log/firstmate/agy-usage.jsonl}"
MIN_REMAINING_PCT="${FM_AGY_MIN_PCT:-15}"         # Switch accounts when <= 15% left
WINDOW_SECONDS="${FM_AGY_WINDOW_SEC:-18000}"       # Fallback 5-hour rolling window
START_FAIL_COUNT="${FM_AGY_START_FAIL_COUNT:-2}"           # Start failures that trigger a cooldown
START_FAIL_WINDOW_SEC="${FM_AGY_START_FAIL_WINDOW_SEC:-600}"  # ...within this many seconds
START_COOLDOWN_SEC="${FM_AGY_START_COOLDOWN_SEC:-2700}"       # Cooldown length (default 45 minutes)
DEFAULT_BUDGET_SEC="${FM_AGY_BUDGET_SEC:-5400}"    # Fallback budget
MODELS_TTL="${FM_AGY_MODELS_TTL:-86400}"           # 24h catalog cache TTL
DRIFT_COOLDOWN_SEC="${FM_AGY_DRIFT_COOLDOWN_SEC:-7200}" # 2h catalog-drift cooldown
PACING_SECONDS="${FM_AGY_PACING_SEC:-60}"          # Min gap across different accounts
LIVE_TIMEOUT="${FM_AGY_LIVE_TIMEOUT:-30}"          # Per-query timeout seconds
LIVE_LOCK_WAIT="${FM_AGY_LIVE_LOCK_WAIT:-30}"      # Bounded wait on live-query.lock
FQD_LOCK_CONF="${FM_AGY_FQD_LOCK_CONF:-/etc/fqd/agy-lock.conf}"
FQD_QUOTA_SOURCE="${FM_AGY_QUOTA_SOURCE:-auto}"
FQD_CONF="${FM_AGY_FQD_CONF:-/etc/fqd/reporter.env}"
FQD_URL="${FM_AGY_FQD_URL:-}"
FQD_HOST="${FM_AGY_FQD_HOST:-}"
FQD_CACERT="${FM_AGY_FQD_CACERT:-/etc/fqd/caddy-root.crt}"
FQD_TIMEOUT="${FM_AGY_FQD_TIMEOUT:-3}"
FQD_MAX_AGE="${FM_AGY_FQD_MAX_AGE:-0}"
SHORT_FAIL_SEC="${FM_AGY_SHORT_FAIL_SEC:-15}"
SELECT_LOCK_MARKER_WAIT="${FM_AGY_LOCK_MARKER_WAIT:-10}"
LIMITS_CONF="${FM_AGY_LIMITS_CONF:-$(dirname "$POOL_CONF")/gpro-limits.conf}"
HYDROGEN_ACCOUNTS=2
NEON_ACCOUNTS=2
AGENTS_PER_ACCOUNT=3
if [[ -f "$LIMITS_CONF" ]]; then
  while IFS='=' read -r _lk _lv || [[ -n "${_lk:-}" ]]; do
    _lk="${_lk%%#*}"
    _lk="${_lk#"${_lk%%[![:space:]]*}"}"
    _lk="${_lk%"${_lk##*[![:space:]]}"}"
    _lv="${_lv%%#*}"
    _lv="${_lv#"${_lv%%[![:space:]]*}"}"
    _lv="${_lv%"${_lv##*[![:space:]]}"}"
    [[ -n "$_lk" && "$_lv" =~ ^[1-9][0-9]*$ ]] || continue
    case "$_lk" in
      hydrogen_accounts)  HYDROGEN_ACCOUNTS="$_lv" ;;
      neon_accounts)      NEON_ACCOUNTS="$_lv" ;;
      agents_per_account) AGENTS_PER_ACCOUNT="$_lv" ;;
    esac
  done < "$LIMITS_CONF"
fi
if [[ "${FM_AGY_MAX_ACTIVE:-}" =~ ^[1-9][0-9]*$ ]]; then
  HYDROGEN_ACCOUNTS="$FM_AGY_MAX_ACTIVE"
  NEON_ACCOUNTS="$FM_AGY_MAX_ACTIVE"
fi
if [[ "${FM_AGY_AGENTS_PER_ACCOUNT:-}" =~ ^[1-9][0-9]*$ ]]; then
  AGENTS_PER_ACCOUNT="$FM_AGY_AGENTS_PER_ACCOUNT"
fi
[[ "$MODELS_TTL" =~ ^[0-9]+$ ]] || MODELS_TTL=86400
[[ "$DRIFT_COOLDOWN_SEC" =~ ^[0-9]+$ ]] || DRIFT_COOLDOWN_SEC=7200
[[ "$PACING_SECONDS" =~ ^[0-9]+$ ]] || PACING_SECONDS=60
[[ "$LIVE_TIMEOUT" =~ ^[0-9]+$ ]] || LIVE_TIMEOUT=30
[[ "$LIVE_LOCK_WAIT" =~ ^[1-9][0-9]*$ ]] || LIVE_LOCK_WAIT=30
LIVE_LOCK_TIMEOUT_MARK="$STATE_DIR/live-lock-timeout.$$"
rm -f "$LIVE_LOCK_TIMEOUT_MARK"
trap 'rm -f "$LIVE_LOCK_TIMEOUT_MARK"' EXIT
[[ "$FQD_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || FQD_TIMEOUT=3
[[ "$FQD_MAX_AGE" =~ ^[0-9]+$ ]] || FQD_MAX_AGE=0
[[ "$SHORT_FAIL_SEC" =~ ^[0-9]+$ ]] || SHORT_FAIL_SEC=15
[[ "$SELECT_LOCK_MARKER_WAIT" =~ ^[1-9][0-9]*$ ]] || SELECT_LOCK_MARKER_WAIT=10
case "$FQD_QUOTA_SOURCE" in
  auto|live) ;;
  *) FQD_QUOTA_SOURCE="auto" ;;
esac
TASK_LABEL="${FM_TASK_ID:-${PWD##*/}}"

# The --check-* spawn gates are read-only: they never create or touch pool state.
if [[ "${1:-}" != --check-* ]]; then
  umask 0022
  if [[ ! -d "$STATE_DIR" ]]; then
    mkdir -p "$STATE_DIR"
    chmod 0755 "$STATE_DIR" 2>/dev/null || true
  fi
  fm_agy_pool_migrate_legacy_state "$STATE_DIR"
fi

if [[ -f "$POOL_CONF" ]]; then
  mapfile -t GPRO_USERS < <(grep -Ev '^\s*(#|$)' "$POOL_CONF" | awk '{print $1}')
else
  GPRO_USERS=()
fi

now_epoch() { date +%s; }

list_contains() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

pool_user_home() {
  local user="$1" h=""
  if [[ -n "${FM_AGY_HOME_BASE:-}" ]]; then
    printf '%s/%s\n' "${FM_AGY_HOME_BASE%/}" "$user"
    return 0
  fi
  h=$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)
  if [[ -n "$h" ]]; then
    printf '%s\n' "$h"
  else
    printf '/home/%s\n' "$user"
  fi
}

is_authenticated() {
  local uhome
  uhome=$(pool_user_home "$1")
  sudo -n -u "$1" test -s "$uhome/.gemini/antigravity-cli/antigravity-oauth-token" 2>/dev/null
}

model_usage_group() {
  case "${1,,}" in
    gpt*|claude*) printf '%s\n' "Claude and GPT models" ;;
    *) printf '%s\n' "Gemini Models" ;;
  esac
}

is_neon_model() {
  case "${1,,}" in
    *neon*) return 0 ;;
    *) return 1 ;;
  esac
}

reset_to_epoch() {
  local reset_str="${1:-}" rst_epoch=0
  if [[ -n "$reset_str" ]]; then
    rst_epoch=$(date -d "$reset_str" +%s 2>/dev/null || echo 0)
    [[ "$rst_epoch" =~ ^[0-9]+$ ]] || rst_epoch=0
  fi
  (( rst_epoch <= 0 )) && rst_epoch=$(( $(now_epoch) + WINDOW_SECONDS ))
  echo "$rst_epoch"
}

get_sticky_user() {
  local sfile="$STATE_DIR/last-active"
  [[ -f "$sfile" ]] || return 0
  head -n 1 "$sfile" 2>/dev/null | tr -d '[:space:]' || true
}

record_sticky_user() {
  [[ -n "${1:-}" ]] || return 0
  local sfile="$STATE_DIR/last-active"
  printf '%s\n' "$1" > "$sfile" 2>/dev/null || true
  chmod 0644 "$sfile" 2>/dev/null || true
}

record_task_user() {
  local user="${1:-}" task="${FM_TASK_ID:-}"
  [[ -n "$user" && -n "$task" && "$task" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  local ufile="$STATE_DIR/task-${task}.user"
  printf '%s\n' "$user" > "$ufile" 2>/dev/null || true
  chmod 0644 "$ufile" 2>/dev/null || true
}

# --- Per-account local state & quota persistence ---

write_state_file() {
  local user="$1" ws="$2" ra="$3" us="$4" bg="$5" ex="$6" prune="${7:-}"
  local qfile="$STATE_DIR/${user}.state.json" updated=""
  if [[ -f "$qfile" ]]; then
    updated=$(jq --arg u "$user" --argjson ws "$ws" --argjson ra "$ra" \
      --argjson us "$us" --argjson bg "$bg" --argjson ex "$ex" --arg prune "$prune" \
      '{user: $u, window_start: $ws, reset_at: $ra, used_sec: $us, budget_sec: $bg, exhausted: $ex}
       + (if .quota then {quota: (if $prune != "" then (.quota | with_entries(select((.value.reset_at // 0) <= 0 or ($prune | tonumber) < (.value.reset_at // 0)))) else .quota end)} else {} end)
       + ({verification_block, start_fail_count, start_fail_first, start_cooldown_until} | with_entries(select(.value != null)))' \
      "$qfile" 2>/dev/null || true)
  fi
  if [[ -n "$updated" ]]; then
    printf '%s\n' "$updated" > "$qfile"
  else
    jq -n --arg u "$user" --argjson ws "$ws" --argjson ra "$ra" \
      --argjson us "$us" --argjson bg "$bg" --argjson ex "$ex" \
      '{user: $u, window_start: $ws, reset_at: $ra, used_sec: $us, budget_sec: $bg, exhausted: $ex}' > "$qfile"
  fi
  chmod 0644 "$qfile" 2>/dev/null || true
}

init_or_roll_window() {
  local user="$1" qfile="$STATE_DIR/${1}.state.json" now
  now=$(now_epoch)
  if [[ ! -f "$qfile" ]]; then
    write_state_file "$user" 0 0 0 "$DEFAULT_BUDGET_SEC" false
    return
  fi
  # A verification block is not a quota window: it survives the rolling reset
  # until a successful check or an explicit --clear-exhausted removes it.
  [[ "$(jq -r '.verification_block // false' "$qfile" 2>/dev/null || echo false)" == true ]] && return
  local reset_at=0 budget="$DEFAULT_BUDGET_SEC"
  IFS='|' read -r reset_at budget < <(
    jq -r --argjson db "$DEFAULT_BUDGET_SEC" \
      '[(.reset_at // 0), (.budget_sec // $db)] | map(tostring) | join("|")' "$qfile" 2>/dev/null || printf '0|%s\n' "$DEFAULT_BUDGET_SEC"
  ) || true
  [[ "$reset_at" =~ ^[0-9]+$ ]] || reset_at=0
  [[ "$budget" =~ ^[0-9]+$ ]] || budget=$DEFAULT_BUDGET_SEC
  if (( reset_at > 0 && now >= reset_at )); then
    write_state_file "$user" 0 0 0 "$budget" false "$now"
  fi
}

get_remaining_pct() {
  local user="$1" qfile="$STATE_DIR/${1}.state.json"
  init_or_roll_window "$user"
  local exhausted=false used=0 budget="$DEFAULT_BUDGET_SEC"
  IFS='|' read -r exhausted used budget < <(
    jq -r --argjson db "$DEFAULT_BUDGET_SEC" \
      '[(.exhausted // false), (.used_sec // 0), (.budget_sec // $db)] | map(tostring) | join("|")' "$qfile" 2>/dev/null || printf 'false|0|%s\n' "$DEFAULT_BUDGET_SEC"
  ) || true
  if [[ "$exhausted" == "true" ]]; then
    echo 0
    return
  fi
  # Only agy /usage or a failed run's quota error marks an account exhausted;
  # local time-used is telemetry unless FM_AGY_LOCAL_ESTIMATE=on.
  if [[ "${FM_AGY_LOCAL_ESTIMATE:-off}" != on ]]; then
    echo 100
    return
  fi
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  [[ "$budget" =~ ^[0-9]+$ ]] && (( budget > 0 )) || budget=$DEFAULT_BUDGET_SEC
  local pct=$(( 100 - (used * 100 / budget) ))
  (( pct < 0 )) && pct=0
  echo "$pct"
}

is_user_exhausted() {
  local pct
  pct=$(get_remaining_pct "$1")
  (( pct <= MIN_REMAINING_PCT ))
}

# Read-only check: is the account's recorded exhaustion window still open.
account_marked_exhausted() {
  local qfile="$STATE_DIR/${1}.state.json" exhausted=false reset_at=0
  [[ -f "$qfile" ]] || return 1
  IFS='|' read -r exhausted reset_at < <(
    jq -r '[(.exhausted // false), (.reset_at // 0)] | map(tostring) | join("|")' "$qfile" 2>/dev/null || echo "false|0"
  ) || true
  [[ "$exhausted" == true ]] || return 1
  account_verification_blocked "$1" && return 0
  [[ "$reset_at" =~ ^[0-9]+$ ]] && (( reset_at > 0 && $(now_epoch) >= reset_at )) && return 1
  return 0
}

# Is the account held by a manual verification-block mark (no expiry).
account_verification_blocked() {
  local qfile="$STATE_DIR/${1}.state.json"
  [[ -f "$qfile" ]] || return 1
  [[ "$(jq -r '.verification_block // false' "$qfile" 2>/dev/null || echo false)" == true ]]
}

# Merge a jq object into the account's state file (creating it when absent).
state_merge() {  # <user> <jq-object-expression> [jq args...]
  local user="$1" expr="$2" qfile="$STATE_DIR/${1}.state.json" updated
  shift 2
  [[ -f "$qfile" ]] || write_state_file "$user" 0 0 0 "$DEFAULT_BUDGET_SEC" false
  updated=$(jq "$@" ". + ($expr)" "$qfile" 2>/dev/null || true)
  [[ -n "$updated" ]] || return 1
  printf '%s\n' "$updated" > "$qfile"
  chmod 0644 "$qfile" 2>/dev/null || true
}

# Per-account start-failure cooldown: FM_AGY_START_FAIL_COUNT failures within
# FM_AGY_START_FAIL_WINDOW_SEC rotate the account off for FM_AGY_START_COOLDOWN_SEC.
account_start_cooldown_until() {
  local qfile="$STATE_DIR/${1}.state.json" until_ts
  [[ -f "$qfile" ]] || { echo 0; return; }
  until_ts=$(jq -r '.start_cooldown_until // 0' "$qfile" 2>/dev/null || echo 0)
  [[ "$until_ts" =~ ^[0-9]+$ ]] || until_ts=0
  echo "$until_ts"
}

account_in_start_cooldown() {
  (( $(account_start_cooldown_until "$1") > $(now_epoch) ))
}

record_start_failure() {
  local user="$1" qfile="$STATE_DIR/${1}.state.json" now count first
  now=$(now_epoch)
  [[ -f "$qfile" ]] || write_state_file "$user" 0 0 0 "$DEFAULT_BUDGET_SEC" false
  IFS='|' read -r count first < <(jq -r '[(.start_fail_count // 0), (.start_fail_first // 0)] | map(tostring) | join("|")' "$qfile" 2>/dev/null || echo "0|0") || true
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  [[ "$first" =~ ^[0-9]+$ ]] || first=0
  if (( count == 0 || now - first > START_FAIL_WINDOW_SEC )); then
    count=1 first=$now
  else
    count=$(( count + 1 ))
  fi
  local cd_until=0
  if (( count >= START_FAIL_COUNT )); then
    cd_until=$(( now + START_COOLDOWN_SEC ))
    echo "[fm-agy-pool] Account '$user' failed to start a worker $count times within ${START_FAIL_WINDOW_SEC}s; cooling down until $(date -d "@$cd_until" +%FT%T%z 2>/dev/null || echo "$cd_until")." >&2
  fi
  # shellcheck disable=SC2016 # jq expression, not shell
  state_merge "$user" '{start_fail_count: $c, start_fail_first: $f, start_cooldown_until: $u}' \
    --argjson c "$count" --argjson f "$first" --argjson u "$cd_until"
}

clear_account_holds() {
  local user="$1" qfile="$STATE_DIR/${1}.state.json"
  [[ -f "$qfile" ]] || return 0
  local updated
  updated=$(jq 'del(.verification_block, .start_fail_count, .start_fail_first, .start_cooldown_until)' "$qfile" 2>/dev/null || true)
  [[ -n "$updated" ]] || return 0
  printf '%s\n' "$updated" > "$qfile"
  chmod 0644 "$qfile" 2>/dev/null || true
}

record_run() {
  local user="$1" dur="$2" qfile="$STATE_DIR/${1}.state.json" now
  init_or_roll_window "$user"
  now=$(now_epoch)
  local wstart=0 reset_at=0 used=0 budget="$DEFAULT_BUDGET_SEC" exhausted=false
  IFS='|' read -r wstart reset_at used budget exhausted < <(
    jq -r --argjson db "$DEFAULT_BUDGET_SEC" \
      '[(.window_start // 0), (.reset_at // 0), (.used_sec // 0), (.budget_sec // $db), (.exhausted // false)] | map(tostring) | join("|")' \
      "$qfile" 2>/dev/null || printf '0|0|0|%s|false\n' "$DEFAULT_BUDGET_SEC"
  ) || true
  [[ "$wstart" =~ ^[0-9]+$ ]] || wstart=0
  [[ "$reset_at" =~ ^[0-9]+$ ]] || reset_at=0
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  [[ "$budget" =~ ^[0-9]+$ ]] || budget=$DEFAULT_BUDGET_SEC
  [[ "$exhausted" == "true" ]] || exhausted=false
  if (( wstart == 0 )); then
    wstart=$now
    reset_at=$(( now + WINDOW_SECONDS ))
  fi
  write_state_file "$user" "$wstart" "$reset_at" "$(( used + dur ))" "$budget" "$exhausted"
}

mark_account_exhausted() {
  local user="$1" reset_epoch="${2:-0}" qfile="$STATE_DIR/${1}.state.json" now
  now=$(now_epoch)
  (( reset_epoch <= 0 )) && reset_epoch=$(( now + WINDOW_SECONDS ))
  init_or_roll_window "$user"
  local used=0 budget="$DEFAULT_BUDGET_SEC"
  IFS='|' read -r used budget < <(
    jq -r --argjson db "$DEFAULT_BUDGET_SEC" \
      '[(.used_sec // 0), (.budget_sec // $db)] | map(tostring) | join("|")' "$qfile" 2>/dev/null || printf '0|%s\n' "$DEFAULT_BUDGET_SEC"
  ) || true
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  [[ "$budget" =~ ^[0-9]+$ ]] || budget=$DEFAULT_BUDGET_SEC
  write_state_file "$user" "$now" "$reset_epoch" "$used" "$budget" true
  if [[ "${3:-}" == verification ]]; then
    state_merge "$user" '{verification_block: true}'
  fi
}

save_account_quota() {
  local user="$1" group="$2" min_pct="$3" min_reset="$4" wk_pct="$5" wk_reset="$6" fh_pct="$7" fh_reset="$8" rst_epoch="${9:-0}"
  init_or_roll_window "$user"
  local qfile="$STATE_DIR/${user}.state.json" now min_val="null" wk_val="null" fh_val="null"
  now=$(now_epoch)
  [[ "$min_pct" =~ ^[0-9]+$ ]] && min_val="$min_pct"
  [[ "$wk_pct" =~ ^[0-9]+$ ]] && wk_val="$wk_pct"
  [[ "$fh_pct" =~ ^[0-9]+$ ]] && fh_val="$fh_pct"
  [[ "$rst_epoch" =~ ^[0-9]+$ ]] || rst_epoch=0

  local updated
  updated=$(jq \
    --arg g "$group" --argjson mp "$min_val" --arg mr "${min_reset:-}" --argjson ra "$rst_epoch" \
    --argjson wp "$wk_val" --arg wr "${wk_reset:-}" --argjson fp "$fh_val" --arg fr "${fh_reset:-}" \
    --argjson ca "$now" \
    '.quota = ((.quota // {}) + {($g): {min_pct: $mp, reset: $mr, reset_at: $ra, weekly_pct: $wp, weekly_reset: $wr, five_hour_pct: $fp, five_hour_reset: $fr, checked_at: $ca}})' \
    "$qfile" 2>/dev/null || true)
  if [[ -n "$updated" ]]; then
    printf '%s\n' "$updated" > "$qfile"
    chmod 0644 "$qfile" 2>/dev/null || true
  fi
}

# Read-only lookup of last recorded quota reading for (user, group).
# Prints "<pct>|<reset_at>|<exhausted>" (pct empty when unknown/expired).
get_last_quota_reading() {
  local user="$1" group="${2:-Gemini Models}" qfile="$STATE_DIR/${1}.state.json"
  local now pct="" rst_at=0 exh=false
  now=$(now_epoch)

  if [[ -f "$qfile" ]]; then
    local qline
    qline=$(jq -r --arg g "$group" \
      '(.exhausted // false) as $ex | (.reset_at // 0) as $sra | (.quota[$g] // null) as $q |
       if $q != null then [($q.min_pct // ""), ($q.reset_at // $sra), $ex] else ["", $sra, $ex] end | map(tostring) | join("|")' \
      "$qfile" 2>/dev/null || true)
    if [[ -n "$qline" ]]; then IFS='|' read -r pct rst_at exh <<<"$qline" || true; fi
    [[ "$rst_at" =~ ^[0-9]+$ ]] || rst_at=0
    if (( rst_at > 0 && now >= rst_at )); then
      pct=""; exh=false; rst_at=0
    fi
  fi

  if [[ -z "$pct" && "$exh" != "true" && -f "$USAGE_LOG" ]]; then
    local l_pct="" l_rst="" l_rst_ep=0
    IFS='|' read -r l_pct l_rst < <(
      jq -R -r --arg u "$user" --arg g "$group" \
        'fromjson? // empty | select(.user == $u and (.event == "usage_check" or .event == "quota_end") and ((.group // "Gemini Models") == $g) and .gemini_min_pct != null) | [(.gemini_min_pct // ""), (.reset // "")] | map(tostring) | join("|")' \
        "$USAGE_LOG" 2>/dev/null | tail -n 1 || true
    ) || true
    if [[ "$l_pct" =~ ^[0-9]+$ ]]; then
      if [[ -n "$l_rst" ]]; then
        l_rst_ep=$(date -d "$l_rst" +%s 2>/dev/null || echo 0)
        [[ "$l_rst_ep" =~ ^[0-9]+$ ]] || l_rst_ep=0
      fi
      if (( l_rst_ep == 0 || now < l_rst_ep )); then
        pct="$l_pct"; rst_at="$l_rst_ep"
      fi
    fi
  fi

  printf '%s|%s|%s\n' "$pct" "$rst_at" "$exh"
}

# Read-only lookup of local state.json quota for (user, group) without USAGE_LOG.
# Prints "<pct>|<reset_at>|<exhausted>|<checked_at>|<reset_str>".
get_local_state_quota_detail() {
  local user="$1" group="${2:-Gemini Models}" qfile="$STATE_DIR/${1}.state.json"
  local now pct="" rst_at=0 exh=false checked_at=0 rst_str=""
  now=$(now_epoch)
  if [[ -f "$qfile" ]]; then
    local qline top_ra=0
    qline=$(jq -r --arg g "$group" \
      '(.exhausted // false) as $ex | (.reset_at // 0) as $sra | (.quota[$g] // null) as $q |
       if $q != null then [($q.min_pct // ""), ($q.reset_at // 0), $ex, $sra, ($q.checked_at // 0), ($q.reset // "")]
       else ["", 0, $ex, $sra, 0, ""] end | map(tostring) | join("|")' \
      "$qfile" 2>/dev/null || true)
    if [[ -n "$qline" ]]; then
      IFS='|' read -r pct rst_at exh top_ra checked_at rst_str <<<"$qline" || true
    fi
    [[ "$rst_at" =~ ^[0-9]+$ ]] || rst_at=0
    [[ "$top_ra" =~ ^[0-9]+$ ]] || top_ra=0
    [[ "$checked_at" =~ ^[0-9]+$ ]] || checked_at=0
    if (( top_ra > 0 && now >= top_ra )); then
      exh=false
    fi
    if (( rst_at > 0 && now >= rst_at )); then
      pct=""; rst_at=0; checked_at=0; rst_str=""
    fi
  fi
  printf '%s|%s|%s|%s|%s\n' "$pct" "$rst_at" "$exh" "$checked_at" "$rst_str"
}

# --- FQD snapshot loader (read-only GET /api/quota) ---

FQD_ACTIVE=0
FQD_SNAPSHOT_LOADED=0
FQD_FALLBACK_NOTICED=0
FQD_FALLBACK_MARKER_EMITTED=0
FQD_UNKNOWN_SKIPPED=0
_LIVE_INELIGIBLE=0
_LIVE_UNKNOWN=0
declare -A FQD_USER_PRESENT=() FQD_USER_ELIGIBLE=() FQD_USER_FETCHED_EPOCH=() FQD_GROUP_DATA=() FQD_USER_MODELS=()

fqd_read_conf_var() {
  local key="$1" file="$2"
  [[ -r "$file" ]] || return 0
  awk -F= -v k="$key" '
    /^[[:space:]]*(#|$)/ { next }
    {
      lhs = $1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
      if (lhs == k) {
        rhs = substr($0, index($0, "=") + 1)
        sub(/[[:space:]]+#.*$/, "", rhs)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
        if ((rhs ~ /^".*"$/) || (rhs ~ /^'\''.*'\''$/)) {
          rhs = substr(rhs, 2, length(rhs) - 2)
        }
        val = rhs
      }
    }
    END { if (val != "") print val }
  ' "$file" 2>/dev/null || true
}

fqd_covers() {
  local user="$1" group="$2" f_exh=0 f_has=0
  [[ -n "${FQD_USER_PRESENT[$user]+set}" ]] || return 1
  [[ "${FQD_USER_ELIGIBLE[$user]:-0}" == "1" ]] || return 0
  IFS='|' read -r f_exh _ _ _ _ _ _ f_has <<<"${FQD_GROUP_DATA["$user|$group"]:-}" || true
  [[ "$f_exh" == "1" || "$f_has" == "1" ]]
}

is_fqd_ineligible() {
  local user="$1"
  [[ -n "${FQD_USER_PRESENT[$user]+set}" && "${FQD_USER_ELIGIBLE[$user]:-0}" != "1" ]]
}

fqd_fall_back_to_live() {
  FQD_ACTIVE=0
  FQD_SNAPSHOT_LOADED=1
  # Preserve FQD_USER_PRESENT and FQD_USER_ELIGIBLE so known-locked/ineligible
  # accounts remain excluded during live fallback instead of being probed or picked.
  FQD_USER_FETCHED_EPOCH=()
  FQD_GROUP_DATA=()
  FQD_USER_MODELS=()
  fqd_emit_fallback_notice
}

fqd_emit_fallback_notice() {
  if (( FQD_FALLBACK_NOTICED == 0 )); then
    FQD_FALLBACK_NOTICED=1
    echo "[fm-agy-pool] Notice: FQD unavailable; falling back to paced live /usage checks." >&2
  fi
  fqd_emit_waiting_marker
}

fqd_emit_waiting_marker() {
  if (( FQD_FALLBACK_MARKER_EMITTED == 0 )) && [[ -t 2 ]]; then
    FQD_FALLBACK_MARKER_EMITTED=1
    echo "[fm-agy-pool] Waiting for account selection (FQD fallback, paced live quota checks)..." >&2
  fi
}

acquire_select_lock() {
  exec 8>"$STATE_DIR/select.lock"
  chmod 0644 "$STATE_DIR/select.lock" 2>/dev/null || true
  if (( FQD_FALLBACK_MARKER_EMITTED == 0 )) && [[ -t 2 ]]; then
    if ! flock -x -w "$SELECT_LOCK_MARKER_WAIT" 8; then
      fqd_emit_waiting_marker
      flock -x 8
    fi
  else
    flock -x 8
  fi
}

load_fqd_snapshot() {
  FQD_ACTIVE=0
  FQD_SNAPSHOT_LOADED=1
  FQD_USER_PRESENT=()
  FQD_USER_ELIGIBLE=()
  FQD_USER_FETCHED_EPOCH=()
  FQD_GROUP_DATA=()
  FQD_USER_MODELS=()

  [[ "$FQD_QUOTA_SOURCE" == "live" ]] && return 0

  local url="$FQD_URL" host="$FQD_HOST"
  if [[ -z "$url" && -r "$FQD_CONF" ]]; then
    url=$(fqd_read_conf_var FQD_URL "$FQD_CONF")
  fi
  if [[ -z "$host" && -r "$FQD_CONF" ]]; then
    host=$(fqd_read_conf_var LINUX_HOST "$FQD_CONF")
  fi
  if [[ "$url" == "off" || -z "$url" ]]; then
    return 0
  fi
  if [[ "$url" =~ ^(https?://[^/]+) ]]; then
    url="${BASH_REMATCH[1]}"
  else
    url="${url%/}"
  fi
  if [[ -z "$host" ]]; then
    host=$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)
  fi

  local -a curl_args=(-fsS --connect-timeout 2 --max-time "$FQD_TIMEOUT")
  if [[ -n "$FQD_CACERT" && -f "$FQD_CACERT" ]]; then
    curl_args+=(--cacert "$FQD_CACERT")
  fi

  local resp=""
  resp=$(curl "${curl_args[@]}" "${url}/api/quota" 2>/dev/null) || resp=""
  if [[ -z "$resp" ]] || ! jq -e '(.accounts | type == "array")' <<<"$resp" >/dev/null 2>&1; then
    fqd_emit_fallback_notice
    return 0
  fi

  local now parsed_lines
  now=$(now_epoch)
  parsed_lines=$(jq -r --arg host "$host" --argjson now "$now" --argjson max_age "$FQD_MAX_AGE" '
    def to_ep:
      if . == null or . == "" then 0
      else ((tostring | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?) // 0) end;
    def grp_summary($wins; $ids):
      ([$wins[]? | select(.id as $id | $ids | index($id) != null)] ) as $gw |
      (if ([ $gw[]? | select(.exhausted == true and ((.resetsAt | to_ep) == 0 or (.resetsAt | to_ep) > $now)) ] | length) > 0 then 1 else 0 end) as $exh |
      ([$gw[]? | select(.remainingPct != null and ((.resetsAt | to_ep) == 0 or (.resetsAt | to_ep) > $now))]) as $act |
      (if ($act | length) > 0 then ($act | min_by(.remainingPct)) else null end) as $minw |
      ([$gw[]? | select((.id | endswith("_weekly")) and .remainingPct != null and ((.resetsAt | to_ep) == 0 or (.resetsAt | to_ep) > $now))] | first // null) as $wkw |
      ([$gw[]? | select((.id | endswith("_5h")) and .remainingPct != null and ((.resetsAt | to_ep) == 0 or (.resetsAt | to_ep) > $now))] | first // null) as $fhw |
      [
        $exh,
        (if $minw != null then ($minw.remainingPct | floor) else "" end),
        (if $minw != null then ($minw.resetsAt // "") else "" end),
        (if $wkw != null then ($wkw.remainingPct | floor) else "" end),
        (if $wkw != null then ($wkw.resetsAt // "") else "" end),
        (if $fhw != null then ($fhw.remainingPct | floor) else "" end),
        (if $fhw != null then ($fhw.resetsAt // "") else "" end),
        (if ([$gw[]? | select(.remainingPct != null)] | length) > 0 then 1 else 0 end)
      ] | map(tostring) | join("|");
    .accounts[]
    | select(.provider == "antigravity" and .source == "local_linux" and ($host == "" or .linuxHost == $host))
    | (.fetchedAt | to_ep) as $fep
    | select($max_age == 0 or ((if .ageSeconds != null then (.ageSeconds | tonumber? // null) elif $fep > 0 then ($now - $fep) else null end) as $age | $age != null and $age <= $max_age))
    | .linuxUser as $u
    | (if (.operational == true and .status == "ok" and .hold == null and .advisoryCooldown == null) then 1 else 0 end) as $elig
    | ([.availableModels[]? | if type == "string" then . else (.id // .modelId // .name // empty) end] | join(",")) as $mods
    | [
        $u,
        ($elig | tostring),
        ($fep | tostring),
        grp_summary(.windows; ["gemini_weekly", "gemini_5h"]),
        grp_summary(.windows; ["3p_weekly", "3p_5h"]),
        $mods
      ] | @tsv
  ' <<<"$resp" 2>/dev/null || true)

  local u elig fetched_ep gem_info tp_info models_csv matched=0
  while IFS=$'\t' read -r u elig fetched_ep gem_info tp_info models_csv; do
    [[ -n "$u" ]] || continue
    list_contains "$u" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"} || continue
    matched=$(( matched + 1 ))
    FQD_USER_PRESENT["$u"]=1
    FQD_USER_ELIGIBLE["$u"]="$elig"
    FQD_USER_FETCHED_EPOCH["$u"]="${fetched_ep:-0}"
    FQD_GROUP_DATA["$u|Gemini Models"]="$gem_info"
    FQD_GROUP_DATA["$u|Claude and GPT models"]="$tp_info"
    FQD_USER_MODELS["$u"]="$models_csv"
  done <<<"$parsed_lines"

  if (( matched == 0 )); then
    fqd_emit_fallback_notice
    return 0
  fi
  FQD_ACTIVE=1
  return 0
}

get_effective_quota_reading() {
  local user="$1" group="${2:-Gemini Models}"
  if (( FQD_ACTIVE == 0 )); then
    get_last_quota_reading "$user" "$group"
    return 0
  fi

  local l_pct="" l_rst_at=0 l_exh=false l_ca=0 l_rst=""
  IFS='|' read -r l_pct l_rst_at l_exh l_ca l_rst < <(get_local_state_quota_detail "$user" "$group") || true
  if [[ "$l_exh" == "true" ]]; then
    printf '0|%s|true\n' "$l_rst_at"
    return 0
  fi

  if fqd_covers "$user" "$group"; then
    local f_info="${FQD_GROUP_DATA["$user|$group"]:-}"
    local f_exh=0 f_min="" f_mr="" f_ca="${FQD_USER_FETCHED_EPOCH[$user]:-0}"
    IFS='|' read -r f_exh f_min f_mr _ _ _ _ _ <<<"$f_info" || true
    if [[ "$l_pct" =~ ^[0-9]+$ ]] && (( l_ca > f_ca )); then
      printf '%s|%s|false\n' "$l_pct" "$l_rst_at"
      return 0
    fi
    local f_rst_ep=0
    [[ -n "$f_mr" ]] && f_rst_ep=$(reset_to_epoch "$f_mr")
    if [[ "${FQD_USER_ELIGIBLE[$user]:-0}" != "1" || "$f_exh" == "1" ]]; then
      printf '%s|%s|true\n' "${f_min:-0}" "$f_rst_ep"
      return 0
    fi
    printf '%s|%s|false\n' "$f_min" "$f_rst_ep"
    return 0
  fi

  if [[ "$l_pct" =~ ^[0-9]+$ ]]; then
    printf '%s|%s|false\n' "$l_pct" "$l_rst_at"
  else
    printf '|0|false\n'
  fi
}

# --- Machine-wide locked and paced live agy query ---

# Resolve the directory holding live-query.lock and last-live-query.
# When FQD_LOCK_CONF exists, parse FQD_AGY_STATE_DIR without sourcing; on
# missing/malformed config, report and fall back to STATE_DIR.
resolve_live_lock_dir() {
  _LIVE_LOCK_IS_FQD=0
  _LIVE_LOCK_DIR="$STATE_DIR"
  [[ -e "$FQD_LOCK_CONF" ]] || return 0
  if [[ ! -f "$FQD_LOCK_CONF" || ! -r "$FQD_LOCK_CONF" ]]; then
    echo "[fm-agy-pool] Notice: FQD lock config '$FQD_LOCK_CONF' is unreadable; falling back to '$STATE_DIR'." >&2
    return 0
  fi
  local line key val found=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" ]] || continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$key" == "FQD_AGY_STATE_DIR" ]]; then
      if [[ "$val" =~ ^\"(.*)\"$ ]]; then
        val="${BASH_REMATCH[1]}"
      elif [[ "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      found="$val"
    fi
  done < "$FQD_LOCK_CONF"
  if [[ -z "$found" || "$found" != /* || ! -d "$found" ]]; then
    echo "[fm-agy-pool] Notice: malformed or missing FQD_AGY_STATE_DIR in '$FQD_LOCK_CONF'; falling back to '$STATE_DIR'." >&2
    return 0
  fi
  _LIVE_LOCK_IS_FQD=1
  _LIVE_LOCK_DIR="$found"
}

# Worker and live-query failures are reported to FQD only through the installed
# reporter's --report-error entry point (bounded, output discarded, never fatal);
# the reporter classifies the message, and quota or catalog-drift exits are left
# to their own handling.
_fm_fqd_sanitize_stream() {
  tr -d '\r' | sed -E 's/\x1B\]8;[^;]*;([^\x07\x1B]*)(\x07|\x1B\\)/ \1 /g; s/\x1B\][^\x07]*(\x07|\x1B\\)//g; s/\x1B\[[0-9;?<>=]*[ -\/]*[@-~]//g; s/\x1B[@-Z\\-_]//g'
}

_fm_fqd_redact_tail() {
  sed -E \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<redacted-email>/g' \
    -e 's/([?&](plt|token|access_token|refresh_token|id_token|code|state|auth|key|api_key|secret|session|sid)=)[^&#[:space:]]+/\1<redacted-token>/gi' \
    -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[^[:space:]]+/\1<redacted-token>/gi' \
    -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+\/-]+=*/\1<redacted-token>/g' \
    -e 's/ya29\.[A-Za-z0-9._-]+/<redacted-token>/g' \
    -e 's/AIza[A-Za-z0-9_-]{10,}/<redacted-token>/g' \
    -e 's/sk-[A-Za-z0-9_-]{10,}/<redacted-token>/g' \
    -e 's/gh[pousr]_[A-Za-z0-9_]{10,}/<redacted-token>/g'
}

_fm_fqd_unwrap_anchored_tail() {
  grep -v '^[[:space:]]*$' | tail -n 10 | awk '
    /^[[:space:]]*(Error:|error:|Eligibility check failed|antigravity (exited|reported error)|rpc error: code =|\[agy\])/ {
      found = 1; buf = $0; next
    }
    found { buf = buf " " $0 }
    END { if (found) print buf }
  '
}

_fm_fqd_report_error_message() {
  local user="$1" msg="$2" interactive="${3:-0}"
  [[ -n "$user" && -n "$msg" ]] || return 0
  local reporter="${FM_AGY_FQD_REPORTER:-/usr/local/bin/fqd-quota-reporter.mjs}"
  [[ -r "$reporter" ]] || return 0
  local -a _inter_flag=()
  (( interactive == 1 )) && _inter_flag=(--interactive)
  local -a _timeout_cmd=()
  command -v timeout >/dev/null 2>&1 && _timeout_cmd=(timeout 4)
  printf '%s\n' "$msg" | env -u FQD_REPORTER_NO_RECURSE FQD_TIMEOUT_MS=2500 "${_timeout_cmd[@]}" \
    node "$reporter" \
    --provider antigravity --user "$user" --report-error ${_inter_flag[@]+"${_inter_flag[@]}"} --message-stdin \
    >/dev/null 2>&1 || true
}

_fm_run_log_tail() {
  [[ -n "${RUN_LOG:-}" && -f "${RUN_LOG:-}" ]] || return 0
  tail -c +"$((${RUN_LOG_OFFSET:-0} + 1))" "$RUN_LOG" 2>/dev/null | tail -n 50 | _fm_fqd_sanitize_stream || true
}

# A run log tail matching the given quota pattern marks the account exhausted
# until the parsed reset and reports only the matching lines to FQD.
_fm_record_quota_exhaustion() {
  local tail_clean="$1" re="$2" rst_epoch msg
  [[ -n "${SELECTED_USER:-}" && -n "$tail_clean" ]] || return 1
  grep -Eiq "$re" <<<"$tail_clean" || return 1
  QUOTA_LOG_MATCH="true"
  rst_epoch=$(parse_reset_epoch_from_log "$tail_clean")
  mark_account_exhausted "$SELECTED_USER" "$rst_epoch"
  echo "[fm-agy-pool] Account '$SELECTED_USER' hit quota exhaustion; marked exhausted until ${rst_epoch:-default-window}." >&2
  msg=$(grep -Ei "$re" <<<"$tail_clean" | _fm_fqd_redact_tail | tail -n 3 || true)
  _fm_fqd_report_error_message "$SELECTED_USER" "$msg" "${IS_INTERACTIVE:-0}"
  return 0
}

_fm_fqd_error_callout() {
  (( ${_FM_FQD_CALLOUT_DONE:-0} == 1 )) && return 0
  _FM_FQD_CALLOUT_DONE=1
  [[ -n "${SELECTED_USER:-}" && -n "${RUN_LOG:-}" && -f "${RUN_LOG:-}" ]] || return 0
  [[ "${QUOTA_LOG_MATCH:-false}" != "true" && "${DRIFT_LOG_MATCH:-false}" != "true" ]] || return 0
  local ec="${EXIT_CODE:-1}"
  (( ec != 0 || ${IS_INTERACTIVE:-0} == 1 )) || [[ -n "${_FM_FQD_SIGNAL:-}" ]] || return 0
  local offset="${RUN_LOG_OFFSET:-0}"
  local err_extract=""
  if (( ${IS_INTERACTIVE:-0} == 1 )); then
    err_extract=$(tail -c +"$((offset + 1))" "$RUN_LOG" 2>/dev/null | head -c 262144 | _fm_fqd_sanitize_stream || true)
  else
    err_extract=$(tail -c +"$((offset + 1))" "$RUN_LOG" 2>/dev/null | tail -n 50 | _fm_fqd_sanitize_stream || true)
  fi
  [[ -n "$err_extract" ]] || return 0
  local dur=""
  if [[ -n "${LAUNCH_TS:-}" ]]; then
    dur=$(( $(now_epoch) - LAUNCH_TS ))
    (( dur < 1 )) && dur=1
  fi
  local report_msg="$err_extract"
  if (( ${IS_INTERACTIVE:-0} == 0 && ec != 0 )) && [[ "${dur:-999}" =~ ^[0-9]+$ ]] && (( dur <= SHORT_FAIL_SEC )); then
    local short_dir="${FM_AGY_SHORT_FAIL_DIR:-$(dirname "$USAGE_LOG")/agy-short-failures}"
    if mkdir -p "$short_dir" 2>/dev/null && [[ -w "$short_dir" ]]; then
      local sample_file=""
      sample_file="$short_dir/$(date -u +%Y%m%dT%H%M%SZ)-${SELECTED_USER}-$$.log"
      ( umask 027; printf '%s\n' "$err_extract" | _fm_fqd_redact_tail > "$sample_file" ) 2>/dev/null || true
      chmod 0640 "$sample_file" 2>/dev/null || true
      local -a _samples=()
      shopt -s nullglob
      _samples=("$short_dir"/*.log)
      shopt -u nullglob
      if (( ${#_samples[@]} > 20 )); then
        rm -f -- "${_samples[@]:0:${#_samples[@]}-20}" 2>/dev/null || true
      fi
    fi
    local normalized=""
    normalized=$(printf '%s\n' "$err_extract" | _fm_fqd_unwrap_anchored_tail || true)
    if [[ -n "$normalized" ]]; then
      report_msg="$normalized"
    fi
  fi
  _fm_fqd_report_error_message "$SELECTED_USER" "$report_msg" "${IS_INTERACTIVE:-0}"
}

# Serialize every live agy query (models and /usage) across all homes and tasks
# on this host under one flock file, enforcing PACING_SECONDS between queries on
# different accounts (same-account back-to-back queries are not gapped).
# The gap exists because one host and IP issuing the same command on several
# accounts at once risks Google banning those accounts.
run_live_agy_query() {
  local user="$1"
  shift
  local _LIVE_LOCK_IS_FQD=0 _LIVE_LOCK_DIR="$STATE_DIR"
  resolve_live_lock_dir
  local lockfile="$_LIVE_LOCK_DIR/live-query.lock" last_file="$_LIVE_LOCK_DIR/last-live-query"
  if (( _LIVE_LOCK_IS_FQD == 1 )) && [[ ! -f "$lockfile" || ! -w "$lockfile" || ! -f "$last_file" || ! -w "$last_file" ]]; then
    echo "[fm-agy-pool] Notice: FQD lock files '$lockfile' and '$last_file' must both exist and be writable; falling back to '$STATE_DIR'." >&2
    _LIVE_LOCK_IS_FQD=0
    lockfile="$STATE_DIR/live-query.lock"
    last_file="$STATE_DIR/last-live-query"
  fi
  if (( _LIVE_LOCK_IS_FQD == 0 )) && [[ ! -e "$lockfile" ]]; then
    : > "$lockfile" 2>/dev/null || true
    chmod 0644 "$lockfile" 2>/dev/null || true
  fi
  if [[ -e "$LIVE_LOCK_TIMEOUT_MARK" ]]; then
    echo "[fm-agy-pool] Notice: live-query.lock already timed out in this run; skipping live query for '$user'." >&2
    return 1
  fi
  local rc=0 err_buf=""
  err_buf=$(mktemp "${TMPDIR:-/tmp}/fm-agy-live-err.XXXXXX" 2>/dev/null || true)
  (
    if ! flock -x -w "$LIVE_LOCK_WAIT" 9; then
      echo "[fm-agy-pool] Notice: live-query.lock wait timed out after ${LIVE_LOCK_WAIT}s; skipping live query for '$user'." >&2
      : > "$LIVE_LOCK_TIMEOUT_MARK" 2>/dev/null || true
      exit 1
    fi
    local last_ts="" last_user="" now elapsed
    if [[ -f "$last_file" ]]; then
      IFS=$'\t' read -r last_ts last_user < "$last_file" || true
    fi
    if [[ -n "$last_user" && "$last_user" != "$user" && "$PACING_SECONDS" -gt 0 && "$last_ts" =~ ^[0-9]+$ ]]; then
      now=$(now_epoch)
      elapsed=$(( now - last_ts ))
      if (( elapsed >= 0 && elapsed < PACING_SECONDS )); then
        sleep "$(( PACING_SECONDS - elapsed ))"
      fi
    fi
    local qrc=0
    local -a cmd=(sudo -n -u "$user" -H "$AGY_BIN" "$@")
    if command -v timeout >/dev/null 2>&1 && (( LIVE_TIMEOUT > 0 )); then
      cmd=(timeout "$LIVE_TIMEOUT" "${cmd[@]}")
    fi
    if [[ -n "$err_buf" ]]; then
      "${cmd[@]}" </dev/null 2>"$err_buf" || qrc=$?
    else
      "${cmd[@]}" </dev/null 2>/dev/null || qrc=$?
    fi
    printf '%s\t%s\n' "$(now_epoch)" "$user" > "$last_file" 2>/dev/null || true
    if (( _LIVE_LOCK_IS_FQD == 0 )); then
      chmod 0644 "$last_file" 2>/dev/null || true
    fi
    exit "$qrc"
  ) 9>>"$lockfile" || rc=$?
  if (( rc != 0 )) && [[ -n "$err_buf" && -s "$err_buf" ]]; then
    local live_err=""
    live_err=$(_fm_fqd_sanitize_stream < "$err_buf" || true)
    if [[ -n "$live_err" ]] && grep -Eiq 'VALIDATION_REQUIRED|verify[[:space:]]+your[[:space:]]+account|please[[:space:]]+verify|verification_url|Eligibility check failed' <<<"$live_err"; then
      local live_norm=""
      live_norm=$(printf '%s\n' "$live_err" | _fm_fqd_unwrap_anchored_tail || true)
      _fm_fqd_report_error_message "$user" "${live_norm:-$live_err}" 0
    fi
  fi
  [[ -n "$err_buf" ]] && rm -f "$err_buf"
  return "$rc"
}

# --- Per-account model catalog cache (read-only queries + TTL refresh) ---

catalog_cache_status() {
  local cfile="$STATE_DIR/${1}.models.json" fetched="" count=0
  [[ -f "$cfile" ]] || { echo "missing"; return 0; }
  IFS='|' read -r fetched count < <(
    jq -r '[(.fetched_at // ""), ((.models // []) | if type == "array" then length else 0 end)] | map(tostring) | join("|")' "$cfile" 2>/dev/null || true
  ) || true
  if [[ ! "$fetched" =~ ^[0-9]+$ ]] || [[ ! "$count" =~ ^[0-9]+$ ]] || (( count == 0 )); then
    echo "missing"
  elif (( $(now_epoch) - fetched < MODELS_TTL )); then
    echo "fresh"
  else
    echo "stale"
  fi
}

catalog_has_model() {
  local cfile="$STATE_DIR/${1}.models.json"
  [[ -f "$cfile" ]] && jq -e --arg m "$2" '(.models // []) | index($m) != null' "$cfile" >/dev/null 2>&1
}

catalog_is_reserved() {
  local cfile="$STATE_DIR/${1}.models.json"
  [[ -f "$cfile" ]] && jq -e '(.models // []) | any(ascii_downcase | contains("neon"))' "$cfile" >/dev/null 2>&1
}

parse_agy_models_output() {
  tr -d '\r' | awk -F'\t' '{
    id = (NF >= 2) ? $1 : $0
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", id)
    if (id ~ /^[A-Za-z0-9][A-Za-z0-9._-]+$/ && tolower(id) !~ /^(error|warning|notice|fetching)$/ && !seen[id]++) print id
  }'
}

# Refresh one account's catalog only when absent or older than MODELS_TTL.
# Failed fetches keep any previous cache and return non-zero (uncertainty).
ensure_account_catalog() {
  local user="$1"
  [[ "$(catalog_cache_status "$user")" == "fresh" ]] && return 0

  local cfile="$STATE_DIR/${user}.models.json" tmp json
  if (( FQD_ACTIVE == 1 )) && [[ -n "${FQD_USER_MODELS[$user]:-}" ]]; then
    local -a fqd_parsed=()
    local _m
    IFS=',' read -r -a fqd_parsed <<<"${FQD_USER_MODELS[$user]}" || true
    if (( ${#fqd_parsed[@]} > 0 )); then
      local fqd_ts="${FQD_USER_FETCHED_EPOCH[$user]:-0}"
      if [[ ! "$fqd_ts" =~ ^[0-9]+$ ]] || (( fqd_ts <= 0 )); then
        fqd_ts=$(now_epoch)
      fi
      json=$(printf '%s\n' "${fqd_parsed[@]}" | grep -v '^$' | jq -R . | jq -s --arg u "$user" --argjson ts "$fqd_ts" '{user: $u, fetched_at: $ts, models: .}')
      tmp=$(mktemp "$STATE_DIR/.${user}.models.XXXXXX" 2>/dev/null || true)
      if [[ -n "$tmp" ]]; then
        printf '%s\n' "$json" > "$tmp"
        chmod 0644 "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$cfile" 2>/dev/null || { cat "$tmp" > "$cfile"; rm -f "$tmp"; }
      else
        printf '%s\n' "$json" > "$cfile"
      fi
      chmod 0644 "$cfile" 2>/dev/null || true
      return 0
    fi
  fi

  local raw_models rc=0
  raw_models=$(run_live_agy_query "$user" models) || rc=$?
  local -a parsed=()
  if (( rc == 0 )) && [[ -n "$raw_models" ]]; then
    mapfile -t parsed < <(parse_agy_models_output <<<"$raw_models")
  fi
  if (( rc == 0 && ${#parsed[@]} > 0 )); then
    json=$(printf '%s\n' "${parsed[@]}" | jq -R . | jq -s --arg u "$user" --argjson ts "$(now_epoch)" '{user: $u, fetched_at: $ts, models: .}')
    tmp=$(mktemp "$STATE_DIR/.${user}.models.XXXXXX" 2>/dev/null || true)
    if [[ -n "$tmp" ]]; then
      printf '%s\n' "$json" > "$tmp"
      chmod 0644 "$tmp" 2>/dev/null || true
      mv -f "$tmp" "$cfile" 2>/dev/null || { cat "$tmp" > "$cfile"; rm -f "$tmp"; }
    else
      printf '%s\n' "$json" > "$cfile"
    fi
    chmod 0644 "$cfile" 2>/dev/null || true
    return 0
  fi

  echo "[fm-agy-pool] Notice: model catalog fetch for '$user' failed or returned no models (exit $rc); catalog is uncertain (keeping any prior cache)." >&2
  return 1
}

# Per-(account, model) catalog-drift cooldown: never mutates <user>.models.json.
record_catalog_drift() {
  local user="$1" model="${2:-}"
  [[ -n "$model" && "$model" != "default" ]] || return 0
  (( DRIFT_COOLDOWN_SEC > 0 )) || return 0
  local dfile="$STATE_DIR/${user}.drift.json" now until tmp updated=""
  now=$(now_epoch)
  until=$(( now + DRIFT_COOLDOWN_SEC ))
  if [[ -f "$dfile" ]]; then
    updated=$(jq --arg m "$model" --argjson u "$until" --argjson now "$now" \
      'with_entries(select((.value | tonumber? // 0) > $now)) + {($m): $u}' "$dfile" 2>/dev/null || true)
  fi
  [[ -n "$updated" ]] || updated=$(jq -n --arg m "$model" --argjson u "$until" '{($m): $u}')
  tmp=$(mktemp "$STATE_DIR/.${user}.drift.XXXXXX" 2>/dev/null || true)
  if [[ -n "$tmp" ]]; then
    printf '%s\n' "$updated" > "$tmp"
    chmod 0644 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$dfile" 2>/dev/null || { cat "$tmp" > "$dfile"; rm -f "$tmp"; }
  else
    printf '%s\n' "$updated" > "$dfile"
  fi
  chmod 0644 "$dfile" 2>/dev/null || true
}

is_model_in_drift_cooldown() {
  local user="$1" model="${2:-}"
  [[ -n "$model" && "$model" != "default" ]] || return 1
  local dfile="$STATE_DIR/${user}.drift.json" until=0
  [[ -f "$dfile" ]] || return 1
  until=$(jq -r --arg m "$model" '.[$m] // 0' "$dfile" 2>/dev/null || echo 0)
  [[ "$until" =~ ^[0-9]+$ ]] && (( until > $(now_epoch) ))
}

active_drift_models() {
  local user="$1" dfile="$STATE_DIR/${1}.drift.json" now
  [[ -f "$dfile" ]] || return 0
  now=$(now_epoch)
  jq -r --argjson now "$now" 'to_entries | map(select((.value | tonumber? // 0) > $now) | "\(.key)(\(.value - $now)s)") | join(",")' "$dfile" 2>/dev/null || true
}

# A catalog that cannot be refreshed is uncertainty, not refusal: a caller that
# already targets an account (reuse or conversation affinity) may still use it.
is_user_allowed_for_model() {
  local user="$1" model="${2:-}"
  [[ -z "$model" || "$model" == "default" ]] && return 0
  if ensure_account_catalog "$user"; then
    catalog_has_model "$user" "$model" || return 1
  fi
  ! is_model_in_drift_cooldown "$user" "$model"
}

# --- Quota parse + live start/end/gate/manual recording ---

# Parse `agy -p /usage` output for a model group into:
#   min_pct|min_reset|weekly_pct|weekly_reset|five_hour_pct|five_hour_reset
parse_live_usage_output() {
  local group="${1:-Gemini Models}"
  tr -d '\r' | awk -F'\t' -v grp="$group" '
  BEGIN { min_pct = 999; min_reset = ""; count = 0; wk_pct = ""; wk_reset = ""; fh_pct = ""; fh_reset = "" }
  tolower($1) == tolower(grp) {
    label = tolower($2)
    pct = $3; gsub(/[^0-9]/, "", pct)
    reset = $4; gsub(/^[[:space:]]+|[[:space:]]+$/, "", reset)
    if (pct != "") {
      pct_val = pct + 0; count++
      if (pct_val < min_pct) { min_pct = pct_val; min_reset = reset }
      if (label ~ /weekly/) { wk_pct = pct_val; wk_reset = reset }
      else if (label ~ /five[[:space:]_-]*hour/) { fh_pct = pct_val; fh_reset = reset }
    }
  }
  END {
    if (count > 0 && min_pct != 999) printf "%s|%s|%s|%s|%s|%s\n", min_pct, min_reset, wk_pct, wk_reset, fh_pct, fh_reset
    else exit 1
  }'
}

query_live_usage_detail() {
  local user="$1" group="${2:-Gemini Models}" verbose="${3:-false}" raw_output parsed
  raw_output=$(run_live_agy_query "$user" -p /usage || true)
  [[ -n "$raw_output" ]] || return 1
  parsed=$(parse_live_usage_output "$group" <<<"$raw_output") || return 1
  if [[ "$verbose" == "true" ]]; then
    awk -F'\t' -v grp="$group" 'tolower($1) == tolower(grp)' <<<"$raw_output" || true
  fi
  printf '%s\n' "$parsed"
}

log_usage_event() {
  local event="$1" account="$2" group="$3" min_pct="$4" reset="$5" wk_pct="$6" wk_reset="$7" fh_pct="$8" fh_reset="$9" decision="${10:-}" source="${11:-}"
  [[ -d "$(dirname "$USAGE_LOG")" ]] || return 0
  local pct_val="null" wk_val="null" fh_val="null"
  [[ "$min_pct" =~ ^[0-9]+$ ]] && pct_val="$min_pct"
  [[ "$wk_pct" =~ ^[0-9]+$ ]] && wk_val="$wk_pct"
  [[ "$fh_pct" =~ ^[0-9]+$ ]] && fh_val="$fh_pct"
  jq -nc \
    --arg ts "$(date -Iseconds)" --arg user "$account" \
    --arg model "${ROUTE_MODEL:-default}" --arg task "${FM_TASK_ID:-}" \
    --arg ev "$event" --arg grp "$group" --arg dec "$decision" --arg src "$source" \
    --arg reset "${reset:-}" --arg wr "${wk_reset:-}" --arg fr "${fh_reset:-}" \
    --argjson pct "$pct_val" --argjson wp "$wk_val" --argjson fp "$fh_val" \
    '{ts: $ts, provider: "google-ai-pro-direct", user: $user, model: $model, task: $task, event: $ev, group: $grp, gemini_min_pct: $pct, reset: $reset, weekly_pct: $wp, weekly_reset: $wr, five_hour_pct: $fp, five_hour_reset: $fr}
     + (if $dec != "" then {decision: $dec} else {} end)
     + (if $src != "" then {source: $src} else {} end)' \
    >> "$USAGE_LOG" 2>/dev/null || true
}

# Single owner for querying live /usage, persisting quota state, marking low
# accounts exhausted, and appending the JSONL record. Sets _LIVE_PCT and
# _LIVE_RESET. Modes:
#   gate   - log usage_check start/skip/unknown; return 2 when <= floor
#   start  - log usage_check start/skip/unknown; return 2 when <= floor (reuse)
#   end    - log quota_end (post-task reading)
#   manual - print verbose lines + "<pct> <reset>", log usage_check manual;
#            return 1 on query failure
record_live_quota() {
  local mode="$1" user="$2" group="${3:-Gemini Models}" verbose="false"
  [[ "$mode" == "manual" ]] && verbose="true"
  _LIVE_PCT="" _LIVE_RESET=""

  local raw detail wk_pct="" wk_reset="" fh_pct="" fh_reset=""
  if ! raw=$(query_live_usage_detail "$user" "$group" "$verbose"); then
    case "$mode" in
      manual) return 1 ;;
      end)    log_usage_event "quota_end" "$user" "$group" "" "" "" "" "" "" ;;
      *)      log_usage_event "usage_check" "$user" "$group" "" "" "" "" "" "" "unknown" ;;
    esac
    return 0
  fi

  if [[ "$mode" == "manual" ]]; then
    local line_count
    line_count=$(wc -l <<<"$raw")
    if (( line_count > 1 )); then
      head -n $(( line_count - 1 )) <<<"$raw"
    fi
    detail=$(tail -n 1 <<<"$raw")
  else
    detail="$raw"
  fi

  IFS='|' read -r _LIVE_PCT _LIVE_RESET wk_pct wk_reset fh_pct fh_reset <<<"$detail" || true
  if [[ "$mode" == "manual" ]]; then
    printf '%s %s\n' "$_LIVE_PCT" "$_LIVE_RESET"
  fi

  local rst_epoch=0 low=0
  if [[ "$_LIVE_PCT" =~ ^[0-9]+$ ]]; then
    rst_epoch=$(reset_to_epoch "$_LIVE_RESET")
    save_account_quota "$user" "$group" "$_LIVE_PCT" "$_LIVE_RESET" "$wk_pct" "$wk_reset" "$fh_pct" "$fh_reset" "$rst_epoch"
    if (( _LIVE_PCT <= MIN_REMAINING_PCT )); then
      low=1
      mark_account_exhausted "$user" "$rst_epoch"
    elif account_verification_blocked "$user"; then
      # A live check that answered above the floor proves the block is gone.
      clear_account_holds "$user"
      write_state_file "$user" 0 0 0 "$DEFAULT_BUDGET_SEC" false
    fi
  fi

  case "$mode" in
    end)    log_usage_event "quota_end" "$user" "$group" "$_LIVE_PCT" "$_LIVE_RESET" "$wk_pct" "$wk_reset" "$fh_pct" "$fh_reset" ;;
    manual) log_usage_event "usage_check" "$user" "$group" "$_LIVE_PCT" "$_LIVE_RESET" "$wk_pct" "$wk_reset" "$fh_pct" "$fh_reset" "manual" ;;
    start|gate)
      if (( low == 1 )); then
        log_usage_event "usage_check" "$user" "$group" "$_LIVE_PCT" "$_LIVE_RESET" "$wk_pct" "$wk_reset" "$fh_pct" "$fh_reset" "skip"
        return 2
      fi
      log_usage_event "usage_check" "$user" "$group" "$_LIVE_PCT" "$_LIVE_RESET" "$wk_pct" "$wk_reset" "$fh_pct" "$fh_reset" "start"
      ;;
  esac
  return 0
}

# Check quota for (mode, user, group) using FQD snapshot when active, else live.
# Never stamps state.json checked_at=now from an FQD reading.
check_account_quota() {
  local mode="$1" user="$2" group="${3:-Gemini Models}"
  _LIVE_INELIGIBLE=0
  _LIVE_UNKNOWN=0
  if (( FQD_ACTIVE == 0 )) || [[ "$mode" != "gate" && "$mode" != "start" ]]; then
    if [[ "$mode" == "gate" || "$mode" == "start" ]] && is_fqd_ineligible "$user"; then
      _LIVE_INELIGIBLE=1
      return 2
    fi
    record_live_quota "$mode" "$user" "$group"
    return $?
  fi

  _LIVE_PCT="" _LIVE_RESET=""
  if account_marked_exhausted "$user"; then
    log_usage_event "usage_check" "$user" "$group" "" "" "" "" "" "" "skip" "fqd"
    return 2
  fi

  if fqd_covers "$user" "$group"; then
    local f_info="${FQD_GROUP_DATA["$user|$group"]:-}"
    local f_exh=0 f_min="" f_mr="" f_wk="" f_wr="" f_fh="" f_fr=""
    IFS='|' read -r f_exh f_min f_mr f_wk f_wr f_fh f_fr _ <<<"$f_info" || true
    local f_elig="${FQD_USER_ELIGIBLE[$user]:-0}"
    local f_ca="${FQD_USER_FETCHED_EPOCH[$user]:-0}"

    local min_pct="$f_min" min_reset="$f_mr"
    local l_pct="" l_rst_at=0 l_exh=false l_ca=0 l_rst=""
    IFS='|' read -r l_pct l_rst_at l_exh l_ca l_rst < <(get_local_state_quota_detail "$user" "$group") || true
    if [[ "$l_pct" =~ ^[0-9]+$ ]] && (( l_ca > f_ca )); then
      min_pct="$l_pct"
      min_reset="$l_rst"
    fi

    if [[ "$f_exh" == "1" ]] || { [[ "$min_pct" =~ ^[0-9]+$ ]] && (( min_pct <= MIN_REMAINING_PCT )); }; then
      local rst_epoch
      rst_epoch=$(reset_to_epoch "$min_reset")
      mark_account_exhausted "$user" "$rst_epoch"
      _LIVE_PCT="${min_pct:-0}"
      _LIVE_RESET="${min_reset:-}"
      log_usage_event "usage_check" "$user" "$group" "$min_pct" "$min_reset" "$f_wk" "$f_wr" "$f_fh" "$f_fr" "skip" "fqd"
      return 2
    fi
    if [[ "$f_elig" != "1" ]]; then
      _LIVE_INELIGIBLE=1
      _LIVE_PCT="${min_pct:-0}"
      _LIVE_RESET="${min_reset:-}"
      log_usage_event "usage_check" "$user" "$group" "$min_pct" "$min_reset" "$f_wk" "$f_wr" "$f_fh" "$f_fr" "skip" "fqd"
      return 2
    fi

    _LIVE_PCT="$min_pct"
    _LIVE_RESET="$min_reset"
    log_usage_event "usage_check" "$user" "$group" "$min_pct" "$min_reset" "$f_wk" "$f_wr" "$f_fh" "$f_fr" "start" "fqd"
    return 0
  fi

  local c_pct="" c_rst=""
  IFS='|' read -r c_pct _ _ _ c_rst < <(get_local_state_quota_detail "$user" "$group") || true
  if [[ "$c_pct" =~ ^[0-9]+$ ]]; then
    _LIVE_PCT="$c_pct"
    _LIVE_RESET="$c_rst"
    if (( c_pct <= MIN_REMAINING_PCT )); then
      log_usage_event "usage_check" "$user" "$group" "$c_pct" "$c_rst" "" "" "" "" "skip" "fqd_missing"
      return 2
    fi
    log_usage_event "usage_check" "$user" "$group" "$c_pct" "$c_rst" "" "" "" "" "start" "fqd_missing"
    return 0
  fi
  _LIVE_UNKNOWN=1
  FQD_UNKNOWN_SKIPPED=1
  _LIVE_PCT=""
  _LIVE_RESET=""
  log_usage_event "usage_check" "$user" "$group" "" "" "" "" "" "" "skip" "fqd_missing"
  return 2
}

quota_skip_detail() {
  if (( ${_LIVE_INELIGIBLE:-0} == 1 )); then
    printf 'is ineligible per FQD (status/hold/cooldown)'
  elif (( ${_LIVE_UNKNOWN:-0} == 1 )); then
    printf 'has no FQD or cached quota reading'
  else
    printf '%squota is %s%% (floor=%s%%), exhausted until %s' "${1:-}" "$_LIVE_PCT" "$MIN_REMAINING_PCT" "$_LIVE_RESET"
  fi
}

# Evaluate one candidate account for model support (refreshing stale/missing
# catalog once) and live /usage check (once). Returns 0 on accept, 2 if deferred
# as reserved, 1 otherwise. Uses caller-scoped _EVAL_PICKED _EVAL_LIVE_PCT
# _CHECKED_MODELS _CHECKED_USAGE _DEFERRED_RESERVED.
evaluate_candidate_account() {
  local u="$1" model="$2" group="$3" allow_reserved="$4"
  _EVAL_PICKED="" _EVAL_LIVE_PCT=""
  local want_neon=0
  is_neon_model "$model" && want_neon=1

  case " $_CHECKED_USAGE " in *" $u "*) return 1 ;; esac
  id "$u" >/dev/null 2>&1 || return 1
  is_authenticated "$u" || return 1
  is_user_exhausted "$u" && return 1
  account_in_start_cooldown "$u" && return 1
  is_fqd_ineligible "$u" && return 1

  local last_pct="" last_exh=false
  IFS='|' read -r last_pct _ last_exh < <(get_effective_quota_reading "$u" "$group") || true
  [[ "$last_exh" == "true" ]] && return 1
  if (( FQD_ACTIVE == 0 )) && [[ "$last_pct" =~ ^[0-9]+$ ]] && (( last_pct <= MIN_REMAINING_PCT )); then
    return 1
  fi

  local catalog_ok=1
  case " $_CHECKED_MODELS " in
    *" $u "*) [[ "$(catalog_cache_status "$u")" != "missing" ]] || catalog_ok=0 ;;
    *)
      _CHECKED_MODELS="$_CHECKED_MODELS $u"
      ensure_account_catalog "$u" || catalog_ok=0
      ;;
  esac
  (( catalog_ok == 1 )) || return 1

  if (( want_neon == 0 && allow_reserved == 0 )) && catalog_is_reserved "$u"; then
    case " $_DEFERRED_RESERVED " in *" $u "*) ;; *) _DEFERRED_RESERVED="$_DEFERRED_RESERVED $u" ;; esac
    return 2
  fi

  if [[ -n "$model" && "$model" != "default" ]]; then
    catalog_has_model "$u" "$model" || return 1
    if is_model_in_drift_cooldown "$u" "$model"; then
      return 1
    fi
  fi

  _CHECKED_USAGE="$_CHECKED_USAGE $u"
  local lrc=0
  check_account_quota gate "$u" "$group" || lrc=$?
  if (( lrc == 2 )); then
    echo "[fm-agy-pool] Account '$u' $(quota_skip_detail 'live '); skipping to next account." >&2
    return 1
  fi
  _EVAL_PICKED="$u"
  _EVAL_LIVE_PCT="$_LIVE_PCT"
  return 0
}

# Order accounts: idle accounts first (sticky first, then known quota descending,
# then unknown in config order), then in-use accounts (known quota descending, then unknown).
sort_candidates_by_quota() {
  local group="$1" sticky="$2"
  shift 2
  local -a rows=()
  local idx=0 u pct key load
  for u in "$@"; do
    idx=$(( idx + 1 ))
    load=$(account_load "$u")
    IFS='|' read -r pct _ _ < <(get_effective_quota_reading "$u" "$group") || true
    if (( FQD_ACTIVE == 1 )) && ! fqd_covers "$u" "$group"; then
      [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
      if (( load >= 1 )); then key=$(( 500 + pct )); else key=$(( 5000 + pct )); fi
    elif (( load >= 1 )); then
      if [[ "$pct" =~ ^[0-9]+$ ]]; then
        key=$(( 1000 + pct ))
      else
        key=500
      fi
    elif [[ "$u" == "$sticky" ]]; then
      key=20000
    elif [[ "$pct" =~ ^[0-9]+$ ]]; then
      key=$(( 10000 + pct ))
    else
      key=5000
    fi
    rows+=("$(printf '%06d\t%06d\t%s\n' "$key" "$idx" "$u")")
  done
  if (( ${#rows[@]} > 0 )); then
    printf '%s\n' "${rows[@]}" | sort -t$'\t' -k1,1nr -k2,2n | cut -f3
  fi
}

try_candidate_pool() {
  local model="$1" group="$2" sticky="$3" allow_reserved="$4"
  shift 4
  (( $# > 0 )) || return 1
  local -a ordered=()
  mapfile -t ordered < <(sort_candidates_by_quota "$group" "$sticky" "$@")
  local u rc
  for u in ${ordered[@]+"${ordered[@]}"}; do
    rc=0
    evaluate_candidate_account "$u" "$model" "$group" "$allow_reserved" || rc=$?
    if (( rc == 0 )) && [[ -n "$_EVAL_PICKED" ]]; then
      printf '%s|%s\n' "$_EVAL_PICKED" "$_EVAL_LIVE_PCT"
      return 0
    fi
  done
  return 1
}

pick_sticky_user() {
  local model="${1:-}" explicit_user="${2:-${FM_AGY_USER:-}}" group
  group=$(model_usage_group "$model")

  if [[ -n "$explicit_user" ]]; then
    if ! id "$explicit_user" >/dev/null 2>&1; then
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' does not exist." >&2
      return 1
    fi
    if ! is_authenticated "$explicit_user"; then
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' is not authenticated." >&2
      return 1
    fi
    if is_user_exhausted "$explicit_user"; then
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' is marked exhausted for model '${model:-default}'." >&2
      return 1
    fi
    if is_fqd_ineligible "$explicit_user"; then
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' is ineligible per FQD (status/hold/cooldown)." >&2
      return 1
    fi
    if [[ -n "$model" && "$model" != "default" ]] && ensure_account_catalog "$explicit_user"; then
      if ! catalog_has_model "$explicit_user" "$model"; then
        echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' catalog does not list model '$model'." >&2
        return 1
      fi
    fi
    if [[ -n "$model" && "$model" != "default" ]] && is_model_in_drift_cooldown "$explicit_user" "$model"; then
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' is in catalog-drift cooldown for model '$model'." >&2
      return 1
    fi
    local lrc=0
    check_account_quota gate "$explicit_user" "$group" || lrc=$?
    if (( lrc == 2 )); then
      (( _LIVE_UNKNOWN == 1 )) && return 76
      echo "[fm-agy-pool] ERROR: Requested user '$explicit_user' $(quota_skip_detail)." >&2
      return 1
    fi
    printf '%s|%s\n' "$explicit_user" "$_LIVE_PCT"
    return 0
  fi

  local sticky want_neon=0
  sticky=$(get_sticky_user)
  is_neon_model "$model" && want_neon=1

  local _CHECKED_MODELS="" _CHECKED_USAGE="" _DEFERRED_RESERVED="" _EVAL_PICKED="" _EVAL_LIVE_PCT=""
  local -a tier1_pool=() known_reserved=()
  local u cstat cap_skipped=0
  for u in "${GPRO_USERS[@]}"; do
    cstat=$(catalog_cache_status "$u")
    if [[ "$cstat" == "fresh" && -n "$model" && "$model" != "default" ]]; then
      catalog_has_model "$u" "$model" || continue
    fi
    if (( want_neon == 0 )) && [[ "$cstat" != "missing" ]] && catalog_is_reserved "$u"; then
      known_reserved+=("$u")
    elif ! pool_room "$u" "$model"; then
      cap_skipped=1
    else
      tier1_pool+=("$u")
    fi
  done

  if try_candidate_pool "$model" "$group" "$sticky" "$want_neon" ${tier1_pool[@]+"${tier1_pool[@]}"}; then
    return 0
  fi
  (( FQD_UNKNOWN_SKIPPED == 1 )) && return 76

  # Neon accounts take other models only when no other account can serve the
  # call, never because Hydrogen accounts hit a capacity limit.
  if (( want_neon == 0 && cap_skipped == 0 )); then
    local -a tier2_pool=()
    local d
    for d in ${known_reserved[@]+"${known_reserved[@]}"} $_DEFERRED_RESERVED; do
      [[ -n "$d" ]] || continue
      pool_room "$d" "$model" || continue
      list_contains "$d" ${tier2_pool[@]+"${tier2_pool[@]}"} || tier2_pool+=("$d")
    done
    if try_candidate_pool "$model" "$group" "$sticky" 1 ${tier2_pool[@]+"${tier2_pool[@]}"}; then
      return 0
    fi
  fi

  (( FQD_UNKNOWN_SKIPPED == 1 )) && return 76
  return 1
}

# Per-account live process count and family/room helpers (no network).
SELECTION_SNAPSHOT=0
declare -A SELECTION_LOAD=() SELECTION_FAMILY=()

selection_snapshot_begin() {
  (( SELECTION_SNAPSHOT == 0 )) || return 0
  local u
  SELECTION_SNAPSHOT=1
  for u in "${GPRO_USERS[@]}"; do
    SELECTION_LOAD["$u"]=$(_account_load_live "$u")
    SELECTION_FAMILY["$u"]=$(_account_family_live "$u")
  done
}

account_load() {
  if (( SELECTION_SNAPSHOT )) && [[ -n "${1:-}" && -n "${SELECTION_LOAD[$1]+set}" ]]; then
    printf '%s\n' "${SELECTION_LOAD[$1]}"
    return 0
  fi
  _account_load_live "$1"
}

_account_load_live() {
  local out="" rc=0
  out=$("${FM_AGY_PGREP:-pgrep}" -c -u "$1" -x agy 2>/dev/null) || rc=$?
  if [[ "$out" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$out"
  elif (( rc == 0 )); then
    printf '1\n'
  else
    printf '0\n'
  fi
}

account_family() {
  if (( SELECTION_SNAPSHOT )) && [[ -n "${1:-}" && -n "${SELECTION_FAMILY[$1]+set}" ]]; then
    printf '%s\n' "${SELECTION_FAMILY[$1]}"
    return 0
  fi
  _account_family_live "$1"
}

_account_family_live() {
  local cstat
  cstat=$(catalog_cache_status "$1")
  if [[ "$cstat" == "missing" ]]; then
    printf 'unknown\n'
  elif catalog_is_reserved "$1"; then
    printf 'neon\n'
  else
    printf 'hydrogen\n'
  fi
}

in_family() {
  local afam
  afam=$(account_family "$1")
  [[ "$afam" == "$2" || "$afam" == "unknown" ]]
}

model_family() {
  if is_neon_model "${1:-}"; then printf 'neon\n'; else printf 'hydrogen\n'; fi
}

family_limit() {
  case "${1:-hydrogen}" in
    neon) printf '%s\n' "$NEON_ACCOUNTS" ;;
    *)    printf '%s\n' "$HYDROGEN_ACCOUNTS" ;;
  esac
}

find_active_pool_users() {
  local fam="${1:-}"
  local -a active=()
  local u load
  for u in "${GPRO_USERS[@]}"; do
    if [[ -n "$fam" ]] && ! in_family "$u" "$fam"; then
      continue
    fi
    load=$(account_load "$u")
    if (( load >= 1 )); then
      active+=("$u")
    fi
  done
  if (( ${#active[@]} > 0 )); then
    printf '%s\n' "${active[@]}"
  fi
}

POOL_ROOM_DETAIL=""
pool_room() {
  local target="${1:-}" model="${2:-}"
  POOL_ROOM_DETAIL=""
  local call_fam fam limit
  call_fam=$(model_family "$model")
  if [[ -n "$target" ]]; then
    fam=$(account_family "$target")
    [[ "$fam" == "unknown" ]] && fam="$call_fam"
  else
    fam="$call_fam"
  fi
  limit=$(family_limit "$fam")

  local -a active=() fam_loads=()
  local u load in_use=0 target_load=0
  for u in "${GPRO_USERS[@]}"; do
    in_family "$u" "$fam" || continue
    load=$(account_load "$u")
    if (( load >= 1 )); then
      in_use=$(( in_use + 1 ))
      active+=("$u")
      fam_loads+=("${u}=${load}/${AGENTS_PER_ACCOUNT}")
    fi
    [[ "$u" == "$target" ]] && target_load="$load"
  done

  if [[ -n "$target" ]]; then
    if ! list_contains "$target" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"}; then
      target_load=$(account_load "$target")
    fi
    if (( target_load < AGENTS_PER_ACCOUNT )) && (( target_load >= 1 || in_use < limit )); then
      return 0
    fi
    if (( ${#fam_loads[@]} == 0 )); then
      fam_loads=("${target}=${target_load}/${AGENTS_PER_ACCOUNT}")
    elif ! list_contains "$target" ${active[@]+"${active[@]}"}; then
      fam_loads+=("${target}=${target_load}/${AGENTS_PER_ACCOUNT}")
    fi
  else
    for u in "${GPRO_USERS[@]}"; do
      in_family "$u" "$fam" || continue
      load=$(account_load "$u")
      if (( load < AGENTS_PER_ACCOUNT )) && (( load >= 1 || in_use < limit )); then
        return 0
      fi
    done
  fi

  local list_str="${fam_loads[*]:-none}"
  POOL_ROOM_DETAIL="$fam accounts ${list_str}; cap is $limit (FM_AGY_MAX_ACTIVE) $fam accounts and $AGENTS_PER_ACCOUNT (FM_AGY_AGENTS_PER_ACCOUNT) agents per account in $LIMITS_CONF"
  return 75
}

# --- Subcommands (--usage, --status, --reset, --release, --check-*) ---

cmd_usage() {
  local target="${1:-}"
  if [[ -z "$target" ]]; then
    echo "[fm-agy-pool] ERROR: --usage requires an account argument (e.g. --usage <account>)." >&2
    exit 1
  fi
  local fam limit
  fam=$(account_family "$target")
  [[ "$fam" == "unknown" ]] && fam="hydrogen"
  limit=$(family_limit "$fam")
  local -a active_users=()
  mapfile -t active_users < <(find_active_pool_users "$fam")
  if ! list_contains "$target" ${active_users[@]+"${active_users[@]}"} && (( ${#active_users[@]} >= limit )); then
    echo "[fm-agy-pool] ERROR: Another pool account ('${active_users[0]}') is currently active; refusing live usage check for '$target' (${#active_users[@]} pool accounts active, cap is $limit (FM_AGY_MAX_ACTIVE))." >&2
    exit 75
  fi
  if ! record_live_quota manual "$target" "Gemini Models"; then
    echo "[fm-agy-pool] ERROR: Failed to query live usage for '$target'." >&2
    exit 1
  fi
  exit 0
}

cmd_status() {
  printf "limits: %s hydrogen and %s neon accounts in use at once, %s agents per account (%s)\n" \
    "$HYDROGEN_ACCOUNTS" "$NEON_ACCOUNTS" "$AGENTS_PER_ACCOUNT" "$LIMITS_CONF"
  printf "%-11s %-14s %-16s %-22s %-26s %-18s %-8s %s\n" "ACCOUNT" "STATUS" "REMAINING" "RESET_AT" "CHECKED_AT" "CATALOG_TIER" "AGENTS" "DRIFT_COOLDOWN"
  local u
  for u in "${GPRO_USERS[@]}"; do
    local auth="PENDING_LOGIN"
    id "$u" >/dev/null 2>&1 || auth="MISSING_USER"
    [[ "$auth" == "PENDING_LOGIN" ]] && is_authenticated "$u" && auth="READY"

    local pct="unknown" rst_str="unknown" chk_ts="unknown"
    if [[ -f "$USAGE_LOG" ]]; then
      local p="" r="" t=""
      IFS='|' read -r p r t < <(
        jq -R -r --arg u "$u" \
          'fromjson? // empty | select(.user == $u and (.event == "usage_check" or .event == "quota_end")) | [(.gemini_min_pct // ""), (.reset // ""), (.ts // "")] | map(tostring) | join("|")' \
          "$USAGE_LOG" 2>/dev/null | tail -n 1 || true
      ) || true
      [[ -n "$r" ]] && rst_str="$r"
      [[ -n "$t" ]] && chk_ts="$t"
      if [[ "$p" =~ ^[0-9]+$ ]]; then
        if (( p <= MIN_REMAINING_PCT )); then pct="${p}% (skip)"; else pct="${p}%"; fi
      fi
    fi

    local tier="unknown" cstat
    cstat=$(catalog_cache_status "$u")
    if [[ "$cstat" != "missing" ]]; then
      if catalog_is_reserved "$u"; then tier="reserved (neon)"; else tier="standard"; fi
      [[ "$cstat" == "stale" ]] && tier="$tier,stale"
    fi

    local load drift
    load=$(account_load "$u")
    drift=$(active_drift_models "$u")
    [[ -n "$drift" ]] || drift="none"
    printf "%-11s %-14s %-16s %-22s %-26s %-18s %-8s %s\n" "$u" "$auth" "$pct" "$rst_str" "$chk_ts" "$tier" "${load}/${AGENTS_PER_ACCOUNT}" "$drift"
  done
  exit 0
}

# Parse reset time from agy log tail ("Resets in 2h48m0s" or "Resets at <ts>").
parse_reset_epoch_from_log() {
  local text="${1:-}" now rst_epoch=0
  now=$(now_epoch)

  local dur_line
  dur_line=$(grep -Eio 'resets?[[:space:]]+in[[:space:]]+[0-9]+[[:space:]]*[dhms]([[:space:]]*[0-9]+[[:space:]]*[dhms])*' <<<"$text" | tail -n 1 || true)
  if [[ -n "$dur_line" ]]; then
    local total_sec
    total_sec=$(awk '{
      s = tolower($0); sub(/^.*resets?[[:space:]]+in[[:space:]]+/, "", s); total = 0
      while (match(s, /^[[:space:]]*[0-9]+[[:space:]]*[dhms]/)) {
        tok = substr(s, RSTART, RLENGTH); unit = substr(tok, length(tok), 1)
        val = tok; gsub(/[^0-9]/, "", val); val += 0
        if (unit == "d") total += val * 86400
        else if (unit == "h") total += val * 3600
        else if (unit == "m") total += val * 60
        else if (unit == "s") total += val
        s = substr(s, RSTART + RLENGTH)
      }
      print total
    }' <<<"$dur_line")
    if [[ "$total_sec" =~ ^[0-9]+$ ]] && (( total_sec > 0 )); then
      echo $(( now + total_sec ))
      return 0
    fi
  fi

  local ts_line ts_val
  ts_line=$(grep -Eio '(resets?[[:space:]]+at|until)[[:space:]]+[^[:space:]]+' <<<"$text" | tail -n 1 || true)
  if [[ -n "$ts_line" ]]; then
    ts_val=$(sed -E 's/^(resets?[[:space:]]+at|until)[[:space:]]+//I; s/[.,;]+$//' <<<"$ts_line")
    rst_epoch=$(date -d "$ts_val" +%s 2>/dev/null || echo 0)
    if [[ "$rst_epoch" =~ ^[0-9]+$ ]] && (( rst_epoch > now )); then
      echo "$rst_epoch"
      return 0
    fi
  fi

  echo 0
}

# Resolve a pool account from an account name or a task id (the task's
# recorded pool account); prints nothing and returns 1 when neither matches.
resolve_pool_account() {
  local ref="${1:-}" cand=""
  [[ -n "$ref" ]] || return 1
  if list_contains "$ref" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"}; then
    printf '%s\n' "$ref"
    return 0
  fi
  if [[ "$ref" =~ ^[A-Za-z0-9._-]+$ && -f "$STATE_DIR/task-${ref}.user" ]]; then
    cand=$(head -n 1 "$STATE_DIR/task-${ref}.user" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -n "$cand" ]] && list_contains "$cand" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"}; then
      printf '%s\n' "$cand"
      return 0
    fi
  fi
  return 1
}

# --mark-exhausted <account> --verification: hold a verification-blocked account
# out of rotation until --clear-exhausted lifts it.
cmd_mark_exhausted() {
  local user="${1:-}"
  if [[ $# -ne 2 || "$2" != --verification ]]; then
    echo "[fm-agy-pool] ERROR: usage: --mark-exhausted <account> --verification" >&2
    exit 1
  fi
  list_contains "$user" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"} || { echo "[fm-agy-pool] ERROR: '$user' is not a pool account." >&2; exit 1; }
  mark_account_exhausted "$user" 0 verification
  echo "[fm-agy-pool] Marked '$user' exhausted (verification block; held until cleared)."
  exit 0
}

# --clear-exhausted <account>: explicit clear of exhaustion, verification block and start cooldown.
cmd_clear_exhausted() {
  local user="${1:-}"
  list_contains "$user" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"} || { echo "[fm-agy-pool] ERROR: '$user' is not a pool account." >&2; exit 1; }
  clear_account_holds "$user"
  write_state_file "$user" 0 0 0 "$DEFAULT_BUDGET_SEC" false
  echo "[fm-agy-pool] Cleared exhaustion and holds for '$user'."
  exit 0
}

# --record-start-failure <task|account>: a worker failed to start on the account.
cmd_record_start_failure() {
  local user
  user=$(resolve_pool_account "${1:-}") || exit 0
  record_start_failure "$user" || true
  exit 0
}

# --check-account <account> [<model>]: read-only spawn gate for a named account.
cmd_check_account() {
  local user="${1:-}" model="${2:-${FM_AGY_POOL_MODEL:-}}"
  if [[ -z "$user" ]]; then
    echo "[fm-agy-pool] ERROR: --check-account requires an account argument." >&2
    exit 1
  fi
  if ! list_contains "$user" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"}; then
    echo "[fm-agy-pool] ERROR: '$user' is not an account in $POOL_CONF (pool accounts: ${GPRO_USERS[*]:-none})." >&2
    exit 1
  fi
  if ! id "$user" >/dev/null 2>&1; then
    echo "[fm-agy-pool] ERROR: pool account '$user' does not exist as a Linux user." >&2
    exit 1
  fi
  if ! is_authenticated "$user"; then
    echo "[fm-agy-pool] ERROR: pool account '$user' is not authenticated (no agy sign-in token)." >&2
    exit 1
  fi
  if [[ -n "$model" && "$model" != "default" ]]; then
    local cstat
    cstat=$(catalog_cache_status "$user")
    if [[ "$cstat" == "fresh" ]]; then
      if ! catalog_has_model "$user" "$model"; then
        echo "[fm-agy-pool] ERROR: pool account '$user' cached catalog does not list model '$model'." >&2
        exit 1
      fi
    else
      echo "[fm-agy-pool] Notice: model catalog for pool account '$user' is unknown ($cstat); allowing model '$model' unvalidated." >&2
    fi
  fi
  if account_marked_exhausted "$user"; then
    echo "[fm-agy-pool] ERROR: pool account '$user' is marked exhausted for model '${model:-default}'." >&2
    exit 1
  fi
  printf '%s\n' "$user"
  exit 0
}

# --check-model <model> [<account>]: read-only spawn-time model probe.
cmd_check_model() {
  local model="${1:-}" user="${2:-}"
  [[ -z "$model" || "$model" == "default" ]] && exit 0
  if [[ -n "$user" ]]; then
    local cstat
    cstat=$(catalog_cache_status "$user")
    if [[ "$cstat" == "fresh" ]]; then
      catalog_has_model "$user" "$model" && exit 0
      echo "[fm-agy-pool] ERROR: agy model '$model' is not listed in pool account '$user' cached catalog; choose a listed id or omit --model." >&2
      exit 1
    fi
    echo "[fm-agy-pool] Notice: model catalog for pool account '$user' is unknown ($cstat); allowing '--model $model' unvalidated." >&2
    exit 0
  fi

  if (( ${#GPRO_USERS[@]} == 0 )); then
    echo "[fm-agy-pool] Notice: no pool accounts configured; allowing '--model $model' unvalidated." >&2
    exit 0
  fi

  local u cstat found_fresh=0 has_unknown=0
  for u in "${GPRO_USERS[@]}"; do
    cstat=$(catalog_cache_status "$u")
    if [[ "$cstat" == "fresh" ]]; then
      if catalog_has_model "$u" "$model"; then
        found_fresh=1
        break
      fi
    else
      has_unknown=1
    fi
  done
  (( found_fresh == 1 )) && exit 0
  if (( has_unknown == 1 )); then
    echo "[fm-agy-pool] Notice: cached model catalog is unknown for one or more pool accounts; allowing '--model $model' unvalidated." >&2
    exit 0
  fi
  echo "[fm-agy-pool] ERROR: agy model '$model' is not listed in any pool account's cached catalog; choose a listed id or omit --model." >&2
  exit 1
}

# --check-capacity [<account> [<model>]]: read-only spawn-time capacity gate.
cmd_check_capacity() {
  pool_room "${1:-}" "${2:-}" && exit 0
  echo "[fm-agy-pool] ERROR: pool at capacity: $POOL_ROOM_DETAIL. Retry once a pool worker finishes or exits." >&2
  exit 75
}

# --release <task>: end pool-owned agy descendants of operator launchers for <task>.
# No lease or starttime check: the 5 s TERM-to-KILL window makes pid reuse irrelevant in practice.
cmd_release() {
  local task="${1:-}"
  if [[ ! "$task" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "[fm-agy-pool] ERROR: invalid task id '$task'." >&2
    exit 1
  fi
  if (( ${#GPRO_USERS[@]} == 0 )); then
    echo "released $task: 0 agy process(es)"
    exit 0
  fi

  local my_uid pid uid comm
  my_uid=$(id -u)
  local -a roots=()
  while read -r pid uid comm; do
    [[ -n "$pid" ]] || continue
    [[ "$pid" == "$$" ]] && continue
    [[ "$uid" == "$my_uid" ]] || continue
    [[ "$comm" == "agy" || "$comm" == "fm-agy-pool.sh" ]] || continue
    if tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null \
       | grep -qxF -e "FM_TASK_ID=$task" -e "FM_AGY_TASK=$task"; then
      roots+=("$pid")
    fi
  done < <(ps -eo pid=,uid=,comm= 2>/dev/null || true)

  if (( ${#roots[@]} == 0 )); then
    echo "released $task: 0 agy process(es)"
    exit 0
  fi

  local root_list acct_list
  root_list=$(IFS=,; printf '%s' "${roots[*]}")
  acct_list=$(IFS=,; printf '%s' "${GPRO_USERS[*]}")
  local -a v_pids=() v_accts=()
  local vpid vacct
  while read -r vpid vacct; do
    [[ -n "$vpid" ]] || continue
    v_pids+=("$vpid")
    v_accts+=("$vacct")
  done < <(
    ps -eo pid=,ppid=,user:64=,comm= 2>/dev/null | awk -v roots="$root_list" -v accts="$acct_list" '
      BEGIN {
        n = split(roots, r, ","); for (i = 1; i <= n; i++) if (r[i] != "") is_root[r[i]] = 1
        m = split(accts, a, ","); for (i = 1; i <= m; i++) if (a[i] != "") is_acct[a[i]] = 1
      }
      {
        pid = $1; ppid[pid] = $2; user[pid] = $3; comm[pid] = $4
        pids[++count] = pid
      }
      END {
        for (i = 1; i <= count; i++) {
          p = pids[i]
          if (is_root[p] || comm[p] != "agy" || !is_acct[user[p]]) continue
          cur = ppid[p]
          seen = 0
          delete vis
          while (cur != "" && cur != "0" && cur != "1" && !vis[cur]) {
            vis[cur] = 1
            if (is_root[cur]) { seen = 1; break }
            cur = ppid[cur]
          }
          if (seen) print p, user[p]
        }
      }
    ' || true
  )

  local i count="${#v_pids[@]}"
  if (( count == 0 )); then
    echo "released $task: 0 agy process(es)"
    exit 0
  fi
  for (( i = 0; i < count; i++ )); do
    sudo -n -u "${v_accts[$i]}" /usr/bin/env kill -TERM "${v_pids[$i]}" 2>/dev/null || true
  done
  local attempt alive
  for (( attempt = 0; attempt < 20; attempt++ )); do
    alive=0
    for (( i = 0; i < count; i++ )); do
      if [[ -e "/proc/${v_pids[$i]}" ]]; then
        alive=1
        break
      fi
    done
    (( alive == 0 )) && break
    sleep 0.25
  done
  for (( i = 0; i < count; i++ )); do
    if [[ -e "/proc/${v_pids[$i]}" ]]; then
      sudo -n -u "${v_accts[$i]}" /usr/bin/env kill -KILL "${v_pids[$i]}" 2>/dev/null || true
    fi
  done
  echo "released $task: $count agy process(es)"
  exit 0
}

case "${1:-}" in
  --usage)          cmd_usage "${2:-}" ;;
  --usage=*)        cmd_usage "${1#*=}" ;;
  --status|--stats) cmd_status ;;
  --reset)
    target="${2:-}"
    if [[ -n "$target" ]]; then
      rm -f "$STATE_DIR/${target}.state.json"
      echo "[fm-agy-pool] Reset local window counter for '$target'."
    else
      rm -f "$STATE_DIR"/*.state.json
      echo "[fm-agy-pool] Reset local window counters for all accounts."
    fi
    exit 0
    ;;
  --mark-exhausted)    cmd_mark_exhausted "${@:2}" ;;
  --clear-exhausted)   cmd_clear_exhausted "${2:-}" ;;
  --record-start-failure) cmd_record_start_failure "${2:-}" ;;
  --check-account)  cmd_check_account "${2:-}" "${3:-}" ;;
  --check-model)    cmd_check_model "${2:-}" "${3:-}" ;;
  --check-capacity) cmd_check_capacity "${2:-}" "${3:-}" ;;
  --release)        cmd_release "${2:-}" ;;
esac

# --- Launch argument parsing, Claude guard, conversation affinity ---

EXPLICIT_USER="${FM_AGY_USER:-}"
REQ_MODEL=""
REQ_CONVERSATION=""
AGY_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user|--account)      EXPLICIT_USER="${2:-}"; shift 2 ;;
    --user=*|--account=*)  EXPLICIT_USER="${1#*=}"; shift ;;
    --model|-m)            REQ_MODEL="${2:-}"; AGY_ARGS+=("$1" "${2:-}"); shift 2 ;;
    --model=*|-m=*)        REQ_MODEL="${1#*=}"; AGY_ARGS+=("$1"); shift ;;
    --conversation)        REQ_CONVERSATION="${2:-}"; AGY_ARGS+=("$1" "${2:-}"); shift 2 ;;
    --conversation=*)      REQ_CONVERSATION="${1#*=}"; AGY_ARGS+=("$1"); shift ;;
    *)                     AGY_ARGS+=("$1"); shift ;;
  esac
done

ROUTE_MODEL="${REQ_MODEL:-${FM_AGY_POOL_MODEL:-}}"

case "${ROUTE_MODEL,,}" in
  claude*)
    echo "[fm-agy-pool] ERROR: model '$ROUTE_MODEL' is a Claude model; Claude does not run through Antigravity. Use the claude or pi harness." >&2
    exit 2
    ;;
esac

# Conversation affinity: keep resumed conversations on their owning account so
# server-side cache is not dropped.
AGY_HOME_BASE="${FM_AGY_HOME_BASE:-/home}"
CONV_RECORD="$STATE_DIR/conversations.tsv"
CONVERSATION_PINNED=0

conversation_owner() {
  local id="$1" u owner=""
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  if [[ -f "$CONV_RECORD" ]]; then
    owner=$(awk -F'\t' -v id="$id" '$1 == id {u = $2} END {if (u != "") print u}' "$CONV_RECORD")
    if [[ -n "$owner" ]] && list_contains "$owner" ${GPRO_USERS[@]+"${GPRO_USERS[@]}"} && is_user_allowed_for_model "$owner" "$ROUTE_MODEL"; then
      printf '%s\n' "$owner"
      return 0
    fi
  fi
  for u in "${GPRO_USERS[@]}"; do
    if [[ -n "$(sudo -n -u "$u" find "$AGY_HOME_BASE/$u/.gemini/antigravity-cli/conversations" -maxdepth 1 -name "*${id}*" -print -quit 2>/dev/null)" ]] \
      && is_user_allowed_for_model "$u" "$ROUTE_MODEL"; then
      printf '%s\n' "$u"
      return 0
    fi
  done
  return 1
}

record_conversation_owner() {
  local user="$1" log_tail="$2" id
  id=$(grep -Eo '"conversation_id"[[:space:]]*:[[:space:]]*"[A-Za-z0-9._-]+"' <<<"$log_tail" | tail -n 1 | sed -E 's/.*"([^"]+)"$/\1/' || true)
  [[ -n "$id" ]] || return 0
  grep -qF "$id"$'\t'"$user" "$CONV_RECORD" 2>/dev/null && return 0
  printf '%s\t%s\n' "$id" "$user" >> "$CONV_RECORD" 2>/dev/null || true
  chmod 0644 "$CONV_RECORD" 2>/dev/null || true
}

if [[ -n "$REQ_CONVERSATION" && "${AGY_ARGS[0]:-}" != models ]]; then
  if conv_owner=$(conversation_owner "$REQ_CONVERSATION"); then
    if [[ -n "$EXPLICIT_USER" && "$EXPLICIT_USER" != "$conv_owner" ]]; then
      echo "[fm-agy-pool] Conversation '$REQ_CONVERSATION' belongs to '$conv_owner'; overriding requested account '$EXPLICIT_USER'." >&2
    fi
    EXPLICIT_USER="$conv_owner"
    CONVERSATION_PINNED=1
  fi
fi

note_active_skip() {
  local reason="at or below the quota floor"
  (( _LIVE_INELIGIBLE == 1 )) && reason="ineligible per FQD (status/hold/cooldown)"
  (( _LIVE_UNKNOWN == 1 )) && reason="without an FQD or cached quota reading"
  active_low=1
  [[ "$active_skip" == *"$reason"* ]] || active_skip="${active_skip:+$active_skip or }$reason"
}

select_pool_user() {
  selection_snapshot_begin
  (( FQD_SNAPSHOT_LOADED == 1 )) || load_fqd_snapshot
  local fam limit active_user picked="" picked_pct="" active_low=0 active_skip=""
  local -a active_users=()
  if [[ -n "$EXPLICIT_USER" ]]; then
    fam=$(account_family "$EXPLICIT_USER")
    [[ "$fam" == "unknown" ]] && fam=$(model_family "$ROUTE_MODEL")
  else
    fam=$(model_family "$ROUTE_MODEL")
  fi
  limit=$(family_limit "$fam")
  mapfile -t active_users < <(find_active_pool_users "$fam")

  if [[ -n "$EXPLICIT_USER" ]]; then
    local target_load
    target_load=$(account_load "$EXPLICIT_USER")
    if (( target_load >= 1 )); then
      if ! pool_room "$EXPLICIT_USER" "$ROUTE_MODEL"; then
        echo "[fm-agy-pool] ERROR: pool at capacity: $POOL_ROOM_DETAIL." >&2
        return 75
      fi
      if is_user_allowed_for_model "$EXPLICIT_USER" "$ROUTE_MODEL" && ! is_user_exhausted "$EXPLICIT_USER" && ! is_fqd_ineligible "$EXPLICIT_USER"; then
        local rrc=0
        check_account_quota start "$EXPLICIT_USER" "$(model_usage_group "$ROUTE_MODEL")" || rrc=$?
        if (( rrc == 2 )); then
          note_active_skip
        else
          picked="$EXPLICIT_USER"
          picked_pct="$_LIVE_PCT"
        fi
      fi
    elif (( ${#active_users[@]} >= limit )); then
      pool_room "$EXPLICIT_USER" "$ROUTE_MODEL" || true
      echo "[fm-agy-pool] ERROR: ${#active_users[@]} pool accounts already active (${active_users[*]}), pool at capacity: $POOL_ROOM_DETAIL." >&2
      return 75
    fi
  elif (( ${#active_users[@]} >= limit )); then
    local group sticky want_neon=0
    group=$(model_usage_group "$ROUTE_MODEL")
    sticky=$(get_sticky_user)
    is_neon_model "$ROUTE_MODEL" && want_neon=1
    local -a fit_normal=() fit_reserved=() ordered=()
    for active_user in "${active_users[@]}"; do
      (( $(account_load "$active_user") < AGENTS_PER_ACCOUNT )) || continue
      is_user_allowed_for_model "$active_user" "$ROUTE_MODEL" || continue
      is_user_exhausted "$active_user" && continue
      account_in_start_cooldown "$active_user" && continue
      is_fqd_ineligible "$active_user" && continue
      if (( want_neon == 0 )) && catalog_is_reserved "$active_user"; then
        fit_reserved+=("$active_user")
      else
        fit_normal+=("$active_user")
      fi
    done
    local -a fit_pool=()
    if (( ${#fit_normal[@]} > 0 )); then fit_pool=("${fit_normal[@]}"); else fit_pool=(${fit_reserved[@]+"${fit_reserved[@]}"}); fi
    if (( ${#fit_pool[@]} > 0 )); then
      mapfile -t ordered < <(sort_candidates_by_quota "$group" "$sticky" "${fit_pool[@]}")
      local u rrc
      for u in ${ordered[@]+"${ordered[@]}"}; do
        rrc=0
        check_account_quota start "$u" "$group" || rrc=$?
        if (( rrc == 2 )); then
          note_active_skip
          continue
        fi
        picked="$u"
        picked_pct="$_LIVE_PCT"
        break
      done
    fi
  fi

  if [[ -z "$picked" ]]; then
    (( FQD_UNKNOWN_SKIPPED == 1 )) && return 76
    if [[ -n "$EXPLICIT_USER" ]] && (( active_low == 1 )) && (( ${#active_users[@]} < limit )); then
      echo "[fm-agy-pool] ERROR: Requested user '$EXPLICIT_USER' $(quota_skip_detail)." >&2
      return 1
    fi
    if (( ${#active_users[@]} >= limit )); then
      if (( active_low == 1 )); then
        echo "[fm-agy-pool] ERROR: ${#active_users[@]} pool accounts already active (${active_users[*]}), active account(s) are ${active_skip}; cap is $limit (FM_AGY_MAX_ACTIVE)." >&2
      elif ! pool_room "$EXPLICIT_USER" "$ROUTE_MODEL"; then
        echo "[fm-agy-pool] ERROR: ${#active_users[@]} pool accounts already active (${active_users[*]}), pool at capacity: $POOL_ROOM_DETAIL." >&2
      else
        echo "[fm-agy-pool] ERROR: ${#active_users[@]} pool accounts already active (${active_users[*]}), none fit model '${ROUTE_MODEL:-default}'${EXPLICIT_USER:+ / account $EXPLICIT_USER}; cap is $limit (FM_AGY_MAX_ACTIVE)." >&2
      fi
      return 75
    fi
    local selection psrc=0
    selection=$(pick_sticky_user "$ROUTE_MODEL" "$EXPLICIT_USER") || psrc=$?
    (( psrc == 76 )) && return 76
    if [[ -n "$selection" ]]; then
      picked="${selection%%|*}"
      picked_pct="${selection#*|}"
    fi
  fi
  [[ -n "$picked" ]] || return 1
  printf '%s|%s\n' "$picked" "$picked_pct"
}

# --- Execution environment setup (logs, schema copies, ACLs, trust, settings) ---

RUN_LOG_EPHEMERAL=1
if [[ -n "${FM_AGY_RUN_LOG:-}" ]]; then
  RUN_LOG="$FM_AGY_RUN_LOG"
  RUN_LOG_EPHEMERAL=0
  mkdir -p "$(dirname "$RUN_LOG")" 2>/dev/null || true
  : >> "$RUN_LOG"
  chmod 0644 "$RUN_LOG" 2>/dev/null || true
else
  RUN_LOG=$(mktemp /tmp/fm-agy-run.XXXXXX)
  chmod 0644 "$RUN_LOG" 2>/dev/null || true
fi
SCHEMA_COPIES=()
ARGV_DIR=""
# shellcheck disable=SC2329 # invoked by EXIT trap below
cleanup_pool_tmp() {
  [[ "$RUN_LOG_EPHEMERAL" -eq 1 ]] && rm -f "$RUN_LOG"
  (( ${#SCHEMA_COPIES[@]} > 0 )) && rm -f "${SCHEMA_COPIES[@]}"
  [[ -n "${STDIN_BUF:-}" ]] && rm -f "$STDIN_BUF"
  [[ -n "${ARGV_DIR:-}" ]] && rm -rf -- "$ARGV_DIR"
  rm -f "$LIVE_LOCK_TIMEOUT_MARK"
  store_grant_revoke || true
  return 0
}
trap cleanup_pool_tmp EXIT
umask 0002

# Hand the pool a world-readable copy of any private --json-schema file; the
# schema holds no secrets.
_fix_args=()
_want_schema=0
for _a in "${AGY_ARGS[@]}"; do
  _sf=""
  if (( _want_schema )) && [[ -f "$_a" ]]; then
    _sf="$_a"
  elif [[ "$_a" == --json-schema=* && -f "${_a#--json-schema=}" ]]; then
    _sf="${_a#--json-schema=}"
  fi
  if [[ -n "$_sf" ]]; then
    _copy=$(mktemp /tmp/fm-agy-schema.XXXXXX)
    cat "$_sf" > "$_copy" && chmod 0644 "$_copy"
    SCHEMA_COPIES+=("$_copy")
    if [[ "$_a" == --json-schema=* ]]; then _a="--json-schema=$_copy"; else _a="$_copy"; fi
  fi
  _want_schema=0
  [[ "$_a" == --json-schema ]] && _want_schema=1
  _fix_args+=("$_a")
done
AGY_ARGS=("${_fix_args[@]}")

# Forward worker environment across sudo env_reset while keeping the pool account's HOME.
FORWARD_ENV=()
while IFS= read -r name; do
  case "$name" in
    PATH|TERM|COLORTERM|LANG|LC_*|TMPDIR|TMP|TEMP|GOTMPDIR|COMPACT_ADVISER_DISABLE|LAVISH_AXI_HOST|TRACEPARENT|FM_*|HERDR_*|TMUX|TMUX_PANE)
      FORWARD_ENV+=("$name=${!name}") ;;
  esac
done < <(compgen -e)

# Resolve optional shared read-mostly cache roots (env overrides config/agy-pool-cache).
SHARED_UV_CACHE=""
SHARED_HF_HOME=""
_fm_cache_cfg_dir="${FM_CONFIG_OVERRIDE:-${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}/config}"
if [[ -n "${FM_AGY_POOL_CACHE_CONF:-}" || -e "$_fm_cache_cfg_dir/agy-pool-cache" ]]; then
  fm_agy_pool_cache_load_config "$_fm_cache_cfg_dir" >/dev/null 2>&1 || true
fi
if [[ -n "${FM_AGY_SHARED_UV_CACHE+x}" ]]; then
  SHARED_UV_CACHE="$FM_AGY_SHARED_UV_CACHE"
else
  SHARED_UV_CACHE="${FM_SHARED_UV_CACHE:-}"
fi
if [[ -n "${FM_AGY_SHARED_HF_HOME+x}" ]]; then
  SHARED_HF_HOME="$FM_AGY_SHARED_HF_HOME"
else
  SHARED_HF_HOME="${FM_SHARED_HF_HOME:-}"
fi

# Export UV_CACHE_DIR (with UV_LINK_MODE=copy) and HF_HOME for the selected pool
# account when configured and usable by that account; otherwise leave its own
# cache untouched. UV_LINK_MODE=copy avoids cross-UID hardlink failures under
# fs.protected_hardlinks and prevents shared-inode mutations across accounts.
SHARED_CACHE_ENV=()
shared_cache_env_for_user() {  # <user> -> populates SHARED_CACHE_ENV
  local user=$1
  SHARED_CACHE_ENV=()
  if [[ -n "$SHARED_UV_CACHE" && "$SHARED_UV_CACHE" == /* && "$SHARED_UV_CACHE" != *[[:space:]]* ]] \
    && sudo -n -u "$user" test -d "$SHARED_UV_CACHE" -a -r "$SHARED_UV_CACHE" -a -w "$SHARED_UV_CACHE" -a -x "$SHARED_UV_CACHE" 2>/dev/null; then
    SHARED_CACHE_ENV+=("UV_CACHE_DIR=$SHARED_UV_CACHE" "UV_LINK_MODE=copy")
  fi
  if [[ -n "$SHARED_HF_HOME" && "$SHARED_HF_HOME" == /* && "$SHARED_HF_HOME" != *[[:space:]]* ]] \
    && sudo -n -u "$user" test -d "$SHARED_HF_HOME" -a -r "$SHARED_HF_HOME" -a -w "$SHARED_HF_HOME" -a -x "$SHARED_HF_HOME" 2>/dev/null; then
    SHARED_CACHE_ENV+=("HF_HOME=$SHARED_HF_HOME")
  fi
}

# Grant the shared agents group access to fm-owned /tmp/fm-* temp roots.
grant_task_tmp() {
  local dir=$1 root
  [[ -n "$dir" ]] || return 0
  root=$dir
  while [[ "$root" == /tmp/fm-*/* ]]; do root=${root%/*}; done
  [[ "$root" == /tmp/fm-* && -d "$root" && -O "$root" ]] || return 0
  setfacl -R -m g:agents:rwX -m d:g:agents:rwX "$root" 2>/dev/null || true
}
grant_task_tmp "${GOTMPDIR:-}"
grant_task_tmp "${TMPDIR:-}"

# Grant only the selected pool account access to this task's data/<task> dir.
grant_task_data() {
  local user=$1 task=${FM_TASK_ID:-} home
  [[ -n "$task" && "$task" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  home=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
  [[ -d "$home/data/$task" && ! -L "$home/data/$task" && -O "$home/data/$task" ]] || return 0
  setfacl -R -m "u:${user}:rwX" -m "d:u:${user}:rwX" "$home/data/$task" 2>/dev/null || true
}

# Mirror an operator-trusted workspace entry into the pool account's trust store.
mirror_trust() {
  local own="$HOME/.gemini/antigravity-cli/settings.json" logical=$PWD resolved
  resolved=$(pwd -P)
  [[ -f "$own" ]] || return 0
  jq -e --arg a "$logical" --arg b "$resolved" '(.trustedWorkspaces // []) | index($a) or index($b)' "$own" >/dev/null 2>&1 || return 0
  sudo -n -H -u "$SELECTED_USER" /usr/bin/env A="$logical" B="$resolved" bash -c '
    f="$HOME/.gemini/antigravity-cli/settings.json"
    mkdir -p "${f%/*}"; [ -s "$f" ] || echo "{}" > "$f"
    t=$(mktemp "${f}.XXXXXX") &&
    jq --arg a "$A" --arg b "$B" ".trustedWorkspaces = (((.trustedWorkspaces // []) + [\$a, \$b]) | unique)" "$f" > "$t" &&
    mv "$t" "$f"' 2>/dev/null || true
}

# Keep shared agents-group access on task state, inbox, data, and git files
# written through mktemp+mv by either the pool worker or the operator.
# Operator-owned git-dir files are covered by the spawn-time grant
# (bin/fm-spawn.sh agy_pool_grant_worktrees).
keep_group_access() {
  local home task=${FM_TASK_ID:-}
  [[ -n "$task" ]] || return 0
  home=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
  [[ -d "$home/state" ]] || return 0
  local dirs=("$home/state")
  [[ -d "$home/data/$task" ]] && dirs+=("$home/data/$task")
  local d me
  me=$(id -un)
  for d in "${dirs[@]}"; do
    [[ -O "$d" ]] && setfacl -m "u:$me:rwX" -m "d:u:$me:rwX" "$d" 2>/dev/null
  done
  local top common
  top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  # shellcheck disable=SC2016  # expanded by the pool account's bash, not here
  setsid sudo -n -H -u "$SELECTED_USER" /usr/bin/env WATCH_PID=$$ OP="$me" TOP="$top" COMMON="$common" bash -c '
    me=$(id -un)
    sweep() { find "$@" -maxdepth 2 -user "$me" ! -perm -g=rw -exec chmod g+rwX {} + 2>/dev/null; }
    while [ -d "/proc/$WATCH_PID" ]; do sweep "$@"; sleep 0.5; done
    sweep "$@"
    for d in "$TOP" "$COMMON"; do
      [ -n "$d" ] && [ -d "$d" ] || continue
      find "$d" -user "$me" ! -perm -g=rw -exec chmod g+rwX {} + 2>/dev/null
      find "$d" -user "$me" -type f -exec setfacl -m "u:$OP:rwX" {} + 2>/dev/null
      find "$d" -user "$me" -type d -exec setfacl -m "u:$OP:rwx" -m "d:u:$OP:rwx" {} + 2>/dev/null
    done' _ "${dirs[@]}" </dev/null >/dev/null 2>&1 8>&- &
  # shellcheck disable=SC2016  # expanded by the helper's bash, not here
  setsid /usr/bin/env WATCH_PID=$$ ME="$me" STATE_DIR="$home/state" TASK="$task" bash -c '
    sweep() {
      find "$STATE_DIR" -maxdepth 1 \( -name "$TASK.meta" -o -name "$TASK.status" \) \
        -user "$ME" ! -perm -g=rw -exec chmod g+rw {} + 2>/dev/null
      [ -d "$STATE_DIR/$TASK.inbox" ] &&
        find "$STATE_DIR/$TASK.inbox" -maxdepth 2 -user "$ME" ! -perm -g=rw -exec chmod g+rwX {} + 2>/dev/null
    }
    while [ -d "/proc/$WATCH_PID" ]; do sweep; sleep 0.5; done
    sweep' </dev/null >/dev/null 2>&1 8>&- &
}

# --- Scoped pipeline-store grant ---------------------------------------------
# A no-mistakes pipeline worktree's git store (NM_REPOS_ROOT/<id>.git) is owned
# by the operator. When the launch cwd is such a worktree, the selected pool
# account alone gets rwX (plus default ACLs) on exactly objects/ (minus
# objects/info/ and the files in objects/pack/), refs/, logs/, and this run's
# worktrees/<id>/ (directories and single-link files; a hard-linked object is
# shared with another repo). The store root stays operator-only, so hooks/,
# config, commondir, no-mistakes-gate-config, and packed-refs can never be
# created or changed by the pool account. objects/ and objects/pack/ carry the
# sticky bit for the grant's lifetime: the pool account can add new packs (a
# fetch) but cannot replace or remove the operator's packs or rename info/
# away (no alternates). The operator also gets default ACLs, so entries the
# pool account creates stay operator-writable during the run.
# Each grant is recorded under GRANT_DIR before it is applied, revoked on exit
# (normal, error, or signal), and any grant whose launcher is gone is swept at
# the next launch. Revoke removes the pool account's stale git locks, replaces
# every pool-created entry with an operator-owned copy, strips the grant's
# entries, clears the residual mask on paths that had no ACL before the grant,
# and restores the objects/ and objects/pack/ modes. While any entry is still
# pool-owned (git holds its lock), the record is kept so the next sweep retries.
NM_REPOS_ROOT="${FM_AGY_NM_REPOS:-$HOME/.no-mistakes/repos}"
GRANT_DIR="$STATE_DIR/store-grants-$EUID"
STORE_GRANT_REC=""
STORE_GRANT_USER=""

_grant_proc_start() {
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  s=${s##*) }
  # shellcheck disable=SC2086 # split the stat fields on purpose
  set -- $s
  printf '%s\n' "${20:-}"
}

# Print "<store>|<worktree-gitdir>" when the cwd is a worktree whose store sits
# directly under NM_REPOS_ROOT, with root, store, objects/ (and its info/ and
# pack/), and gitdir operator-owned.
store_grant_target() {
  local root common gitdir d
  root=$(readlink -f "$NM_REPOS_ROOT" 2>/dev/null) || return 1
  [[ -n "$root" && -d "$root" && -O "$root" ]] || return 1
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  gitdir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  common=$(readlink -f "$common") || return 1
  gitdir=$(readlink -f "$gitdir") || return 1
  [[ "$common" == "$root"/* && "${common#"$root"/}" != */* && -d "$common" && -O "$common" ]] || return 1
  [[ "$gitdir" == "$common/worktrees/"* && "${gitdir#"$common/worktrees/"}" != */* && -d "$gitdir" && -O "$gitdir" ]] || return 1
  for d in "$common/objects" "$common/objects/info" "$common/objects/pack"; do
    [[ -d "$d" && ! -L "$d" && -O "$d" ]] || return 1
  done
  printf '%s|%s\n' "$common" "$gitdir"
}

_grant_trees() {  # <store> [wtdir] -> operator-owned recursive grant roots
  local p
  for p in "$1/objects" "$1/refs" "$1/logs" ${2:+"$2"}; do
    if [[ -d "$p" && ! -L "$p" && -O "$p" ]]; then printf '%s\n' "$p"; fi
  done
}

_grant_lock() {
  [[ -d "$GRANT_DIR" ]] || mkdir -m 0700 "$GRANT_DIR" 2>/dev/null || true
  [[ -d "$GRANT_DIR" && ! -L "$GRANT_DIR" && -O "$GRANT_DIR" ]] || return 1
  exec 7>>"$GRANT_DIR/.lock" && flock -x 7
}

_grant_read() {  # <record> -> G_PID G_START G_USER G_STORE G_WT G_MODE G_PMODE
  local k v
  G_PID="" G_START="" G_USER="" G_STORE="" G_WT="" G_MODE="" G_PMODE=""
  while IFS='=' read -r k v; do
    case "$k" in
      pid) G_PID=$v ;; start) G_START=$v ;; user) G_USER=$v ;;
      store) G_STORE=$v ;; wt) G_WT=$v ;; mode) G_MODE=$v ;; pmode) G_PMODE=$v ;;
    esac
  done < "$1"
  [[ "$G_PID" =~ ^[0-9]+$ && "$G_USER" =~ ^[A-Za-z0-9._-]+$ && "$G_MODE" =~ ^[0-7]{3,4}$ && "$G_PMODE" =~ ^[0-7]{3,4}$ \
    && "$G_STORE" == /* && "$G_WT" == "$G_STORE/worktrees/"* && "${G_WT#"$G_STORE/worktrees/"}" != */* ]]
}

_grant_live() { [[ -n "$G_START" && "$(_grant_proc_start "$G_PID" || true)" == "$G_START" ]]; }

# Scan live records other than <self> on <store>: GRANT_OTHER_ANY, GRANT_OTHER_USER
# (same <user>), and GRANT_OTHER_REC (one of them, holding the pre-grant mode and
# ACL list).
_grant_scan_others() {  # <self-record> <store> <user>
  local rec
  GRANT_OTHER_ANY=0 GRANT_OTHER_USER=0 GRANT_OTHER_REC=""
  for rec in "$GRANT_DIR"/*.grant; do
    [[ -f "$rec" && -O "$rec" && "$rec" != "$1" ]] || continue
    _grant_read "$rec" && _grant_live && [[ "$G_STORE" == "$2" ]] || continue
    GRANT_OTHER_ANY=1 GRANT_OTHER_REC=$rec
    [[ "$G_USER" == "$3" ]] && GRANT_OTHER_USER=1
  done
  return 0
}

_grant_strip() {  # <user> <path>... : drop the user's entries from operator-owned paths
  find "${@:2}" -xdev -uid "$EUID" -exec setfacl -x "u:$1" {} + 2>/dev/null || true
  find "${@:2}" -xdev -uid "$EUID" -type d -exec setfacl -x "d:u:$1" {} + 2>/dev/null || true
}

# Replace every <user>-owned entry under <path>... with an operator-owned one:
# a file is copied into git's "<file>.lock" (skipped while git holds it) and
# renamed over the original; a directory is recreated and its entries are moved
# in before it is renamed over the emptied original, never clobbering an entry.
_grant_reown() {  # <user> <path>...
  local p t
  find "${@:2}" -xdev -user "$1" -type f -name '*.lock' -delete 2>/dev/null || true
  while IFS= read -r -d '' p; do
    t="${p%/*}/.fm-reown.$$.${p##*/}"
    if [[ -d "$p" && ! -L "$p" ]]; then
      mkdir "$t" 2>/dev/null || continue
      chmod "$(stat -c %a "$p")" "$t" 2>/dev/null || true
      find "$p" -mindepth 1 -maxdepth 1 -exec mv -t "$t" {} + 2>/dev/null || true
      if ! mv -T "$t" "$p" 2>/dev/null; then
        find "$t" -mindepth 1 -maxdepth 1 -exec mv -n -t "$p" {} + 2>/dev/null || true
        rmdir "$t" 2>/dev/null || true
      fi
    elif ( set -C; : > "$p.lock" ) 2>/dev/null; then
      if ! { cp -P --preserve=mode,timestamps "$p" "$p.lock" && mv -fT "$p.lock" "$p"; } 2>/dev/null; then
        rm -f "$p.lock"
      fi
    fi
  done < <(find "${@:2}" -xdev -user "$1" -print0 2>/dev/null)
  return 0
}

# Clear the residual mask from operator-owned paths that had no extended ACL
# before the grant and now carry no named entry.
_grant_clear_residue() {  # <orig-acl-list> <store>
  local p
  getfacl -R -s -P -p "$2" 2>/dev/null | awk '
    /^# file: /{ if (f != "" && !n) print f; f = substr($0, 9); n = 0; next }
    /^(default:)?(user|group):[^:]+:/{ n = 1 }
    END{ if (f != "" && !n) print f }' |
    while IFS= read -r p; do
      [[ -O "$p" ]] || continue
      grep -qxF -- "$p" "$1" 2>/dev/null && continue
      setfacl -b "$p" 2>/dev/null || true
    done
}

# Revoke one record; the caller holds the grant lock.
_grant_revoke_record() {  # <record>
  local rec=$1 user store wt mode pmode op left="" trees=()
  if ! _grant_read "$rec" || [[ ! -d "$G_STORE" || -L "$G_STORE" || ! -O "$G_STORE" ]]; then
    rm -f "$rec" "$rec.acl"
    return 0
  fi
  user=$G_USER store=$G_STORE wt=$G_WT mode=$G_MODE pmode=$G_PMODE
  op=$(stat -c %U "$store" 2>/dev/null || true)
  _grant_scan_others "$rec" "$store" "$user"
  # The pool account hands back what it created: group rw and an operator ACL.
  # shellcheck disable=SC2016  # expanded by the pool account's bash, not here
  sudo -n -H -u "$user" /usr/bin/env OP="$op" ME="$user" bash -c '
    find "$1" -xdev -user "$ME" ! -perm -g=rw -exec chmod g+rwX {} + 2>/dev/null
    find "$1" -xdev -user "$ME" ! -type d -exec setfacl -m "u:$OP:rwX" {} + 2>/dev/null
    find "$1" -xdev -user "$ME" -type d -exec setfacl -m "u:$OP:rwx" -m "d:u:$OP:rwx" -x "d:u:$ME" {} + 2>/dev/null
    exit 0' _ "$store" </dev/null >/dev/null 2>&1 || true
  [[ -d "$wt" && ! -L "$wt" ]] && trees+=("$wt")
  (( GRANT_OTHER_USER )) || mapfile -t -O "${#trees[@]}" trees < <(_grant_trees "$store")
  if (( ${#trees[@]} )); then
    _grant_reown "$user" "${trees[@]}"
    left=$(find "${trees[@]}" -xdev -user "$user" -print -quit 2>/dev/null || true)
  fi
  (( ${#trees[@]} )) && _grant_strip "$user" "${trees[@]}"
  trees=()
  [[ -d "$wt" && ! -L "$wt" ]] && trees+=("$wt")
  (( GRANT_OTHER_ANY )) || mapfile -t -O "${#trees[@]}" trees < <(_grant_trees "$store")
  (( ${#trees[@]} )) && _grant_strip "$op" "${trees[@]}"
  if (( ! GRANT_OTHER_ANY )); then
    chmod "$mode" "$store/objects" 2>/dev/null || true
    chmod "$pmode" "$store/objects/pack" 2>/dev/null || true
    _grant_clear_residue "$rec.acl" "$store"
  fi
  if [[ -n "$left" ]]; then
    echo "[fm-agy-pool] WARNING: $user still owns $left (a git lock is held); keeping $rec so the next launch retries." >&2
    return 0
  fi
  rm -f "$rec" "$rec.acl"
}

# Revoke this launcher's grant.
store_grant_revoke() {
  [[ -n "$STORE_GRANT_REC" ]] || return 0
  if _grant_lock; then
    _grant_revoke_record "$STORE_GRANT_REC"
    exec 7>&-
  fi
  STORE_GRANT_REC="" STORE_GRANT_USER=""
}

# Revoke every recorded grant whose launcher is no longer live.
store_grant_sweep() {
  local rec
  [[ -d "$GRANT_DIR" ]] && compgen -G "$GRANT_DIR/*.grant" >/dev/null || return 0
  _grant_lock || return 0
  for rec in "$GRANT_DIR"/*.grant; do
    [[ -f "$rec" && -O "$rec" ]] || continue
    _grant_read "$rec" && _grant_live && continue
    _grant_revoke_record "$rec"
  done
  exec 7>&-
}

# Grant <user> the scoped store access when the cwd is a pipeline worktree.
store_grant() {  # <pool-user>
  local user=$1 target store wt mode pmode op rec trees=()
  [[ "$STORE_GRANT_REC" != "" && "$STORE_GRANT_USER" == "$user" ]] && return 0
  store_grant_revoke
  target=$(store_grant_target) || return 0
  store=${target%%|*} wt=${target#*|}
  if ! _grant_lock; then
    echo "[fm-agy-pool] WARNING: grant record dir $GRANT_DIR is unusable; not granting pipeline store access." >&2
    return 0
  fi
  rec="$GRANT_DIR/$$-$user.grant"
  mapfile -t trees < <(_grant_trees "$store" "$wt")
  _grant_scan_others "$rec" "$store" "$user"
  if [[ -n "$GRANT_OTHER_REC" ]]; then
    _grant_read "$GRANT_OTHER_REC"
    mode=$G_MODE pmode=$G_PMODE
    cp "$GRANT_OTHER_REC.acl" "$rec.acl" 2>/dev/null || : > "$rec.acl"
  else
    mode=$(stat -c %a "$store/objects") pmode=$(stat -c %a "$store/objects/pack")
    getfacl -R -s -P -p "$store" 2>/dev/null | sed -n 's/^# file: //p' > "$rec.acl" || true
  fi
  printf 'pid=%s\nstart=%s\nuser=%s\nstore=%s\nwt=%s\nmode=%s\npmode=%s\n' \
    "$$" "$(_grant_proc_start $$)" "$user" "$store" "$wt" "$mode" "$pmode" > "$rec.tmp" && mv "$rec.tmp" "$rec"
  STORE_GRANT_REC=$rec STORE_GRANT_USER=$user
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # Hard-linked files (objects shared with a local clone source or another
  # store) are skipped: git never rewrites them in place, and an ACL on the
  # shared inode would reach outside this store.
  op=$(id -un)
  chmod +t "$store/objects" "$store/objects/pack"
  setfacl -m "u:$user:rwx" -m "d:u:$op:rwx" "$store/objects/pack" 2>/dev/null
  if (( ${#trees[@]} )); then
    find "${trees[@]}" -xdev \( -path "$store/objects/info" -o -path "$store/objects/pack" \) -prune -o \
      -uid "$EUID" -type d -exec setfacl -m "u:$user:rwX" -m "d:u:$user:rwX" -m "d:u:$op:rwx" {} + 2>/dev/null
    find "${trees[@]}" -xdev \( -path "$store/objects/info" -o -path "$store/objects/pack" \) -prune -o \
      -uid "$EUID" -type f -links 1 -exec setfacl -m "u:$user:rwX" {} + 2>/dev/null
  fi
  exec 7>&-
}

IS_INTERACTIVE=0
for _a in "${AGY_ARGS[@]}"; do
  case "$_a" in
    --prompt-interactive|--prompt-interactive=*|-i) IS_INTERACTIVE=1 ;;
  esac
done

# Forward the operator's gh config path to interactive local-only ship workers.
# Direct-PR ship spawns are refused on the pool at bin/fm-spawn.sh. Pool accounts
# cannot read the forwarded gh config, so gh and git push from a worker fail at
# GitHub login, and the note below says so.
forward_gh_config() {
  local meta kind mode dir
  (( IS_INTERACTIVE )) || return 0
  [[ -n "${FM_TASK_ID:-}" && "${FM_TASK_ID}" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  meta="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}/state/${FM_TASK_ID}.meta"
  [[ -f "$meta" ]] || return 0
  kind=$(sed -n 's/^kind=//p' "$meta" | head -n 1)
  mode=$(sed -n 's/^mode=//p' "$meta" | head -n 1)
  [[ "$kind" == ship && "$mode" == local-only ]] || return 0
  dir="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}"
  [[ -d "$dir" ]] && FORWARD_ENV+=("GH_CONFIG_DIR=$dir")
  # Pool accounts hold no GitHub credential and cannot read the operator's gh
  # login (bin/fm-agy-pool-setup.sh step git-auth), so say so up front.
  echo "[fm-agy-pool] note: pool accounts hold no GitHub credential; git push and gh pull request commands from this $mode worker fail at GitHub login. Deliver through bin/fm-deliver.sh (no-mistakes), which pushes as the operator." >&2
  return 0
}
forward_gh_config

# Interactive sessions deliver mid-turn steering and suppress the feedback survey,
# which otherwise replaces the idle input row and makes exit and steering checks
# read unknown.
add_queued_messages_setting() {
  local mode="${FM_AGY_QUEUED_MESSAGES:-send-immediately}" a json
  for a in "${AGY_ARGS[@]}"; do
    case "$a" in --settings|--settings=*) return 0 ;; esac
  done
  (( IS_INTERACTIVE )) || return 0
  json='"showFeedbackSurvey":false'
  [[ "$mode" == queue ]] || json="\"queuedMessages\":\"$mode\",$json"
  AGY_ARGS+=(--settings "{$json}")
}
add_queued_messages_setting

# --- Main execution and quota-rotation loop ---

QUOTA_EXHAUSTION_RE='^[[:space:]]*(\[fm-agy-pool\][[:space:]]*ERROR:.*|antigravity exited .*error=.*|antigravity reported error:.*|error:.*)?[[:space:]]*(All eligible accounts|No eligible account|Individual quota reached|RESOURCE_EXHAUSTED|429([[:space:]]|$)|rate[ -]?limit exceeded|quota exceeded|out of quota)'
AGY_QUOTA_STOP_RE='^[[:space:]]*(antigravity reported error:[[:space:]]*)?Individual quota reached'
CATALOG_DRIFT_RE='invalid model selection .*not recognized'
RETRIED_AFTER_QUOTA=0
RETRIED_AFTER_DRIFT=0
STDIN_BUF=""
if [[ ! -t 0 && "$IS_INTERACTIVE" -eq 0 ]]; then
  for a in "${AGY_ARGS[@]}"; do
    if [[ "$a" == --input-format || "$a" == --input-format=* ]]; then
      STDIN_BUF=$(mktemp)
      cat > "$STDIN_BUF"
      break
    fi
  done
fi
MAX_ATTEMPTS=$(( ${#GPRO_USERS[@]} + 2 ))
ATTEMPT=0
EXIT_CODE=0
KEPT_ACCESS_USERS=""

if [[ "${AGY_ARGS[0]:-}" != models ]]; then store_grant_sweep || true; fi

ARGS_SENT=("${AGY_ARGS[@]}")
ARGV_SLOTS=""
ARGV_GRANTED_USER=""
# shellcheck disable=SC2016  # constant loader script; expanded by the pool account's bash
ARGV_LOADER='
bin=$1; shift; args=("$@")
for i in $FM_AGY_ARGV_SLOTS; do
  f=$FM_AGY_ARGV_DIR/$i
  [ -f "$f" ] && [ -r "$f" ] || { echo "fm-agy-pool: launch argument file $f unreadable" >&2; exit 126; }
  v=; IFS= read -r -d "" v < "$f" || true
  args[i]=$v
done
unset FM_AGY_ARGV_DIR FM_AGY_ARGV_SLOTS
exec "$bin" "${args[@]}"
'
if [[ "${AGY_ARGS[0]:-}" != models ]]; then
  _argv_i=0
  for _argv_i in "${!AGY_ARGS[@]}"; do
    _argv_len=$(LC_ALL=C printf '%s' "${AGY_ARGS[_argv_i]}" | wc -c)
    if (( _argv_len > 512 )); then
      if [[ -z "$ARGV_DIR" ]]; then
        ARGV_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-agy-argv.XXXXXX")
        chmod 0700 "$ARGV_DIR" 2>/dev/null || true
      fi
      printf '%s' "${AGY_ARGS[_argv_i]}" > "$ARGV_DIR/$_argv_i"
      chmod 0600 "$ARGV_DIR/$_argv_i"
      ARGS_SENT[_argv_i]=""
      ARGV_SLOTS="${ARGV_SLOTS:+${ARGV_SLOTS} }${_argv_i}"
    fi
  done
fi

while (( ATTEMPT < MAX_ATTEMPTS )); do
  ATTEMPT=$(( ATTEMPT + 1 ))
  rm -f "$LIVE_LOCK_TIMEOUT_MARK"
  SELECTED_USER=""
  SELECTED_PCT=""
  select_rc=0
  FQD_SNAPSHOT_LOADED=0
  if [[ "${AGY_ARGS[0]:-}" != models ]]; then
    load_fqd_snapshot
    acquire_select_lock
  fi
  selection=$(select_pool_user 8>&-) || select_rc=$?
  if (( select_rc == 76 )); then
    [[ "${AGY_ARGS[0]:-}" == models ]] || exec 8>&-
    fqd_fall_back_to_live
    if [[ "${AGY_ARGS[0]:-}" != models ]]; then
      acquire_select_lock
    fi
    select_rc=0
    selection=$(select_pool_user 8>&-) || select_rc=$?
  fi
  if [[ -n "$selection" ]]; then
    SELECTED_USER="${selection%%|*}"
    SELECTED_PCT="${selection#*|}"
  fi
  if [[ -z "$SELECTED_USER" ]]; then
    if [[ "${AGY_ARGS[0]:-}" != models ]]; then exec 8>&-; fi
    if [[ $CONVERSATION_PINNED -eq 1 ]]; then
      echo "[fm-agy-pool] ERROR: account '$EXPLICIT_USER' owns conversation '$REQ_CONVERSATION' but cannot take the call now; not running it on another account, which would drop the conversation and its cache." >&2
      exit 75
    fi
    if [[ $RETRIED_AFTER_QUOTA -eq 1 ]]; then
      echo "[fm-agy-pool] ERROR: All eligible accounts for model '${ROUTE_MODEL:-default}' are exhausted." >&2
      exit 75
    fi
    if [[ $select_rc -ne 75 ]]; then
      echo "[fm-agy-pool] ERROR: No eligible account in $POOL_CONF for model '${ROUTE_MODEL:-default}' above ${MIN_REMAINING_PCT}% remaining quota." >&2
    fi
    exit 75
  fi

  PCT_LABEL="unknown"
  [[ -n "$SELECTED_PCT" ]] && PCT_LABEL="${SELECTED_PCT}%"
  START_TS=$(now_epoch)
  if [[ "$RUN_LOG_EPHEMERAL" -eq 1 ]]; then : > "$RUN_LOG"; fi
  chmod 0644 "$RUN_LOG" 2>/dev/null || true
  RUN_LOG_OFFSET=$(wc -c < "$RUN_LOG" 2>/dev/null || echo 0)

  echo "[fm-agy-pool] Routing model '${ROUTE_MODEL:-default}' to '$SELECTED_USER' (${PCT_LABEL} remaining, floor=${MIN_REMAINING_PCT}%)..." >&2

  if [[ "${AGY_ARGS[0]:-}" != models ]]; then
    record_sticky_user "$SELECTED_USER"
    record_task_user "$SELECTED_USER"
    mirror_trust
    grant_task_data "$SELECTED_USER"
    store_grant "$SELECTED_USER" || true
    case " $KEPT_ACCESS_USERS " in
      *" $SELECTED_USER "*) ;;
      *)
        keep_group_access
        KEPT_ACCESS_USERS="${KEPT_ACCESS_USERS} ${SELECTED_USER}"
        ;;
    esac
    pre_load=$(account_load "$SELECTED_USER")
    (
      _w_i=0
      while (( _w_i < 40 )); do
        (( $(account_load "$SELECTED_USER") > pre_load )) && break
        sleep 0.25
        _w_i=$(( _w_i + 1 ))
      done
    ) </dev/null >/dev/null 2>&1 &
    exec 8>&-
  fi
  rm -f "$LIVE_LOCK_TIMEOUT_MARK"

  CACHE_LOCK=$(fm_agy_pool_cache_lock_path "$STATE_DIR" "$SELECTED_USER")
  exec 6>>"$CACHE_LOCK"
  chmod 0644 "$CACHE_LOCK" 2>/dev/null || true
  if ! flock -s -n 6; then
    echo "[fm-agy-pool] Waiting for cache cleanup on '$SELECTED_USER' to finish..." >&2
    flock -s 6
  fi

  USE_ARGV_FILES=0
  if [[ -n "$ARGV_SLOTS" && -n "$ARGV_DIR" ]]; then
    if [[ -n "$ARGV_GRANTED_USER" && "$ARGV_GRANTED_USER" != "$SELECTED_USER" ]]; then
      setfacl -x "u:$ARGV_GRANTED_USER" "$ARGV_DIR" "$ARGV_DIR"/* 2>/dev/null || true
      ARGV_GRANTED_USER=""
    fi
    if command -v setfacl >/dev/null 2>&1 \
      && setfacl -m "u:$SELECTED_USER:r-x" "$ARGV_DIR" 2>/dev/null \
      && setfacl -m "u:$SELECTED_USER:r--" "$ARGV_DIR"/* 2>/dev/null; then
      ARGV_GRANTED_USER="$SELECTED_USER"
      USE_ARGV_FILES=1
    else
      echo "[fm-agy-pool] Notice: setfacl failed for launch argument files; falling back to direct argv." >&2
    fi
  fi

  SHARED_CACHE_ENV=()
  if [[ "${AGY_ARGS[0]:-}" != models ]]; then
    shared_cache_env_for_user "$SELECTED_USER"
  fi

  if [[ "$USE_ARGV_FILES" -eq 1 ]]; then
    RUN_CMD=(sudo -H -u "$SELECTED_USER"
      /usr/bin/env -u GEMINI_API_KEY -u GOOGLE_API_KEY -u ANTHROPIC_BASE_URL -u OPENAI_BASE_URL -u LITELLM_BASE_URL
      "${FORWARD_ENV[@]}" ${SHARED_CACHE_ENV[@]+"${SHARED_CACHE_ENV[@]}"}
      "FM_AGY_ARGV_DIR=$ARGV_DIR" "FM_AGY_ARGV_SLOTS=$ARGV_SLOTS"
      /bin/bash -c "$ARGV_LOADER" fm-agy-pool "$AGY_BIN" "${ARGS_SENT[@]}")
  else
    RUN_CMD=(sudo -H -u "$SELECTED_USER"
      /usr/bin/env -u GEMINI_API_KEY -u GOOGLE_API_KEY -u ANTHROPIC_BASE_URL -u OPENAI_BASE_URL -u LITELLM_BASE_URL
      "${FORWARD_ENV[@]}" ${SHARED_CACHE_ENV[@]+"${SHARED_CACHE_ENV[@]}"}
      "$AGY_BIN" "${AGY_ARGS[@]}")
  fi

  _FM_FQD_CALLOUT_DONE=0
  _FM_FQD_SIGNAL=""
  QUOTA_LOG_MATCH="false"
  DRIFT_LOG_MATCH="false"
  unset EXIT_CODE
  trap '_FM_FQD_SIGNAL=HUP; _fm_record_quota_exhaustion "$(_fm_run_log_tail)" "$AGY_QUOTA_STOP_RE" || true; _fm_fqd_error_callout; exit 129' HUP
  trap '_FM_FQD_SIGNAL=TERM; _fm_record_quota_exhaustion "$(_fm_run_log_tail)" "$AGY_QUOTA_STOP_RE" || true; _fm_fqd_error_callout; exit 143' TERM
  LAUNCH_TS=$(now_epoch)
  set +e
  if [[ -t 0 && -t 1 ]]; then
    # Interactive worker pane: script(1) preserves the TTY while capturing output.
    _sc_args=(-q -f -e)
    if [[ "$RUN_LOG_EPHEMERAL" -eq 0 ]]; then _sc_args+=(-a); fi
    script "${_sc_args[@]}" -c "$(printf '%q ' "${RUN_CMD[@]}")" "$RUN_LOG"
    EXIT_CODE=$?
  else
    if [[ -n "$STDIN_BUF" ]]; then exec 3<"$STDIN_BUF"; else exec 3<&0; fi
    _tee_args=()
    if [[ "$RUN_LOG_EPHEMERAL" -eq 0 ]]; then _tee_args+=(-a); fi
    "${RUN_CMD[@]}" 2>&1 <&3 | tee ${_tee_args[@]+"${_tee_args[@]}"} "$RUN_LOG"
    EXIT_CODE=${PIPESTATUS[0]}
    exec 3<&-
  fi
  set -e
  _FM_FQD_SIGNAL=""
  trap 'exit 129' HUP
  trap 'exit 143' TERM

  DURATION=$(( $(now_epoch) - START_TS ))
  (( DURATION < 1 )) && DURATION=1

  HIT_QUOTA="false"
  QUOTA_LOG_MATCH="false"
  DRIFT_LOG_MATCH="false"
  tail_clean=$(_fm_run_log_tail)
  if { (( EXIT_CODE != 0 )) && _fm_record_quota_exhaustion "$tail_clean" "$QUOTA_EXHAUSTION_RE"; } \
    || { (( IS_INTERACTIVE == 1 )) && _fm_record_quota_exhaustion "$tail_clean" "$AGY_QUOTA_STOP_RE"; }; then
    HIT_QUOTA="true"
  elif [[ -n "$tail_clean" ]] && (( EXIT_CODE != 0 )) && grep -Eiq "$CATALOG_DRIFT_RE" <<<"$tail_clean"; then
    DRIFT_LOG_MATCH="true"
    record_catalog_drift "$SELECTED_USER" "${ROUTE_MODEL:-}"
    echo "[fm-agy-pool] Account '$SELECTED_USER' hit catalog drift for model '${ROUTE_MODEL:-default}'; cooling down for ${DRIFT_COOLDOWN_SEC}s." >&2
    if [[ -d "$(dirname "$USAGE_LOG")" ]]; then
      jq -nc \
        --arg ts "$(date -Iseconds)" --arg user "$SELECTED_USER" \
        --arg model "${ROUTE_MODEL:-default}" --arg task "$TASK_LABEL" \
        '{ts: $ts, provider: "google-ai-pro-direct", user: $user, model: $model, task: $task, event: "catalog_drift"}' \
        >> "$USAGE_LOG" 2>/dev/null || true
    fi
  elif [[ $EXIT_CODE -eq 42 ]]; then
    HIT_QUOTA="true"
  fi
  _fm_fqd_error_callout

  record_run "$SELECTED_USER" "$DURATION" "$HIT_QUOTA"
  if [[ "${AGY_ARGS[0]:-}" != models ]] && (( FQD_ACTIVE == 0 )); then
    record_live_quota end "$SELECTED_USER" "$(model_usage_group "${ROUTE_MODEL:-}")"
  fi
  if (( EXIT_CODE == 0 )) && [[ "${AGY_ARGS[0]:-}" != models ]]; then
    record_conversation_owner "$SELECTED_USER" "$(tail -c +"$((RUN_LOG_OFFSET + 1))" "$RUN_LOG" 2>/dev/null | tail -n 200 || true)"
  fi
  AFTER_PCT=$(get_remaining_pct "$SELECTED_USER")

  if [[ -d "$(dirname "$USAGE_LOG")" ]]; then
    jq -nc \
      --arg ts "$(date -Iseconds)" --arg user "$SELECTED_USER" \
      --arg model "${ROUTE_MODEL:-default}" --arg task "$TASK_LABEL" \
      --argjson dur "$DURATION" --argjson rc "$EXIT_CODE" \
      --argjson pct "$AFTER_PCT" --argjson quota "$HIT_QUOTA" \
      '{ts: $ts, provider: "google-ai-pro-direct", user: $user, model: $model, task: $task, duration_sec: $dur, exit_code: $rc, est_remaining_pct: $pct, quota_hit: $quota}' \
      >> "$USAGE_LOG" 2>/dev/null || true
  fi

  if [[ "$QUOTA_LOG_MATCH" == "true" && "$IS_INTERACTIVE" -eq 0 && -z "$EXPLICIT_USER" && "${AGY_ARGS[0]:-}" != models ]]; then
    RETRIED_AFTER_QUOTA=1
    echo "[fm-agy-pool] Rotating away from exhausted account '$SELECTED_USER' to next eligible account..." >&2
    continue
  fi
  if [[ "$DRIFT_LOG_MATCH" == "true" && "$RETRIED_AFTER_DRIFT" -eq 0 && "$IS_INTERACTIVE" -eq 0 && -z "$EXPLICIT_USER" && "${AGY_ARGS[0]:-}" != models ]]; then
    RETRIED_AFTER_DRIFT=1
    echo "[fm-agy-pool] Rotating away from drifted account '$SELECTED_USER' to next eligible account..." >&2
    continue
  fi
  break
done

exit "$EXIT_CODE"
