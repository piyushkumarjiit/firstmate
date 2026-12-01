#!/usr/bin/env bash
# Session-explicit Herdr calls for the task-scoped delivery views: the
# "deliver: <task>" progress tab that bin/fm-deliver.sh opens and the
# review/fix viewer tabs that bin/agy-pool/nm-agy opens.
#
# Every call names the task's recorded Herdr session (state/<id>.meta
# herdr_session=, default "default") through both HERDR_SESSION and an
# explicit --session option, placed before any -- delimiter so it stays a
# Herdr option. It also clears HERDR_SOCKET_PATH, HERDR_PANE_ID, HERDR_TAB_ID
# and HERDR_WORKSPACE_ID, which a process started from another Herdr pane
# inherits, so an ambient session or socket can never redirect the call.
# Every call is bounded to FM_HERDR_TASK_TIMEOUT seconds (default 3) and only
# returns Herdr's status: callers treat these views as best effort.
# The Herdr control socket stays owned by the main account; nothing here may
# be run as a pool account or widen that socket's permissions.
#
# Sourced only; safe under `set -u` and under `set -euo pipefail` callers that
# guard each call with `|| true`.

fm_herdr_task_meta_get() {  # <meta-file> <key>
  grep -E "^$2=" "$1" 2>/dev/null | head -n 1 | cut -d= -f2- || true
}

fm_herdr_task_session() {  # <meta-file>
  local session
  session=$(fm_herdr_task_meta_get "$1" herdr_session)
  printf '%s' "${session:-default}"
}

fm_herdr_task_cli() {  # <session> <herdr arguments...>
  local session=$1 i limit=${FM_HERDR_TASK_TIMEOUT:-3}
  shift
  local -a args=("$@") pre=() post=() bound=()
  case "$limit" in ''|*[!0-9]*) limit=3 ;; esac
  if command -v timeout >/dev/null 2>&1; then
    bound=(timeout "$limit")
  fi
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [ "${args[i]}" = -- ]; then
      pre=("${args[@]:0:i}")
      post=("${args[@]:i}")
      break
    fi
  done
  if [ "${#pre[@]}" -eq 0 ] && [ "${#post[@]}" -eq 0 ]; then
    pre=("${args[@]}")
  fi
  ${bound[@]+"${bound[@]}"} env -u HERDR_SOCKET_PATH -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    HERDR_SESSION="$session" herdr ${pre[@]+"${pre[@]}"} --session "$session" ${post[@]+"${post[@]}"}
}

# Succeeds when <pane> exists and does not report a workspace other than
# <workspace>. Only positive contrary evidence (a different workspace_id)
# rejects a live pane, so a reply without workspace detail still counts.
fm_herdr_task_pane_usable() {  # <session> <pane> <workspace>
  local out ws
  [ -n "$2" ] || return 1
  out=$(fm_herdr_task_cli "$1" pane get "$2" 2>/dev/null) || return 1
  ws=$(printf '%s' "$out" | jq -r '.result.pane.workspace_id // empty' 2>/dev/null || true)
  [ -z "$ws" ] || [ "$ws" = "$3" ]
}

# Succeeds only when <pane> positively exists in <workspace>.
fm_herdr_task_pane_in_workspace() {  # <session> <pane> <workspace>
  local out ws
  [ -n "$2" ] && [ -n "$3" ] || return 1
  out=$(fm_herdr_task_cli "$1" pane get "$2" 2>/dev/null) || return 1
  ws=$(printf '%s' "$out" | jq -r '.result.pane.workspace_id // empty' 2>/dev/null || true)
  [ "$ws" = "$3" ]
}
