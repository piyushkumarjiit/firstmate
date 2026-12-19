#!/usr/bin/env bash
# fm-notify.sh - opt-in, default-off ntfy phone paging for Firstmate.
#
# Usage:
#   fm-notify.sh test [--priority 1-5] [--dry-run]
#   fm-notify.sh send --class <class> --title <title> --body <body>
#       [--priority 1-5] [--tags <csv>] [--click <url>] [--task <id>]
#       [--dedupe-key <key>] [--force] [--dry-run]
#   fm-notify.sh hook <wake|captain-hold|pr-ready|branch-captain|wedge-alarm> <args...>
#   fm-notify.sh flush-batch [--dry-run]
#   fm-notify.sh status
#   fm-notify.sh doctor [--offline]
#
# Environment:
#   FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE  Resolve home paths.
#   FM_NTFY_DISABLED=1                              Kill switch (no-op exit 0).
#   FM_NTFY_DRY_RUN=1                               Print request, no network.
#   FM_NTFY_TRANSPORT=mock + FM_NTFY_MOCK_LOG=path  Test transport seam.
#   FM_NTFY_NOW_EPOCH=<epoch>                       Clock override for tests.
#   FM_NTFY_SYNC=1                                  Run hook delivery synchronously.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-notify-lib.sh
. "$SCRIPT_DIR/fm-notify-lib.sh"
fm_notify_reset_config

usage() {
  sed -n '2,20p' "$SCRIPT_DIR/fm-notify.sh" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

fm_notify_http_post() {
  local cls=$1 title=$2 body=$3 priority=$4 tags=$5 click=$6
  local topic_hash8 server_host attempts=0 max_attempts=3 http_status=0 curl_rc=0
  local hdr_tmp="" body_tmp="" retry_after="" backoff_list="" b=0
  FM_POST_OUTCOME="failed_network"
  FM_POST_STATUS=0
  FM_POST_ATTEMPTS=0

  topic_hash8=$(fm_notify_sha8 "$FM_NTFY_TOPIC")
  server_host=$(fm_notify_server_host "$FM_NTFY_SERVER")

  if [ "${FM_NTFY_TRANSPORT:-}" = "mock" ]; then
    FM_POST_OUTCOME="sent"
    FM_POST_STATUS=200
    FM_POST_ATTEMPTS=1
    if [ -n "${FM_NTFY_MOCK_LOG:-}" ]; then
      python3 -c '
import json, sys
row = {
    "server": sys.argv[1],
    "topic_hash8": sys.argv[2],
    "class": sys.argv[3],
    "title": sys.argv[4],
    "priority": int(sys.argv[5]),
    "tags": sys.argv[6],
    "click": sys.argv[7],
    "body": sys.argv[8],
    "auth_set": bool(sys.argv[9]),
}
with open(sys.argv[10], "a", encoding="utf-8") as f:
    f.write(json.dumps(row, separators=(",", ":")) + "\n")
' "$server_host" "$topic_hash8" "$cls" "$title" "$priority" "$tags" "$click" "$body" "$FM_NTFY_TOKEN" "$FM_NTFY_MOCK_LOG"
    fi
    return 0
  fi

  local -a proto_args=(--proto '=https')
  case "$FM_NTFY_SERVER" in
    http://127.0.0.1*|http://localhost*) proto_args=(--proto '=http,https') ;;
  esac

  backoff_list="${FM_NTFY_RETRY_BACKOFF_SECS:-2 5}"
  local -a backoffs=()
  local item
  for item in $backoff_list; do
    backoffs+=("$item")
  done

  hdr_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-ntfy-hdr.XXXXXX") || return 1
  body_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-ntfy-body.XXXXXX") || { rm -f "$hdr_tmp"; return 1; }

  local auth_header=""
  if [ -n "$FM_NTFY_TOKEN" ]; then
    case "$FM_NTFY_TOKEN" in
      Basic\ *) auth_header="$FM_NTFY_TOKEN" ;;
      *) auth_header="Bearer $FM_NTFY_TOKEN" ;;
    esac
  fi

  local retry_429_done=0
  while [ "$attempts" -lt "$max_attempts" ]; do
    attempts=$((attempts + 1))
    : > "$hdr_tmp"
    : > "$body_tmp"
    curl_rc=0
    http_status=$(
      {
        printf 'url = "%s/%s"\n' "$FM_NTFY_SERVER" "$FM_NTFY_TOPIC"
        if [ -n "$auth_header" ]; then
          printf 'header = "Authorization: %s"\n' "$auth_header"
        fi
      } | curl --config - \
        --silent --show-error \
        --connect-timeout 5 --max-time 10 \
        "${proto_args[@]}" \
        --tlsv1.2 \
        -D "$hdr_tmp" \
        -o "$body_tmp" \
        -w '%{http_code}' \
        -H "Title: $title" \
        -H "Priority: $priority" \
        -H "Tags: $tags" \
        ${click:+-H "Click: $click"} \
        --data-binary "$body" 2>/dev/null
    ) || curl_rc=$?

    case "$http_status" in
      ''|*[!0-9]*) http_status=0 ;;
    esac
    FM_POST_STATUS=$http_status
    FM_POST_ATTEMPTS=$attempts

    if [ "$curl_rc" -eq 0 ] && [ "$http_status" -ge 200 ] && [ "$http_status" -lt 300 ]; then
      FM_POST_OUTCOME="sent"
      rm -f "$hdr_tmp" "$body_tmp"
      return 0
    fi

    if [ "$http_status" -eq 429 ]; then
      if [ "$retry_429_done" -eq 0 ]; then
        retry_after=$(awk 'BEGIN{IGNORECASE=1} /^Retry-After:/{gsub(/\r/,"",$2); print $2; exit}' "$hdr_tmp" 2>/dev/null || true)
        case "$retry_after" in
          ''|*[!0-9]*) retry_after="" ;;
        esac
        if [ -n "$retry_after" ] && [ "$retry_after" -le 15 ]; then
          retry_429_done=1
          [ "$retry_after" -eq 0 ] || sleep "$retry_after"
          continue
        fi
      fi
      FM_POST_OUTCOME="rate_limited_remote"
      rm -f "$hdr_tmp" "$body_tmp"
      return 1
    fi

    if [ "$http_status" -ge 400 ] && [ "$http_status" -lt 500 ]; then
      FM_POST_OUTCOME="failed_http"
      rm -f "$hdr_tmp" "$body_tmp"
      return 1
    fi

    # Retry on transient network errors or 5xx.
    local should_retry=0
    case "$curl_rc" in
      6|7|28|35|52|56) should_retry=1 ;;
    esac
    [ "$http_status" -ge 500 ] && should_retry=1

    if [ "$should_retry" -eq 1 ] && [ "$attempts" -lt "$max_attempts" ]; then
      b="${backoffs[$((attempts - 1))]:-2}"
      [ "$b" -eq 0 ] 2>/dev/null || sleep "$b"
      continue
    fi

    if [ "$http_status" -ge 500 ]; then
      FM_POST_OUTCOME="failed_http"
    else
      FM_POST_OUTCOME="failed_network"
    fi
    rm -f "$hdr_tmp" "$body_tmp"
    return 1
  done

  rm -f "$hdr_tmp" "$body_tmp"
  return 1
}

