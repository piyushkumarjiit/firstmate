#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034
# fm-notify-lib.sh - core library for Firstmate ntfy phone paging.
#
# Provides config parsing, permission/topic/URL validation, secret redaction,
# event classification, cross-hook deduplication, rate limiting, quiet hours,
# batching, posture resolution, and audit logging.
#
# Callers (bin/fm-notify.sh) set FM_HOME, STATE, CONFIG before sourcing.

FM_NOTIFY_LIB_SOURCED=1

fm_notify_now_epoch() {
  if [ -n "${FM_NTFY_NOW_EPOCH:-}" ]; then
    printf '%s\n' "$FM_NTFY_NOW_EPOCH"
  else
    date +%s
  fi
}

fm_notify_iso_from_epoch() {
  local epoch=$1
  if date -u -d "@$epoch" '+%Y-%m-%dT%H:%M:%SZ' >/dev/null 2>&1; then
    date -u -d "@$epoch" '+%Y-%m-%dT%H:%M:%SZ'
  else
    date -u -r "$epoch" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u '+%Y-%m-%dT%H:%M:%SZ'
  fi
}

fm_notify_sha8() {
  local input=$1 hash=""
  if command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$input" | sha256sum | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$input" | shasum -a 256 | awk '{print $1}')
  elif command -v openssl >/dev/null 2>&1; then
    hash=$(printf '%s' "$input" | openssl dgst -sha256 | awk '{print $NF}')
  fi
  printf '%.8s\n' "$hash"
}

fm_notify_lock_acquire() {
  local lockdir=$1 attempts=0 max_attempts=100 pid
  mkdir -p "$(dirname "$lockdir")" 2>/dev/null || return 1
  while ! mkdir "$lockdir" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [ -f "$lockdir/pid" ]; then
      pid=$(cat "$lockdir/pid" 2>/dev/null || true)
      case "$pid" in
        ''|*[!0-9]*) ;;
        *)
          if ! kill -0 "$pid" 2>/dev/null; then
            rm -rf "$lockdir" 2>/dev/null || true
            continue
          fi
          ;;
      esac
    fi
    if [ "$attempts" -ge "$max_attempts" ]; then
      return 1
    fi
    sleep 0.05
  done
  printf '%s\n' "$$" > "$lockdir/pid" 2>/dev/null || true
  return 0
}

fm_notify_lock_release() {
  local lockdir=$1
  rm -rf "$lockdir" 2>/dev/null || true
}

