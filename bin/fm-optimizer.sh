#!/usr/bin/env bash
# fm-optimizer.sh - cadence scheduler and watcher check lifecycle for the
# recurring-failure optimizer.
#
# Usage:
#   fm-optimizer.sh poll           # Called by state/optimizer.check.sh; fast no-op unless due
#   fm-optimizer.sh run [--force]  # Run digest now (respects cadence unless --force)
#   fm-optimizer.sh arm            # Write state/optimizer.check.sh & register via fm-check-register.sh
#   fm-optimizer.sh disarm         # Unregister via fm-check-unregister.sh
#   fm-optimizer.sh status         # Print enabled, cadence, last_run_at, next_due_at, armed state
#
# Exit status:
#   0  success (or silent no-op for poll when disabled, not due, or locked)
#   1  invalid config (for run/arm/status), missing dependencies, or runtime error
#   2  bad CLI usage
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG"

STATE_FILE="$STATE/optimizer-state.json"
LOCK_PATH="$STATE/.optimizer.lock"
ERR_HASH_FILE="$STATE/.optimizer-config-error.hash"
LOCK_HELD=0

# shellcheck source=bin/fm-optimizer-config-lib.sh
. "$SCRIPT_DIR/fm-optimizer-config-lib.sh"

fail() { printf 'fm-optimizer: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }

cleanup() {
  if [ "$LOCK_HELD" = 1 ]; then
    fm_lock_release "$LOCK_PATH" || true
  fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

load_lock_lib() {
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
}

read_state_field() {
  local key=$1 default_val=$2
  [ -f "$STATE_FILE" ] && [ ! -L "$STATE_FILE" ] || { printf '%s\n' "$default_val"; return 0; }
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg k "$key" --arg d "$default_val" '.[$k] // $d' "$STATE_FILE" 2>/dev/null || printf '%s\n' "$default_val"
  else
    python3 - "$STATE_FILE" "$key" "$default_val" <<'PY' 2>/dev/null || printf '%s\n' "$default_val"
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    v = d.get(sys.argv[2], sys.argv[3])
    print(sys.argv[3] if v is None else v)
except Exception:
    print(sys.argv[3])
PY
  fi
}

write_state_atomic() {
  local run_at=$1 digest_date=$2 digest_md=$3 status=$4 actionable=$5 wake_date=$6
  local staged state_dev
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  state_dev=$(fm_pr_file_device "$STATE") || fail 'state directory unavailable'
  fm_pr_regular_destination_on_device_or_absent "$STATE_FILE" "$state_dev" || fail 'unsafe optimizer state destination'
  staged=$(umask 077; mktemp "$STATE/.optimizer-state.XXXXXX")
  python3 - "$staged" "$run_at" "$digest_date" "$digest_md" "$status" "$actionable" "$wake_date" <<'PY'
import json, sys
out, run_at, ddate, dmd, status, act, wdate = sys.argv[1:8]
payload = {
    "version": 1,
    "last_run_at": int(run_at),
    "last_digest_date": ddate,
    "last_digest_md": dmd,
    "last_status": status,
    "last_actionable_count": int(act),
    "last_wake_digest": wdate,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
    fh.write("\n")
PY
  chmod 600 "$staged"
  mv -f -- "$staged" "$STATE_FILE"
}

config_error_hash() {
  local path="$CONFIG/optimizer.json"
  if [ -e "$path" ]; then
    python3 - "$path" <<'PY' 2>/dev/null || printf 'present\n'
import hashlib, sys
with open(sys.argv[1], "rb") as fh:
    print(hashlib.sha256(fh.read()).hexdigest())
PY
  else
    printf 'absent\n'
  fi
}

run_digest_and_update() {
  local emit_wake=$1
  local now date_str digest_out status actionable top_score digest_md prev_wake wake_date
  local -a flags=()

  now=$(date +%s)
  date_str=$(TZ=UTC0 date -u +%Y-%m-%d 2>/dev/null || TZ=UTC0 date +%Y-%m-%d)
  flags=(
    --date "$date_str"
    --days "$FM_OPTIMIZER_LOOKBACK_DAYS"
    --max-proposals "$FM_OPTIMIZER_MAX_PROPOSALS"
    --min-occurrences "$FM_OPTIMIZER_MIN_OCCURRENCES"
    --min-manual-approvals "$FM_OPTIMIZER_MIN_MANUAL_APPROVALS"
    --min-failed-minutes "$FM_OPTIMIZER_MIN_FAILED_MINUTES"
  )
  [ "$FM_OPTIMIZER_SRC_DRIVE_LOGS" = "true" ] && flags+=(--drive-logs) || flags+=(--no-drive-logs)
  [ "$FM_OPTIMIZER_SRC_PIPELINE_SPEND" = "true" ] && flags+=(--pipeline-spend) || flags+=(--no-pipeline-spend)
  [ "$FM_OPTIMIZER_SRC_NO_MISTAKES_DB" = "true" ] && flags+=(--no-mistakes-db) || flags+=(--no-no-mistakes-db)
  [ "$FM_OPTIMIZER_SRC_FLEET_LEDGER" = "true" ] && flags+=(--fleet-ledger) || flags+=(--no-fleet-ledger)

  digest_out=$("$SCRIPT_DIR/fm-optimizer-digest.sh" "${flags[@]}") || return 1

  status=$(printf '%s\n' "$digest_out" | sed -n 's/.*status=\([^ ]*\).*/\1/p' | head -n 1)
  actionable=$(printf '%s\n' "$digest_out" | sed -n 's/.*actionable=\([0-9]*\).*/\1/p' | head -n 1)
  top_score=$(printf '%s\n' "$digest_out" | sed -n 's/.*top_score=\([^ ]*\).*/\1/p' | head -n 1)
  [ -n "$status" ] || fail "unexpected digest output: $digest_out"
  [ -n "$actionable" ] || actionable=0
  [ -n "$top_score" ] || top_score=0
  digest_md="data/optimizer-digests/${date_str}.md"

  prev_wake=$(read_state_field last_wake_digest "")
  wake_date=$prev_wake
  if [ "$emit_wake" = "1" ] && [ "$status" = "ACTIONABLE_CLUSTERS" ] && [ "$prev_wake" != "$date_str" ]; then
    wake_date=$date_str
  fi

  write_state_atomic "$now" "$date_str" "$digest_md" "$status" "$actionable" "$wake_date"

  if [ "$emit_wake" = "1" ]; then
    if [ "$status" = "ACTIONABLE_CLUSTERS" ] && [ "$prev_wake" != "$date_str" ]; then
      printf 'optimizer-due digest=%s clusters=%s top_score=%s\n' "$digest_md" "$actionable" "$top_score"
    fi
  else
    printf '%s\n' "$digest_out"
  fi
}

cmd_poll() {
  local now last_run hash prev_hash reason
  if ! fm_optimizer_config_load "$CONFIG" 2>/dev/null; then
    [ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 0
    hash=$(config_error_hash)
    prev_hash=$(cat "$ERR_HASH_FILE" 2>/dev/null || true)
    if [ "$hash" != "$prev_hash" ]; then
      (umask 077; printf '%s\n' "$hash" > "$ERR_HASH_FILE") 2>/dev/null || true
      reason=${FM_OPTIMIZER_CONFIG_ERROR#OPTIMIZER: invalid config/optimizer.json - }
      printf 'optimizer-config-error: %s\n' "$reason"
    fi
    exit 0
  fi
  [ ! -e "$ERR_HASH_FILE" ] || rm -f -- "$ERR_HASH_FILE"
  fm_optimizer_config_is_enabled || exit 0
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail 'state directory unavailable'

  now=$(date +%s)
  last_run=$(read_state_field last_run_at 0)
  case "$last_run" in ''|*[!0-9]*) last_run=0 ;; esac
  if [ $((now - last_run)) -lt "$FM_OPTIMIZER_CADENCE_SECONDS" ]; then
    exit 0
  fi

  load_lock_lib
  fm_lock_try_acquire "$LOCK_PATH" || exit 0
  LOCK_HELD=1

  now=$(date +%s)
  last_run=$(read_state_field last_run_at 0)
  case "$last_run" in ''|*[!0-9]*) last_run=0 ;; esac
  if [ $((now - last_run)) -lt "$FM_OPTIMIZER_CADENCE_SECONDS" ]; then
    exit 0
  fi

  run_digest_and_update 1
}

cmd_run() {
  local force=0 now last_run
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force) force=1; shift ;;
      *) echo "fm-optimizer: unknown option for run: $1" >&2; usage >&2; exit 2 ;;
    esac
  done
  fm_optimizer_config_load "$CONFIG" || exit 1
  if [ "$force" = 0 ] && ! fm_optimizer_config_is_enabled; then
    fail 'config/optimizer.json is absent or disabled; pass --force to run on demand'
  fi
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail 'state directory unavailable'

  if [ "$force" = 0 ]; then
    now=$(date +%s)
    last_run=$(read_state_field last_run_at 0)
    case "$last_run" in ''|*[!0-9]*) last_run=0 ;; esac
    if [ $((now - last_run)) -lt "$FM_OPTIMIZER_CADENCE_SECONDS" ]; then
      printf 'status=SKIPPED_NOT_DUE last_run_at=%s next_due_at=%s\n' "$last_run" "$((last_run + FM_OPTIMIZER_CADENCE_SECONDS))"
      return 0
    fi
  fi

  load_lock_lib
  fm_lock_try_acquire "$LOCK_PATH" || fail 'optimizer lock is held by another run'
  LOCK_HELD=1
  run_digest_and_update 0
}