fm_notify_deliver_and_log() {
  local now=$1 cls=$2 title=$3 body=$4 priority=$5 tags=$6 click=$7 posture=$8 task=$9 dedupe_key=${10}
  local server_host rc=0
  server_host=$(fm_notify_server_host "$FM_NTFY_SERVER")
  fm_notify_http_post "$cls" "$title" "$body" "$priority" "$tags" "$click" || rc=$?
  fm_notify_audit_log "$now" "$FM_POST_OUTCOME" "$FM_POST_STATUS" "$FM_POST_ATTEMPTS" \
    "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
  return "$rc"
}

fm_notify_print_dry_run() {
  local verdict=$1 cls=$2 title=$3 body=$4 priority=$5 tags=$6 click=$7
  local body_bytes server_host topic_hash8
  body_bytes=$(printf '%s' "$body" | wc -c | tr -d ' ')
  server_host=$(fm_notify_server_host "$FM_NTFY_SERVER")
  topic_hash8=$(fm_notify_sha8 "$FM_NTFY_TOPIC")
  printf 'DRY_RUN verdict=%s\n' "$verdict"
  printf 'URL: %s/<redacted:%s>\n' "$FM_NTFY_SERVER" "$topic_hash8"
  printf 'Server: %s\n' "$server_host"
  printf 'Class: %s\n' "$cls"
  printf 'Title: %s\n' "$title"
  printf 'Priority: %s\n' "$priority"
  printf 'Tags: %s\n' "$tags"
  [ -z "$click" ] || printf 'Click: %s\n' "$click"
  [ -z "$FM_NTFY_TOKEN" ] || printf 'Authorization: Bearer [REDACTED]\n'
  printf 'Body (%s bytes): %s\n' "$body_bytes" "$body"
}

