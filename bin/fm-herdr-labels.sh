#!/usr/bin/env bash
# fm-herdr-labels.sh - opt-in Herdr space names, pane labels, and fm_line
# metadata showing state, project, task, and agent.
#
# docs/herdr-backend.md "Pane labels" owns the public contract. Off by default:
# config/herdr-labels must contain "on" for sync to contact Herdr.
#
# Usage:
#   fm-herdr-labels.sh sync          one display-only pass; always exits 0
#   fm-herdr-labels.sh plan          print each task's id, state, space name, and
#                                    builder label; never contacts Herdr, so a
#                                    task only its pane can classify reads IDLE
#   fm-herdr-labels.sh config-block  print the sidebar colour block
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LOCK="$STATE/.herdr-labels.lock"
BACKLOG="$STATE/.herdr-labels-backlog"

usage() {
  echo "usage: fm-herdr-labels.sh sync | plan | config-block" >&2
  exit 2
}

load_libs() {
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  # shellcheck source=bin/fm-herdr-task-lib.sh
  . "$SCRIPT_DIR/fm-herdr-task-lib.sh" || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" || return 1
  fm_backend_source herdr
}

# A failed read keeps the old copy; with none, the caller ends the pass rather
# than guess that nothing is held.
load_backlog() {
  local tmp
  if [ "$(fm_path_age "$BACKLOG")" -ge 60 ] || [ "$DATA/backlog.md" -nt "$BACKLOG" ]; then
    tmp=$(mktemp "$BACKLOG.XXXXXX" 2>/dev/null) || tmp=
    if [ -n "$tmp" ]; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" \
        fm_run_timed 5 "${FM_HERDR_LABELS_TASKS_BIN:-$SCRIPT_DIR/fm-tasks-axi.sh}" \
        list --fields hold_kind,hold_until,held >"$tmp" 2>/dev/null \
        && grep -q '^tasks\[' "$tmp" && mv -f "$tmp" "$BACKLOG"
      rm -f "$tmp"
    fi
  fi
  [ -f "$BACKLOG" ]
}