cmd_arm() {
  local staged state_dev
  fm_optimizer_config_load "$CONFIG" || exit 1
  fm_optimizer_config_is_enabled || fail 'config/optimizer.json is absent or disabled; optimizer stays off'
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || fail 'state directory unavailable'
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  state_dev=$(fm_pr_file_device "$STATE") || fail 'state directory unavailable'
  fm_pr_regular_destination_on_device_or_absent "$STATE/optimizer.check.sh" "$state_dev" || fail 'unsafe check destination'
  staged=$(umask 077; mktemp "$STATE/.optimizer-check.XXXXXX")
  printf '%s\n' '#!/usr/bin/env bash' \
    "export FM_HOME=$(printf '%q' "$FM_HOME")" \
    "export FM_STATE_OVERRIDE=$(printf '%q' "$STATE")" \
    "export FM_DATA_OVERRIDE=$(printf '%q' "$DATA")" \
    "export FM_CONFIG_OVERRIDE=$(printf '%q' "$CONFIG")" \
    "exec $(printf '%q' "$SCRIPT_DIR/fm-optimizer.sh") poll" > "$staged"
  chmod 700 "$staged"
  mv -f -- "$staged" "$STATE/optimizer.check.sh"
  "$SCRIPT_DIR/fm-check-register.sh" optimizer
}