fm_notify_dispatch() {
  local cls=$1 raw_title=$2 raw_body=$3 opt_prio=${4:-} opt_tags=${5:-} click=${6:-}
  local task=${7:-} dedupe_key=${8:-} force=${9:-0} dry_run=${10:-0} hook_mode=${11:-0}
  local project=${12:-} summary=${13:-}

  [ "${FM_NTFY_DISABLED:-0}" != "1" ] || return 0
  [ "${FM_NTFY_DRY_RUN:-0}" != "1" ] || dry_run=1

  local cfg_rc=0
  fm_notify_load_config || cfg_rc=$?
  if [ "$cfg_rc" -eq 2 ] || [ "$cfg_rc" -eq 3 ]; then
    return 0
  fi
  if [ "$cfg_rc" -ne 0 ]; then
    mkdir -p "$STATE" 2>/dev/null || true
    fm_notify_audit_log "$(fm_notify_now_epoch)" "failed_config" 0 0 "$cls" 0 "unknown" "$task" "$dedupe_key" "$FM_NTFY_CONFIG_ERROR" ""
    if [ "$hook_mode" -eq 1 ]; then
      return 0
    fi
    printf 'fm-notify: config error: %s\n' "$FM_NTFY_CONFIG_ERROR" >&2
    return 2
  fi

  local now posture priority tags title body server_host
  now=$(fm_notify_now_epoch)
  posture=$(fm_notify_posture)
  fm_notify_class_defaults "$cls" "$posture"
  priority=${opt_prio:-$FM_CLS_PRIORITY}
  tags=${opt_tags:-$FM_CLS_TAGS}
  server_host=$(fm_notify_server_host "$FM_NTFY_SERVER")
  if [ "$FM_NTFY_LABEL" != "FM" ]; then
    case "$raw_title" in
      "[FM] "*) raw_title="[$FM_NTFY_LABEL] ${raw_title#\[FM\] }" ;;
    esac
  fi

  if [ "$FM_NTFY_REDACT_MODE" = "strict" ]; then
    title="[$FM_NTFY_LABEL] $FM_CLS_STRICT_TITLE"
    body="$FM_CLS_STRICT_BODY"
    click=""
    project=""
    summary="$FM_CLS_STRICT_TITLE"
  else
    title=$(fm_notify_redact_text "$raw_title")
    body=$(fm_notify_redact_text "$raw_body")
    summary=$(fm_notify_redact_text "${summary:-$raw_body}")
    summary=$(fm_notify_utf8_truncate_bytes "$summary" 200)
  fi
  title=$(fm_notify_utf8_truncate_bytes "$title" 80)
  body=$(fm_notify_utf8_truncate_bytes "$body" 512)

  mkdir -p "$STATE" 2>/dev/null || true

  if [ "$force" -ne 1 ]; then
    if ! fm_notify_posture_allows "$posture" "$priority"; then
      if [ "$dry_run" -eq 1 ]; then
        fm_notify_print_dry_run "suppressed_posture" "$cls" "$title" "$body" "$priority" "$tags" "$click"
        return 0
      fi
      fm_notify_audit_log "$now" "suppressed_posture" 0 0 "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
      return 0
    fi

    local lock="$STATE/.ntfy.lock" send_throttle=0
    fm_notify_lock_acquire "$lock" || { [ "$hook_mode" -eq 1 ] && return 0; return 1; }

    if ! fm_notify_dedupe_check_locked "$dedupe_key" "$priority" "$cls" "$now"; then
      fm_notify_lock_release "$lock"
      if [ "$dry_run" -eq 1 ]; then
        fm_notify_print_dry_run "deduped" "$cls" "$title" "$body" "$priority" "$tags" "$click"
        return 0
      fi
      fm_notify_audit_log "$now" "deduped" 0 0 "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
      return 0
    fi

    if fm_notify_is_quiet_hours "$FM_NTFY_QUIET_HOURS" "$FM_NTFY_TZ" "$now"; then
      local quiet_block=0
      if [ "$priority" -lt 4 ]; then
        quiet_block=1
      elif [ "$priority" -eq 4 ] && [ "$FM_NTFY_QUIET_ALLOW_HIGH" != "true" ]; then
        quiet_block=1
      fi
      if [ "$quiet_block" -eq 1 ]; then
        if [ "$dry_run" -eq 1 ]; then
          fm_notify_lock_release "$lock"
          fm_notify_print_dry_run "suppressed_quiet" "$cls" "$title" "$body" "$priority" "$tags" "$click"
          return 0
        fi
        fm_notify_batch_append_locked "$now" "$cls" "$project" "$summary" "$click"
        fm_notify_dedupe_record_locked "$dedupe_key" "$priority" "$now"
        fm_notify_audit_log_locked "$now" "suppressed_quiet" 0 0 "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
        fm_notify_lock_release "$lock"
        return 0
      fi
    fi

    if [ "$priority" -le 3 ] && [ "$FM_NTFY_BATCH_SECS" -gt 0 ]; then
      if [ "$cls" != "review_ready" ] || [ "$FM_NTFY_IMMEDIATE_REVIEW" != "true" ]; then
        if [ "$dry_run" -eq 1 ]; then
          fm_notify_lock_release "$lock"
          fm_notify_print_dry_run "would_batch" "$cls" "$title" "$body" "$priority" "$tags" "$click"
          return 0
        fi
        fm_notify_batch_append_locked "$now" "$cls" "$project" "$summary" "$click"
        fm_notify_dedupe_record_locked "$dedupe_key" "$priority" "$now"
        fm_notify_audit_log_locked "$now" "batched" 0 0 "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
        fm_notify_lock_release "$lock"
        return 0
      fi
    fi

    if ! fm_notify_rate_allow_locked "$priority" "$now"; then
      if [ "$dry_run" -eq 1 ]; then
        fm_notify_lock_release "$lock"
        fm_notify_print_dry_run "rate_limited_local" "$cls" "$title" "$body" "$priority" "$tags" "$click"
        return 0
      fi
      fm_notify_audit_log_locked "$now" "rate_limited_local" 0 0 "$cls" "$priority" "$posture" "$task" "$dedupe_key" "$title" "$server_host"
      local notice_file="$STATE/.ntfy-throttle-notice" last_notice=0
      [ -f "$notice_file" ] && last_notice=$(cat "$notice_file" 2>/dev/null || echo 0)
      case "$last_notice" in ''|*[!0-9]*) last_notice=0 ;; esac
      if [ $((now - last_notice)) -ge 3600 ]; then
        printf '%s\n' "$now" > "$notice_file" 2>/dev/null || true
        send_throttle=1
      fi
      fm_notify_lock_release "$lock"
      if [ "$send_throttle" -eq 1 ]; then
        local t_title="[$FM_NTFY_LABEL] Paging throttled"
        local t_body="Hourly or daily paging rate limit reached. Check Firstmate session."
        if [ "$hook_mode" -eq 1 ] && [ "${FM_NTFY_TRANSPORT:-}" != "mock" ] && [ "${FM_NTFY_SYNC:-0}" != "1" ]; then
          ( fm_notify_deliver_and_log "$now" "away_waiting" "$t_title" "$t_body" 3 "warning" "" "$posture" "" "" ) </dev/null >/dev/null 2>&1 &
        else
          fm_notify_deliver_and_log "$now" "away_waiting" "$t_title" "$t_body" 3 "warning" "" "$posture" "" "" || true
        fi
      fi
      return 0
    fi

    if [ "$dry_run" -eq 1 ]; then
      fm_notify_lock_release "$lock"
      fm_notify_print_dry_run "would_send" "$cls" "$title" "$body" "$priority" "$tags" "$click"
      return 0
    fi

    fm_notify_dedupe_record_locked "$dedupe_key" "$priority" "$now"
    fm_notify_rate_record_locked "$now"
    fm_notify_lock_release "$lock"
  elif [ "$dry_run" -eq 1 ]; then
    fm_notify_print_dry_run "would_send" "$cls" "$title" "$body" "$priority" "$tags" "$click"
    return 0
  fi

  if [ "$hook_mode" -eq 1 ] && [ "${FM_NTFY_TRANSPORT:-}" != "mock" ] && [ "${FM_NTFY_SYNC:-0}" != "1" ]; then
    ( fm_notify_deliver_and_log "$now" "$cls" "$title" "$body" "$priority" "$tags" "$click" "$posture" "$task" "$dedupe_key" ) </dev/null >/dev/null 2>&1 &
    return 0
  fi

  fm_notify_deliver_and_log "$now" "$cls" "$title" "$body" "$priority" "$tags" "$click" "$posture" "$task" "$dedupe_key"
}