# Titles contain commas, so a row is four fields, the title, then three fields.
backlog_lookup() {  # <task-id>
  local row pattern='^([^,]*,){4}(.*),([^,]*),([^,]*),([^,]*)$'
  BL_TITLE='' BL_HOLD_KIND=- BL_HOLD_UNTIL=- BL_HELD=no
  row=$(awk -v key="  $1," 'index($0, key) == 1 { print; exit }' "$BACKLOG")
  [[ "$row" =~ $pattern ]] || return 0
  BL_TITLE=${BASH_REMATCH[2]#\"}
  BL_HOLD_KIND=${BASH_REMATCH[3]//\"/}
  BL_HOLD_UNTIL=${BASH_REMATCH[4]//\"/}
  BL_HELD=${BASH_REMATCH[5]//\"/}
}

clean_part() {
  printf '%s' "$1" | tr '\\\000-\037\177"' ' ' \
    | sed -e 's/·/ /g' -e 's/p:/p /g' -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

label_project() {  # <project-path>
  local path=${1%/} url
  url=$(git -C "${path:-/nonexistent}" remote get-url origin 2>/dev/null) || url=
  url=${url%/}
  url=${url%.git}
  url=${url##*[:/]}
  clean_part "${url:-${path##*/}}"
}

label_title() {  # <task-id> <project> <backlog-title>
  local t=${3%%\\n... (truncated*} low proj
  low=$(lower "$t")
  proj=$(lower "$2")
  case "$low" in
    "$proj"|"$proj "*|"$proj:"*) t=${t:${#proj}}; t=${t#:}; t=${t# } ;;
  esac
  t=$(clean_part "$t")
  t=${t:0:48}
  printf '%s' "${t:-$1}" | sed 's/ $//'
}

normalize_agent() {  # <model-or-harness>
  clean_part "${1##*/}" | sed -E -e 's/^gemini-[0-9.]+-//' -e 's/-(minimal|low|medium|high|xhigh)$//' \
    -e '/^claude-/{s///;s/-([0-9]+)-([0-9]+)$/-\1.\2/;}' -e 's/^(.{12}).*/\1/' -e 's/ $//'
}

# fm-spawn records model=default when the harness chooses its own model.
label_agent() {  # <meta>
  local raw
  raw=$(fm_meta_get "$1" model)
  case "$raw" in ''|default) raw=$(fm_meta_get "$1" harness) ;; esac
  normalize_agent "$raw"
}

# First match wins; docs/herdr-backend.md "State rules" owns the table.
label_state() {  # <task-id> <kind> <pane agent_status | missing | unread>
  local id=$1 kind=$2 pane=$3 line verb note
  line=$(status_current_line "$STATE/$id.status" "$kind" 2>/dev/null) || line=
  verb=$(status_line_verb "$line" 2>/dev/null) || verb=
  note=$(status_line_note "$line" 2>/dev/null) || note=
  # shellcheck disable=SC2071  # Lexical YYYY-MM-DD comparison, not numeric.
  if [ "$BL_HELD/$BL_HOLD_KIND" = yes/captain ] \
    && { [ "$BL_HOLD_UNTIL" = - ] || [ ! "$BL_HOLD_UNTIL" \> "$(date -u +%Y-%m-%d)" ]; }; then
    echo YOU; return
  fi
  [ "$verb" != "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ] || { echo YOU; return; }
  if grep -Eq "fm-deliver\\.sh ${id//./\\.} (run|respond)( |\$)" <<<"$PS_OUT"; then echo VERIFY; return; fi
  case "$verb" in blocked|failed) echo STUCK; return ;; esac
  if [ "$BL_HELD" = yes ]; then echo WAIT; return; fi
  case "$kind/$verb/$note" in
    scout/done/*) echo READY; return ;;
    */needs-decision/*|*/done/committed*) echo WAIT; return ;;
    */done/*'checks green'*) echo READY; return ;;
    */done/*https://*) echo WAIT; return ;;
    */done/*) echo READY; return ;;
  esac
  case "$verb/$pane" in
    */working) echo WORK ;;
    paused/*) echo WAIT ;;
    */missing|*/blocked) echo STUCK ;;
    *) echo IDLE ;;
  esac
}

TASKS=()
collect_tasks() {
  local meta id
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
    [ "$(fm_meta_get "$meta" backend)" = herdr ] || continue
    case "$(fm_meta_get "$meta" kind)" in ''|ship|scout) TASKS+=("$id") ;; esac
  done
}

compute_labels() {  # <task-id> <pane-status>
  local id=$1 meta="$STATE/$1.meta" kind role=build title agent
  kind=$(fm_meta_get "$meta" kind)
  [ "$kind" != scout ] || role=scout
  backlog_lookup "$id"
  T_PROJECT=$(label_project "$(fm_meta_get "$meta" project)")
  title=$(label_title "$id" "$T_PROJECT" "$BL_TITLE")
  agent=$(label_agent "$meta")
  T_STATE=$(label_state "$id" "${kind:-ship}" "$2")
  T_SPACE="└ $T_STATE $T_PROJECT · $title${agent:+ · $agent}"
  T_FM_LINE="${agent:+$agent · }$title"
  T_BUILDER="$T_STATE $T_PROJECT · $role${agent:+ · $agent}"
}

cmd_plan() {
  local id
  load_libs && load_backlog || return 1
  PS_OUT=$(ps -axo pid=,args= 2>/dev/null) || PS_OUT=
  collect_tasks
  for id in ${TASKS[@]+"${TASKS[@]}"}; do
    compute_labels "$id" unread
    printf '%s\t%s\t%s\t%s\n' "$id" "$T_STATE" "$T_SPACE · p:<token>" "$T_BUILDER"
  done
}

# Writes only where the live label differs and the pane is in the task's space.
label_pane() {  # <session> <workspace> <pane> <label>
  local live
  live=$(jq -r --arg w "$2" --arg p "$3" '.result.panes[]?
    | select(.pane_id == $p and .workspace_id == $w) | "=" + (.label // "")' <<<"$PANES" 2>/dev/null)
  case "$live" in ''|"=$4") return 0 ;; esac
  fm_herdr_task_cli "$1" pane rename "$3" "$4" >/dev/null 2>&1
}

# Only the task's own projected space: its version 2 journal binds this session
# and space, and this is the one live space whose name ends with its token.
label_space() {  # <task-id> <session> <workspace>
  local id=$1 session=$2 workspace=$3 token live name
  fm_backend_herdr_projection_journal_snapshot \
    "$STATE/$id$FM_BACKEND_HERDR_PRESENTATION_JOURNAL_SUFFIX" "$id" 2>/dev/null || return 0
  [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ] \
    && [ "$FM_BACKEND_HERDR_JOURNAL_SESSION" = "$session" ] \
    && [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" = "$workspace" ] || return 0
  token=$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID
  live=$(jq -r --arg w "$workspace" --arg s " · p:$token" '
    [.result.workspaces[]? | select((.label // "") | endswith($s))]
    | select(length == 1 and .[0].workspace_id == $w) | .[0]
    | .label + "\n" + (.tokens.fm_line // "")' <<<"$WORKSPACES" 2>/dev/null)
  [ -n "$live" ] || return 0
  name="$T_SPACE · p:$token"
  # Cleanup refuses a name in which "p:" appears anywhere but before the token.
  if [ "${live%%$'\n'*}" != "$name" ] && [ "${name#*p:}" = "$token" ]; then
    fm_herdr_task_cli "$session" workspace rename "$workspace" "$name" >/dev/null 2>&1
  fi
  # $(...) drops the newline of an empty fm_line, which then reads as the name.
  [ "${live#*$'\n'}" = "$T_FM_LINE" ] || fm_herdr_task_cli "$session" workspace report-metadata "$workspace" \
    --source firstmate:labels --token "fm_line=$T_FM_LINE" >/dev/null 2>&1
}

apply_labels() {  # <task-id> <session>
  local id=$1 session=$2 workspace pane status role tab agent
  workspace=$(fm_meta_get "$STATE/$id.meta" herdr_workspace_id)
  pane=$(fm_meta_get "$STATE/$id.meta" herdr_pane_id)
  [ -n "$workspace" ] && [ -n "$pane" ] || return 0
  status=$(jq -r --arg p "$pane" '[.result.panes[]? | select(.pane_id == $p)]
    | if length == 1 then .[0].agent_status // "unknown" else "missing" end' <<<"$PANES" 2>/dev/null)
  compute_labels "$id" "$status"
  label_space "$id" "$session" "$workspace"
  label_pane "$session" "$workspace" "$pane" "$T_BUILDER"
  for role in deliver review fix; do
    tab="$DATA/$id/nm-$role-tab"
    [ "$role" != deliver ] || tab="$DATA/$id/deliver-tab"
    [ -s "$tab" ] || continue
    IFS=$'\t' read -r pane _ < "$tab"
    agent=
    # The live tab name, "review: <task> (<model>)", names the reviewer or fixer.
    [ "$role" = deliver ] || agent=$(jq -rs --arg p "$pane" '
      (.[0].result.panes[]? | select(.pane_id == $p) | .tab_id) as $t
      | .[1].result.tabs[]? | select(.tab_id == $t) | .label // ""
      | capture(" \\((?<model>[^()]*)\\)$").model' <<<"$PANES$TABS" 2>/dev/null)
    [ -z "$agent" ] || agent=$(normalize_agent "$agent")
    label_pane "$session" "$workspace" "$pane" "$T_STATE $T_PROJECT · $role${agent:+ · $agent}"
  done
}

session_list() {  # <session> <workspace|tab|pane>
  local out
  out=$(fm_herdr_task_cli "$1" "$2" list 2>/dev/null) || return 1
  jq -e --arg key "$2s" '.result[$key] | type == "array"' <<<"$out" >/dev/null 2>&1 || return 1
  printf '%s\n' "$out"
}

sync_session() {  # <session>
  local id
  WORKSPACES=$(session_list "$1" workspace) && TABS=$(session_list "$1" tab) \
    && PANES=$(session_list "$1" pane) || return 0
  for id in "${TASKS[@]}"; do
    [ "$(fm_meta_get "$STATE/$id.meta" herdr_session)" = "$1" ] || continue
    [ "$SECONDS" -lt 10 ] || return 0
    apply_labels "$id" "$1"
  done
}

cmd_sync() {
  local id session
  [ "$(tr -d '[:space:]' 2>/dev/null < "$CONFIG/herdr-labels")" = on ] || return 0
  SECONDS=0
  load_libs || return 0
  fm_lock_try_acquire "$LOCK" || return 0
  trap 'fm_lock_release "$LOCK" 2>/dev/null || true' EXIT
  collect_tasks
  [ "${#TASKS[@]}" -gt 0 ] && load_backlog || return 0
  PS_OUT=$(ps -axo pid=,args= 2>/dev/null) || PS_OUT=
  while IFS= read -r session; do
    [ -z "$session" ] || [ "$SECONDS" -ge 10 ] || sync_session "$session" </dev/null
  done < <(for id in "${TASKS[@]}"; do fm_meta_get "$STATE/$id.meta" herdr_session; echo; done | sort -u)
}

cmd_config_block() {
  cat <<'EOF'
[ui]
sidebar_width = 36

[ui.sidebar.spaces]
rows = [
  ["state_icon", { token = "workspace", rules = [
    { starts_with = "└ YOU ", fg = "#f38ba8", bold = true },
    { starts_with = "└ STUCK ", fg = "#cba6f7", bold = true },
    { starts_with = "└ VERIFY ", fg = "#89b4fa" },
    { starts_with = "└ WORK ", fg = "#f9e2af" },
    { starts_with = "└ WAIT ", fg = "#9399b2" },
    { starts_with = "└ READY ", fg = "#94e2d5" },
    { starts_with = "└ IDLE ", fg = "#fab387" }
  ] }],
  ["$fm_line"],
]

[ui.sidebar.agents]
rows = [
  ["state_icon", { token = "pane", rules = [
    { starts_with = "YOU ", fg = "#f38ba8", bold = true },
    { starts_with = "STUCK ", fg = "#cba6f7", bold = true },
    { starts_with = "VERIFY ", fg = "#89b4fa" },
    { starts_with = "WORK ", fg = "#f9e2af" },
    { starts_with = "WAIT ", fg = "#9399b2" },
    { starts_with = "READY ", fg = "#94e2d5" },
    { starts_with = "IDLE ", fg = "#fab387" }
  ] }],
  ["agent", "workspace"],
]
EOF
}

case "${1:-}" in
  sync) [ "$#" -eq 1 ] || usage; cmd_sync 2>/dev/null; exit 0 ;;
  plan) [ "$#" -eq 1 ] || usage; cmd_plan ;;
  config-block) [ "$#" -eq 1 ] || usage; cmd_config_block ;;
  *) usage ;;
esac