fm_notify_file_mode_private() {
  local path=$1 mode=""
  if mode=$(stat -c '%a' "$path" 2>/dev/null); then
    :
  elif mode=$(stat -f '%Lp' "$path" 2>/dev/null); then
    :
  else
    return 1
  fi
  case "$mode" in
    ''|*[!0-7]*) return 1 ;;
  esac
  # Group and world bits (last two octal digits) must be 00.
  [ $(( 8#$mode & 8#077 )) -eq 0 ]
}

fm_notify_reset_config() {
  FM_NTFY_SERVER=""
  FM_NTFY_TOPIC=""
  FM_NTFY_ENABLED="true"
  FM_NTFY_LABEL="FM"
  FM_NTFY_POSTURE_POLICY="away_and_urgent"
  FM_NTFY_REDACT_MODE="standard"
  FM_NTFY_BATCH_SECS="300"
  FM_NTFY_RATE_MAX_PER_HOUR="12"
  FM_NTFY_RATE_MAX_PER_DAY="80"
  FM_NTFY_QUIET_HOURS=""
  FM_NTFY_QUIET_ALLOW_HIGH="false"
  FM_NTFY_TZ=""
  FM_NTFY_IMMEDIATE_REVIEW="false"
  FM_NTFY_TOKEN=""
  FM_NTFY_CONFIG_ERROR=""
}

fm_notify_trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

fm_notify_load_config() {
  local cfg="$CONFIG/ntfy" token_file="$CONFIG/ntfy-token"
  local line key val
  fm_notify_reset_config

  [ -e "$cfg" ] || { FM_NTFY_CONFIG_ERROR="config/ntfy absent"; return 2; }
  [ -f "$cfg" ] && [ ! -L "$cfg" ] || { FM_NTFY_CONFIG_ERROR="config/ntfy must be a regular file"; return 1; }
  fm_notify_file_mode_private "$cfg" || { FM_NTFY_CONFIG_ERROR="config/ntfy permissions too open (must be 0600)"; return 1; }

  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    line=$(fm_notify_trim "$line")
    case "$line" in
      ''|'#'*) continue ;;
      *=*)
        key=$(fm_notify_trim "${line%%=*}")
        val=$(fm_notify_trim "${line#*=}")
        case "$key" in
          server) FM_NTFY_SERVER="${val%/}" ;;
          topic) FM_NTFY_TOPIC="$val" ;;
          enabled) FM_NTFY_ENABLED="$val" ;;
          label) FM_NTFY_LABEL="$val" ;;
          posture_policy) FM_NTFY_POSTURE_POLICY="$val" ;;
          redact_mode) FM_NTFY_REDACT_MODE="$val" ;;
          batch_secs) FM_NTFY_BATCH_SECS="$val" ;;
          rate_max_per_hour) FM_NTFY_RATE_MAX_PER_HOUR="$val" ;;
          rate_max_per_day) FM_NTFY_RATE_MAX_PER_DAY="$val" ;;
          quiet_hours) FM_NTFY_QUIET_HOURS="$val" ;;
          quiet_allow_high) FM_NTFY_QUIET_ALLOW_HIGH="$val" ;;
          tz) FM_NTFY_TZ="$val" ;;
          immediate_review) FM_NTFY_IMMEDIATE_REVIEW="$val" ;;
          *) FM_NTFY_CONFIG_ERROR="unknown config key: $key"; return 1 ;;
        esac
        ;;
      *)
        FM_NTFY_CONFIG_ERROR="malformed line in config/ntfy"
        return 1
        ;;
    esac
  done < "$cfg"

  case "$FM_NTFY_ENABLED" in
    true|false) ;;
    *) FM_NTFY_CONFIG_ERROR="invalid enabled value: $FM_NTFY_ENABLED"; return 1 ;;
  esac
  [ "$FM_NTFY_ENABLED" = "true" ] || { FM_NTFY_CONFIG_ERROR="disabled"; return 3; }

  case "$FM_NTFY_SERVER" in
    https://*) ;;
    http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*) ;;
    *) FM_NTFY_CONFIG_ERROR="server must use https:// (got non-https URL)"; return 1 ;;
  esac

  case "$FM_NTFY_TOPIC" in
    '') FM_NTFY_CONFIG_ERROR="topic is required"; return 1 ;;
  esac
  if [ "${#FM_NTFY_TOPIC}" -gt 64 ] || ! printf '%s' "$FM_NTFY_TOPIC" | grep -Eq '^[-_A-Za-z0-9]{1,64}$'; then
    FM_NTFY_CONFIG_ERROR="invalid topic format (must match ^[-_A-Za-z0-9]{1,64}\$)"
    return 1
  fi

  case "$FM_NTFY_POSTURE_POLICY" in
    away_and_urgent|always|away_only) ;;
    *) FM_NTFY_CONFIG_ERROR="invalid posture_policy: $FM_NTFY_POSTURE_POLICY"; return 1 ;;
  esac
  case "$FM_NTFY_REDACT_MODE" in
    standard|strict) ;;
    *) FM_NTFY_CONFIG_ERROR="invalid redact_mode: $FM_NTFY_REDACT_MODE"; return 1 ;;
  esac
  case "$FM_NTFY_BATCH_SECS" in
    ''|*[!0-9]*) FM_NTFY_CONFIG_ERROR="invalid batch_secs: $FM_NTFY_BATCH_SECS"; return 1 ;;
  esac
  case "$FM_NTFY_RATE_MAX_PER_HOUR" in
    ''|*[!0-9]*) FM_NTFY_CONFIG_ERROR="invalid rate_max_per_hour"; return 1 ;;
  esac
  case "$FM_NTFY_RATE_MAX_PER_DAY" in
    ''|*[!0-9]*) FM_NTFY_CONFIG_ERROR="invalid rate_max_per_day"; return 1 ;;
  esac
  case "$FM_NTFY_QUIET_ALLOW_HIGH" in
    true|false) ;;
    *) FM_NTFY_CONFIG_ERROR="invalid quiet_allow_high"; return 1 ;;
  esac
  case "$FM_NTFY_IMMEDIATE_REVIEW" in
    true|false) ;;
    *) FM_NTFY_CONFIG_ERROR="invalid immediate_review"; return 1 ;;
  esac
  if [ -n "$FM_NTFY_QUIET_HOURS" ]; then
    if ! printf '%s' "$FM_NTFY_QUIET_HOURS" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$'; then
      FM_NTFY_CONFIG_ERROR="invalid quiet_hours format (expected HH:MM-HH:MM)"
      return 1
    fi
  fi

  if [ -e "$token_file" ]; then
    [ -f "$token_file" ] && [ ! -L "$token_file" ] || { FM_NTFY_CONFIG_ERROR="config/ntfy-token must be a regular file"; return 1; }
    fm_notify_file_mode_private "$token_file" || { FM_NTFY_CONFIG_ERROR="config/ntfy-token permissions too open (must be 0600)"; return 1; }
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      line=$(fm_notify_trim "$line")
      case "$line" in ''|'#'*) continue ;; esac
      FM_NTFY_TOKEN="$line"
      break
    done < "$token_file"
  fi
  return 0
}

