#!/usr/bin/env bash
# Close a finished pool builder's exited pane once its delivery tab owns the
# task's Herdr workspace.
#
# Usage: bin/fm-pool-builder-close.sh <task-id> <committed-sha>
#
# bin/fm-deliver.sh calls this after it has exited the builder's agy (the
# release recorded in data/<id>/pool-slot-released) and opened the
# "deliver: <id>" tab. Without it the builder tab sat as a bare shell for the
# whole delivery. Best effort: it prints one outcome line (closed, kept,
# deferred, or skipped, with the reason) and always exits 0 except on usage
# errors; a kept or deferred pane is retried by the next fm-deliver
# transition and finally removed by teardown.
#
# It closes only when every condition holds, rechecking all of them under the
# session's presentation lock immediately before the close:
#   - backend=herdr, builder=pool, harness=agy, FM_DELIVER_TAB is not off;
#   - pool-slot-released records <committed-sha>;
#   - the worktree is clean, HEAD is <committed-sha>, and no keyed
#     needs-decision or blocked line is still open;
#   - the recorded deliver-tab pane is a different, live pane positively in
#     the same workspace as the builder pane;
#   - the builder pane holds no agent AND is a provably idle childless shell
#     (fm_backend_herdr_pane_agent_state = no-agent plus
#     fm_backend_herdr_pane_idle_shell_pid); "no agent" alone is not enough,
#     because a pane running any ordinary command also reports no agent;
#   - the builder tab is not the active tab of the focused workspace (the
#     close is deferred while it is in view, or while focus is unreadable).
# The lock is retried for up to 5 seconds. The close itself goes through
# fm_backend_herdr_kill_serialized, which restores focus.
set -u

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

if [ $# -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: bin/fm-pool-builder-close.sh <task-id> <committed-sha>" >&2
  exit 2
fi
TASK=$1
SHA=$2
META="$FM_STATE/$TASK.meta"
STATUS="$FM_STATE/$TASK.status"

# shellcheck source=bin/fm-herdr-task-lib.sh
. "$SCRIPT_DIR/fm-herdr-task-lib.sh"

outcome() {  # <word> <reason...>
  local word=$1
  shift
  printf 'builder pane %s: %s\n' "$word" "$*"
  exit 0
}

meta() { fm_herdr_task_meta_get "$META" "$1"; }

open_keys() {
  local line key open=""
  [ -f "$STATUS" ] || return 0
  while IFS= read -r line; do
    key=$(sed -n 's/.*\[key=\([^]]*\)\].*/\1/p' <<<"$line")
    [ -n "$key" ] || continue
    case "$line" in
      resolved*) open=$(grep -vxF "$key" <<<"$open" || true) ;;
      needs-decision*|blocked*) open="${open:+$open$'\n'}$key" ;;
    esac
  done < "$STATUS"
  printf '%s' "$open"
}