cmd_test() {
  local prio=3 dry_run=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --priority) shift; prio=${1:-3} ;;
      --dry-run) dry_run=1 ;;
      *) usage ;;
    esac
    shift
  done
  case "$prio" in [1-5]) ;; *) usage ;; esac

  local cfg_rc=0
  fm_notify_load_config || cfg_rc=$?
  if [ "$cfg_rc" -ne 0 ]; then
    printf 'fm-notify test: %s\n' "${FM_NTFY_CONFIG_ERROR:-not configured}" >&2
    exit 2
  fi

  fm_notify_dispatch "review_ready" "[$FM_NTFY_LABEL] Test notification" \
    "Test page from Firstmate (priority $prio)." "$prio" "white_check_mark" "" "test" "" 1 "$dry_run" 0
  local rc=$?
  if [ "$rc" -eq 0 ] && [ "$dry_run" -eq 0 ]; then
    printf 'sent (HTTP %s)\n' "${FM_POST_STATUS:-200}"
  fi
  return "$rc"
}

cmd_send() {
  local cls="" title="" body="" prio="" tags="" click="" task="" dedupe_key="" force=0 dry_run=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --class) shift; cls=${1:-} ;;
      --title) shift; title=${1:-} ;;
      --body) shift; body=${1:-} ;;
      --priority) shift; prio=${1:-} ;;
      --tags) shift; tags=${1:-} ;;
      --click) shift; click=${1:-} ;;
      --task) shift; task=${1:-} ;;
      --dedupe-key) shift; dedupe_key=${1:-} ;;
      --force) force=1 ;;
      --dry-run) dry_run=1 ;;
      *) usage ;;
    esac
    shift
  done
  [ -n "$cls" ] && [ -n "$title" ] && [ -n "$body" ] || usage
  if [ -n "$prio" ]; then
    case "$prio" in [1-5]) ;; *) usage ;; esac
  fi
  fm_notify_dispatch "$cls" "$title" "$body" "$prio" "$tags" "$click" "$task" "$dedupe_key" "$force" "$dry_run" 0
}