fm_notify_server_host() {
  local s=${1#https://}
  s=${s#http://}
  printf '%s' "${s%%/*}"
}

fm_notify_posture() {
  if [ -f "$STATE/.afk-contract" ]; then
    if grep -q '^mode: quiet$' "$STATE/.afk-contract" 2>/dev/null; then
      printf 'quiet\n'
    else
      printf 'away\n'
    fi
  elif [ -f "$STATE/.afk" ]; then
    if [ "$(cat "$STATE/.afk" 2>/dev/null || true)" = "quiet" ]; then
      printf 'quiet\n'
    else
      printf 'away\n'
    fi
  else
    printf 'present\n'
  fi
}

fm_notify_posture_allows() {
  local posture=$1 priority=$2 policy=${3:-$FM_NTFY_POSTURE_POLICY}
  case "$policy" in
    always) return 0 ;;
    away_only)
      [ "$posture" = "away" ] && return 0
      return 1
      ;;
    away_and_urgent)
      if [ "$posture" = "away" ]; then
        return 0
      fi
      [ "$priority" -ge 4 ] && return 0
      return 1
      ;;
  esac
  return 1
}

fm_notify_is_quiet_hours() {
  local qh=${1:-$FM_NTFY_QUIET_HOURS} tz=${2:-$FM_NTFY_TZ} now_epoch=${3:-}
  local start_str end_str start_h start_m end_h end_m start_min end_min cur_hm cur_h cur_m cur_min
  [ -n "$qh" ] || return 1
  [ -n "$now_epoch" ] || now_epoch=$(fm_notify_now_epoch)

  start_str=${qh%-*}
  end_str=${qh#*-}
  start_h=${start_str%:*}
  start_m=${start_str#*:}
  end_h=${end_str%:*}
  end_m=${end_str#*:}
  start_min=$(( 10#$start_h * 60 + 10#$start_m ))
  end_min=$(( 10#$end_h * 60 + 10#$end_m ))
  [ "$start_min" -ne "$end_min" ] || return 1

  if [ -n "$tz" ]; then
    cur_hm=$(TZ="$tz" date -d "@$now_epoch" '+%H:%M' 2>/dev/null || TZ="$tz" date -r "$now_epoch" '+%H:%M' 2>/dev/null)
  else
    cur_hm=$(date -d "@$now_epoch" '+%H:%M' 2>/dev/null || date -r "$now_epoch" '+%H:%M' 2>/dev/null)
  fi
  [ -n "$cur_hm" ] || return 1
  cur_h=${cur_hm%:*}
  cur_m=${cur_hm#*:}
  cur_min=$(( 10#$cur_h * 60 + 10#$cur_m ))

  if [ "$start_min" -lt "$end_min" ]; then
    [ "$cur_min" -ge "$start_min" ] && [ "$cur_min" -lt "$end_min" ]
  else
    [ "$cur_min" -ge "$start_min" ] || [ "$cur_min" -lt "$end_min" ]
  fi
}

# Scrub ANSI escapes, control chars, secret tokens, key=value secrets, URL
# userinfo, and local home paths; collapse whitespace to single spaces.
fm_notify_redact_text() {
  local input=$1
  python3 -c '
import re, sys
s = sys.argv[1]
s = re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]", "", s)
s = re.sub(r"[\x00-\x1f\x7f]+", " ", s)
s = re.sub(r"\b(tk_[A-Za-z0-9]{10,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]+)\b", "[REDACTED]", s)
s = re.sub(r"(?i)\b(password|passwd|secret|token|api[_-]?key|private[_-]?key)([=: ]+)([^ \t\r\n]+)", r"\1\2[REDACTED]", s)
s = re.sub(r"(https?://)[^/@:\s]+:[^/@\s]+@", r"\1[REDACTED]@", s)
s = re.sub(r"/(?:home|Users)/[^/\s]+", "~", s)
s = re.sub(r" {2,}", " ", s).strip()
sys.stdout.write(s)
' "$input"
}

fm_notify_utf8_truncate_bytes() {
  local input=$1 max_bytes=$2
  python3 -c '
import sys
s = sys.argv[1]
limit = int(sys.argv[2])
b = s.encode("utf-8")
if len(b) <= limit:
    sys.stdout.write(s)
elif limit <= 3:
    sys.stdout.write(b[:limit].decode("utf-8", errors="ignore"))
else:
    cut = b[:limit - 3].decode("utf-8", errors="ignore")
    sys.stdout.write(cut + "...")
' "$input" "$max_bytes"
}

fm_notify_resolve_project() {
  local task_id=${1:-} origin=${2:-} meta="" proj="" m line
  if [ -n "$task_id" ] && [ -f "$STATE/$task_id.meta" ]; then
    meta="$STATE/$task_id.meta"
  elif [ -n "$task_id" ]; then
    for m in "$STATE"/*.meta; do
      [ -f "$m" ] || continue
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          window=*|terminal=*|t3_thread_id=*)
            if [ "${line#*=}" = "$task_id" ]; then
              meta=$m
              break
            fi
            ;;
        esac
      done < "$m"
      [ -z "$meta" ] || break
    done
  fi
  if [ -z "$meta" ] && [ -n "$origin" ] && [ -f "$STATE/$origin.meta" ]; then
    meta="$STATE/$origin.meta"
  fi
  if [ -n "$meta" ]; then
    proj=$(awk -F= '/^(project|repo)=/{v=$2} END{print v}' "$meta" 2>/dev/null || true)
    proj=${proj%/}
    proj=${proj##*/}
  fi
  if [ -n "$proj" ]; then
    printf '%s' "$proj"
  elif [ -n "$origin" ]; then
    printf '%s' "$origin"
  elif [ -n "$task_id" ]; then
    printf '%s' "$task_id"
  else
    printf 'Firstmate'
  fi
}

# Strip raw internal status verbs / timestamps / key tags for plain-English output.
fm_notify_plain_summary() {
  local raw=$1
  python3 -c '
import re, sys
s = sys.argv[1]
s = re.sub(r"\[(?:at|key)=[^\]]*\]", "", s)
s = re.sub(r"^(?:check|stale|signal|heartbeat):\s*", "", s, flags=re.IGNORECASE)
s = re.sub(r"^(?:done|failed|blocked|needs-decision|working|paused|resolved|captain-held)\s*:\s*", "", s, flags=re.IGNORECASE)
s = re.sub(r"\[security-destructive\]", "", s, flags=re.IGNORECASE)
s = re.sub(r"\s+", " ", s).strip()
sys.stdout.write(s)
' "$raw"
}

fm_notify_class_defaults() {
  local cls=$1 posture=$2
  FM_CLS_PRIORITY=3
  FM_CLS_TAGS="bell"
  FM_CLS_STRICT_TITLE="Notification"
  FM_CLS_STRICT_BODY="Check Firstmate session"
  case "$cls" in
    wedge_alarm)
      FM_CLS_PRIORITY=5
      FM_CLS_TAGS="rotating_light,warning"
      FM_CLS_STRICT_TITLE="Supervisor stalled"
      FM_CLS_STRICT_BODY="Supervisor is stalled - check Firstmate session"
      ;;
    security_destructive)
      FM_CLS_PRIORITY=5
      FM_CLS_TAGS="shield,warning"
      FM_CLS_STRICT_TITLE="Security approval"
      FM_CLS_STRICT_BODY="Security or destructive approval needed - check Firstmate session"
      ;;
    credential_needed)
      FM_CLS_PRIORITY=4
      FM_CLS_TAGS="key,lock"
      FM_CLS_STRICT_TITLE="Login needed"
      FM_CLS_STRICT_BODY="Authentication needed - check Firstmate session"
      ;;
    decision_needed)
      if [ "$posture" = "away" ]; then
        FM_CLS_PRIORITY=4
      else
        FM_CLS_PRIORITY=3
      fi
      FM_CLS_TAGS="question"
      FM_CLS_STRICT_TITLE="Decision needed"
      FM_CLS_STRICT_BODY="Decision needed - check Firstmate session"
      ;;
    review_ready)
      FM_CLS_PRIORITY=3
      FM_CLS_TAGS="white_check_mark"
      FM_CLS_STRICT_TITLE="Review ready"
      FM_CLS_STRICT_BODY="Pull request ready for review - check Firstmate session"
      ;;
    away_waiting)
      FM_CLS_PRIORITY=2
      FM_CLS_TAGS="inbox_tray"
      FM_CLS_STRICT_TITLE="Waiting summary"
      FM_CLS_STRICT_BODY="Items waiting - check Firstmate session"
      ;;
  esac
}

fm_notify_dedupe_cooldown() {
  case "$1" in
    review_ready) printf '1800\n' ;;
    decision_needed) printf '2592000\n' ;;
    credential_needed) printf '900\n' ;;
    wedge_alarm|security_destructive) printf '300\n' ;;
    *) printf '300\n' ;;
  esac
}