# Every precondition that must still hold at the instant of the close.
recheck() {  # sets REASON on failure
  local wt head deliver_ws builder_ws info
  REASON=""
  wt=$(meta worktree)
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then REASON="worktree missing"; return 1; fi
  if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null || echo dirty)" ]; then REASON="worktree has uncommitted changes"; return 1; fi
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)
  if [ "$head" != "$SHA" ]; then REASON="HEAD $head is not the committed sha"; return 1; fi
  if [ -n "$(open_keys)" ]; then REASON="open decision or blocker ($(open_keys | tr '\n' ' '))"; return 1; fi
  if [ "$(cat "$FM_DATA/$TASK/pool-slot-released" 2>/dev/null || true)" != "$SHA" ]; then REASON="builder slot not released for this sha"; return 1; fi
  info=$(fm_backend_herdr_cli "$SESSION" pane get "$BUILDER" 2>/dev/null) || { REASON="builder pane unreadable"; return 1; }
  builder_ws=$(printf '%s' "$info" | jq -r '.result.pane.workspace_id // empty' 2>/dev/null)
  BUILDER_TAB=$(printf '%s' "$info" | jq -r '.result.pane.tab_id // empty' 2>/dev/null)
  if [ "$builder_ws" != "$WS" ] || [ -z "$BUILDER_TAB" ]; then REASON="builder pane is not in the task workspace"; return 1; fi
  info=$(fm_backend_herdr_cli "$SESSION" pane get "$DELIVER" 2>/dev/null) || { REASON="delivery tab is not live"; return 1; }
  deliver_ws=$(printf '%s' "$info" | jq -r '.result.pane.workspace_id // empty' 2>/dev/null)
  if [ "$deliver_ws" != "$WS" ]; then REASON="delivery tab is not in the task workspace"; return 1; fi
  if [ "$(fm_backend_herdr_pane_agent_state "$SESSION" "$BUILDER")" != no-agent ]; then REASON="builder pane still reports an agent"; return 1; fi
  if ! fm_backend_herdr_pane_idle_shell_pid "$SESSION" "$BUILDER" >/dev/null; then REASON="builder pane is not a provably idle shell"; return 1; fi
  return 0
}

[ -f "$META" ] || outcome skipped "no task record"
[ "${FM_DELIVER_TAB:-on}" != off ] || outcome skipped "FM_DELIVER_TAB=off"
[ "$(meta backend)" = herdr ] || outcome skipped "not a herdr task"
[ "$(meta builder)" = pool ] && [ "$(meta harness)" = agy ] || outcome skipped "not a pool agy builder"
command -v herdr >/dev/null 2>&1 || outcome skipped "herdr not installed"
SESSION=$(fm_herdr_task_session "$META")
WS=$(meta herdr_workspace_id)
BUILDER=$(meta herdr_pane_id)
DELIVER=$(cat "$FM_DATA/$TASK/deliver-tab" 2>/dev/null || true)
[ -n "$WS" ] && [ -n "$BUILDER" ] || outcome skipped "no recorded workspace or builder pane"
[ -n "$DELIVER" ] || outcome kept "no delivery tab recorded"
[ "$DELIVER" != "$BUILDER" ] || outcome kept "delivery tab is the builder pane"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
fm_backend_source herdr || outcome kept "herdr adapter unavailable"

case "$(fm_backend_herdr_pane_presence_state "$SESSION" "$BUILDER")" in
  dead) outcome skipped "$BUILDER already closed" ;;
  present) ;;
  *) outcome kept "$BUILDER presence unreadable" ;;
esac
recheck || outcome kept "$REASON"

LOCK=$(fm_backend_herdr_presentation_session_lock_path "$SESSION" 2>/dev/null) || outcome kept "presentation lock unavailable"
held=0
for _ in $(seq 50); do
  if fm_lock_try_acquire "$LOCK"; then held=1; break; fi
  sleep 0.1
done
[ "$held" = 1 ] || outcome kept "presentation lock busy"
release() { fm_lock_release "$LOCK" || true; }

if ! recheck; then release; outcome kept "$REASON (in-lock recheck)"; fi
focus=$(fm_backend_herdr_projection_focus_snapshot "$SESSION") || { release; outcome deferred "focus unreadable"; }
if [ "${focus%%$'\t'*}" = "$WS" ] && [ "${focus#*$'\t'}" = "$BUILDER_TAB" ]; then
  release
  outcome deferred "tab is in view"
fi
fm_backend_herdr_kill_serialized "$SESSION" "$BUILDER"
after_builder=$(fm_backend_herdr_pane_presence_state "$SESSION" "$BUILDER")
after_deliver=$(fm_backend_herdr_pane_presence_state "$SESSION" "$DELIVER")
release
[ "$after_builder" = dead ] || outcome kept "close of $BUILDER not confirmed ($after_builder)"
outcome closed "$BUILDER (idle shell, no agent); delivery tab $DELIVER $after_deliver in $WS"