cmd_flush_batch() {
  local dry_run=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) dry_run=1 ;;
      *) usage ;;
    esac
    shift
  done
  [ "${FM_NTFY_DISABLED:-0}" != "1" ] || return 0
  [ "${FM_NTFY_DRY_RUN:-0}" != "1" ] || dry_run=1

  local cfg_rc=0
  fm_notify_load_config || cfg_rc=$?
  [ "$cfg_rc" -eq 0 ] || return 0

  local batch_file="$STATE/.ntfy-batch.jsonl"
  [ -s "$batch_file" ] || return 0

  local now posture
  now=$(fm_notify_now_epoch)
  posture=$(fm_notify_posture)
  if fm_notify_is_quiet_hours "$FM_NTFY_QUIET_HOURS" "$FM_NTFY_TZ" "$now"; then
    return 0
  fi

  local lock="$STATE/.ntfy.lock"
  fm_notify_lock_acquire "$lock" || return 1
  if [ ! -s "$batch_file" ]; then
    fm_notify_lock_release "$lock"
    return 0
  fi

  local parsed count summary_list
  parsed=$(python3 -c '
import json, sys
rows = []
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            rows.append(json.loads(line))
        except Exception:
            continue
if not rows:
    sys.exit(1)
oldest = min(int(r.get("epoch", 0)) for r in rows)
now = int(sys.argv[2])
batch_secs = int(sys.argv[3])
if now - oldest < batch_secs:
    sys.exit(2)
head = rows[:10]
items = []
for r in head:
    proj = (r.get("project") or "").strip()
    summ = (r.get("summary") or r.get("class") or "item").strip()
    if proj:
        items.append(f"{proj}: {summ}")
    else:
        items.append(summ)
print(len(head))
print("; ".join(items))
' "$batch_file" "$now" "$FM_NTFY_BATCH_SECS" 2>/dev/null) || {
    local py_rc=$?
    fm_notify_lock_release "$lock"
    [ "$py_rc" -eq 2 ] && return 0
    return 0
  }
  count=$(printf '%s\n' "$parsed" | sed -n '1p')
  summary_list=$(printf '%s\n' "$parsed" | sed -n '2p')

  local title="[$FM_NTFY_LABEL] Summary ($count waiting)"
  local body
  if [ "$FM_NTFY_REDACT_MODE" = "strict" ]; then
    body="$count items waiting - check Firstmate session"
  else
    body=$(fm_notify_utf8_truncate_bytes "$summary_list" 512)
  fi

  if [ "$dry_run" -eq 1 ]; then
    fm_notify_lock_release "$lock"
    fm_notify_print_dry_run "would_send" "away_waiting" "$title" "$body" 2 "inbox_tray" ""
    return 0
  fi

  if ! fm_notify_rate_allow_locked 2 "$now"; then
    fm_notify_lock_release "$lock"
    fm_notify_audit_log "$now" "rate_limited_local" 0 0 "away_waiting" 2 "$posture" "" "" "$title" "$(fm_notify_server_host "$FM_NTFY_SERVER")"
    return 0
  fi
  fm_notify_rate_record_locked "$now"
  fm_notify_batch_drop_first_locked "$count" || true
  fm_notify_lock_release "$lock"

  fm_notify_deliver_and_log "$now" "away_waiting" "$title" "$body" 2 "inbox_tray" "" "$posture" "" ""
}

