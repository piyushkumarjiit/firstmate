#!/usr/bin/env bash
# Shared live-query locking, pacing, and model catalog cache helpers for agy pool tools.
# Sourced by bin/fm-agy-pool.sh and bin/fm-agy-model-census.sh.

now_epoch() { date +%s; }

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

# Resolve the directory holding live-query.lock and last-live-query.
# When FQD_LOCK_CONF exists, parse FQD_AGY_STATE_DIR without sourcing; on
# missing/malformed config, report and fall back to STATE_DIR.
resolve_live_lock_dir() {
  local fqd_conf="${FQD_LOCK_CONF:-/etc/fqd/agy-lock.conf}"
  local state_dir="${STATE_DIR:-}"
  _LIVE_LOCK_IS_FQD=0
  _LIVE_LOCK_DIR="$state_dir"
  [[ -e "$fqd_conf" ]] || return 0
  if [[ ! -f "$fqd_conf" || ! -r "$fqd_conf" ]]; then
    echo "[fm-agy-pool] Notice: FQD lock config '$fqd_conf' is unreadable; falling back to '$state_dir'." >&2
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
  done < "$fqd_conf"
  if [[ -z "$found" || "$found" != /* || ! -d "$found" ]]; then
    echo "[fm-agy-pool] Notice: malformed or missing FQD_AGY_STATE_DIR in '$fqd_conf'; falling back to '$state_dir'." >&2
    return 0
  fi
  _LIVE_LOCK_IS_FQD=1
  _LIVE_LOCK_DIR="$found"
}

# Sleep out the remaining PACING_SECONDS gap since the last live query recorded
# in last_file when it was issued for a different account.
_live_pacing_wait() {
  local user="$1" last_file="$2" pacing="$3"
  local last_ts="" last_user="" now elapsed
  if [[ -f "$last_file" ]]; then
    IFS=$'\t' read -r last_ts last_user < "$last_file" || true
  fi
  if [[ -n "$last_user" && "$last_user" != "$user" && "$pacing" -gt 0 && "$last_ts" =~ ^[0-9]+$ ]]; then
    now=$(now_epoch)
    elapsed=$(( now - last_ts ))
    if (( elapsed >= 0 && elapsed < pacing )); then
      sleep "$(( pacing - elapsed ))"
    fi
  fi
}

# Serialize every live agy query (models and /usage) across all homes and tasks
# on this host under one flock file, enforcing PACING_SECONDS between queries on
# different accounts (same-account back-to-back queries are not gapped).
# The gap exists because one host and IP issuing the same command on several
# accounts at once risks Google banning those accounts.
run_live_agy_query() {
  local user="$1"
  shift
  local state_dir="${STATE_DIR:-}"
  local lock_wait="${LIVE_LOCK_WAIT:-30}"
  local pacing="${PACING_SECONDS:-60}"
  local live_timeout="${LIVE_TIMEOUT:-30}"
  local agy_bin="${AGY_BIN:-/usr/local/bin/agy}"
  local timeout_mark="${LIVE_LOCK_TIMEOUT_MARK:-}"
  local _LIVE_LOCK_IS_FQD=0 _LIVE_LOCK_DIR="$state_dir"
  resolve_live_lock_dir
  local lockfile="$_LIVE_LOCK_DIR/live-query.lock" last_file="$_LIVE_LOCK_DIR/last-live-query"
  if (( _LIVE_LOCK_IS_FQD == 1 )) && [[ ! -f "$lockfile" || ! -w "$lockfile" || ! -f "$last_file" || ! -w "$last_file" ]]; then
    echo "[fm-agy-pool] Notice: FQD lock files '$lockfile' and '$last_file' must both exist and be writable; falling back to '$state_dir'." >&2
    _LIVE_LOCK_IS_FQD=0
    lockfile="$state_dir/live-query.lock"
    last_file="$state_dir/last-live-query"
  fi
  if (( _LIVE_LOCK_IS_FQD == 0 )) && [[ ! -e "$lockfile" ]]; then
    : > "$lockfile" 2>/dev/null || true
    chmod 0644 "$lockfile" 2>/dev/null || true
  fi
  if [[ -n "$timeout_mark" && -e "$timeout_mark" ]]; then
    echo "[fm-agy-pool] Notice: live-query.lock already timed out in this run; skipping live query for '$user'." >&2
    return 1
  fi
  _live_pacing_wait "$user" "$last_file" "$pacing"
  local rc=0 err_buf=""
  err_buf=$(mktemp "${TMPDIR:-/tmp}/fm-agy-live-err.XXXXXX" 2>/dev/null || true)
  (
    if ! flock -x -w "$lock_wait" 9; then
      echo "[fm-agy-pool] Notice: live-query.lock wait timed out after ${lock_wait}s; skipping live query for '$user'." >&2
      if [[ -n "$timeout_mark" ]]; then
        : > "$timeout_mark" 2>/dev/null || true
      fi
      exit 1
    fi
    _live_pacing_wait "$user" "$last_file" "$pacing"
    local qrc=0
    local -a cmd=(sudo -n -u "$user" -H "$agy_bin" "$@")
    if command -v timeout >/dev/null 2>&1 && (( live_timeout > 0 )); then
      cmd=(timeout "$live_timeout" "${cmd[@]}")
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

parse_agy_models_output() {
  tr -d '\r' | awk -F'\t' '{
    id = (NF >= 2) ? $1 : $0
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", id)
    if (id ~ /^[A-Za-z0-9][A-Za-z0-9._-]+$/ && tolower(id) !~ /^(error|warning|notice|fetching)$/ && !seen[id]++) print id
  }'
}

# Atomically write <user>.models.json in STATE_DIR in the format fm-agy-pool reads.
fm_agy_write_models_cache() {
  local user="$1" fetched_ts="$2"
  shift 2
  local state_dir="${STATE_DIR:-}"
  local cfile="$state_dir/${user}.models.json" tmp json
  json=$(printf '%s\n' "$@" | grep -v '^$' | jq -R . | jq -s --arg u "$user" --argjson ts "$fetched_ts" '{user: $u, fetched_at: $ts, models: .}')
  tmp=$(mktemp "$state_dir/.${user}.models.XXXXXX" 2>/dev/null || true)
  if [[ -n "$tmp" ]]; then
    printf '%s\n' "$json" > "$tmp"
    chmod 0644 "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$cfile" 2>/dev/null || { cat "$tmp" > "$cfile"; rm -f "$tmp"; }
  else
    printf '%s\n' "$json" > "$cfile"
  fi
  chmod 0644 "$cfile" 2>/dev/null || true
}
