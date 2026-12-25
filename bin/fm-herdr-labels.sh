#!/usr/bin/env bash
# fm-herdr-labels.sh - opt-in Herdr space names, pane labels, and fm_line
# metadata showing state, project, task, and agent.
#
# docs/herdr-backend.md "Pane labels" owns the public contract. Off by default:
# config/herdr-labels must contain "on" for sync to contact Herdr.
#
# Usage:
#   fm-herdr-labels.sh sync
#   fm-herdr-labels.sh plan
#   fm-herdr-labels.sh config-block
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

FM_HERDR_LABELS_CONFIG="herdr-labels"
FM_HERDR_LABELS_SOURCE="firstmate:labels"
FM_HERDR_LABELS_LOCK="$STATE/.herdr-labels.lock"
FM_HERDR_LABELS_BACKLOG="$STATE/.herdr-labels-backlog"

usage() {
  echo "usage: fm-herdr-labels.sh sync | plan | config-block" >&2
  exit 2
}

warn() {
  printf 'warning: herdr labels: %s\n' "$*" >&2
}

task_ok() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

setting_enabled() {
  local file="$CONFIG/$FM_HERDR_LABELS_CONFIG" line trimmed val=""
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=${line#"${line%%[![:space:]]*}"}
    trimmed=${trimmed%"${trimmed##*[![:space:]]}"}
    case "$trimmed" in ''|'#'*) continue ;; esac
    [ -z "$val" ] || return 1
    val=$(printf '%s' "$trimmed" | tr '[:upper:]' '[:lower:]')
  done < "$file"
  [ "$val" = on ]
}

LIBS_LOADED=0
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  # shellcheck source=bin/fm-herdr-task-lib.sh
  . "$SCRIPT_DIR/fm-herdr-task-lib.sh" || return 1
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh" || return 1
  fm_backend_source herdr || return 1
  LIBS_LOADED=1
}

file_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

load_backlog() {
  local now mtime age refresh=0 tmp tasks_bin
  now=$(date +%s)
  if [ ! -f "$FM_HERDR_LABELS_BACKLOG" ]; then
    refresh=1
  else
    mtime=$(file_mtime "$FM_HERDR_LABELS_BACKLOG")
    age=$((now - mtime))
    if [ "$age" -ge 60 ] || { [ -e "$DATA/backlog.md" ] && [ "$DATA/backlog.md" -nt "$FM_HERDR_LABELS_BACKLOG" ]; }; then
      refresh=1
    fi
  fi
  if [ "$refresh" = 1 ]; then
    tasks_bin=${FM_HERDR_LABELS_TASKS_BIN:-$SCRIPT_DIR/fm-tasks-axi.sh}
    tmp=$(mktemp "$STATE/.herdr-labels-backlog.XXXXXX" 2>/dev/null) || tmp=
    if [ -n "$tmp" ] && FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        FM_DATA_OVERRIDE="$DATA" fm_run_timed 5 "$tasks_bin" list --fields hold_kind,hold_until,held \
        >"$tmp" 2>/dev/null && grep -q '^tasks\[' "$tmp" 2>/dev/null; then
      mv -f "$tmp" "$FM_HERDR_LABELS_BACKLOG" 2>/dev/null || rm -f "$tmp"
    else
      [ -z "$tmp" ] || rm -f "$tmp"
    fi
  fi
  [ -f "$FM_HERDR_LABELS_BACKLOG" ]
}