# Returns 0 if allowed to send, 1 if deduped within cooldown (unless an urgent
# priority-5 escalation outranks it). decision:* keys are retained for 30 days
# so an open decision (same id+occurrence) never re-pages across reminders.
fm_notify_dedupe_check_locked() {
  local dedupe_key=$1 priority=$2 cls=$3 now=$4
  local file="$STATE/.ntfy-dedupe.tsv" cooldown cutoff decision_cutoff row_cutoff tmp found_prio=-1
  [ -n "$dedupe_key" ] || return 0
  cooldown=$(fm_notify_dedupe_cooldown "$cls")
  cutoff=$((now - 86400))
  decision_cutoff=$((now - 2592000))
  [ -f "$file" ] || return 0

  tmp=$(mktemp "$STATE/.ntfy-dedupe.XXXXXX") || return 0
  while IFS=$'\t' read -r ts key prio || [ -n "$ts" ]; do
    case "$ts" in ''|*[!0-9]*) continue ;; esac
    case "$key" in
      decision:*) row_cutoff=$decision_cutoff ;;
      *) row_cutoff=$cutoff ;;
    esac
    [ "$ts" -ge "$row_cutoff" ] || continue
    printf '%s\t%s\t%s\n' "$ts" "$key" "$prio" >> "$tmp"
    if [ "$key" = "$dedupe_key" ] && [ $((now - ts)) -lt "$cooldown" ]; then
      case "$prio" in
        ''|*[!0-9]*) ;;
        *) [ "$prio" -gt "$found_prio" ] && found_prio=$prio ;;
      esac
    fi
  done < "$file"
  mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"

  if [ "$found_prio" -ge 0 ]; then
    [ "$priority" -eq 5 ] && [ "$found_prio" -lt 5 ] && return 0
    return 1
  fi
  return 0
}