cmd_hook() {
  local sub=${1:-}
  [ -n "$sub" ] || usage
  shift
  if [ "$sub" != "captain-hold" ]; then
    [ "${FM_NTFY_DISABLED:-0}" != "1" ] || return 0
    [ -e "$CONFIG/ntfy" ] || return 0
  fi

  case "$sub" in
    wake)
      local kind=${1:-} key=${2:-} payload=${3:-}
      case "$kind" in
        stale)
          case "$payload" in
            *PERMANENTLY-WEDGED*)
              local proj
              proj=$(fm_notify_resolve_project "$key")
              fm_notify_dispatch "wedge_alarm" "[$FM_NTFY_LABEL] Task stuck: $proj" \
                "$proj has a stuck task that needs attention. Action: Open Firstmate session to inspect." \
                4 "warning" "" "$key" "wedge_alarm:permanent:$key" 0 0 1 "$proj" "Task stuck"
              ;;
            *) return 0 ;;
          esac
          ;;
        check)
          if [ "$key" = "startup-network" ]; then
            local has_auth=0
            case "$payload" in *NEEDS_GH_AUTH*) has_auth=1 ;; esac
            if [ "$has_auth" -eq 0 ] && [ -r "$STATE/.startup-network.report" ]; then
              grep -q 'NEEDS_GH_AUTH' "$STATE/.startup-network.report" 2>/dev/null && has_auth=1
            fi
            [ "$has_auth" -eq 1 ] || return 0
            fm_notify_dispatch "credential_needed" "[$FM_NTFY_LABEL] Login needed: GitHub" \
              "GitHub CLI authentication is needed before Firstmate can continue. Action: Run gh auth login in Firstmate." \
              4 "key,lock" "" "startup-network" "credential:github" 0 0 1 "GitHub" "GitHub login needed"
          elif case "$key:$payload" in open-decision:*|*:*"open decision overdue:"*) true ;; *) false ;; esac; then
            local d_task="" d_key="" d_opened="" proj
            if case "$key" in open-decision:*) true ;; *) false ;; esac; then
              d_task=${key#open-decision:}
              case "$d_task" in
                *:*) d_key=${d_task#*:}; d_task=${d_task%%:*} ;;
              esac
            else
              d_task=$(printf '%s' "$payload" | sed -n 's/.*open decision overdue: \([^ ]*\).*/\1/p')
              d_key=$(printf '%s' "$payload" | sed -n 's/.* key=\([^ ]*\).*/\1/p')
            fi
            d_opened=$(printf '%s' "$payload" | sed -n 's/.* opened=\([0-9][0-9]*\).*/\1/p')
            proj=$(fm_notify_resolve_project "$d_task")
            fm_notify_dispatch "decision_needed" "[$FM_NTFY_LABEL] Decision needed: $proj" \
              "$proj has an overdue decision waiting for you. Action: Reply in Firstmate session." \
              "" "question" "" "$d_task" "decision:${d_task:-overdue}:${d_key:-overdue}:${d_opened:-unknown}" 0 0 1 "$proj" "Decision is overdue"
          elif case "$payload" in *"secondmate wake-loop stalled:"*) true ;; *) false ;; esac; then
            local mate
            mate=$(printf '%s' "$payload" | sed -n 's/.*mate=\([^ ]*\).*/\1/p')
            fm_notify_dispatch "wedge_alarm" "[$FM_NTFY_LABEL] Supervisor stalled" \
              "Secondmate ${mate:-unknown} wake loop is stalled and needs attention. Action: Open Firstmate session to inspect." \
              5 "rotating_light,warning" "" "$mate" "wedge_alarm:secondmate:${mate:-wake}" 0 0 1 "${mate:-Firstmate}" "Secondmate wake loop stalled"
          elif case "$payload" in *"secondmate "*" auto-relaunch failed"*) true ;; *) false ;; esac; then
            local mate
            mate=$(printf '%s' "$payload" | sed -n 's/.*secondmate \([^ ]*\) auto-relaunch failed.*/\1/p')
            fm_notify_dispatch "wedge_alarm" "[$FM_NTFY_LABEL] Supervisor stalled" \
              "Secondmate ${mate:-unknown} failed to auto-relaunch. Action: Open Firstmate session to inspect." \
              5 "rotating_light,warning" "" "$mate" "wedge_alarm:relaunch:${mate:-unknown}" 0 0 1 "${mate:-Firstmate}" "Secondmate auto-relaunch failed"
          else
            return 0
          fi
          ;;
        *) return 0 ;;
      esac
      ;;
    captain-hold)
      local id=${1:-} reason=${2:-} until=${3:-} sec_flag=${4:-0} origin=${5:-} occurrence=${6:-}
      if [ -n "$until" ]; then
        local today
        today=$(date -u '+%Y-%m-%d')
        if [ "$until" \> "$today" ]; then
          return 0
        fi
      fi
      local cls="decision_needed" title_prefix="Decision needed"
      if [ "$sec_flag" = "1" ] || case "$reason" in *"[security-destructive]"*) true ;; *) false ;; esac; then
        cls="security_destructive"
        title_prefix="Security approval"
      fi
      local proj plain dkey
      proj=$(fm_notify_resolve_project "$id" "$origin")
      plain=$(fm_notify_plain_summary "$reason")
      dkey="decision:$id:${occurrence:-1}"
      if [ -n "$id" ] && [ "$cls" != "security_destructive" ] && [ -x "$SCRIPT_DIR/fm-collie-ask.sh" ]; then
        FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
          "$SCRIPT_DIR/fm-collie-ask.sh" post "$id" --fact "$plain" || true
      fi
      if [ "${FM_NTFY_DISABLED:-0}" != "1" ] && [ -e "$CONFIG/ntfy" ]; then
        fm_notify_dispatch "$cls" "[$FM_NTFY_LABEL] $title_prefix: $proj" \
          "$proj: $plain. Action: Reply in Firstmate session." \
          "" "" "" "$id" "$dkey" 0 0 1 "$proj" "$plain"
      fi
      ;;
    pr-ready)
      local task=${1:-} url=${2:-} yolo=${3:-off}
      [ "$yolo" != "on" ] || return 0
      [ -n "$url" ] || return 0
      local norm_url pr_hash proj pr_num body_text
      norm_url=${url%%#*}
      norm_url=${norm_url%%\?*}
      norm_url=${norm_url%/}
      pr_hash=$(fm_notify_sha8 "$norm_url")
      proj=$(fm_notify_resolve_project "$task")
      pr_num=$(printf '%s' "$norm_url" | sed -n 's|.*/\([0-9][0-9]*\)$|\1|p')
      if [ -n "$pr_num" ]; then
        body_text="$proj: Pull request #$pr_num is ready for review. Action: Open PR to review or merge."
      else
        body_text="$proj: Pull request is ready for review. Action: Open PR to review or merge."
      fi
      fm_notify_dispatch "review_ready" "[$FM_NTFY_LABEL] Review ready: $proj" \
        "$body_text" 3 "white_check_mark" "$url" "$task" "pr:$pr_hash" 0 0 1 "$proj" "PR #${pr_num:-ready} ready for review"
      ;;
    branch-captain)
      local task=${1:-} _seq=${2:-} summary=${3:-}
      local proj plain pr_url dkey
      proj=$(fm_notify_resolve_project "$task")
      plain=$(fm_notify_plain_summary "$summary")
      pr_url=$(printf '%s' "$summary" | grep -Eo 'https://[^[:space:])">]+/(pull|pulls|merge_requests)/[0-9]+' | head -n 1 || true)
      if [ -n "$pr_url" ]; then
        local norm_url
        norm_url=${pr_url%/}
        dkey="pr:$(fm_notify_sha8 "$norm_url")"
      else
        dkey="decision:${task}:${_seq:-0}"
      fi
      fm_notify_dispatch "decision_needed" "[$FM_NTFY_LABEL] Decision needed: $proj" \
        "$proj: $plain. Action: Reply in Firstmate session." \
        "" "question" "$pr_url" "$task" "$dkey" 0 0 1 "$proj" "$plain"
      ;;
    wedge-alarm)
      local key=${1:-daemon}
      fm_notify_dispatch "wedge_alarm" "[$FM_NTFY_LABEL] Supervisor stalled" \
        "Firstmate could not hand off away-mode updates, so supervision is stalled. Action: Open Firstmate session to inspect." \
        5 "rotating_light,warning" "" "" "wedge_alarm:$key" 0 0 1 "Firstmate" "Supervisor stalled"
      ;;
    *) usage ;;
  esac
}