strip_toon_field() {
  local s=$1
  case "$s" in
    \"*\")
      s=${s#\"}
      s=${s%\"}
      s=${s//\\\"/\"}
      s=${s//\\\\/\\}
      ;;
  esac
  printf '%s' "$s"
}

# backlog_lookup <task-id>: sets BL_TITLE, BL_HOLD_KIND, BL_HOLD_UNTIL, BL_HELD
backlog_lookup() {
  local want=$1 in_tasks=0 line row f1 rest held hold_until hold_kind title
  BL_TITLE='' BL_HOLD_KIND='-' BL_HOLD_UNTIL='-' BL_HELD=no
  [ -f "$FM_HERDR_LABELS_BACKLOG" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      tasks\[*\]*:) in_tasks=1; continue ;;
      '  '*) [ "$in_tasks" = 1 ] || continue ;;
      *)
        if [ "$in_tasks" = 1 ]; then break; fi
        continue
        ;;
    esac
    row=${line#  }
    f1=${row%%,*}
    [ "$f1" = "$want" ] || continue
    rest=${row#*,*,*,*,}
    [ "$rest" != "$row" ] || continue
    held=${rest##*,}; rest=${rest%,*}
    hold_until=${rest##*,}; rest=${rest%,*}
    hold_kind=${rest##*,}; title=${rest%,*}
    BL_TITLE=$(strip_toon_field "$title")
    BL_HOLD_KIND=$(strip_toon_field "$hold_kind")
    BL_HOLD_UNTIL=$(strip_toon_field "$hold_until")
    BL_HELD=$(strip_toon_field "$held")
    return 0
  done < "$FM_HERDR_LABELS_BACKLOG"
}

clean_part() {
  printf '%s' "$1" | tr '\\\000-\037\177"' ' ' | sed -e 's/·/ /g' -e 's/p:/p /g' -e 's/[[:space:]][[:space:]]*/ /g' -e 's/^ //' -e 's/ $//'
}

label_project() {
  local path=${1%/} url='' name=''
  if [ -n "$path" ] && [ -d "$path" ]; then
    url=$(git -C "$path" remote get-url origin 2>/dev/null) || url=
  fi
  if [ -n "$url" ]; then
    url=${url%/}
    url=${url%.git}
    url=${url##*:}
    name=${url##*/}
  fi
  [ -n "$name" ] || name=${path##*/}
  clean_part "${name:-unknown}"
}

label_title() {
  local id=$1 proj=$2 raw=$3 t proj_l t_l prefix prefix_l
  t=${raw%%\\n... (truncated*}
  proj_l=$(printf '%s' "$proj" | tr '[:upper:]' '[:lower:]')
  t_l=$(printf '%s' "$t" | tr '[:upper:]' '[:lower:]')
  if [ -n "$proj_l" ]; then
    case "$t" in
      *': '*)
        prefix=${t%%: *}
        prefix_l=${t_l%%: *}
        case "$prefix_l" in
          "$proj_l"*) t=${t#*: } ;;
          *)
            case "$t_l" in
              "$proj_l"*) t=${t:${#proj}} ;;
            esac
            ;;
        esac
        ;;
      *)
        case "$t_l" in
          "$proj_l"*) t=${t:${#proj}} ;;
        esac
        ;;
    esac
  fi
  t=$(clean_part "$t")
  t=${t:0:48}
  t=${t% }
  printf '%s' "${t:-$id}"
}

normalize_agent() {
  local raw=$1 a is_claude=0
  a=${raw##*/}
  case "$a" in claude-*) is_claude=1; a=${a#claude-} ;; esac
  a=$(printf '%s' "$a" | sed -E 's/^gemini-[0-9]+(\.[0-9]+)*-//')
  case "$a" in
    *-minimal) a=${a%-minimal} ;;
    *-low) a=${a%-low} ;;
    *-medium) a=${a%-medium} ;;
    *-high) a=${a%-high} ;;
    *-xhigh) a=${a%-xhigh} ;;
  esac
  if [ "$is_claude" = 1 ]; then
    case "$a" in *-5-6) a=${a%-5-6}-5.6 ;; esac
  fi
  a=$(clean_part "$a")
  a=${a:0:12}
  a=${a% }
  printf '%s' "$a"
}

label_agent() {
  local meta=$1 raw
  raw=$(meta_value "$meta" model)
  [ -n "$raw" ] || raw=$(meta_value "$meta" harness)
  normalize_agent "$raw"
}

label_state() {
  local id=$1 kind=$2 pane_list_ok=$3 pane_found=$4 pane_status=$5
  local line verb note today escaped_id captain_verb
  line=$(status_current_line "$STATE/$id.status" "$kind" 2>/dev/null) || line=
  verb=$(status_line_verb "$line" 2>/dev/null) || verb=
  note=$(status_line_note "$line" 2>/dev/null) || note=
  today=$(date -u +%Y-%m-%d)
  captain_verb=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}

  # 1. YOU
  if [ "$BL_HELD" = yes ] && [ "$BL_HOLD_KIND" = captain ] && { [ "$BL_HOLD_UNTIL" = "-" ] || [ ! "$BL_HOLD_UNTIL" \> "$today" ]; }; then
    printf 'YOU'; return
  fi
  if [ "$verb" = "$captain_verb" ]; then
    printf 'YOU'; return
  fi

  # 2. VERIFY
  # shellcheck disable=SC2016
  escaped_id=$(printf '%s' "$id" | sed 's/[.[\\*^$()+?{|]/\\&/g')
  if printf '%s\n' "$PS_OUT" | grep -Eq "fm-deliver\\.sh ${escaped_id} (run|respond)( |$)"; then
    printf 'VERIFY'; return
  fi

  # 3. STUCK (blocked/failed)
  if [ "$verb" = blocked ] || [ "$verb" = failed ]; then
    printf 'STUCK'; return
  fi

  # 4. READY (scout done, not held)
  if [ "$kind" = scout ] && [ "$verb" = "done" ] && [ "$BL_HELD" != yes ]; then
    printf 'READY'; return
  fi

  # 5. WAIT
  if [ "$verb" = needs-decision ] \
    || { [ "$verb" = paused ] && [ "$pane_status" != working ]; } \
    || [ "$BL_HELD" = yes ] \
    || { [ "$verb" = "done" ] && case "$note" in committed*) true ;; *) false ;; esac; } \
    || { [ "$verb" = "done" ] && case "$note" in *https://*) case "$note" in *'checks green'*) false ;; *) true ;; esac ;; *) false ;; esac; }; then
    printf 'WAIT'; return
  fi

  # 6. READY (done)
  if [ "$verb" = "done" ]; then
    printf 'READY'; return
  fi

  # 7-9 only when pane list was read successfully
  if [ "$pane_list_ok" = 1 ]; then
    if [ "$pane_found" != 1 ] || [ "$pane_status" = blocked ]; then
      printf 'STUCK'; return
    fi
    if [ "$pane_status" = working ]; then
      printf 'WORK'; return
    fi
  fi
  printf 'IDLE'
}

meta_value() {
  local line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) value=${line#*=} ;; esac
  done < "$1" 2>/dev/null
  printf '%s' "$value"
}

TASKS=()
collect_tasks() {
  local meta id kind project session workspace pane
  TASKS=()
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    task_ok "$id" || continue
    [ "$(meta_value "$meta" backend)" = herdr ] || continue
    kind=$(meta_value "$meta" kind)
    case "${kind:-ship}" in ship|scout) ;; *) continue ;; esac
    project=$(meta_value "$meta" project)
    session=$(meta_value "$meta" herdr_session)
    workspace=$(meta_value "$meta" herdr_workspace_id)
    pane=$(meta_value "$meta" herdr_pane_id)
    case "$session$workspace$pane" in *[[:space:]]*) continue ;; esac
    [ -n "$session" ] && [ -n "$workspace" ] && [ -n "$pane" ] || continue
    TASKS+=("$id"$'\t'"${kind:-ship}"$'\t'"$project"$'\t'"$session"$'\t'"$workspace"$'\t'"$pane")
  done
}

