#!/usr/bin/env bash
# fm-standin.sh - manage stand-in mode (config/standin.json, state/.standin,
# crew-dispatch.json profile resolution, spawn-gate, and morning ledger).
#
# Usage:
#   fm-standin.sh validate [--config <path>]
#   fm-standin.sh resolve-profile [--dispatch-rule <match>]
#   fm-standin.sh enter [--until <ISO-8601>] [--max-workers <N>] [--dispatch-rule <match>]
#                       [--allow-class <cls>] [--deny-class <cls>] [--note <text>]
#   fm-standin.sh update-overrides [--until <ISO-8601>] [--max-workers <N>]
#                                  [--allow-class <cls>] [--deny-class <cls>] [--note <text>]
#   fm-standin.sh active | expired | status | context
#   fm-standin.sh spawn-gate [--standin-scout]
#   fm-standin.sh record-verdict --task-id <id> --repo <repo> --class <cls> --question <q>
#                                --verdict <APPROVE|FIX|REJECT|ESCALATE|ESCALATED_BY_POLICY> [...]
#   APPROVE, FIX and REJECT also require --standin-scout-id and an existing --report-path.
#   fm-standin.sh ledger [--json|--markdown] [--session <id>]
#   fm-standin.sh exit
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-standin-lib.sh
. "$SCRIPT_DIR/fm-standin-lib.sh"

log() { printf 'fm-standin: %s\n' "$*" >&2; }
die() { local rc=$1; shift; log "$*"; exit "$rc"; }
need_jq() { command -v jq >/dev/null 2>&1 || die 1 "jq is required"; }

LOCK_HELD=""
TMP_CLEANUP=""
cleanup() {
  [ -z "$TMP_CLEANUP" ] || rm -f "$TMP_CLEANUP"
  if [ -n "$LOCK_HELD" ]; then
    fm_lock_release "$LOCK_HELD" 2>/dev/null || true
    LOCK_HELD=""
  fi
}
trap cleanup EXIT

acquire_lock() {
  mkdir -p "$STATE"
  if ! command -v fm_lock_acquire_wait_bounded >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  local lock="$STATE/.standin.lock"
  fm_lock_acquire_wait_bounded "$lock" 10 || die 1 "could not acquire $lock"
  LOCK_HELD="$lock"
}

write_atomic() {
  local target=$1 content=$2 tmp
  mkdir -p "$(dirname "$target")" || die 1 "cannot create directory for $target"
  tmp=$(mktemp "${target}.XXXXXX") || die 1 "mktemp failed for $target"
  TMP_CLEANUP=$tmp
  printf '%s\n' "$content" >"$tmp" || die 1 "cannot write $tmp"
  chmod 0600 "$tmp" || die 1 "cannot chmod $tmp"
  mv -f "$tmp" "$target" || die 1 "cannot move $tmp to $target"
  TMP_CLEANUP=""
}

ledger_file_for() {
  local sid
  sid=$(jq -er '.session_id' "$1" 2>/dev/null) || die 1 "cannot read session_id from $1"
  printf '%s/standin-sessions/%s.jsonl\n' "$STATE" "$sid"
}

read_ledger_rows() {
  if [ -s "$1" ]; then
    jq -s '.' "$1"
  else
    printf '[]\n'
  fi
}

epoch_to_iso() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || /bin/date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}

epoch_to_date() {
  date -u -d "@$1" +%Y-%m-%d 2>/dev/null || /bin/date -u -r "$1" +%Y-%m-%d
}

epoch_to_sid() {
  local s
  s=$(date -u -d "@$1" +%Y%m%d-%H%M%S 2>/dev/null || /bin/date -u -r "$1" +%Y%m%d-%H%M%S)
  printf '%s-%s\n' "$s" "$1"
}

is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; }