cmd_disarm() {
  "$SCRIPT_DIR/fm-check-unregister.sh" optimizer
}

cmd_status() {
  local last_run next_due armed last_status last_digest
  fm_optimizer_config_load "$CONFIG" || exit 1
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  # shellcheck source=bin/fm-check-lib.sh
  . "$SCRIPT_DIR/fm-check-lib.sh"
  last_run=$(read_state_field last_run_at 0)
  case "$last_run" in ''|*[!0-9]*) last_run=0 ;; esac
  if [ "$last_run" = 0 ]; then
    next_due=0
  else
    next_due=$((last_run + FM_OPTIMIZER_CADENCE_SECONDS))
  fi
  if fm_custom_check_registered "$STATE" optimizer >/dev/null 2>&1; then
    armed=true
  else
    armed=false
  fi
  last_status=$(read_state_field last_status none)
  last_digest=$(read_state_field last_digest_md none)
  printf 'enabled=%s\ncadence=%s\nlast_run_at=%s\nnext_due_at=%s\narmed=%s\nlast_status=%s\nlast_digest_md=%s\n' \
    "$FM_OPTIMIZER_ENABLED" "$FM_OPTIMIZER_CADENCE" "$last_run" "$next_due" "$armed" "$last_status" "$last_digest"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  poll) [ "$#" -eq 1 ] || { echo "fm-optimizer: poll takes no arguments" >&2; exit 2; }; cmd_poll ;;
  run) shift; cmd_run "$@" ;;
  arm) [ "$#" -eq 1 ] || { echo "fm-optimizer: arm takes no arguments" >&2; exit 2; }; cmd_arm ;;
  disarm) [ "$#" -eq 1 ] || { echo "fm-optimizer: disarm takes no arguments" >&2; exit 2; }; cmd_disarm ;;
  status) [ "$#" -eq 1 ] || { echo "fm-optimizer: status takes no arguments" >&2; exit 2; }; cmd_status ;;
  *) usage >&2; exit 2 ;;
esac