task_sessions() {
  local record session
  for record in ${TASKS[@]+"${TASKS[@]}"}; do
    IFS=$'\t' read -r _ _ _ session _ _ <<EOF
$record
EOF
    printf '%s\n' "$session"
  done | awk '!seen[$0]++'
}

space_name_valid() {
  local name=$1 rest
  case "$name" in
    '└ '*' · p:'*) ;;
    *) return 1 ;;
  esac
  rest=${name#*p:}
  [ "$rest" != "$name" ] || return 1
  case "$rest" in *p:*) return 1 ;; esac
  return 0
}

compute_task_labels() {
  local id=$1 kind=$2 project_path=$3 pane_ok=$4 pane_found=$5 pane_status=$6
  local role
  backlog_lookup "$id"
  T_PROJECT=$(label_project "$project_path")
  T_TITLE=$(label_title "$id" "$T_PROJECT" "$BL_TITLE")
  T_AGENT=$(label_agent "$STATE/$id.meta")
  T_STATE=$(label_state "$id" "$kind" "$pane_ok" "$pane_found" "$pane_status")
  role=build
  [ "$kind" = scout ] && role=scout
  if [ -n "$T_AGENT" ]; then
    T_BUILDER_LABEL="$T_STATE $T_PROJECT · $role · $T_AGENT"
    T_FM_LINE="$T_AGENT · $T_TITLE"
  else
    T_BUILDER_LABEL="$T_STATE $T_PROJECT · $role"
    T_FM_LINE="$T_TITLE"
  fi
}