cmd_status() {
  local cfg_rc=0
  fm_notify_load_config || cfg_rc=$?
  local posture batch_count=0
  posture=$(fm_notify_posture)
  if [ -f "$STATE/.ntfy-batch.jsonl" ]; then
    batch_count=$(wc -l < "$STATE/.ntfy-batch.jsonl" 2>/dev/null | tr -d ' ')
  fi
  if [ "$cfg_rc" -eq 2 ]; then
    printf 'enabled: false (unconfigured)\nposture: %s\nbatch_count: %s\n' "$posture" "$batch_count"
    return 0
  elif [ "$cfg_rc" -eq 3 ]; then
    printf 'enabled: false\nposture: %s\nbatch_count: %s\n' "$posture" "$batch_count"
    return 0
  elif [ "$cfg_rc" -ne 0 ]; then
    printf 'enabled: error (%s)\nposture: %s\nbatch_count: %s\n' "$FM_NTFY_CONFIG_ERROR" "$posture" "$batch_count"
    return 1
  fi

  local now
  now=$(fm_notify_now_epoch)
  FM_RATE_1H=0
  FM_RATE_24H=0
  local lock="$STATE/.ntfy.lock"
  if fm_notify_lock_acquire "$lock"; then
    fm_notify_rate_counts_locked "$now"
    fm_notify_lock_release "$lock"
  fi
  printf 'enabled: true\nserver: %s\nposture: %s\nposture_policy: %s\nredact_mode: %s\nbatch_count: %s\nsent_1h: %s\nsent_24h: %s\n' \
    "$(fm_notify_server_host "$FM_NTFY_SERVER")" "$posture" "$FM_NTFY_POSTURE_POLICY" "$FM_NTFY_REDACT_MODE" \
    "$batch_count" "$FM_RATE_1H" "$FM_RATE_24H"
  if [ -f "$STATE/ntfy-log.jsonl" ]; then
    printf 'recent_logs:\n'
    tail -n 5 "$STATE/ntfy-log.jsonl" 2>/dev/null || true
  fi
}