fm_notify_dedupe_record_locked() {
  local dedupe_key=$1 priority=$2 now=$3
  local file="$STATE/.ntfy-dedupe.tsv"
  [ -n "$dedupe_key" ] || return 0
  printf '%s\t%s\t%s\n' "$now" "$dedupe_key" "$priority" >> "$file"
}

# Prune rate log >24h and count 1h and 24h sends.
fm_notify_rate_counts_locked() {
  local now=$1
  local file="$STATE/.ntfy-rate.log" hour_cut=$((now - 3600)) day_cut=$((now - 86400)) tmp
  FM_RATE_1H=0
  FM_RATE_24H=0
  [ -f "$file" ] || return 0
  tmp=$(mktemp "$STATE/.ntfy-rate.XXXXXX") || return 0
  while IFS= read -r ts || [ -n "$ts" ]; do
    case "$ts" in ''|*[!0-9]*) continue ;; esac
    [ "$ts" -ge "$day_cut" ] || continue
    printf '%s\n' "$ts" >> "$tmp"
    FM_RATE_24H=$((FM_RATE_24H + 1))
    [ "$ts" -ge "$hour_cut" ] && FM_RATE_1H=$((FM_RATE_1H + 1))
  done < "$file"
  mv -f "$tmp" "$file" 2>/dev/null || rm -f "$tmp"
}