cmd_plan() {
  local record id kind project session workspace pane space_label
  load_libs || return 1
  load_backlog || return 1
  PS_OUT=$(ps -axo pid=,args= 2>/dev/null) || PS_OUT=
  collect_tasks
  for record in ${TASKS[@]+"${TASKS[@]}"}; do
    IFS=$'\t' read -r id kind project session workspace pane <<EOF
$record
EOF
    compute_task_labels "$id" "$kind" "$project" 0 0 ""
    if [ -n "$T_AGENT" ]; then
      space_label="└ $T_STATE $T_PROJECT · $T_TITLE · $T_AGENT · p:<token>"
    else
      space_label="└ $T_STATE $T_PROJECT · $T_TITLE · p:<token>"
    fi
    printf '%s\t%s\t%s\t%s\n' "$id" "$T_STATE" "$space_label" "$T_BUILDER_LABEL"
  done
}

rename_pane_if_needed() {
  local session=$1 workspace=$2 panes=$3 pane=$4 want=$5
  local live_info found live_label
  live_info=$(printf '%s' "$panes" | jq -r --arg p "$pane" --arg w "$workspace" '
    [.result.panes[]? | select(.pane_id == $p and .workspace_id == $w)]
    | if length == 1 then ("1\t" + (.[0].label // "")) else "0\t" end' 2>/dev/null) || return 0
  found=${live_info%%$'\t'*}
  live_label=${live_info#*$'\t'}
  [ "$found" = 1 ] || return 0
  [ "$live_label" = "$want" ] && return 0
  fm_herdr_task_cli "$session" pane rename "$pane" "$want" >/dev/null 2>&1 || \
    warn "could not rename pane $pane"
}

apply_labels() {
  local id=$1 kind=$2 project=$3 session=$4 workspace=$5 pane=$6
  local workspaces=$7 tabs=$8 panes=$9
  local pane_info pane_found pane_status token ws_count live_ws_label live_fm_line space_name
  local tab_file tab_pane tab_id tab_label model_raw tab_agent role_name role_label

  pane_info=$(printf '%s' "$panes" | jq -r --arg p "$pane" '
    [.result.panes[]? | select(.pane_id == $p)]
    | if length == 1 then ("1\t" + (.[0].agent_status // "")) else "0\t" end' 2>/dev/null) || pane_info=$'0\t'
  pane_found=${pane_info%%$'\t'*}
  pane_status=${pane_info#*$'\t'}

  compute_task_labels "$id" "$kind" "$project" 1 "$pane_found" "$pane_status"

  # Space name and fm_line (own projected space only)
  if fm_backend_herdr_projection_journal_snapshot \
      "$STATE/$id$FM_BACKEND_HERDR_PRESENTATION_JOURNAL_SUFFIX" "$id" 2>/dev/null \
      && [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ] \
      && [ "$FM_BACKEND_HERDR_JOURNAL_SESSION" = "$session" ] \
      && [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" = "$workspace" ]; then
    token=$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID
    ws_count=$(printf '%s' "$workspaces" | jq -r --arg t "$token" '
      [.result.workspaces[]? | select((.label // "") | endswith(" · p:" + $t))] | length' 2>/dev/null) || ws_count=0
    if [ "$ws_count" = 1 ]; then
      live_ws_label=$(printf '%s' "$workspaces" | jq -r --arg w "$workspace" --arg t "$token" '
        [.result.workspaces[]? | select(.workspace_id == $w and ((.label // "") | endswith(" · p:" + $t)))]
        | if length == 1 then .[0].label else empty end' 2>/dev/null) || live_ws_label=
      if [ -n "$live_ws_label" ]; then
        if [ -n "$T_AGENT" ]; then
          space_name="└ $T_STATE $T_PROJECT · $T_TITLE · $T_AGENT · p:$token"
        else
          space_name="└ $T_STATE $T_PROJECT · $T_TITLE · p:$token"
        fi
        if space_name_valid "$space_name" && [ "$live_ws_label" != "$space_name" ]; then
          fm_herdr_task_cli "$session" workspace rename "$workspace" "$space_name" >/dev/null 2>&1 || \
            warn "could not rename workspace $workspace for $id"
        fi
        live_fm_line=$(printf '%s' "$workspaces" | jq -r --arg w "$workspace" '
          [.result.workspaces[]? | select(.workspace_id == $w)][0].tokens.fm_line // empty' 2>/dev/null) || live_fm_line=
        if [ "$live_fm_line" != "$T_FM_LINE" ]; then
          fm_herdr_task_cli "$session" workspace report-metadata "$workspace" \
            --source "$FM_HERDR_LABELS_SOURCE" --token "fm_line=$T_FM_LINE" >/dev/null 2>&1 || \
            warn "could not report fm_line on $workspace for $id"
        fi
      fi
    fi
  fi

  # Builder pane label
  rename_pane_if_needed "$session" "$workspace" "$panes" "$pane" "$T_BUILDER_LABEL"

  # Deliver, review, fix pane labels
  if [ -s "$DATA/$id/deliver-tab" ]; then
    IFS=$'\t' read -r tab_pane _ < "$DATA/$id/deliver-tab"
    [ -z "$tab_pane" ] || rename_pane_if_needed "$session" "$workspace" "$panes" "$tab_pane" "$T_STATE $T_PROJECT · deliver"
  fi
  for role_name in review fix; do
    tab_file="$DATA/$id/nm-$role_name-tab"
    [ -s "$tab_file" ] || continue
    IFS=$'\t' read -r tab_pane _ < "$tab_file"
    [ -n "$tab_pane" ] || continue
    tab_id=$(printf '%s' "$panes" | jq -r --arg p "$tab_pane" --arg w "$workspace" '
      [.result.panes[]? | select(.pane_id == $p and .workspace_id == $w)][0].tab_id // empty' 2>/dev/null) || tab_id=
    [ -n "$tab_id" ] || continue
    tab_label=$(printf '%s' "$tabs" | jq -r --arg t "$tab_id" '
      [.result.tabs[]? | select(.tab_id == $t)][0].label // empty' 2>/dev/null) || tab_label=
    tab_agent=
    case "$tab_label" in
      *' ('*')')
        model_raw=${tab_label##*' ('}
        model_raw=${model_raw%')'}
        tab_agent=$(normalize_agent "$model_raw")
        ;;
    esac
    if [ -n "$tab_agent" ]; then
      role_label="$T_STATE $T_PROJECT · $role_name · $tab_agent"
    else
      role_label="$T_STATE $T_PROJECT · $role_name"
    fi
    rename_pane_if_needed "$session" "$workspace" "$panes" "$tab_pane" "$role_label"
  done
}

sync_session() {
  local session=$1 start_epoch=$2 workspaces tabs panes record id kind project rec_session workspace pane
  workspaces=$(fm_herdr_task_cli "$session" workspace list 2>/dev/null) || return 0
  printf '%s' "$workspaces" | jq -e '(.result.workspaces | type) == "array"' >/dev/null 2>&1 || return 0
  tabs=$(fm_herdr_task_cli "$session" tab list 2>/dev/null) || return 0
  printf '%s' "$tabs" | jq -e '(.result.tabs | type) == "array"' >/dev/null 2>&1 || return 0
  panes=$(fm_herdr_task_cli "$session" pane list 2>/dev/null) || return 0
  printf '%s' "$panes" | jq -e '(.result.panes | type) == "array"' >/dev/null 2>&1 || return 0

  for record in "${TASKS[@]}"; do
    [ $(( $(date +%s) - start_epoch )) -lt 10 ] || return 0
    IFS=$'\t' read -r id kind project rec_session workspace pane <<EOF
$record
EOF
    [ "$rec_session" = "$session" ] || continue
    apply_labels "$id" "$kind" "$project" "$session" "$workspace" "$pane" "$workspaces" "$tabs" "$panes"
  done
}

cmd_sync() {
  local start_epoch session
  setting_enabled || return 0
  load_libs || return 0
  fm_lock_try_acquire "$FM_HERDR_LABELS_LOCK" || return 0
  trap 'fm_lock_release "$FM_HERDR_LABELS_LOCK" 2>/dev/null || true' EXIT
  start_epoch=$(date +%s)
  collect_tasks
  [ "${#TASKS[@]}" -gt 0 ] || return 0
  load_backlog || return 0
  PS_OUT=$(ps -axo pid=,args= 2>/dev/null) || PS_OUT=
  for session in $(task_sessions); do
    [ $(( $(date +%s) - start_epoch )) -lt 10 ] || break
    sync_session "$session" "$start_epoch"
  done
  return 0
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
  sync) [ "$#" -eq 1 ] || usage; cmd_sync; exit 0 ;;
  plan) [ "$#" -eq 1 ] || usage; cmd_plan ;;
  config-block) [ "$#" -eq 1 ] || usage; cmd_config_block ;;
  *) usage ;;
esac