cmd_doctor() {
  local offline=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --offline) offline=1 ;;
      *) usage ;;
    esac
    shift
  done
  local cfg_rc=0
  fm_notify_load_config || cfg_rc=$?
  if [ "$cfg_rc" -ne 0 ]; then
    printf 'FAIL: %s\n' "${FM_NTFY_CONFIG_ERROR:-not configured}" >&2
    return 1
  fi
  if [ "${#FM_NTFY_TOPIC}" -lt 24 ] && [ "$FM_NTFY_SERVER" = "https://ntfy.sh" ]; then
    printf 'WARN: topic length (%s) is under 24 chars on public ntfy.sh; use 128-bit random topic\n' "${#FM_NTFY_TOPIC}" >&2
  fi
  command -v curl >/dev/null 2>&1 || { printf 'FAIL: curl not found\n' >&2; return 1; }
  command -v python3 >/dev/null 2>&1 || { printf 'FAIL: python3 not found\n' >&2; return 1; }
  if [ "$offline" -eq 0 ] && [ "${FM_NTFY_TRANSPORT:-}" != "mock" ]; then
    if ! curl --silent --show-error --connect-timeout 5 --max-time 10 -o /dev/null "$FM_NTFY_SERVER/v1/health" 2>/dev/null; then
      printf 'FAIL: cannot reach %s\n' "$(fm_notify_server_host "$FM_NTFY_SERVER")" >&2
      return 1
    fi
  fi
  printf 'OK\n'
}

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
  test) cmd_test "$@" ;;
  send) cmd_send "$@" ;;
  hook) cmd_hook "$@" ;;
  flush-batch) cmd_flush_batch "$@" ;;
  status) cmd_status "$@" ;;
  doctor) cmd_doctor "$@" ;;
  *) usage ;;
esac
