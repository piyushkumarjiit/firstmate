#!/usr/bin/env bash
# fm-standin-lib.sh - sourced read-only helpers for stand-in mode (state/.standin).
#
# No side effects on source. Callers pass <state-dir> explicitly (defaulting to
# ${FM_STATE_OVERRIDE:-${FM_HOME:-.}/state}).

FM_STANDIN_KNOWN_CLASSES="gate_oversized_diff gate_tooling_env stale_test_dispute spec_scope_clarification fix_escalation_review non_security_gate_waiver"
FM_STANDIN_NEVER_DELEGABLE_CLASSES="destructive_action irreversible_action security_waiver red_ci_merge missing_check_merge no_pipeline_merge auto_merge_queue force_teardown local_only_merge release_preexisting_hold release_security_hold non_yolo_merge secondmate_provisioning direct_project_edit"

_fm_standin_default_state() {
  printf '%s' "${1:-${FM_STATE_OVERRIDE:-${FM_HOME:-.}/state}}"
}

fm_standin_path() {
  printf '%s/.standin' "$(_fm_standin_default_state "${1:-}")"
}

fm_standin_present() {
  [ -f "$(fm_standin_path "${1:-}")" ]
}

fm_standin_parse_iso_epoch() {
  local iso=${1:-} ep=""
  [ -n "$iso" ] || return 1
  case "$iso" in
    *[!0-9]*)
      ep=$(date -u -d "$iso" +%s 2>/dev/null) || ep=$(/bin/date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$iso" +%s 2>/dev/null) || return 1
      ;;
    *)
      ep=$iso
      ;;
  esac
  case "$ep" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$ep"
}

fm_standin_now_epoch() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_STANDIN_NOW:-}" ]; then
    fm_standin_parse_iso_epoch "$FM_STANDIN_NOW" && return 0
  fi
  date +%s
}

fm_standin_field() {
  local state field path val
  state=$(_fm_standin_default_state "${1:-}")
  field=${2:-}
  path=$(fm_standin_path "$state")
  [ -f "$path" ] && [ -n "$field" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  val=$(jq -r --arg f "$field" '.[$f] // empty' "$path" 2>/dev/null) || return 1
  [ -n "$val" ] || return 1
  printf '%s\n' "$val"
}

fm_standin_expired() {
  local state path end_ep now_ep
  state=$(_fm_standin_default_state "${1:-}")
  path=$(fm_standin_path "$state")
  [ -f "$path" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  end_ep=$(jq -r '.end_epoch // empty' "$path" 2>/dev/null) || return 1
  case "$end_ep" in ''|*[!0-9]*) return 1 ;; esac
  now_ep=$(fm_standin_now_epoch) || return 1
  [ "$now_ep" -ge "$end_ep" ]
}

fm_standin_active() {
  local state path ver
  state=$(_fm_standin_default_state "${1:-}")
  path=$(fm_standin_path "$state")
  [ -f "$path" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  ver=$(jq -r '.version // empty' "$path" 2>/dev/null) || return 1
  [ "$ver" = "1" ] || return 1
  ! fm_standin_expired "$state"
}

fm_standin_known_class() {
  local cls=${1:-} item
  [ -n "$cls" ] || return 1
  for item in $FM_STANDIN_KNOWN_CLASSES; do
    [ "$item" = "$cls" ] && return 0
  done
  return 1
}

fm_standin_never_delegable() {
  local cls=${1:-} item
  [ -n "$cls" ] || return 1
  for item in $FM_STANDIN_NEVER_DELEGABLE_CLASSES; do
    [ "$item" = "$cls" ] && return 0
  done
  return 1
}

fm_standin_class_allowed() {
  local state cls path
  state=$(_fm_standin_default_state "${1:-}")
  cls=${2:-}
  fm_standin_active "$state" || return 1
  fm_standin_never_delegable "$cls" && return 1
  fm_standin_known_class "$cls" || return 1
  path=$(fm_standin_path "$state")
  jq -e --arg c "$cls" '(.effective_delegable_classes // []) | index($c) != null' "$path" >/dev/null 2>&1
}