fm_notify_rate_allow_locked() {
  local priority=$1 now=$2 safety_max=200
  fm_notify_rate_counts_locked "$now"
  if [ "$priority" -ge 5 ]; then
    [ "$FM_RATE_24H" -lt "$safety_max" ] && return 0
    return 1
  fi
  [ "$FM_RATE_1H" -lt "$FM_NTFY_RATE_MAX_PER_HOUR" ] || return 1
  [ "$FM_RATE_24H" -lt "$FM_NTFY_RATE_MAX_PER_DAY" ] || return 1
  return 0
}

fm_notify_rate_record_locked() {
  local now=$1
  printf '%s\n' "$now" >> "$STATE/.ntfy-rate.log"
}

fm_notify_batch_append_locked() {
  local epoch=$1 cls=$2 project=$3 summary=$4 click=$5
  local file="$STATE/.ntfy-batch.jsonl"
  python3 -c '
import json, sys
row = {
    "epoch": int(sys.argv[1]),
    "class": sys.argv[2],
    "project": sys.argv[3],
    "summary": sys.argv[4],
    "click": sys.argv[5],
}
sys.stdout.write(json.dumps(row, separators=(",", ":")) + "\n")
' "$epoch" "$cls" "$project" "$summary" "$click" >> "$file"
}

fm_notify_batch_drop_first_locked() {
  local n=$1 file="$STATE/.ntfy-batch.jsonl" tmp
  case "$n" in ''|*[!0-9]*|0) return 0 ;; esac
  [ -s "$file" ] || return 0
  tmp=$(mktemp "$STATE/.ntfy-batch.XXXXXX") || return 1
  if tail -n +$((n + 1)) "$file" > "$tmp"; then
    mv -f "$tmp" "$file" 2>/dev/null || { rm -f "$tmp"; return 1; }
  else
    rm -f "$tmp"
    return 1
  fi
}

fm_notify_audit_log_locked() {
  local epoch=$1 outcome=$2 http_status=$3 attempts=$4 cls=$5 priority=$6 posture=$7 task=$8 dedupe_key=$9 title=${10} server_host=${11}
  local log_file="$STATE/ntfy-log.jsonl" iso line_count tmp
  iso=$(fm_notify_iso_from_epoch "$epoch")
  python3 -c '
import json, sys
row = {
    "epoch": int(sys.argv[1]),
    "iso": sys.argv[2],
    "outcome": sys.argv[3],
    "http_status": int(sys.argv[4]) if sys.argv[4].isdigit() else 0,
    "attempts": int(sys.argv[5]) if sys.argv[5].isdigit() else 0,
    "class": sys.argv[6],
    "priority": int(sys.argv[7]) if sys.argv[7].isdigit() else 0,
    "posture": sys.argv[8],
    "task": sys.argv[9],
    "dedupe_key": sys.argv[10],
    "title": sys.argv[11],
    "server": sys.argv[12],
}
sys.stdout.write(json.dumps(row, separators=(",", ":")) + "\n")
' "$epoch" "$iso" "$outcome" "$http_status" "$attempts" "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host" >> "$log_file"
  chmod 0600 "$log_file" 2>/dev/null || true
  line_count=$(wc -l < "$log_file" 2>/dev/null || echo 0)
  if [ "$line_count" -gt 1000 ]; then
    tmp=$(mktemp "$STATE/.ntfy-log.XXXXXX") || return 0
    if tail -n 500 "$log_file" > "$tmp" 2>/dev/null && mv -f "$tmp" "$log_file"; then
      chmod 0600 "$log_file" 2>/dev/null || true
    else
      rm -f "$tmp"
    fi
  fi
}

fm_notify_audit_log() {
  local lock="$STATE/.ntfy.lock"
  if fm_notify_lock_acquire "$lock"; then
    fm_notify_audit_log_locked "$@"
    fm_notify_lock_release "$lock"
  fi
}
