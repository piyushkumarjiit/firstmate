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
FAILURE_BACKOFF_SECONDS=3600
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
  local staged state_dev
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh"
  state_dev=$(fm_pr_file_device "$STATE") || fail 'state directory unavailable'
  fm_pr_regular_destination_on_device_or_absent "$STATE_FILE" "$state_dev" || fail 'unsafe optimizer state destination'
  staged=$(umask 077; mktemp "$STATE/.optimizer-state.XXXXXX")
  python3 - "$staged" "$STATE_FILE" "$@" <<'PY' || { rm -f -- "$staged"; fail 'could not write optimizer state'; }
import json, os, sys
out, path, updates = sys.argv[1], sys.argv[2], sys.argv[3:]
ints = {"last_run_at", "last_actionable_count", "last_failed_at"}
payload = {}
if os.path.isfile(path) and not os.path.islink(path):
    try:
        with open(path, encoding="utf-8") as fh:
            loaded = json.load(fh)
        if isinstance(loaded, dict):
            payload = loaded
    except Exception:
        payload = {}
for item in updates:
    key, val = item.split("=", 1)
    payload[key] = int(val) if key in ints else val
payload["version"] = 1
with open(out, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
    fh.write("\n")
PY
  chmod 600 "$staged"
  mv -f -- "$staged" "$STATE_FILE"
}

read_state_int() {
  local val
  val=$(read_state_field "$1" 0)
  case "$val" in ''|*[!0-9]*) val=0 ;; esac
  printf '%s\n' "$val"
}

poll_is_due() {
  local now last_run last_failed
  now=$(date +%s)
  last_run=$(read_state_int last_run_at)
  [ $((now - last_run)) -ge "$FM_OPTIMIZER_CADENCE_SECONDS" ] || return 1
  if [ "$(read_state_field last_status none)" = failed ]; then
    last_failed=$(read_state_int last_failed_at)
    [ $((now - last_failed)) -ge "$FAILURE_BACKOFF_SECONDS" ] || return 1
  fi
  return 0
}

record_failure() {
  local emit_wake=$1 now=$2 date_str=$3 error=$4 key prev_key
  error=$(printf '%s' "$error" | tr '\n\r\t' '   ' | cut -c1-200)
  [ -n "$error" ] || error='digest failed without diagnostics'
  # Dedup on a normalized error so random temp-file suffixes (mkstemp/mktemp
  # tokens) and long hex ids do not make one failure look distinct per retry.
  key="$date_str:$(printf '%s' "$error" \
    | sed -E 's/\.[A-Za-z0-9_]{6,8}([^A-Za-z0-9_.-]|$)/.*\1/g; s/[0-9A-Fa-f]{12,}/*/g' \
    | cksum | cut -d' ' -f1)"
  prev_key=$(read_state_field last_error_wake "")
  if [ "$emit_wake" = "1" ]; then
    write_state_atomic last_status=failed "last_failed_at=$now" "last_error=$error" "last_error_wake=$key"
    [ "$key" = "$prev_key" ] || printf 'optimizer-error: %s\n' "$error"
    return 0
  fi
  write_state_atomic last_status=failed "last_failed_at=$now" "last_error=$error"
  fail "digest failed: $error"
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
  local now date_str digest_out digest_err err_file rc budget='' status actionable top_score digest_md prev_wake wake_date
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

  write_state_atomic last_status=failed "last_failed_at=$now" 'last_error=digest did not complete (timed out or interrupted)'
  err_file=$(umask 077; mktemp "$STATE/.optimizer-digest-err.XXXXXX")
  rc=0
  if [ "$emit_wake" = "1" ]; then
    budget=${FM_CHECK_TIMEOUT:-30}
    case "$budget" in ''|*[!0-9]*) budget=30 ;; esac
    budget=$((budget - 5))
    [ "$budget" -ge 1 ] || budget=1
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    digest_out=$(fm_run_timed "$budget" "$SCRIPT_DIR/fm-optimizer-digest.sh" "${flags[@]}" 2>"$err_file") || rc=$?
  else
    digest_out=$("$SCRIPT_DIR/fm-optimizer-digest.sh" "${flags[@]}" 2>"$err_file") || rc=$?
  fi
  digest_err=$(tail -n 1 "$err_file" 2>/dev/null || true)
  rm -f -- "$err_file"
  [ "$rc" -ne 124 ] || digest_err="digest timed out after ${budget}s"
  if [ "$rc" -ne 0 ]; then
    record_failure "$emit_wake" "$now" "$date_str" "${digest_err:-digest exited with status $rc}"
    return 0
  fi

  status=$(printf '%s\n' "$digest_out" | sed -n 's/.*status=\([^ ]*\).*/\1/p' | head -n 1)
  actionable=$(printf '%s\n' "$digest_out" | sed -n 's/.*actionable=\([0-9]*\).*/\1/p' | head -n 1)
  top_score=$(printf '%s\n' "$digest_out" | sed -n 's/.*top_score=\([^ ]*\).*/\1/p' | head -n 1)
  if [ -z "$status" ]; then
    record_failure "$emit_wake" "$now" "$date_str" "unexpected digest output: $digest_out"
    return 0
  fi
  [ -n "$actionable" ] || actionable=0
  [ -n "$top_score" ] || top_score=0
  digest_md="data/optimizer-digests/${date_str}.md"

  prev_wake=$(read_state_field last_wake_digest "")
  wake_date=$prev_wake
  if [ "$emit_wake" = "1" ] && [ "$status" = "ACTIONABLE_CLUSTERS" ] && [ "$prev_wake" != "$date_str" ]; then
    wake_date=$date_str
  fi

  write_state_atomic "last_run_at=$now" "last_digest_date=$date_str" "last_digest_md=$digest_md" \
    "last_status=$status" "last_actionable_count=$actionable" "last_wake_digest=$wake_date" last_error=

  if [ "$emit_wake" = "1" ]; then
    if [ "$status" = "ACTIONABLE_CLUSTERS" ] && [ "$prev_wake" != "$date_str" ]; then
      printf 'optimizer-due digest=%s clusters=%s top_score=%s\n' "$digest_md" "$actionable" "$top_score"
    fi
  else
    printf '%s\n' "$digest_out"
  fi
}

cmd_poll() {
  local hash prev_hash reason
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

  poll_is_due || exit 0

  load_lock_lib
  fm_lock_try_acquire "$LOCK_PATH" || exit 0
  LOCK_HELD=1

  poll_is_due || exit 0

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
  local last_run next_due armed last_status last_digest last_failed last_error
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
  last_failed=$(read_state_int last_failed_at)
  last_error=$(read_state_field last_error "")
  printf 'enabled=%s\ncadence=%s\nlast_run_at=%s\nnext_due_at=%s\narmed=%s\nlast_status=%s\nlast_digest_md=%s\nlast_failed_at=%s\nlast_error=%s\n' \
    "$FM_OPTIMIZER_ENABLED" "$FM_OPTIMIZER_CADENCE" "$last_run" "$next_due" "$armed" "$last_status" "$last_digest" "$last_failed" "$last_error"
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