validate_config() {
  local cfg=${1:-$CONFIG/standin.json} cls
  need_jq
  [ -f "$cfg" ] || die 1 "stand-in unconfigured: missing $cfg (see docs/configuration.md)"
  jq -e 'type == "object" and .version == 1' "$cfg" >/dev/null 2>&1 || die 2 "invalid $cfg: version must be 1"
  jq -e '(.dispatch | type == "object") and ((.dispatch.role // "") | type == "string") and ((.dispatch.fallback_rule_when_contains // "") | type == "string")' "$cfg" >/dev/null 2>&1 \
    || die 2 "invalid $cfg: dispatch object malformed"
  jq -e '(.delegable_classes | type == "array") and all(.delegable_classes[]; type == "string")' "$cfg" >/dev/null 2>&1 \
    || die 2 "invalid $cfg: delegable_classes must be an array of strings"
  while IFS= read -r cls; do
    [ -n "$cls" ] || continue
    if fm_standin_never_delegable "$cls"; then
      die 2 "invalid $cfg: class '$cls' is never-delegable"
    fi
    if ! fm_standin_known_class "$cls"; then
      die 2 "invalid $cfg: unknown delegable class '$cls'"
    fi
  done < <(jq -r '.delegable_classes[]?' "$cfg")
  jq -e '
    ((.limits // {}) | type == "object") and
    ((.limits.max_concurrent_workers // null) | . == null or (type == "number" and . > 0 and (. == floor))) and
    (.limits.reserve_standin_slot | . == null or type == "boolean") and
    ((.limits.standin_timeout_seconds // 600) | type == "number" and . >= 60 and . <= 3600 and (. == floor)) and
    ((.limits.max_standin_rounds_per_decision // 1) | type == "number" and . >= 1 and . <= 2 and (. == floor))
  ' "$cfg" >/dev/null 2>&1 || die 2 "invalid $cfg: limits out of contract"
  jq -e '
    ((.schedule // {}) | type == "object") and
    ((.schedule.default_duration_hours // null) | . == null or (type == "number" and . > 0)) and
    ((.schedule.default_end_local // null) | . == null or type == "string") and
    ((.schedule.end_behavior // "auto_exit") | . == "auto_exit" or . == "pause_new_dispatch") and
    ((.schedule.auto_exit_on_captain_chat // false) | type == "boolean")
  ' "$cfg" >/dev/null 2>&1 || die 2 "invalid $cfg: schedule out of contract"
}

resolve_profile_internal() {
  local rule_override=${1:-} cfg="$CONFIG/standin.json" disp="$CONFIG/crew-dispatch.json"
  local role fallback arr="" src=""
  need_jq
  [ -f "$cfg" ] || die 1 "missing $cfg"
  [ -f "$disp" ] || die 1 "missing $disp"
  jq empty "$disp" >/dev/null 2>&1 || die 1 "invalid JSON in $disp"
  role=$(jq -r '.dispatch.role // "standin"' "$cfg")
  fallback=$(jq -r '.dispatch.fallback_rule_when_contains // ""' "$cfg")

  if [ -n "$rule_override" ]; then
    arr=$(jq -c --arg m "$rule_override" '
      [ (.rules // [])[] | select(((.when // "") | ascii_downcase) | contains($m | ascii_downcase)) ] | first // empty | .use // empty
    ' "$disp")
    src="override:$rule_override"
  fi
  if [ -z "$arr" ] || [ "$arr" = "null" ] || [ "$arr" = "[]" ]; then
    arr=$(jq -c --arg r "$role" '.roles[$r] // empty' "$disp")
    src="roles.$role"
  fi
  if { [ -z "$arr" ] || [ "$arr" = "null" ] || [ "$arr" = "[]" ]; } && [ -n "$fallback" ]; then
    arr=$(jq -c --arg m "$fallback" '
      [ (.rules // []) | to_entries[] | select(((.value.when // "") | ascii_downcase) | contains($m | ascii_downcase)) ] | first // empty |
      {idx: .key, when: .value.when, use: .value.use}
    ' "$disp")
    if [ -n "$arr" ] && [ "$arr" != "null" ]; then
      src=$(printf '%s' "$arr" | jq -r '"rules[\(.idx)]: \(.when)"')
      arr=$(printf '%s' "$arr" | jq -c '.use // empty')
    fi
  fi
  [ -n "$arr" ] && [ "$arr" != "null" ] && [ "$arr" != "[]" ] || die 1 "no matching stand-in profile in $disp"
  printf '%s\n%s\n' "$src" "$arr"
}

parse_override_flags() {
  OV_UNTIL="" OV_MAX_WORKERS="" OV_RULE="" OV_ALLOW=() OV_DENY=() OV_NOTES=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --until) OV_UNTIL=${2:-}; shift 2 ;;
      --max-workers) OV_MAX_WORKERS=${2:-}; shift 2 ;;
      --dispatch-rule) OV_RULE=${2:-}; shift 2 ;;
      --allow-class) OV_ALLOW+=("${2:-}"); shift 2 ;;
      --deny-class) OV_DENY+=("${2:-}"); shift 2 ;;
      --note) OV_NOTES+=("${2:-}"); shift 2 ;;
      *) die 2 "unknown option: $1" ;;
    esac
  done
  if [ -n "$OV_MAX_WORKERS" ]; then
    is_uint "$OV_MAX_WORKERS" && [ "$OV_MAX_WORKERS" -gt 0 ] || die 2 "--max-workers must be a positive integer"
  fi
  local c
  for c in "${OV_ALLOW[@]+"${OV_ALLOW[@]}"}"; do
    fm_standin_never_delegable "$c" && die 2 "cannot allow never-delegable class '$c'"
    fm_standin_known_class "$c" || die 2 "unknown class '$c'"
  done
  for c in "${OV_DENY[@]+"${OV_DENY[@]}"}"; do
    fm_standin_known_class "$c" || die 2 "unknown class '$c'"
  done
}

apply_class_overrides() {
  local base_json=$1
  local allow_json deny_json
  allow_json=$(printf '%s\n' "${OV_ALLOW[@]+"${OV_ALLOW[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  deny_json=$(printf '%s\n' "${OV_DENY[@]+"${OV_DENY[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  jq -c --argjson a "$allow_json" --argjson d "$deny_json" '
    (. + $a) | unique | map(select(. as $x | ($d | index($x)) == null))
  ' <<<"$base_json"
}

cmd_enter() {
  local cfg="$CONFIG/standin.json"
  validate_config "$cfg"
  parse_override_flags "$@"
  acquire_lock

  if [ -f "$STATE/.standin" ]; then
    die 1 "stand-in session already present; use update-overrides or exit first"
  fi
  if [ -f "$STATE/.afk" ] || { [ -f "$STATE/.afk-contract" ] && [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null || printf 'away')" = away ]; }; then
    die 3 "cannot enter stand-in mode while away posture is active"
  fi

  local resolved src
  resolved=$(resolve_profile_internal "$OV_RULE") || exit $?
  src=$(printf '%s\n' "$resolved" | sed -n '1p')

  local now_ep now_iso sid end_iso="null" end_ep="null" dur end_local
  now_ep=$(fm_standin_now_epoch) || die 1 "cannot read clock"
  now_iso=$(epoch_to_iso "$now_ep")
  sid=$(epoch_to_sid "$now_ep")

  if [ -n "$OV_UNTIL" ]; then
    end_ep=$(fm_standin_parse_iso_epoch "$OV_UNTIL") || die 2 "invalid --until timestamp: $OV_UNTIL"
    end_iso=$(jq -Rn --arg s "$(epoch_to_iso "$end_ep")" '$s')
  else
    end_local=$(jq -r '.schedule.default_end_local // empty' "$cfg")
    dur=$(jq -r '.schedule.default_duration_hours // empty' "$cfg")
    if [ -n "$end_local" ]; then
      end_ep=$(date -d "$end_local" +%s 2>/dev/null) || die 2 "invalid schedule.default_end_local: $end_local"
      [ "$end_ep" -gt "$now_ep" ] || end_ep=$((end_ep + 86400))
      end_iso=$(jq -Rn --arg s "$(epoch_to_iso "$end_ep")" '$s')
    elif [ -n "$dur" ]; then
      end_ep=$(awk -v n="$now_ep" -v h="$dur" 'BEGIN{printf "%d", n + (h * 3600)}')
      end_iso=$(jq -Rn --arg s "$(epoch_to_iso "$end_ep")" '$s')
    fi
  fi

  local base_classes eff_classes eff_max notes_json deny_json ledger_rel="state/standin-sessions/$sid.jsonl"
  base_classes=$(jq -c '.delegable_classes' "$cfg")
  eff_classes=$(apply_class_overrides "$base_classes")
  if [ -n "$OV_MAX_WORKERS" ]; then
    eff_max=$OV_MAX_WORKERS
  else
    eff_max=$(jq -c '.limits.max_concurrent_workers // null' "$cfg")
  fi
  notes_json=$(printf '%s\n' "${OV_NOTES[@]+"${OV_NOTES[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  deny_json=$(printf '%s\n' "${OV_DENY[@]+"${OV_DENY[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')

  local record
  record=$(jq -n \
    --arg sid "$sid" \
    --arg entered "$now_iso" \
    --argjson entered_epoch "$now_ep" \
    --argjson end_time "$end_iso" \
    --argjson end_epoch "$end_ep" \
    --arg end_behavior "$(jq -r '.schedule.end_behavior // "auto_exit"' "$cfg")" \
    --argjson auto_chat "$(jq -c '.schedule.auto_exit_on_captain_chat // false' "$cfg")" \
    --argjson eff_classes "$eff_classes" \
    --argjson eff_max "$eff_max" \
    --argjson reserve "$(jq -c '.limits.reserve_standin_slot | if . == null then true else . end' "$cfg")" \
    --argjson timeout "$(jq -c '.limits.standin_timeout_seconds // 600' "$cfg")" \
    --argjson rounds "$(jq -c '.limits.max_standin_rounds_per_decision // 1' "$cfg")" \
    --arg src "$src" \
    --argjson until "$end_iso" \
    --argjson ov_max "${OV_MAX_WORKERS:-null}" \
    --argjson deny "$deny_json" \
    --argjson notes "$notes_json" \
    --arg ledger "$ledger_rel" \
    '{
      version: 1,
      session_id: $sid,
      entered: $entered,
      entered_epoch: $entered_epoch,
      end_time: $end_time,
      end_epoch: $end_epoch,
      end_behavior: $end_behavior,
      auto_exit_on_captain_chat: $auto_chat,
      effective_delegable_classes: $eff_classes,
      effective_max_concurrent_workers: $eff_max,
      reserve_standin_slot: $reserve,
      standin_timeout_seconds: $timeout,
      max_standin_rounds_per_decision: $rounds,
      dispatch_source: $src,
      overrides: {
        until: $until,
        max_workers: $ov_max,
        denied_classes: $deny,
        notes: $notes
      },
      ledger_path: $ledger
    }') || die 1 "cannot build stand-in session record"
  mkdir -p "$STATE/standin-sessions"
  : >"$STATE/standin-sessions/$sid.jsonl"
  chmod 0600 "$STATE/standin-sessions/$sid.jsonl"
  write_atomic "$STATE/.standin" "$record"
  rm -f "$STATE/.standin-expired-notified"
  printf 'standin: entered session=%s until=%s max_workers=%s source=%s\n' \
    "$sid" "${end_iso//\"/}" "$eff_max" "$src"
}

cmd_update_overrides() {
  need_jq
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  parse_override_flags "$@"
  [ -z "$OV_RULE" ] || die 2 "--dispatch-rule is only valid with enter"
  acquire_lock
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  local path="$STATE/.standin" cur_classes eff_classes end_ep end_iso
  cur_classes=$(jq -c '.effective_delegable_classes' "$path")
  eff_classes=$(apply_class_overrides "$cur_classes")
  end_ep=$(jq -c '.end_epoch' "$path")
  end_iso=$(jq -c '.end_time' "$path")
  if [ -n "$OV_UNTIL" ]; then
    end_ep=$(fm_standin_parse_iso_epoch "$OV_UNTIL") || die 2 "invalid --until timestamp: $OV_UNTIL"
    end_iso=$(jq -Rn --arg s "$(epoch_to_iso "$end_ep")" '$s')
  fi
  local deny_json allow_json notes_json updated
  allow_json=$(printf '%s\n' "${OV_ALLOW[@]+"${OV_ALLOW[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  deny_json=$(printf '%s\n' "${OV_DENY[@]+"${OV_DENY[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  notes_json=$(printf '%s\n' "${OV_NOTES[@]+"${OV_NOTES[@]}"}" | jq -R . | jq -s 'map(select(length > 0))')
  updated=$(jq \
    --argjson eff_classes "$eff_classes" \
    --argjson end_ep "$end_ep" \
    --argjson end_iso "$end_iso" \
    --argjson ov_max "${OV_MAX_WORKERS:-null}" \
    --argjson allow "$allow_json" \
    --argjson deny "$deny_json" \
    --argjson notes "$notes_json" \
    '
      .effective_delegable_classes = $eff_classes |
      .end_epoch = $end_ep |
      .end_time = $end_iso |
      (if $ov_max != null then (.effective_max_concurrent_workers = $ov_max | .overrides.max_workers = $ov_max) else . end) |
      (if $end_iso != null then (.overrides.until = $end_iso) else . end) |
      .overrides.denied_classes = (((.overrides.denied_classes // []) + $deny) - ($allow - $deny) | unique) |
      .overrides.notes = ((.overrides.notes // []) + $notes)
    ' "$path") || die 1 "cannot update $path"
  write_atomic "$path" "$updated"
  printf 'standin: updated overrides\n'
}

cmd_status() {
  need_jq
  local path="$STATE/.standin"
  [ -f "$path" ] || { printf 'standin: inactive\n'; return 1; }
  local state_word="active"
  fm_standin_expired "$STATE" && state_word="expired"
  local ledger_abs count=0
  ledger_abs=$(ledger_file_for "$path")
  [ -f "$ledger_abs" ] && count=$(wc -l <"$ledger_abs" | tr -d ' ')
  jq -r --arg st "$state_word" --arg cnt "$count" '
    "standin: \($st) session=\(.session_id) until=\(.end_time // "none") max_workers=\(.effective_max_concurrent_workers // "lane-capacity")",
    "dispatch_source: \(.dispatch_source)",
    "delegable_classes: \(.effective_delegable_classes | join(","))",
    "denied_classes: \((.overrides.denied_classes // []) | join(","))",
    "notes: \((.overrides.notes // []) | join(" | "))",
    "decisions: \($cnt) ledger=\(.ledger_path)"
  ' "$path"
}

cmd_context() {
  cmd_status || return 1
  local meta scouts=""
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    if grep -qx 'standin_scout=1' "$meta" 2>/dev/null; then
      scouts="${scouts:+$scouts,}$(basename "$meta" .meta)"
    fi
  done
  printf 'open_standin_scouts: %s\n' "${scouts:-none}"
}

cmd_spawn_gate() {
  local is_scout=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --standin-scout) is_scout=1; shift ;;
      *) die 2 "unknown option: $1" ;;
    esac
  done
  fm_standin_present "$STATE" || return 0
  need_jq
  local path="$STATE/.standin"
  if fm_standin_expired "$STATE"; then
    local end_beh
    end_beh=$(jq -r '.end_behavior // "auto_exit"' "$path")
    if [ "$end_beh" = "pause_new_dispatch" ] && [ "$is_scout" -eq 0 ]; then
      log "stand-in window expired with end_behavior=pause_new_dispatch; deferring spawn"
      return 75
    fi
    return 0
  fi

  local standin_cap reserve lane_cap="" eff_cap=""
  standin_cap=$(jq -r '.effective_max_concurrent_workers // empty' "$path")
  reserve=$(jq -r '.reserve_standin_slot | if . == null then true else . end' "$path")
  if [ -f "$CONFIG/lane-capacity" ]; then
    local first_line
    first_line=$(head -n 1 "$CONFIG/lane-capacity" 2>/dev/null | tr -d '[:space:]')
    is_uint "$first_line" && lane_cap=$first_line
  fi
  if [ -n "$standin_cap" ] && [ -n "$lane_cap" ]; then
    eff_cap=$(( standin_cap < lane_cap ? standin_cap : lane_cap ))
  elif [ -n "$standin_cap" ]; then
    eff_cap=$standin_cap
  elif [ -n "$lane_cap" ]; then
    eff_cap=$lane_cap
  fi

  local meta ordinary=0 scouts=0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    grep -qx 'kind=secondmate' "$meta" 2>/dev/null && continue
    if grep -qx 'standin_scout=1' "$meta" 2>/dev/null; then
      scouts=$((scouts + 1))
    else
      ordinary=$((ordinary + 1))
    fi
  done

  [ -n "$eff_cap" ] || return 0
  local reserved=0 used
  [ "$reserve" = "true" ] && reserved=1
  if [ "$is_scout" -eq 1 ]; then
    used=$((ordinary + scouts))
    if [ "$used" -ge $((eff_cap + reserved)) ]; then
      log "stand-in cap reached ($used/$eff_cap + $reserved reserved scout slot)"
      return 75
    fi
    return 0
  fi

  used=$((ordinary + (scouts > reserved ? scouts - reserved : 0)))
  if [ "$used" -ge "$eff_cap" ]; then
    log "stand-in worker cap reached ($used/$eff_cap); deferring spawn"
    return 75
  fi
  return 0
}

cmd_record_verdict() {
  need_jq
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  local task_id="" repo="" cls="" question="" verdict="" confidence="medium"
  local action_taken="" scout_id="" profile="" evidence="" report_path="" override=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task-id) task_id=${2:-}; shift 2 ;;
      --repo) repo=${2:-}; shift 2 ;;
      --class) cls=${2:-}; shift 2 ;;
      --question) question=${2:-}; shift 2 ;;
      --verdict) verdict=${2:-}; shift 2 ;;
      --confidence) confidence=${2:-}; shift 2 ;;
      --action-taken) action_taken=${2:-}; shift 2 ;;
      --standin-scout-id) scout_id=${2:-}; shift 2 ;;
      --standin-profile) profile=${2:-}; shift 2 ;;
      --evidence) evidence=${2:-}; shift 2 ;;
      --report-path) report_path=${2:-}; shift 2 ;;
      --override-applied) override=${2:-}; shift 2 ;;
      *) die 2 "unknown option: $1" ;;
    esac
  done
  [ -n "$task_id" ] && [ -n "$repo" ] && [ -n "$question" ] && [ -n "$verdict" ] \
    || die 2 "--task-id, --repo, --question and --verdict are required"
  case "$verdict" in
    APPROVE|FIX|REJECT|ESCALATE|ESCALATED_BY_POLICY) ;;
    *) die 2 "invalid --verdict '$verdict' (APPROVE|FIX|REJECT|ESCALATE|ESCALATED_BY_POLICY)" ;;
  esac
  case "$confidence" in
    high|medium|low) ;;
    *) die 2 "invalid --confidence '$confidence' (high|medium|low)" ;;
  esac
  if fm_standin_never_delegable "$cls"; then
    [ "$verdict" = ESCALATED_BY_POLICY ] || die 2 "never-delegable class '$cls' requires --verdict ESCALATED_BY_POLICY"
  elif ! fm_standin_known_class "$cls"; then
    die 2 "unknown --class '$cls'"
  fi
  case "$verdict" in
    APPROVE|FIX|REJECT)
      [ -n "$scout_id" ] || die 2 "--standin-scout-id is required for verdict $verdict"
      [ -n "$report_path" ] && [ -f "$report_path" ] \
        || die 2 "--report-path must name an existing arbiter report file for verdict $verdict"
      ;;
  esac

  local path="$STATE/.standin" sid ledger_abs now_ep now_iso row
  now_ep=$(fm_standin_now_epoch) || die 1 "cannot read clock"
  now_iso=$(epoch_to_iso "$now_ep")
  acquire_lock
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  sid=$(jq -r '.session_id' "$path")
  ledger_abs=$(ledger_file_for "$path")
  row=$(jq -cn \
    --arg ts "$now_iso" \
    --argjson epoch "$now_ep" \
    --arg sid "$sid" \
    --arg task_id "$task_id" \
    --arg repo "$repo" \
    --arg cls "$cls" \
    --arg question "$question" \
    --arg scout_id "$scout_id" \
    --arg profile "$profile" \
    --arg verdict "$verdict" \
    --arg confidence "$confidence" \
    --arg action "$action_taken" \
    --arg evidence "$evidence" \
    --arg report "$report_path" \
    --arg override "$override" \
    '{
      ts: $ts, epoch: $epoch, session_id: $sid, task_id: $task_id, repo: $repo,
      decision_class: $cls, question: $question, standin_scout_id: $scout_id,
      standin_profile: $profile, verdict: $verdict, confidence: $confidence,
      action_taken: $action, evidence: $evidence, report_path: $report,
      override_applied: $override
    }') || die 1 "cannot build ledger row"
  local content="$row"
  if [ -s "$ledger_abs" ]; then
    content="$(cat "$ledger_abs")" || die 1 "cannot read $ledger_abs"
    content="$content"$'\n'"$row"
  fi
  write_atomic "$ledger_abs" "$content"
}

render_ledger_markdown() {
  local rec_path=$1 ledger_abs=$2
  local rows
  rows=$(read_ledger_rows "$ledger_abs") || return 1
  jq -r --argjson rows "$rows" '
    def cell: tostring | gsub("\\|"; "\\|") | gsub("\r?\n"; " ");
    ($rows | map(select(.verdict != "ESCALATE" and .verdict != "ESCALATED_BY_POLICY"))) as $settled |
    ($rows | map(select(.verdict == "ESCALATE" or .verdict == "ESCALATED_BY_POLICY"))) as $esc |
    "# Stand-In Morning Ledger (\(.session_id))\n",
    "## Session Summary",
    "- **Window:** \(.entered) -> \(.end_time // "manual exit")",
    "- **Stand-In Dispatch:** \(.dispatch_source)",
    "- **Active Overrides:** max_workers=\(.overrides.max_workers // "default"), denied=\((.overrides.denied_classes // []) | join(",") | if . == "" then "none" else . end), notes=\((.overrides.notes // []) | join("; ") | if . == "" then "none" else . end)",
    "- **Counts:** settled=\($settled | length), escalated=\($esc | length)\n",
    "## Decisions Settled by Stand-In",
    (if ($settled | length) == 0 then "_None._" else
      "| Task / Repo | Class | Question | Verdict | Action Taken | Evidence |",
      "|---|---|---|---|---|---|",
      ($settled[] | "| \(.task_id | cell) (\(.repo | cell)) | \(.decision_class | cell) | \(.question | cell) | \(.verdict | cell) | \(.action_taken | cell) | \(.evidence | cell) \(.report_path | cell) |")
    end),
    "\n## Escalated / Waiting on Captain",
    (if ($esc | length) == 0 then "_None._" else
      ($esc[] | "- **\(.task_id | cell)** (\(.repo | cell), \(.decision_class | cell)): \(.question | cell) - \(.verdict | cell) (\(.action_taken | cell))")
    end),
    "\n## Landed & Blocked Outcomes",
    "_See fleet status and PR links above._"
  ' "$rec_path"
}

cmd_ledger() {
  need_jq
  local fmt="markdown" sid="" rec_path="$STATE/.standin"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) fmt="json"; shift ;;
      --markdown) fmt="markdown"; shift ;;
      --session) sid=${2:-}; shift 2 ;;
      *) die 2 "unknown option: $1" ;;
    esac
  done
  if [ -n "$sid" ] && [ ! -f "$rec_path" ]; then
    rec_path="$STATE/standin-sessions/$sid.standin"
  fi
  [ -f "$rec_path" ] || die 1 "no stand-in session record found"
  local ledger_abs
  ledger_abs=$(ledger_file_for "$rec_path")
  if [ "$fmt" = "json" ]; then
    local rows
    rows=$(read_ledger_rows "$ledger_abs") || die 1 "cannot parse $ledger_abs"
    jq --argjson entries "$rows" '{session: ., entries: $entries}' "$rec_path"
  else
    render_ledger_markdown "$rec_path" "$ledger_abs"
  fi
}

cmd_exit() {
  need_jq
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  acquire_lock
  fm_standin_present "$STATE" || die 1 "stand-in mode is not active"
  local path="$STATE/.standin" sid ledger_abs now_ep date_str out_md arch_path md
  sid=$(jq -r '.session_id' "$path")
  ledger_abs=$(ledger_file_for "$path")
  now_ep=$(fm_standin_now_epoch) || die 1 "cannot read clock"
  date_str=$(epoch_to_date "$now_ep")
  mkdir -p "$DATA" "$STATE/standin-sessions"
  out_md="$DATA/standin-ledger-${date_str}-${sid}.md"
  arch_path="$STATE/standin-sessions/${sid}.standin"

  md=$(render_ledger_markdown "$path" "$ledger_abs") || die 1 "cannot render morning ledger from $ledger_abs; session left active"
  write_atomic "$out_md" "$md"
  mv -f "$path" "$arch_path" || die 1 "cannot archive $path"
  rm -f "$STATE/.standin-expired-notified"
  printf 'standin: exited session=%s ledger=%s\n' "$sid" "$out_md"
}

cmd=${1:-}
[ -n "$cmd" ] || die 2 "missing subcommand"
shift
case "$cmd" in
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//' ;;
  validate)
    cfg_arg=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --config) cfg_arg=${2:-}; shift 2 ;;
        *) die 2 "unknown option: $1" ;;
      esac
    done
    validate_config "$cfg_arg"
    printf 'valid\n'
    ;;
  resolve-profile)
    rule_arg=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --dispatch-rule) rule_arg=${2:-}; shift 2 ;;
        *) die 2 "unknown option: $1" ;;
      esac
    done
    out=$(resolve_profile_internal "$rule_arg") || exit $?
    printf '%s\n' "$out" | sed -n '2p'
    ;;
  enter) cmd_enter "$@" ;;
  update-overrides) cmd_update_overrides "$@" ;;
  active) fm_standin_active "$STATE" ;;
  expired) fm_standin_expired "$STATE" ;;
  status) cmd_status "$@" ;;
  context) cmd_context "$@" ;;
  spawn-gate) cmd_spawn_gate "$@" ;;
  record-verdict) cmd_record_verdict "$@" ;;
  ledger) cmd_ledger "$@" ;;
  exit) cmd_exit "$@" ;;
  *) die 2 "unknown subcommand: $cmd" ;;
esac
