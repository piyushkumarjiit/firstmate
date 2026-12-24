#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# fm-deliver.sh
# Tracked runner with no LLM for no-mistakes validation of pool-built ships.
# Runs as the main account.
#
# Preconditions for `run`: worktree is on the recorded branch with a clean
# tree, and HEAD either matches the worker's `done: committed <sha>` or
# strictly descends from it as a custody-returned pipeline head proven by
# `no-mistakes axi status` (e.g. after `sync --recover` following a transient
# failure on a run that added review/fix commits).
#
# A classified non-code failure is recorded per head, and `run` refuses a
# worktree HEAD whose history still contains that recorded head, from the
# worker's committed SHA up to HEAD, until FM_DELIVER_RETRY=1 acknowledges the
# cause was fixed. A run that validated through push and failed only at `pr`
# is recorded as kind=pr-not-opened.
#
# `respond --ignore` accepts `--ignore-reason ID:REASON` and
# `--ignore-reasons-file PATH` (supervisor `ignore-reason=` / `ignore-reasons-file=`).
# `respond --action approve` accepts `--approve-reason ID:REASON` (supervisor
# `approve-reason=`).
# Checkable reason classes: `sha` (local commit), `path` (worktree-contained
# path with optional `:S[-E]`), `run:`/`cmd:` (syntax-only, never executed), and
# `count` (`N word`). `config/ignore-reasons` sets `warn` (default), `require`,
# or `off`.
#
# Unless FM_DELIVER_FOREGROUND=1 or the caller passes `--wait`, `respond` adds
# `--wait ${FM_DELIVER_RESPOND_WAIT:-30s}` and, while the run is still
# executing, hands off to a background watcher. If respond is interrupted
# (TERM/INT) after the run left the answered gate, or `sync` finds the status
# file still holding a gate the run already left, the gate is resolved and a
# background watcher is started so the next park or outcome is still recorded.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export FM_HOME
FM_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
FM_CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DISPATCH_CONFIG="$FM_CONFIG/crew-dispatch.json"
POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
AGY_USAGE_LOG="${FM_AGY_USAGE_LOG:-/var/log/firstmate/agy-usage.jsonl}"

# Source shared Firstmate libraries
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-agy-pool-state-lib.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
AGY_STATE_DIR=$(fm_agy_pool_state_dir) || exit 1

dlog_note() {  # <drive_log> <message>
  printf '%s [fm-deliver] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >> "$1"
}

dnote() {  # <message>
  printf '%s [fm-deliver] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1"
}

# Extract the http(s) PR URL from the `run:` block of captured no-mistakes TOON
# output $1; step-list lines (`pr: running|completed`) and any `pr:` outside
# that block are ignored, and the result is empty when the block has no URL.
nm_pr_url() {  # <toon-output>
  printf '%s\n' "$1" | awk '
    /^run:[ \t]*$/ { in_run=1; next }
    /^[^ \t]/ { in_run=0 }
    /^[ \t]*pr:[ \t]*/ {
      v = $0
      sub(/^[ \t]*pr:[ \t]*/, "", v)
      gsub(/^[ \t"\047]+|[ \t"\047]+$/, "", v)
      if (in_run && v ~ /^https?:\/\/[^ \t]+$/) { print v; exit }
    }
  '
}

register_pr() {  # <url> <dlog>
  local n pause=${FM_DELIVER_PR_CHECK_RETRY_PAUSE:-1}
  for n in 1 2; do
    if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$FM_STATE" FM_CONFIG_OVERRIDE="$FM_CONFIG" \
      "${FM_DELIVER_PR_CHECK:-$SCRIPT_DIR/fm-pr-check.sh}" "$TASK" "$1" >> "$2" 2>&1; then
      set_open_pr_meta "" ""
      return 0
    fi
    [ "$n" = 2 ] || sleep "$pause"
  done
  set_open_pr_meta "" ""
  dlog_note "$2" "PR registration refused for $1; bin/fm-pr-check.sh scan or the supervisor must record it"
}

set_open_pr_meta() (  # <url> <head>; an empty url clears pr_open=/pr_open_head=
  url=$1 head=$2
  [[ -n "$url" ]] || head=""
  [[ -f "$META_FILE" ]] || exit 0
  export FM_STATE_OVERRIDE="$FM_STATE" STATE="$FM_STATE"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh" || exit 0
  lock=$(fm_meta_lock_path "$META_FILE") || exit 0
  fm_lock_acquire_wait "$lock" || exit 0
  trap 'fm_lock_release "$lock"' EXIT
  [[ -f "$META_FILE" && ! -L "$META_FILE" ]] || exit 0
  cur_url=$(grep '^pr_open=' "$META_FILE" | tail -1 | cut -d= -f2- || true)
  cur_head=$(grep '^pr_open_head=' "$META_FILE" | tail -1 | cut -d= -f2- || true)
  [[ "$cur_url" != "$url" || "$cur_head" != "$head" ]] || exit 0
  tmp=$(mktemp "${META_FILE}.tmp.XXXXXX") || exit 0
  if { grep -vE '^pr_open(_head)?=' "$META_FILE" || true
       [[ -z "$url" ]] || printf 'pr_open=%s\n' "$url"
       [[ -z "$head" ]] || printf 'pr_open_head=%s\n' "$head"
     } > "$tmp"; then
    mv -f "$tmp" "$META_FILE" || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
)

maybe_record_open_pr() {  # <wt> <status_toon>
  local wt=$1 status_toon=$2 open_pr open_head="" gate_step
  [[ -n "$status_toon" ]] || return 0
  open_pr=$(nm_pr_url "$status_toon")
  gate_step=$(awk '/^gate:/{flag=1;next}/^[^ ]/{flag=0}flag && /^[[:space:]]+step:/{print $2; exit}' <<<"$status_toon")
  if [[ -n "$open_pr" ]] && { grep -Eq '^[[:space:]]*(ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,|status:[[:space:]]*"?(ci|fixing)"?[[:space:]]*$)' <<<"$status_toon" || [[ "$gate_step" == "ci" ]]; }; then
    open_head=$(fm_nm_field "$status_toon" head_sha | tr -d '"'"'")
    [[ -n "$open_head" ]] || open_head=$(wt_git "$wt" rev-parse HEAD 2>/dev/null || true)
  else
    open_pr=""
  fi
  set_open_pr_meta "$open_pr" "$open_head"
}
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-herdr-task-lib.sh"

usage() {
  cat <<'EOF'
Usage: bin/fm-deliver.sh <task-id> run|respond|status|sync|ready|autostart [args...]

Subcommands:
  run                Start no-mistakes axi run in background for task worktree
                     (accepts HEAD == worker committed SHA, or a clean strict
                     descendant HEAD proven by no-mistakes axi status to be a
                     recovered pipeline head with custody returned; a recorded
                     non-code-failure blocker for any head between the worker
                     committed SHA and HEAD still requires FM_DELIVER_RETRY=1;
                     a finished builder=pool agy builder is first exited once through
                     fm-control to free its pool agent slot; on Herdr
                     its "deliver: <task>" tab then reports the delivery state
                     and its exited pane is closed by fm-pool-builder-close.sh;
                     FM_DELIVER_TAB=off disables both;
                     a gate park after fix rounds prefixes the note `rounds=<N>;`
                     or `rounds=<N> fix-ladder due;` and queues `check: fix-ladder`
                     (docs/configuration.md "Fix-ladder threshold"))
  ready             Exit 0 when the worker's latest report is `done: committed
                     <sha>`, HEAD is that sha, the tree is clean, and no
                     validation run exists for that head yet; exit 1 otherwise
  autostart          Start a detached poller that runs `ready` every 30s and
                     then `run` once, so delivery starts the moment the
                     builder commits, with no model in the loop.
                     Re-arm after each relaunch (fm-spawn does this for pool
                     builds); FM_DELIVER_AUTOSTART=off disables it
  respond            Send gate response (--action, --findings, --ignore,
                     --ignore-reason ID:REASON, --ignore-reasons-file PATH,
                     --approve-reason ID:REASON)
  status             Show no-mistakes axi status for task worktree, then a
                     `fix_rounds: <n>` line (informational only) and, once
                     n >= the fix-ladder threshold (default 2) with a gate open
                     again, a fix-ladder hint
  sync               Run no-mistakes axi sync for task worktree
EOF
  exit 1
}

if [[ $# -lt 2 ]]; then
  usage
fi

TASK="$1"
SUBCMD="$2"
shift 2

case "$SUBCMD" in
  run|respond|status|sync|ready|autostart) ;;
  *)
    echo "error: unknown subcommand '$SUBCMD'" >&2
    usage
    ;;
esac

if [[ "$SUBCMD" == autostart ]]; then
  # A detached poller (no model, no process-event registry): every 30s it runs
  # `ready`, then `run` once and exits; it also exits when the task record is
  # gone (cleanup) or after 24h. Re-arming replaces the previous poller.
  [[ "${FM_DELIVER_AUTOSTART:-on}" != off ]] || exit 0
  self="$SCRIPT_DIR/fm-deliver.sh"
  pid_file="$FM_DATA/$TASK/autostart.pid"
  mkdir -p "$FM_DATA/$TASK"
  old_pid=$(cat "$pid_file" 2>/dev/null || true)
  if [[ "$old_pid" =~ ^[0-9]+$ ]] && grep -q 'fm-deliver-autostart' "/proc/$old_pid/cmdline" 2>/dev/null; then
    kill "$old_pid" 2>/dev/null || true
  fi
  # shellcheck disable=SC2016  # positional parameters expand inside the poller
  setsid nohup bash -c 'for _ in $(seq 2880); do
      [ -e "$3" ] || exit 0
      if "$1" "$2" ready >/dev/null 2>&1; then "$1" "$2" run; exit $?; fi
      sleep 30
    done' fm-deliver-autostart "$self" "$TASK" "$FM_STATE/$TASK.meta" \
    >>"$FM_DATA/$TASK/autostart.log" 2>&1 </dev/null &
  echo "$!" > "$pid_file"
  echo "armed delivery autostart for $TASK (pid $!)"
  exit 0
fi

# 1. Main account check: must run as main account and refuse otherwise
MAIN_USER="${FM_MAIN_USER:-}"
if [[ -z "$MAIN_USER" ]]; then
  MAIN_USER=$(stat -c %U "$FM_HOME" 2>/dev/null || id -un)
fi
CURRENT_USER=$(id -un)
if [[ "$CURRENT_USER" != "$MAIN_USER" ]]; then
  echo "error: fm-deliver.sh must run as main account '$MAIN_USER', running as '$CURRENT_USER'" >&2
  exit 1
fi

# 2. Meta check: state/<task>.meta names this home's task
META_FILE="$FM_STATE/${TASK}.meta"
if [[ ! -f "$META_FILE" ]]; then
  echo "error: state file $META_FILE does not exist" >&2
  exit 1
fi

ENDPOINT_TASK=$(grep -E '^endpoint_task_id=' "$META_FILE" | head -n 1 | cut -d= -f2-)
if [[ "$ENDPOINT_TASK" != "$TASK" ]]; then
  echo "error: state/$TASK.meta endpoint_task_id '$ENDPOINT_TASK' does not match task '$TASK'" >&2
  exit 1
fi

# 3. Worktree check: recorded worktree exists
WORKTREE=$(grep -E '^worktree=' "$META_FILE" | head -n 1 | cut -d= -f2-)
if [[ -z "$WORKTREE" || ! -d "$WORKTREE" ]]; then
  echo "error: recorded worktree '$WORKTREE' does not exist" >&2
  exit 1
fi

# A pool account can write the worktree and this task's meta, so every git call
# made here on the worktree ignores fsmonitor and hooks, a linked worktree's
# meta must name its project (a standalone repository anchors on its own .git),
# and the worktree's git directories must resolve inside that common .git,
# whose directory entry and config only the operator can write (sudo
# bin/fm-agy-pool-provision.sh migrates a host where they are still
# pool-writable).
wt_git() { git -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$@"; }
operator_only() {  # <path>: owned by this user, writable by no other user
  local uid gid mode acl
  if [[ "$(uname -s)" == Darwin ]]; then
    read -r uid gid mode < <(/usr/bin/stat -f '%u %g %Lp' -- "$1" 2>/dev/null) || return 1
  else
    read -r uid gid mode < <(stat -c '%u %g %a' -- "$1" 2>/dev/null) || return 1
  fi
  [[ "$uid" == "$EUID" ]] || return 1
  (( (8#$mode & 8#002) == 0 )) || return 1
  (( (8#$mode & 8#020) == 0 )) && return 0
  [[ "$gid" == "$(id -g)" ]] || return 1
  acl=$(getfacl -s -p -- "$1" 2>/dev/null) || return 1
  [[ -z "$acl" ]]
}
wt_gitdirs() {  # <worktree>: prints <common> and <gitdir>, one per line, physical paths
  local common gitdir
  common=$(wt_git "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    common=$(cd "$common" 2>/dev/null && pwd -P) || common=
  gitdir=$(wt_git "$1" rev-parse --absolute-git-dir 2>/dev/null) &&
    gitdir=$(cd "$gitdir" 2>/dev/null && pwd -P) || gitdir=
  printf '%s\n%s\n' "$common" "$gitdir"
}
{ IFS= read -r WT_COMMON; IFS= read -r WT_GITDIR; } < <(wt_gitdirs "$WORKTREE")
PROJECT_DIR=$(sed -n 's/^project=//p' "$META_FILE" | head -n 1)
PROJECT_ANCHOR=$PROJECT_DIR
PROJECT_COMMON=
if [[ -n "$PROJECT_ANCHOR" ]]; then
  PROJECT_COMMON=$(wt_git "$PROJECT_ANCHOR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    PROJECT_COMMON=$(cd "$PROJECT_COMMON" 2>/dev/null && pwd -P) || PROJECT_COMMON=
elif [[ -n "$WT_COMMON" && "$WT_COMMON" == "$WT_GITDIR" ]]; then
  # A worktree that is its own repository (git directory == common directory)
  # has no separate project to name, so it anchors on itself; a linked worktree
  # must name its project. The operator-only checks below apply either way, so
  # a git directory another account made or redirected to is still refused.
  PROJECT_ANCHOR=$WORKTREE
  PROJECT_COMMON=$WT_COMMON
fi
if [[ -z "$PROJECT_COMMON" ]]; then
  echo "error: state/$TASK.meta names no project= git repository ('$PROJECT_DIR'); refusing" >&2
  exit 1
fi
if ! operator_only "$PROJECT_COMMON" || ! operator_only "$PROJECT_COMMON/config"; then
  echo "error: project .git '$PROJECT_COMMON' or its config is writable by another account; refusing. Fix: sudo bin/fm-agy-pool-provision.sh (or chmod go-w and remove other accounts' ACL entries on both)" >&2
  exit 1
fi
if [[ "${WT_COMMON:-}" != "$PROJECT_COMMON" ||
      ( "${WT_GITDIR:-}" != "$PROJECT_COMMON" && "${WT_GITDIR:-}" != "$PROJECT_COMMON"/worktrees/* ) ]]; then
  echo "error: worktree '$WORKTREE' git directory resolves outside project '$PROJECT_ANCHOR' .git; refusing" >&2
  exit 1
fi
# Before each no-mistakes call: the worktree must still resolve to the git
# directories verified above, and the project .git must still be operator-only.
wt_unchanged() {  # <worktree>
  local common gitdir
  { IFS= read -r common; IFS= read -r gitdir; } < <(wt_gitdirs "$1")
  if [[ "$1" == "$WORKTREE" && "${common:-}" == "$PROJECT_COMMON" && "${gitdir:-}" == "$WT_GITDIR" ]] &&
     operator_only "$PROJECT_COMMON" && operator_only "$PROJECT_COMMON/config"; then
    return 0
  fi
  echo "error: worktree '$1' git directory changed since the delivery check (now '${gitdir:-none}'); refusing" >&2
  return 1
}
nm_guard() {  # <worktree> <status-file>: wt_unchanged, recording a refusal as blocked
  wt_unchanged "$1" && return 0
  echo "blocked [at=$(date +%s)]: worktree git directory changed after the delivery check; refusing to run no-mistakes" >> "$2"
  return 1
}

# 4. Branch check: worktree branch matches meta
EXPECTED_BRANCH=$(grep -E '^branch=' "$META_FILE" | head -n 1 | cut -d= -f2-)
ACTUAL_BRANCH=$(wt_git "$WORKTREE" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
if [[ "$ACTUAL_BRANCH" != "$EXPECTED_BRANCH" ]]; then
  echo "error: worktree branch '$ACTUAL_BRANCH' does not match meta branch '$EXPECTED_BRANCH'" >&2
  exit 1
fi

# 5. Clean tree check
STATUS_PORCELAIN=$(wt_git "$WORKTREE" status --porcelain 2>/dev/null || true)
if [[ -n "$STATUS_PORCELAIN" ]]; then
  echo "error: worktree '$WORKTREE' has uncommitted changes" >&2
  exit 1
fi

# 6. HEAD equals the sha in worker's done: committed <sha> line
STATUS_FILE="$FM_STATE/${TASK}.status"
if [[ ! -f "$STATUS_FILE" ]]; then
  echo "error: status file $STATUS_FILE does not exist" >&2
  exit 1
fi

COMMITTED_SHA=$(grep -E '^[[:space:]]*done([[:space:]]+\[[^]]*\])*[[:space:]]*:[[:space:]]*committed[[:space:]]+[0-9a-fA-F]+' "$STATUS_FILE" | tail -n 1 | sed -E 's/.*committed[[:space:]]+([0-9a-fA-F]+).*/\1/' || true)
if [[ -z "$COMMITTED_SHA" ]]; then
  echo "error: no 'done: committed <sha>' found in $STATUS_FILE" >&2
  exit 1
fi

ACTUAL_SHA=$(wt_git "$WORKTREE" rev-parse HEAD 2>/dev/null || true)
EXPECTED_SHA=$(wt_git "$WORKTREE" rev-parse "$COMMITTED_SHA" 2>/dev/null || true)

# Returns 0 when worktree HEAD is a custody-returned pipeline head from an
# earlier no-mistakes run on this branch, proven from `no-mistakes axi status`.
verify_recovered_pipeline_head() {
  local nm_status run_branch sync_state next_code pipeline_head resolved_pipeline_head local_head resolved_local_head
  wt_unchanged "$WORKTREE" || return 1
  nm_status=$(fm_nm_run_checked "$WORKTREE" 15 axi status || true)
  grep -q '^run:' <<<"$nm_status" || return 1
  run_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$nm_status" branch)")
  [[ -z "$run_branch" || "$run_branch" == "$ACTUAL_BRANCH" ]] || return 1
  ! fm_nm_run_is_active "$nm_status" || return 1
  sync_state=$(fm_nm_branch_sync_state "$nm_status")
  [[ -n "$sync_state" && "$sync_state" != "pipeline_owned" ]] || return 1
  next_code=$(fm_nm_branch_sync_nested "$nm_status" next_action code)
  case "$next_code" in
    recover_custody|continue_active_run) return 1 ;;
  esac
  pipeline_head=$(fm_nm_branch_sync_nested "$nm_status" pipeline current_head)
  [[ -n "$pipeline_head" ]] || pipeline_head=$(fm_nm_strip_quotes "$(fm_nm_field "$nm_status" head_sha)")
  [[ -n "$pipeline_head" ]] || return 1
  resolved_pipeline_head=$(fm_nm_resolve_commit "$WORKTREE" "$pipeline_head")
  [[ -n "$resolved_pipeline_head" && "$resolved_pipeline_head" == "$ACTUAL_SHA" ]] || return 1
  local_head=$(fm_nm_branch_sync_nested "$nm_status" local head)
  if [[ -n "$local_head" ]]; then
    resolved_local_head=$(fm_nm_resolve_commit "$WORKTREE" "$local_head")
    [[ -n "$resolved_local_head" && "$resolved_local_head" == "$ACTUAL_SHA" ]] || return 1
  fi
  return 0
}

if [[ "$SUBCMD" == "ready" ]]; then
  if [[ -z "$EXPECTED_SHA" || "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    echo "error: worktree HEAD '$ACTUAL_SHA' does not match worker committed SHA '$COMMITTED_SHA'" >&2
    exit 1
  fi
elif [[ "$SUBCMD" == "run" ]]; then
  if [[ -z "$EXPECTED_SHA" || -z "$ACTUAL_SHA" ]]; then
    echo "error: worktree HEAD '$ACTUAL_SHA' does not match worker committed SHA '$COMMITTED_SHA'" >&2
    exit 1
  elif [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    if ! wt_git "$WORKTREE" merge-base --is-ancestor "$EXPECTED_SHA" "$ACTUAL_SHA" 2>/dev/null; then
      echo "error: worktree HEAD '$ACTUAL_SHA' does not match worker committed SHA '$COMMITTED_SHA' (not a descendant)" >&2
      exit 1
    fi
    if ! verify_recovered_pipeline_head; then
      echo "error: worktree HEAD '$ACTUAL_SHA' does not match worker committed SHA '$COMMITTED_SHA' (not a recovered pipeline head)" >&2
      exit 1
    fi
    dnote "Proceeding on recovered pipeline head $ACTUAL_SHA (descends from worker committed SHA $EXPECTED_SHA)"
  fi
else
  # For respond, status, sync: HEAD must equal or descend from COMMITTED_SHA
  if ! wt_git "$WORKTREE" merge-base --is-ancestor "$EXPECTED_SHA" "$ACTUAL_SHA" 2>/dev/null; then
    echo "error: worktree HEAD '$ACTUAL_SHA' is not an ancestor of or equal to committed SHA '$COMMITTED_SHA'" >&2
    exit 1
  fi
fi

BLOCKER_FILE="$FM_STATE/${TASK}.nm-blocker"
FORMAT_GATE_FILE="$FM_DATA/${TASK}/format-gate-failed"

format_gate_failed_for_head() {
  [[ -f "$FORMAT_GATE_FILE" && -n "${ACTUAL_SHA:-}" ]] || return 1
  local rec_head
  rec_head=$(sed -n 's/^head=//p' "$FORMAT_GATE_FILE" | head -n 1)
  [[ -n "$rec_head" && "$rec_head" == "$ACTUAL_SHA" ]]
}

pool_format_gate_project_name() {
  basename "${PROJECT_ANCHOR:-$WORKTREE}"
}

pool_format_gate_opted_out() {
  local cfg="$FM_CONFIG/pool-format-gate-opt-out"
  if [[ -L "$cfg" ]] || { [[ -e "$cfg" ]] && [[ ! -r "$cfg" ]]; }; then
    echo "error: unreadable or symlinked config file '$cfg'" >&2
    return 2
  fi
  [[ -f "$cfg" ]] || return 1
  local proj line
  proj=$(pool_format_gate_project_name)
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$line")
    [[ -n "$line" ]] || continue
    [[ "$line" == "$proj" ]] && return 0
  done < "$cfg"
  return 1
}

FMT_CHECK_KIND=""
FMT_CHECK_DESC=""
FMT_MAKE_TARGETS=()

valid_pool_task_user() {
  local user="${1:-}" me
  [[ -n "$user" && "$user" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  me=$(id -un 2>/dev/null || true)
  [[ "$user" != "root" && "$user" != "$me" ]] || return 1
  if [[ -f "$POOL_CONF" ]]; then
    grep -Ev '^\s*(#|$)' "$POOL_CONF" 2>/dev/null | awk '{print $1}' | grep -qxF "$user" || return 1
  fi
  return 0
}

resolve_pool_task_user() {
  local cand="" ufile="$AGY_STATE_DIR/task-${TASK}.user"
  if [[ -f "$ufile" && ! -L "$ufile" && -r "$ufile" ]]; then
    cand=$(head -n 1 "$ufile" 2>/dev/null | tr -d '[:space:]' || true)
    if valid_pool_task_user "$cand"; then
      printf '%s\n' "$cand"
      return 0
    fi
  fi

  if [[ -f "$AGY_USAGE_LOG" && ! -L "$AGY_USAGE_LOG" && -r "$AGY_USAGE_LOG" ]] && command -v jq >/dev/null 2>&1; then
    cand=$(jq -r --arg t "$TASK" 'select(.task == $t and (.user // "") != "") | .user' "$AGY_USAGE_LOG" 2>/dev/null | tail -n 1 || true)
    if valid_pool_task_user "$cand"; then
      printf '%s\n' "$cand"
      return 0
    fi
  fi

  if [[ -f "$POOL_CONF" ]]; then
    local my_uid pid uid comm
    my_uid=$(id -u)
    local -a roots=()
    while read -r pid uid comm; do
      [[ -n "$pid" ]] || continue
      [[ "$uid" == "$my_uid" ]] || continue
      [[ "$comm" == "agy" || "$comm" == "fm-agy-pool.sh" ]] || continue
      if tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null \
         | grep -qxF -e "FM_TASK_ID=$TASK" -e "FM_AGY_TASK=$TASK"; then
        roots+=("$pid")
      fi
    done < <(ps -eo pid=,uid=,comm= 2>/dev/null || true)
    if (( ${#roots[@]} > 0 )); then
      local root_list acct_list
      root_list=$(IFS=,; printf '%s' "${roots[*]}")
      acct_list=$(grep -Ev '^\s*(#|$)' "$POOL_CONF" 2>/dev/null | awk '{print $1}' | paste -sd, - || true)
      if [[ -n "$acct_list" ]]; then
        cand=$(ps -eo pid=,ppid=,user:64=,comm= 2>/dev/null | awk -v roots="$root_list" -v accts="$acct_list" '
          BEGIN {
            n = split(roots, r, ","); for (i = 1; i <= n; i++) if (r[i] != "") is_root[r[i]] = 1
            m = split(accts, a, ","); for (i = 1; i <= m; i++) if (a[i] != "") is_acct[a[i]] = 1
          }
          { pid = $1; ppid[pid] = $2; user[pid] = $3; comm[pid] = $4; pids[++count] = pid }
          END {
            for (i = 1; i <= count; i++) {
              p = pids[i]
              if (is_root[p] || comm[p] != "agy" || !is_acct[user[p]]) continue
              cur = ppid[p]
              for (depth = 0; cur != "" && cur != 0 && depth < 16; depth++) {
                if (is_root[cur]) { print user[p]; exit }
                cur = ppid[cur]
              }
            }
          }' || true)
        if valid_pool_task_user "$cand"; then
          printf '%s\n' "$cand"
          return 0
        fi
      fi
    fi
  fi

  return 1
}

discover_pool_format_check_cmd() {
  local pool_user="$1" timeout_s="${2:-30}" discovered="" rc=0
  FMT_CHECK_KIND=""
  FMT_CHECK_DESC=""
  FMT_MAKE_TARGETS=()
  discovered=$(
    # shellcheck disable=SC2016  # $1 and $wt expand inside the pool-user bash
    fm_run_timed "$timeout_s" sudo -n -u "$pool_user" -H /usr/bin/env PATH="$PATH" bash -c '
      wt="$1"
      if command -v make >/dev/null 2>&1 && { [ -f "$wt/Makefile" ] || [ -f "$wt/GNUmakefile" ] || [ -f "$wt/makefile" ]; }; then
        targets=""
        for target in check-format lint; do
          if make -C "$wt" -n "$target" >/dev/null 2>&1; then
            targets="${targets:+$targets }$target"
          fi
        done
        if [ -n "$targets" ]; then
          printf "%s\n" "make|make $targets|$targets"
          exit 0
        fi
      fi
      if command -v just >/dev/null 2>&1 && { [ -f "$wt/justfile" ] || [ -f "$wt/Justfile" ] || [ -f "$wt/.justfile" ]; }; then
        if ( cd "$wt" && just --show lint >/dev/null 2>&1 ); then
          printf "%s\n" "just-lint|just lint"
          exit 0
        fi
      fi
      if { [ -f "$wt/.pre-commit-config.yaml" ] || [ -f "$wt/.pre-commit-config.yml" ]; } && command -v pre-commit >/dev/null 2>&1; then
        printf "%s\n" "pre-commit|pre-commit run --all-files"
        exit 0
      fi
      if { [ -f "$wt/ruff.toml" ] || [ -f "$wt/.ruff.toml" ] || { [ -f "$wt/pyproject.toml" ] && grep -Eq "^\[tool\.ruff(\.|])" "$wt/pyproject.toml"; }; } && command -v ruff >/dev/null 2>&1; then
        printf "%s\n" "ruff|ruff check . && ruff format --check ."
        exit 0
      fi
      if { [ -f "$wt/.prettierrc" ] || [ -f "$wt/.prettierrc.json" ] || [ -f "$wt/.prettierrc.yml" ] || [ -f "$wt/.prettierrc.yaml" ] || [ -f "$wt/.prettierrc.json5" ] || [ -f "$wt/.prettierrc.js" ] || [ -f "$wt/.prettierrc.cjs" ] || [ -f "$wt/.prettierrc.mjs" ] || [ -f "$wt/prettier.config.js" ] || [ -f "$wt/prettier.config.cjs" ] || [ -f "$wt/prettier.config.mjs" ] || { [ -f "$wt/package.json" ] && grep -q "\"prettier\"" "$wt/package.json"; }; } && command -v prettier >/dev/null 2>&1; then
        printf "%s\n" "prettier|prettier --check ."
        exit 0
      fi
      exit 0
    ' _ "$WORKTREE" </dev/null 2>/dev/null
  ) || rc=$?
  [[ "$rc" -eq 0 ]] || return "$rc"
  if [[ "$discovered" == *"|"* ]]; then
    FMT_CHECK_KIND="${discovered%%|*}"
    local rest="${discovered#*|}"
    if [[ "$rest" == *"|"* ]]; then
      FMT_CHECK_DESC="${rest%%|*}"
      read -r -a FMT_MAKE_TARGETS <<< "${rest#*|}"
    else
      FMT_CHECK_DESC="$rest"
    fi
  fi
  return 0
}

run_pool_format_check_cmd() {
  local timeout_s="$1" pool_user="$2" cmd_str=""
  # shellcheck disable=SC2016  # $1 expands inside the pool-user bash
  case "$FMT_CHECK_KIND" in
    make)
      local targets_quoted="" t
      for t in "${FMT_MAKE_TARGETS[@]}"; do
        targets_quoted+=" $(printf '%q' "$t")"
      done
      cmd_str="make -k -C \"\$1\"$targets_quoted"
      ;;
    just-lint)         cmd_str='cd "$1" && exec just lint' ;;
    pre-commit)        cmd_str='cd "$1" && exec pre-commit run --all-files' ;;
    ruff)              cmd_str='cd "$1" || exit 1; lint_rc=0; fmt_rc=0; ruff check . || lint_rc=$?; ruff format --check . || fmt_rc=$?; exit $(( lint_rc ? lint_rc : fmt_rc ))' ;;
    prettier)          cmd_str='cd "$1" && exec prettier --check .' ;;
    *)                 return 0 ;;
  esac
  # shellcheck disable=SC2016  # $1 expands inside the pool-user bash
  fm_run_timed "$timeout_s" sudo -n -u "$pool_user" -H /usr/bin/env PATH="$PATH" bash -c "$cmd_str" _ "$WORKTREE" </dev/null
}

run_pool_builder_format_gate() {
  local builder opt_rc=0 pool_user="" disc_rc=0
  builder=$(grep -E '^builder=' "$META_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
  [[ "$builder" == pool ]] || return 0

  pool_format_gate_opted_out || opt_rc=$?
  if [[ "$opt_rc" -eq 0 ]]; then
    dlog_note "$DRIVE_LOG" "format/lint gate: skipped (project '$(pool_format_gate_project_name)' opted out via config/pool-format-gate-opt-out)"
    return 0
  elif [[ "$opt_rc" -eq 2 ]]; then
    return 1
  fi

  pool_user=$(resolve_pool_task_user || true)
  if [[ -z "$pool_user" ]]; then
    dlog_note "$DRIVE_LOG" "format/lint gate: skipped (could not resolve pool user for task '$TASK'; running nothing as operator)"
    return 0
  fi

  if ! command -v sudo >/dev/null 2>&1 || ! fm_run_timed 10 sudo -n -u "$pool_user" -H /usr/bin/env true </dev/null >/dev/null 2>&1; then
    dlog_note "$DRIVE_LOG" "format/lint gate: skipped (sudo -n to pool user '$pool_user' failed; running nothing as operator)"
    return 0
  fi

  local timeout_s="${FM_DELIVER_FORMAT_TIMEOUT:-120}"
  [[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=120
  local disc_timeout_s="${FM_DELIVER_FORMAT_DISCOVERY_TIMEOUT:-$timeout_s}"
  [[ "$disc_timeout_s" =~ ^[1-9][0-9]*$ ]] || disc_timeout_s="$timeout_s"

  discover_pool_format_check_cmd "$pool_user" "$disc_timeout_s" || disc_rc=$?
  if [[ "$disc_rc" -ne 0 ]]; then
    dlog_note "$DRIVE_LOG" "format/lint gate: skipped (discovery as pool user '$pool_user' failed with exit $disc_rc; running nothing as operator)"
    return 0
  fi
  if [[ -z "$FMT_CHECK_KIND" ]]; then
    dlog_note "$DRIVE_LOG" "format/lint gate: no declared format/lint check in $WORKTREE; skipping"
    return 0
  fi

  local out_file rc=0
  out_file=$(mktemp)
  run_pool_format_check_cmd "$timeout_s" "$pool_user" >"$out_file" 2>&1 || rc=$?

  local dirty=""
  if [[ "$rc" -eq 0 ]]; then
    dirty=$(wt_git "$WORKTREE" status --porcelain 2>/dev/null || true)
    if [[ -z "$dirty" ]]; then
      rm -f "$FORMAT_GATE_FILE" "$out_file"
      dlog_note "$DRIVE_LOG" "format/lint gate passed ($FMT_CHECK_DESC) on $ACTUAL_SHA"
      return 0
    fi
    printf 'files changed by the check:\n%s\n' "$dirty" > "$out_file"
  fi

  local fail_reason snippet detail builder_msg send_cmd control_cmd steered=0 now
  if [[ -n "$dirty" ]]; then
    fail_reason="exited 0 but modified the worktree; review and commit the changed files"
  elif [[ "$rc" -eq 124 ]]; then
    fail_reason="timed out after ${timeout_s}s"
  else
    fail_reason="exited $rc"
  fi
  dlog_note "$DRIVE_LOG" "format/lint gate failed ($FMT_CHECK_DESC, $fail_reason) on $ACTUAL_SHA"
  cat "$out_file" >> "$DRIVE_LOG"

  snippet=$(grep -v '^[[:space:]]*$' "$out_file" | head -n 5 | tr '\r\n' '  ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//' | cut -c1-240 || true)
  if [[ "$rc" -eq 124 ]]; then
    detail="timed out after ${timeout_s}s${snippet:+: $snippet}"
  else
    detail="${snippet:-$fail_reason}"
  fi

  mkdir -p "$(dirname "$FORMAT_GATE_FILE")"
  printf 'head=%s\ncmd=%s\nrc=%s\n' "$ACTUAL_SHA" "$FMT_CHECK_DESC" "$rc" > "$FORMAT_GATE_FILE"

  builder_msg="Format/lint gate failed before validation on commit $ACTUAL_SHA. Command: $FMT_CHECK_DESC ($fail_reason). Output: $detail. Please fix the formatting/lint issues in your worktree, run '$FMT_CHECK_DESC' locally to verify, commit the fix, and report done with the new commit SHA."
  send_cmd="${FM_DELIVER_SEND:-$SCRIPT_DIR/fm-send.sh}"
  control_cmd="${FM_DELIVER_CONTROL:-$SCRIPT_DIR/fm-control.sh}"

  if [[ -x "$send_cmd" ]] && FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$FM_STATE" "$send_cmd" "$TASK" "$builder_msg" >>"$DRIVE_LOG" 2>&1; then
    steered=1
    dlog_note "$DRIVE_LOG" "steered pool builder via $send_cmd to fix format/lint failure"
  elif [[ -x "$control_cmd" ]] && FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$FM_STATE" FM_DATA_OVERRIDE="$FM_DATA" FM_CONFIG_OVERRIDE="$FM_CONFIG" "$control_cmd" "$TASK" relaunch --note "$builder_msg" >>"$DRIVE_LOG" 2>&1; then
    steered=2
    dlog_note "$DRIVE_LOG" "relaunched pool builder via $control_cmd to fix format/lint failure"
  fi

  now=$(date +%s)
  if (( steered > 0 )); then
    echo "working [at=$now]: format/lint gate failed ($FMT_CHECK_DESC): $detail" >> "$STATUS_FILE"
  else
    echo "blocked [at=$now]: format/lint gate failed ($FMT_CHECK_DESC) and builder steer/relaunch failed: $detail" >> "$STATUS_FILE"
  fi

  if [[ "$steered" -eq 1 && "${FM_DELIVER_AUTOSTART:-on}" != off ]]; then
    "$0" "$TASK" autostart >/dev/null 2>&1 || true
  fi

  rm -f "$out_file"
  return 1
}
# Prints the blocker kind recorded for a head on the path from the worker
# committed SHA to the worktree HEAD, if any.
recorded_blocker_for_head() {
  [[ -f "$BLOCKER_FILE" ]] || return 1
  local rec_head rec_kind
  rec_head=$(sed -n 's/^head=//p' "$BLOCKER_FILE" | head -n 1)
  rec_kind=$(sed -n 's/^kind=//p' "$BLOCKER_FILE" | head -n 1)
  [[ -n "$rec_head" && -n "$EXPECTED_SHA" && -n "$ACTUAL_SHA" ]] || return 1
  wt_git "$WORKTREE" merge-base --is-ancestor "$EXPECTED_SHA" "$rec_head" 2>/dev/null || return 1
  wt_git "$WORKTREE" merge-base --is-ancestor "$rec_head" "$ACTUAL_SHA" 2>/dev/null || return 1
  printf '%s\n' "$rec_kind"
}

if [[ "$SUBCMD" == ready ]]; then
  # The worker's latest lifecycle line must be the done report itself.
  last_state=$(grep -E '^[[:space:]]*(working|done|blocked|needs-decision|paused)([[:space:]]|\[|:)' "$STATUS_FILE" | tail -n 1 || true)
  [[ "$last_state" =~ ^[[:space:]]*done.*committed ]] || exit 1
  wt_unchanged "$WORKTREE" || exit 1
  run_head=$(cd "$WORKTREE" && no-mistakes axi status 2>/dev/null | sed -n 's/^[[:space:]]*head_sha:[[:space:]]*"\{0,1\}\([0-9a-f]*\).*/\1/p' | head -n 1)
  [[ "$run_head" != "$ACTUAL_SHA" ]] || exit 1
  ! recorded_blocker_for_head >/dev/null || exit 1
  ! format_gate_failed_for_head || exit 1
  exit 0
fi

DRIVE_LOG="$FM_DATA/${TASK}/drive.log"
mkdir -p "$(dirname "$DRIVE_LOG")"
: >> "$DRIVE_LOG"

# Free the builder's pool agent slot once per
# committed sha: a relaunched builder that reports a new commit is exited again.
# A pool builder that reported its commit keeps its agy process alive, so it
# would hold a slot until someone stopped it by hand. Delivery owns validation
# from here, so the builder's agent is exited through the control plane
# (fm-control exit; the endpoint pane, worktree, and records all stay). Only a
# builder=pool agy task whose latest lifecycle line is the done commit report,
# with no open keyed decision or blocker, is exited; the clean tree and the
# HEAD==committed-sha checks already passed above. Best effort: a refusal is
# logged and never stops delivery, and fm-pool-exit.sh remains the fallback.
pool_builder_open_keys() {
  local line key
  while IFS= read -r line; do
    key=$(sed -n 's/.*\[key=\([^]]*\)\].*/\1/p' <<<"$line")
    [[ -n "$key" ]] || continue
    case "$line" in
      resolved*) OPEN_KEYS=$(grep -vxF "$key" <<<"${OPEN_KEYS:-}" || true) ;;
      needs-decision*|blocked*) OPEN_KEYS="${OPEN_KEYS:+$OPEN_KEYS$'\n'}$key" ;;
    esac
  done < "$STATUS_FILE"
  printf '%s' "${OPEN_KEYS:-}"
}

release_pool_builder_slot() {
  local builder harness last marker open control out rc=0
  builder=$(grep -E '^builder=' "$META_FILE" | head -n 1 | cut -d= -f2- || true)
  harness=$(grep -E '^harness=' "$META_FILE" | head -n 1 | cut -d= -f2- || true)
  [[ "$builder" == pool && "$harness" == agy ]] || return 0
  marker="$FM_DATA/$TASK/pool-slot-released"
  [[ "$(cat "$marker" 2>/dev/null || true)" != "$EXPECTED_SHA" ]] || return 0
  last=$(grep -E '^[[:space:]]*(working|done|blocked|needs-decision|paused)([[:space:]]|\[|:)' "$STATUS_FILE" | tail -n 1 || true)
  [[ "$last" =~ ^[[:space:]]*done.*committed ]] || return 0
  OPEN_KEYS=''
  open=$(pool_builder_open_keys)
  if [[ -n "$open" ]]; then
    dlog_note "$DRIVE_LOG" "not exiting the pool builder: open decision or blocker ($open)"
    return 0
  fi
  control="${FM_DELIVER_CONTROL:-$SCRIPT_DIR/fm-control.sh}"
  out=$(FM_HOME="$FM_HOME" "$control" "$TASK" exit 2>&1) || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf '%s\n' "$EXPECTED_SHA" > "$marker"
    dlog_note "$DRIVE_LOG" "pool builder exited to free its account slot: $out"
  else
    dlog_note "$DRIVE_LOG" "could not exit the pool builder (exit $rc); its slot stays held: $out"
  fi
  return 0
}

# Visible progress: on a herdr-backed task open one "deliver: <task>" tab in
# the task's workspace that follows the drive log live. Best effort only - it
# never affects delivery. Teardown closes the pane recorded in this task's data
# directory, and the tab's shell also exits once the task's metadata file is
# removed. A rerun reuses a still-open tab unless Herdr reports it in another
# workspace. Every Herdr call names the task's recorded session
# (fm-herdr-task-lib.sh). FM_DELIVER_TAB=off disables it.
open_progress_tab() {
  [[ "${FM_DELIVER_TAB:-on}" != off ]] || return 0
  command -v herdr >/dev/null 2>&1 || return 0
  local backend ws session tab_file pane out cmd
  backend=$(fm_herdr_task_meta_get "$META_FILE" backend)
  [[ "$backend" == herdr ]] || return 0
  ws=$(fm_herdr_task_meta_get "$META_FILE" herdr_workspace_id)
  [[ -n "$ws" ]] || return 0
  session=$(fm_herdr_task_session "$META_FILE")
  tab_file="$FM_DATA/${TASK}/deliver-tab"
  if [[ -s "$tab_file" ]]; then
    pane=$(cat "$tab_file")
    if fm_herdr_task_pane_usable "$session" "$pane" "$ws"; then
      return 0
    fi
  fi
  out=$(fm_herdr_task_cli "$session" tab create --workspace "$ws" --label "deliver: $TASK" --cwd "$FM_DATA/$TASK" --no-focus 2>/dev/null) || return 0
  pane=$(jq -r '.result.root_pane.pane_id // empty' <<<"$out" 2>/dev/null || true)
  [[ -n "$pane" ]] || return 0
  printf '%s\n' "$pane" > "$tab_file"
  # shellcheck disable=SC2016  # $! and $tp expand in the tab shell, not here
  printf -v cmd 'clear; echo %q; tail -n 60 -F %q & tp=$!; while [ -e %q ]; do sleep 5; done; kill $tp 2>/dev/null; exit' \
    "delivery progress for $TASK (read-only view; closes at cleanup)" "$DRIVE_LOG" "$META_FILE"
  fm_herdr_task_cli "$session" pane run "$pane" "$cmd" >/dev/null 2>&1 || true
}

# Close the finished pool builder's exited pane once the delivery tab owns the
# workspace; bin/fm-pool-builder-close.sh owns every safety condition and runs
# as its own process so a Herdr hiccup can never stop delivery. Its one-line
# outcome goes to the drive log. Repeated at later transitions so a deferred
# close (tab in view, lock busy) is retried.
close_exited_pool_builder_pane() {
  local closer out
  closer="${FM_DELIVER_BUILDER_CLOSE:-$SCRIPT_DIR/fm-pool-builder-close.sh}"
  [[ -x "$closer" ]] || return 0
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$FM_STATE" FM_DATA_OVERRIDE="$FM_DATA" \
    "$closer" "$TASK" "$EXPECTED_SHA" 2>&1 </dev/null) || true
  [[ -z "$out" ]] || dlog_note "$DRIVE_LOG" "$out"
  return 0
}

# Role fallback state (loaded from config/crew-dispatch.json roles.review / roles.fix)
REVIEW_HARNESSES=()
REVIEW_MODELS=()
REVIEW_ACCOUNTS=()
REVIEW_IDX=0
FIX_HARNESSES=()
FIX_MODELS=()
FIX_ACCOUNTS=()
FIX_IDX=0

allowed_users_for_model() {
  local model="${1:-}"
  [[ -f "$POOL_CONF" ]] || return 0
  local u cfile models_ttl="${FM_AGY_MODELS_TTL:-86400}" now fetched age
  [[ "$models_ttl" =~ ^[0-9]+$ ]] || models_ttl=86400
  now=$(date +%s)
  local -a candidates=()
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    cfile="$AGY_STATE_DIR/${u}.models.json"
    if [[ -n "$model" && -f "$cfile" ]]; then
      fetched=$(jq -r '.fetched_at // empty' "$cfile" 2>/dev/null || true)
      if [[ "$fetched" =~ ^[0-9]+$ ]]; then
        age=$(( now - fetched ))
        if (( age < models_ttl )); then
          jq -e --arg m "$model" '(.models // []) | index($m) != null' "$cfile" >/dev/null 2>&1 || continue
        fi
      fi
    fi
    candidates+=("$u")
  done < <(grep -Ev '^\s*(#|$)' "$POOL_CONF" | awk '{print $1}')
  printf '%s\n' "${candidates[*]}"
}

user_is_exhausted() {
  local qfile="$AGY_STATE_DIR/${1}.state.json"
  [[ -f "$qfile" ]] || return 1
  local exh reset_at now
  exh=$(jq -r '.exhausted // false' "$qfile" 2>/dev/null || echo false)
  [[ "$exh" == "true" ]] || return 1
  reset_at=$(jq -r '.reset_at // 0' "$qfile" 2>/dev/null || echo 0)
  now=$(date +%s)
  if (( reset_at > 0 && now >= reset_at )); then
    return 1
  fi
  return 0
}

all_accounts_exhausted_for_entry() {
  local harness="$1" model="$2" account="$3"
  [[ "$harness" == "agy" || "$harness" == "antigravity" ]] || return 1
  local -a candidates=()
  if [[ -n "$account" ]]; then
    candidates=("$account")
  else
    local allowed_str
    allowed_str=$(allowed_users_for_model "$model")
    if [[ -n "$allowed_str" ]]; then
      read -r -a candidates <<<"$allowed_str"
    fi
  fi
  (( ${#candidates[@]} > 0 )) || return 1
  local u
  for u in "${candidates[@]}"; do
    if ! user_is_exhausted "$u"; then
      return 1
    fi
  done
  return 0
}

# Gemini scope: the review/fix role plumbing (role record, pool routing) applies
# only to a pool-built task or one whose worker harness is agy/antigravity, and
# only for role entries naming that harness. Every other task keeps the
# no-mistakes configuration it always had. A record naming neither (a minimal
# or legacy one) counts as in scope so role entries still decide.
task_in_gemini_scope() {
  local builder harness
  builder=$(grep -E '^builder=' "$META_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
  harness=$(grep -E '^harness=' "$META_FILE" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
  [[ "$builder" == pool ]] && return 0
  [[ -z "$harness" ]] && return 0
  case "$harness" in agy|antigravity) return 0 ;; esac
  return 1
}

load_role_configs() {
  REVIEW_HARNESSES=(); REVIEW_MODELS=(); REVIEW_ACCOUNTS=(); REVIEW_IDX=0
  FIX_HARNESSES=(); FIX_MODELS=(); FIX_ACCOUNTS=(); FIX_IDX=0
  [[ -f "$DISPATCH_CONFIG" ]] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  task_in_gemini_scope || return 0
  local h m a
  while IFS=$'\t' read -r h m a; do
    [[ -n "$h" && -n "$m" ]] || continue
    REVIEW_HARNESSES+=("$h")
    REVIEW_MODELS+=("$m")
    REVIEW_ACCOUNTS+=("$a")
  done < <(jq -r '(.roles.review // [])[]? | select((.harness // "") == "agy" or (.harness // "") == "antigravity") | [(.harness // ""), (.model // ""), (.account // "")] | @tsv' "$DISPATCH_CONFIG" 2>/dev/null || true)

  while IFS=$'\t' read -r h m a; do
    [[ -n "$h" && -n "$m" ]] || continue
    FIX_HARNESSES+=("$h")
    FIX_MODELS+=("$m")
    FIX_ACCOUNTS+=("$a")
  done < <(jq -r '(.roles.fix // [])[]? | select((.harness // "") == "agy" or (.harness // "") == "antigravity") | [(.harness // ""), (.model // ""), (.account // "")] | @tsv' "$DISPATCH_CONFIG" 2>/dev/null || true)

  local i
  for (( i = 0; i < ${#REVIEW_MODELS[@]}; i++ )); do
    if ! all_accounts_exhausted_for_entry "${REVIEW_HARNESSES[$i]}" "${REVIEW_MODELS[$i]}" "${REVIEW_ACCOUNTS[$i]}"; then
      REVIEW_IDX=$i
      break
    fi
  done
  for (( i = 0; i < ${#FIX_MODELS[@]}; i++ )); do
    if ! all_accounts_exhausted_for_entry "${FIX_HARNESSES[$i]}" "${FIX_MODELS[$i]}" "${FIX_ACCOUNTS[$i]}"; then
      FIX_IDX=$i
      break
    fi
  done
}

write_role_file() {
  local role_file="$FM_STATE/${TASK}.nm-roles"
  if (( ${#REVIEW_MODELS[@]} == 0 && ${#FIX_MODELS[@]} == 0 )); then
    rm -f "$role_file"
    return 0
  fi
  mkdir -p "$FM_STATE"
  local fb sep m
  {
    if (( ${#REVIEW_MODELS[@]} > 0 )); then
      fb=""; sep=""
      for m in "${REVIEW_MODELS[@]}"; do fb+="${sep}${m}"; sep=","; done
      printf 'review_model=%s\n' "${REVIEW_MODELS[$REVIEW_IDX]}"
      printf 'review_account=%s\n' "${REVIEW_ACCOUNTS[$REVIEW_IDX]}"
      printf 'review_from_config=1\n'
      printf 'review_fallback=%s\n' "$fb"
    fi
    if (( ${#FIX_MODELS[@]} > 0 )); then
      fb=""; sep=""
      for m in "${FIX_MODELS[@]}"; do fb+="${sep}${m}"; sep=","; done
      printf 'fix_model=%s\n' "${FIX_MODELS[$FIX_IDX]}"
      printf 'fix_account=%s\n' "${FIX_ACCOUNTS[$FIX_IDX]}"
      printf 'fix_from_config=1\n'
      printf 'fix_fallback=%s\n' "$fb"
    fi
  } > "$role_file"
}

export_role_env() {
  write_role_file
  if (( ${#REVIEW_MODELS[@]} > 0 )); then
    export FM_NM_REVIEW_MODEL="${REVIEW_MODELS[$REVIEW_IDX]}"
    export FM_NM_REVIEW_HARNESS="${REVIEW_HARNESSES[$REVIEW_IDX]}"
    export FM_NM_REVIEW_ACCOUNT="${REVIEW_ACCOUNTS[$REVIEW_IDX]}"
    export FM_NM_REVIEW_FROM_CONFIG=1
  fi
  if (( ${#FIX_MODELS[@]} > 0 )); then
    export FM_NM_FIX_MODEL="${FIX_MODELS[$FIX_IDX]}"
    export FM_NM_FIX_HARNESS="${FIX_HARNESSES[$FIX_IDX]}"
    export FM_NM_FIX_ACCOUNT="${FIX_ACCOUNTS[$FIX_IDX]}"
    export FM_NM_FIX_FROM_CONFIG=1
  fi
}

load_role_configs

QUOTA_EXHAUSTION_RE='^[[:space:]]*(\[fm-agy-pool\][[:space:]]*(ERROR:.*)?|antigravity exited .*error=.*|antigravity reported error:.*|error:.*)?[[:space:]]*(All eligible accounts|No eligible account|Account [^ ]+ hit quota exhaustion|Individual quota reached|RESOURCE_EXHAUSTED|429([[:space:]]|$)|rate[ -]?limit exceeded|quota exceeded|out of quota)'

pool_log_lines() {
  { grep -E '^[[:space:]]*(\[fm-agy-pool\]|\[nm-agy\]|antigravity )' || true; } |
    awk '/Rotating away from exhausted account/ {m = 0; for (i = 0; i < n; i++) if (buf[i] ~ /^[[:space:]]*\[nm-agy\]/) keep[m++] = buf[i]; n = 0; for (i = 0; i < m; i++) buf[n++] = keep[i]; next} {buf[n++] = $0} END {for (i = 0; i < n; i++) print buf[i]}'
}

is_quota_exhaustion_failure() {
  local wt="$1" status_toon="$2" dlog="$3" log_offset="$4"
  if grep -Eiq "$QUOTA_EXHAUSTION_RE" <<<"$status_toon"; then
    return 0
  fi
  local log_slice=""
  if [[ -f "$dlog" ]]; then
    log_slice=$(tail -c +"$((log_offset + 1))" "$dlog" 2>/dev/null || true)
    if [[ -n "$log_slice" ]] && grep -Eiq "$QUOTA_EXHAUSTION_RE" <<<"$log_slice"; then
      return 0
    fi
  fi
  local run_id nm_log
  run_id=$(fm_nm_field "$status_toon" id | tr -d '"'"'")
  if [[ -n "$run_id" ]]; then
    nm_log="${NM_HOME:-$HOME/.no-mistakes}/logs/$run_id/review.log"
    if [[ -f "$nm_log" ]] && tail -n 100 "$nm_log" 2>/dev/null | pool_log_lines | grep -Eiq "$QUOTA_EXHAUSTION_RE"; then
      return 0
    fi
  fi
  if (( ${#REVIEW_MODELS[@]} > 0 )) && all_accounts_exhausted_for_entry "${REVIEW_HARNESSES[$REVIEW_IDX]}" "${REVIEW_MODELS[$REVIEW_IDX]}" "${REVIEW_ACCOUNTS[$REVIEW_IDX]}"; then
    return 0
  fi
  if (( ${#FIX_MODELS[@]} > 0 )) && all_accounts_exhausted_for_entry "${FIX_HARNESSES[$FIX_IDX]}" "${FIX_MODELS[$FIX_IDX]}" "${FIX_ACCOUNTS[$FIX_IDX]}"; then
    return 0
  fi
  return 1
}

# Try advancing the exhausted role to its next fallback model.
# Sets ADV_ROLE, ADV_OLD_MODEL, ADV_NEW_MODEL and returns 0 when advanced, else 1.
# Must be called directly (not in a subshell) so REVIEW_IDX / FIX_IDX updates persist.
ADV_ROLE=""
ADV_OLD_MODEL=""
ADV_NEW_MODEL=""
advance_fallback_role() {
  local status_toon="$1" dlog="$2" log_offset="$3"
  ADV_ROLE=""; ADV_OLD_MODEL=""; ADV_NEW_MODEL=""
  local log_slice="" nm_log="" run_id="" failed_role=""
  if [[ -f "$dlog" ]]; then
    log_slice=$(tail -c +"$((log_offset + 1))" "$dlog" 2>/dev/null || true)
  fi
  run_id=$(fm_nm_field "$status_toon" id | tr -d '"'"'")
  if [[ -n "$run_id" && -f "${NM_HOME:-$HOME/.no-mistakes}/logs/$run_id/review.log" ]]; then
    nm_log=$(tail -n 100 "${NM_HOME:-$HOME/.no-mistakes}/logs/$run_id/review.log" 2>/dev/null | pool_log_lines)
  fi

  local review_exhausted=0 fix_exhausted=0
  if (( ${#REVIEW_MODELS[@]} > 0 )) && all_accounts_exhausted_for_entry "${REVIEW_HARNESSES[$REVIEW_IDX]}" "${REVIEW_MODELS[$REVIEW_IDX]}" "${REVIEW_ACCOUNTS[$REVIEW_IDX]}"; then
    review_exhausted=1
  fi
  if (( ${#FIX_MODELS[@]} > 0 )) && all_accounts_exhausted_for_entry "${FIX_HARNESSES[$FIX_IDX]}" "${FIX_MODELS[$FIX_IDX]}" "${FIX_ACCOUNTS[$FIX_IDX]}"; then
    fix_exhausted=1
  fi

  if (( review_exhausted == 1 && fix_exhausted == 0 )); then
    failed_role=review
  elif (( fix_exhausted == 1 && review_exhausted == 0 )); then
    failed_role=fix
  else
    local combined_log="${log_slice}"$'\n'"${nm_log}"
    local last_role
    last_role=$(grep -Eo 'role=(review|fix)' <<<"$combined_log" | tail -n 1 | cut -d= -f2 || true)
    if [[ -n "$last_role" ]]; then
      failed_role="$last_role"
    elif grep -Eiq 'fix|fix_review' <<<"$status_toon"; then
      failed_role=fix
    elif grep -Eiq 'review' <<<"$status_toon"; then
      failed_role=review
    fi
  fi

  if [[ "$failed_role" == "fix" ]]; then
    if (( FIX_IDX + 1 < ${#FIX_MODELS[@]} )); then
      ADV_ROLE="fix"
      ADV_OLD_MODEL="${FIX_MODELS[$FIX_IDX]}"
      FIX_IDX=$((FIX_IDX + 1))
      ADV_NEW_MODEL="${FIX_MODELS[$FIX_IDX]}"
      return 0
    fi
    return 1
  elif [[ "$failed_role" == "review" ]]; then
    if (( REVIEW_IDX + 1 < ${#REVIEW_MODELS[@]} )); then
      ADV_ROLE="review"
      ADV_OLD_MODEL="${REVIEW_MODELS[$REVIEW_IDX]}"
      REVIEW_IDX=$((REVIEW_IDX + 1))
      ADV_NEW_MODEL="${REVIEW_MODELS[$REVIEW_IDX]}"
      return 0
    fi
    return 1
  fi

  # Disambiguation absent (e.g. minimal stub): advance review if it has a fallback, else fix
  if (( REVIEW_IDX + 1 < ${#REVIEW_MODELS[@]} )); then
    ADV_ROLE="review"
    ADV_OLD_MODEL="${REVIEW_MODELS[$REVIEW_IDX]}"
    REVIEW_IDX=$((REVIEW_IDX + 1))
    ADV_NEW_MODEL="${REVIEW_MODELS[$REVIEW_IDX]}"
    return 0
  fi
  if (( FIX_IDX + 1 < ${#FIX_MODELS[@]} )); then
    ADV_ROLE="fix"
    ADV_OLD_MODEL="${FIX_MODELS[$FIX_IDX]}"
    FIX_IDX=$((FIX_IDX + 1))
    ADV_NEW_MODEL="${FIX_MODELS[$FIX_IDX]}"
    return 0
  fi
  return 1
}

# Herdr agent status for the delivery: the "deliver: <task>" pane is reported
# as agent fm-deliver (source firstmate:deliver) at every lifecycle transition,
# so the Agents panel lists it and its state icon colours the workspace:
# working while validation runs, blocked at a gate or stop, idle when the PR
# is ready (which Herdr shows as done until someone views the pane). The
# display name and per-state labels are re-sent on every report, so a new
# fm-deliver process or a Herdr restart restores them.
# The review/fix viewer pane nm-agy recorded in nm-active-tab keeps its own
# source. A blocked delivery is mirrored onto it only while that pane exists,
# and it is reset to idle as soon as the delivery leaves blocked
# (nm-mirror-blocked marks a mirror this script still owes a reset; nm-agy
# clears it when it reports for itself). A pane that is somehow both views is
# reported once, under nm-agy's source. Best effort; never fails delivery.
report_herdr_deliver_state() {
  local state="$1" message="${2:-}"
  command -v herdr >/dev/null 2>&1 || return 0
  local backend session deliver_pane="" nm_pane="" nm_label="" marker
  backend=$(fm_herdr_task_meta_get "$META_FILE" backend)
  [[ "$backend" == "herdr" ]] || return 0
  session=$(fm_herdr_task_session "$META_FILE")
  marker="$FM_DATA/${TASK}/nm-mirror-blocked"
  if [[ -s "$FM_DATA/${TASK}/deliver-tab" ]]; then
    deliver_pane=$(cat "$FM_DATA/${TASK}/deliver-tab" 2>/dev/null || true)
  fi
  if [[ -s "$FM_DATA/${TASK}/nm-active-tab" ]]; then
    IFS=$'\t' read -r nm_pane nm_label < "$FM_DATA/${TASK}/nm-active-tab" || true
  fi
  if [[ -n "$deliver_pane" && "$deliver_pane" != "$nm_pane" ]]; then
    fm_herdr_task_cli "$session" pane report-metadata "$deliver_pane" --source firstmate:deliver \
      --display-agent "deliver: $TASK" --state-label "working=delivering" \
      --state-label "blocked=needs attention" --state-label "idle=PR ready" \
      --state-label "done=PR ready" >/dev/null 2>&1 || true
    local -a args=(pane report-agent "$deliver_pane" --source firstmate:deliver --agent fm-deliver --state "$state")
    [[ -n "$message" ]] && args+=(--message "$message")
    fm_herdr_task_cli "$session" "${args[@]}" >/dev/null 2>&1 || true
  fi
  [[ -n "$nm_pane" ]] || { rm -f "$marker"; return 0; }
  if [[ "$state" == blocked ]]; then
    local -a mirror=(pane report-agent "$nm_pane" --source "firstmate:nm-agy" --agent "${nm_label:-deliver:$TASK}" --state blocked)
    [[ -n "$message" ]] && mirror+=(--message "$message")
    fm_herdr_task_cli "$session" "${mirror[@]}" >/dev/null 2>&1 || true
    : > "$marker"
  elif [[ -e "$marker" ]]; then
    fm_herdr_task_cli "$session" pane report-agent "$nm_pane" --source "firstmate:nm-agy" \
      --agent "${nm_label:-deliver:$TASK}" --state idle >/dev/null 2>&1 || true
    rm -f "$marker"
  fi
  return 0
}

build_run_intent_and_args() {
  BRIEF_FILE="$FM_DATA/${TASK}/brief.md"
  [[ ! -f "$BRIEF_FILE" ]] && BRIEF_FILE="$FM_DATA/${TASK}/launch-brief.md"
  INTENT=""
  if [[ -f "$BRIEF_FILE" ]]; then
    INTENT=$(fm_brief_task_heading_body "$BRIEF_FILE" "## Captain's intent" 2>/dev/null || true)
  fi
  if [[ -z "$INTENT" ]]; then
    echo "error: could not extract Captain's intent from $BRIEF_FILE" >&2
    return 1
  fi

  if [[ -f "$STATUS_FILE" ]]; then
    DECISION_LINES=$(awk '
      /^resolved / && /: answered: / {
        if (match($0, /\[key=[^]]+\]/)) {
          key = substr($0, RSTART + 5, RLENGTH - 6)
          if (key !~ /^gate-/) {
            print $0
          }
        }
      }
    ' "$STATUS_FILE" 2>/dev/null || true)
    if [[ -n "$DECISION_LINES" ]]; then
      INTENT="${INTENT}"$'\n\n## Firstmate decisions\n'"${DECISION_LINES}"
    fi
  fi

  local mode base closes
  mode=$(grep -E '^mode=' "$META_FILE" | head -n 1 | cut -d= -f2- || true)
  closes=$(grep -E '^closes=' "$META_FILE" | head -n 1 | cut -d= -f2- || true)
  RUN_EXTRA_ARGS=()
  case "$mode" in
    local-only)
      RUN_EXTRA_ARGS+=(--skip "push,pr,ci")
      ;;
    branch-only|direct-push)
      RUN_EXTRA_ARGS+=(--skip "pr,ci")
      ;;
    *)
      if [[ -n "$closes" ]]; then
        RUN_EXTRA_ARGS+=(--closes "$closes")
      fi
      ;;
  esac

  base=$(grep -E '^base_branch=' "$META_FILE" | head -n 1 | cut -d= -f2- || true)
  if [[ -n "$base" ]]; then
    RUN_EXTRA_ARGS+=(--base-branch "$base")
  fi
}

# Non-code failures: a run that failed for a reason no fresh run can fix is
# never restarted blind. classify_blocker names the cause from the run status,
# the drive log slice and the run's own step logs; handle_gate_or_outcome
# reports it and records it per head so `run` refuses until the cause is fixed
# (FM_DELIVER_RETRY=1 acknowledges that).
BLOCKER_KIND=""
BLOCKER_TEXT=""
classify_blocker() {
  local status_toon="$1" dlog="$2" log_offset="$3" text="" run_id="" d f
  BLOCKER_KIND=""; BLOCKER_TEXT=""
  [[ -f "$dlog" ]] && text=$(tail -c +"$((log_offset + 1))" "$dlog" 2>/dev/null || true)
  text+=$'\n'"$status_toon"
  run_id=$(fm_nm_field "$status_toon" id | tr -d '"'"'")
  d="${NM_HOME:-$HOME/.no-mistakes}/logs/$run_id"
  if [[ -n "$run_id" && -d "$d" ]]; then
    for f in push pr ci; do
      [[ -f "$d/$f.log" ]] && text+=$'\n'"$(tail -n 100 "$d/$f.log" 2>/dev/null || true)"
    done
    [[ -f "$d/review.log" ]] && text+=$'\n'"$(tail -n 100 "$d/review.log" 2>/dev/null | pool_log_lines)"
  fi
  if grep -Eiq 'could not read (Username|Password)|terminal prompts disabled|Authentication failed|Permission denied \(publickey\)|HTTP Basic: Access denied' <<<"$text"; then
    BLOCKER_KIND=push-auth
    BLOCKER_TEXT="push authentication failed; fix the operator account's git push credentials (run bin/fm-agy-pool-setup.sh check and resolve its 'operator push credentials' lines: gh login and git credential helper), then retry with FM_DELIVER_RETRY=1"
  elif grep -Eiq 'argument list too long' <<<"$text"; then
    BLOCKER_KIND=prompt-too-large
    BLOCKER_TEXT="review prompt exceeds the agent command-line limit (argument list too long); use the stdin-patched no-mistakes (contrib/no-mistakes-antigravity-stdin), then retry with FM_DELIVER_RETRY=1"
  elif grep -Eiq 'owns conversation .* cannot take the call' <<<"$text"; then
    BLOCKER_KIND=conversation-owner
    BLOCKER_TEXT="the account that owns this agent conversation cannot take the call now; wait until it is free or its quota resets, then retry with FM_DELIVER_RETRY=1"
  elif grep -Eiq 'refusing to reconcile private mirror ref .*at-risk commit\(s\) contain content absent from live head' <<<"$text"; then
    BLOCKER_KIND=custody
    BLOCKER_TEXT="no-mistakes refused to reconcile at-risk commit(s) in the private mirror ref; inspect with 'bin/fm-deliver.sh status <task>' and reconcile custody before retrying with FM_DELIVER_RETRY=1"
  elif grep -Eiq "$QUOTA_EXHAUSTION_RE" <<<"$text"; then
    BLOCKER_KIND=quota
    BLOCKER_TEXT="every allowed account and fallback model is out of quota; wait for the quota reset, then retry with FM_DELIVER_RETRY=1"
  elif grep -Eiq 'pool at capacity|pool accounts already active|Another pool account|exit status 75|cap is [0-9]+ \(FM_AGY_MAX_ACTIVE\)' <<<"$text"; then
    BLOCKER_KIND="pool-capacity"
    BLOCKER_TEXT="pool account capacity reached (exit 75, pool limits); wait for a pool worker to finish, then retry with FM_DELIVER_RETRY=1"
  fi
  [[ -n "$BLOCKER_KIND" ]]
}

# Helper to inspect gate/outcome and update status file (with quota failover restart)
nm_push_in_progress_blocked() {  # <status_toon>
  [[ "$(fm_nm_branch_sync_nested "$1" next_action code)" == "continue_active_run" ]] &&
    [[ "$(fm_nm_branch_sync_nested "$1" next_action safety)" == "blocked_push_in_progress" ]]
}

handle_gate_or_outcome() {
  local wt="$1" stat_file="$2" dlog="$3" log_offset="${4:-0}"
  local failover_budget=$(( ${#REVIEW_MODELS[@]} + ${#FIX_MODELS[@]} ))
  local failovers=0

  while :; do
    local status_toon attempts=0 max_reattach="${FM_DELIVER_REATTACH_MAX:-15}" green_pr="" reattach_stop_reason=""
    nm_guard "$wt" "$stat_file" || return 0
    status_toon=$(cd "$wt" && no-mistakes axi status 2>/dev/null || true)
    maybe_record_open_pr "$wt" "$status_toon"

    # A drive call returns when its bounded hold (8m) elapses even though the run
    # keeps going ("wait of 8m0s elapsed ... not a pipeline failure"). While the
    # run is still executing or waiting for its driver, and is not at a gate,
    # reattach with `no-mistakes axi run` rather than treating the elapsed hold
    # as a finished run; only the checks-green case below reads that call's own
    # outcome.
    while ! grep -q '^gate:' <<<"$status_toon" &&
      { fm_nm_run_is_executing "$status_toon" || grep -Eq '^[[:space:]]*awaiting_agent:' <<<"$status_toon"; } &&
      (( attempts < max_reattach )); do
      if nm_push_in_progress_blocked "$status_toon"; then
        reattach_stop_reason="blocked_push_in_progress"
        break
      fi
      attempts=$((attempts + 1))
      dlog_note "$dlog" "Run still in progress; reattaching (${attempts}/${max_reattach})"
      report_herdr_deliver_state working "validating (reattach ${attempts}/${max_reattach})" || true
      close_exited_pool_builder_pane || true
      local run_out="" started=$SECONDS
      nm_guard "$wt" "$stat_file" || return 0
      run_out=$(cd "$wt" && no-mistakes axi run 2>&1 || true)
      printf '%s\n' "$run_out" >> "$dlog"
      nm_guard "$wt" "$stat_file" || return 0
      status_toon=$(cd "$wt" && no-mistakes axi status 2>/dev/null || true)
      maybe_record_open_pr "$wt" "$status_toon"
      # Once checks are green the reattach returns checks-passed immediately while
      # the CI monitor keeps the run "running" until merge, so status never shows it.
      # Only this call's own output is read, never an older run's log lines.
      if [[ "$(fm_nm_field "$run_out" outcome | tr -d '"'"'")" == "checks-passed" ]]; then
        green_pr=$(nm_pr_url "$run_out")
        [[ -n "$green_pr" ]] || green_pr=$(nm_pr_url "$status_toon")
        [[ -z "$green_pr" ]] || break
      fi
      if [[ "$run_out" == *"--intent or --intent-file is required"* ]]; then
        reattach_stop_reason="reattach-requires-intent"
        break
      fi
      if [[ "$run_out" == *"the pipeline still owns this branch"* ]]; then
        reattach_stop_reason="pipeline-owns-branch"
        break
      fi
      if nm_push_in_progress_blocked "$status_toon"; then
        reattach_stop_reason="blocked_push_in_progress"
        break
      fi
      # A reattach that returns at once must not burn the whole budget in seconds.
      if (( SECONDS - started < ${FM_DELIVER_REATTACH_PAUSE:-3} )); then
        sleep "${FM_DELIVER_REATTACH_PAUSE:-3}"
      fi
    done

    if [[ -n "$reattach_stop_reason" ]] && ! grep -q '^gate:' <<<"$status_toon" && [[ -z "$green_pr" ]]; then
      local poll_outcome poll_i=0 poll_max="${FM_DELIVER_STATUS_POLL_MAX:-2400}"
      poll_outcome=$(fm_nm_field "$status_toon" outcome | tr -d '"'"'")
      while [[ -z "$poll_outcome" ]] && ! grep -q '^gate:' <<<"$status_toon" &&
        { fm_nm_run_is_executing "$status_toon" || grep -Eq '^[[:space:]]*awaiting_agent:' <<<"$status_toon"; } &&
        (( poll_i < poll_max )); do
        poll_i=$((poll_i + 1))
        sleep "${FM_DELIVER_REATTACH_PAUSE:-3}"
        nm_guard "$wt" "$stat_file" || return 0
        status_toon=$(cd "$wt" && no-mistakes axi status 2>/dev/null || true)
        maybe_record_open_pr "$wt" "$status_toon"
        poll_outcome=$(fm_nm_field "$status_toon" outcome | tr -d '"'"'")
      done
    fi

    # Checks green with a PR: the PR is ready even though the CI monitor keeps the
    # run alive until merge, so report it instead of an in-progress block.
    if ! grep -q '^gate:' <<<"$status_toon"; then
      if [[ -z "$green_pr" && "$(fm_nm_field "$status_toon" outcome | tr -d '"'"'")" == "checks-passed" ]]; then
        green_pr=$(nm_pr_url "$status_toon")
      fi
      if [[ -n "$green_pr" ]]; then
        local green_head now
        green_head=$(fm_nm_field "$status_toon" head_sha | tr -d '"'"'")
        [[ -n "$green_head" ]] || green_head=$(wt_git "$wt" rev-parse HEAD 2>/dev/null || true)
        now=$(date +%s)
        echo "done [at=$now]: head $green_head PR $green_pr checks green" >> "$stat_file"
        dlog_note "$dlog" "Outcome 'checks-passed' with PR $green_pr; reported PR-ready"
        register_pr "$green_pr" "$dlog"
        report_herdr_deliver_state idle "PR ready, checks green" || true
        return 0
      fi
    fi

    # Check if parked at gate
    if grep -q '^gate:' <<<"$status_toon"; then
      local gate_step
      gate_step=$(awk '/^gate:/{flag=1;next}/^[^ ]/{flag=0}flag && /^[[:space:]]+step:/{print $2; exit}' <<<"$status_toon")
      [[ -z "$gate_step" ]] && gate_step="gate"

      local gate_findings
      gate_findings=$(awk '
        /^gate:/{in_gate=1; next}
        /^[^ ]/{in_gate=0}
        in_gate && /^[[:space:]]+summary:/{
          sub(/^[[:space:]]+summary:[[:space:]]*/, "")
          summary=$0
        }
        in_gate && /^[[:space:]]+findings\[/{
          in_findings=1; next
        }
        in_findings && /^[[:space:]]+[a-zA-Z0-9_-]+,/{
          fid = ""
          if (match($0, /^[[:space:]]+[a-zA-Z0-9_-]+/)) {
            fid = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]+/, "", fid)
          }
          if (fid != "") {
            if (fids != "") fids = fids ", " fid
            else fids = fid
          }
        }
        END {
          if (fids != "") print fids
          else if (summary != "") print summary
          else print "unspecified findings"
        }
      ' <<<"$status_toon")

      local now rounds threshold note
      now=$(date +%s)
      rounds=$(fix_round_count "$stat_file")
      threshold=$(fix_ladder_threshold "$dlog")
      if (( rounds == 0 )); then
        note="$gate_findings"
      elif (( rounds < threshold )); then
        note="rounds=${rounds}; ${gate_findings}"
      else
        note="rounds=${rounds} fix-ladder due; ${gate_findings}"
        queue_fix_ladder_wake "$gate_step" "$rounds" "$dlog"
      fi
      echo "needs-decision [at=$now] [key=gate-${gate_step}]: ${note}" >> "$stat_file"
      dlog_note "$dlog" "Parked at gate '${gate_step}', appended needs-decision to $stat_file"
      report_herdr_deliver_state blocked "waiting on firstmate approval" || true
      return 0
    fi

    # Check outcome
    local outcome
    outcome=$(fm_nm_field "$status_toon" outcome)
    outcome=$(echo "$outcome" | tr -d '"'"'")

    # The current run's own status, or its own live call's output read above, is
    # the only outcome source: an older run's "outcome:" line in the shared
    # drive log must never be read as this run's.
    if [[ -z "$outcome" ]]; then
      if fm_nm_run_is_executing "$status_toon"; then
        local now
        now=$(date +%s)
        if [[ -n "$reattach_stop_reason" ]]; then
          local next_code next_safety next_cmd next_desc
          next_code=$(fm_nm_branch_sync_nested "$status_toon" next_action code)
          next_safety=$(fm_nm_branch_sync_nested "$status_toon" next_action safety)
          next_cmd=$(fm_nm_branch_sync_nested "$status_toon" next_action command)
          next_desc="next_action=${next_code:-none}${next_safety:+ safety=${next_safety}}${next_cmd:+ command=${next_cmd}}"
          dlog_note "$dlog" "Reattach stopped (${reattach_stop_reason}); ${next_desc}"
          echo "blocked [at=$now]: ${reattach_stop_reason}; ${next_desc}; check bin/fm-deliver.sh $TASK status" >> "$stat_file"
          report_herdr_deliver_state blocked "${reattach_stop_reason}" || true
          return 0
        fi
        echo "blocked [at=$now]: delivery run still in progress after ${attempts} reattaches; check bin/fm-deliver.sh $TASK status" >> "$stat_file"
        report_herdr_deliver_state blocked "run still in progress after ${attempts} reattaches" || true
        return 0
      fi
    fi

    case "$outcome" in
      passed|passed-with-skips|passed-with-override)
        local sync_cmd
        sync_cmd=$(awk '
          /next_action:/{in_na=1; next}
          in_na && /command:/{
            sub(/.*command:[[:space:]]*/, "")
            print
            exit
          }
        ' <<<"$status_toon")
        sync_cmd=$(echo "$sync_cmd" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//')

        if [[ -z "$sync_cmd" ]]; then
          sync_cmd="no-mistakes axi sync"
        fi

        local -a sync_argv=()
        case "$sync_cmd" in
          "no-mistakes axi sync")
            sync_argv=(no-mistakes axi sync)
            ;;
          "no-mistakes axi sync --recover")
            sync_argv=(no-mistakes axi sync --recover)
            ;;
          "no-mistakes axi sync --recover --keep-local")
            sync_argv=(no-mistakes axi sync --recover --keep-local)
            ;;
          "no-mistakes axi sync --adopt-published")
            sync_argv=(no-mistakes axi sync --adopt-published)
            ;;
          *)
            local now
            now=$(date +%s)
            echo "blocked [at=$now]: unexpected sync action $sync_cmd" >> "$stat_file"
            dlog_note "$dlog" "Unexpected sync command '$sync_cmd'; blocked"
            report_herdr_deliver_state blocked "unexpected sync action" || true
            return 0
            ;;
        esac

        dlog_note "$dlog" "Outcome '$outcome'; running sync command: ${sync_argv[*]}"
        nm_guard "$wt" "$stat_file" || return 0
        ( cd "$wt" && "${sync_argv[@]}" ) >> "$dlog" 2>&1 || true

        local final_head pr_url
        # The run's own published head is authoritative; the local branch can
        # lag it when sync reads an older run's custody record.
        final_head=$(fm_nm_field "$status_toon" head_sha | tr -d '"'"'")
        [[ -n "$final_head" ]] || final_head=$(wt_git "$wt" rev-parse HEAD 2>/dev/null || true)
        pr_url=$(nm_pr_url "$status_toon")

        local now
        now=$(date +%s)
        if [[ -n "$pr_url" ]]; then
          echo "done [at=$now]: head $final_head PR $pr_url" >> "$stat_file"
          register_pr "$pr_url" "$dlog"
          report_herdr_deliver_state idle "PR ready" || true
        else
          echo "done [at=$now]: pushed $final_head" >> "$stat_file"
          report_herdr_deliver_state idle "pushed" || true
        fi
        return 0
        ;;
    esac

    # If failed (or non-executing empty outcome after quota error), check quota failover
    if (( failovers < failover_budget )) && is_quota_exhaustion_failure "$wt" "$status_toon" "$dlog" "$log_offset"; then
      if advance_fallback_role "$status_toon" "$dlog" "$log_offset"; then
        local adv_role="$ADV_ROLE" adv_old="$ADV_OLD_MODEL" adv_new="$ADV_NEW_MODEL"
        failovers=$((failovers + 1))
        local now
        now=$(date +%s)
        dlog_note "$dlog" "Quota exhausted for $adv_role model '$adv_old'; restarting on same head with fallback '$adv_new'"
        echo "working [at=$now]: $adv_role model $adv_old exhausted; failing over to $adv_new" >> "$stat_file"

        nm_guard "$wt" "$stat_file" || return 0
        ( cd "$wt" && no-mistakes axi abort ) >> "$dlog" 2>&1 || true
        local rec_status rec_state
        nm_guard "$wt" "$stat_file" || return 0
        rec_status=$(cd "$wt" && no-mistakes axi status 2>/dev/null || true)
        rec_state=$(fm_nm_branch_sync_state "$rec_status")
        if [[ "$rec_state" == "pipeline_owned" ]] || grep -q 'no-mistakes axi sync --recover' <<<"$rec_status"; then
          nm_guard "$wt" "$stat_file" || return 0
          ( cd "$wt" && no-mistakes axi sync --recover ) >> "$dlog" 2>&1 || true
        fi

        if [[ -z "${INTENT:-}" ]]; then
          build_run_intent_and_args || return 0
        fi
        export_role_env
        log_offset=$(wc -c < "$dlog" 2>/dev/null || echo 0)
        dlog_note "$dlog" "Restarting axi run in $wt with ${adv_role}=$adv_new"
        report_herdr_deliver_state working "failover to $adv_new" || true
        nm_guard "$wt" "$stat_file" || return 0
        ( cd "$wt" && no-mistakes axi run --intent "$INTENT" "${RUN_EXTRA_ARGS[@]}" ) >> "$dlog" 2>&1 || true
        continue
      fi
    fi

    if [[ -n "$outcome" ]] || ! fm_nm_run_is_executing "$status_toon"; then
      local now
      now=$(date +%s)
      if [[ "$outcome" == failed ]] && fm_nm_run_failed_only_at_pr "$status_toon"; then
        local pushed pr_err
        pushed=$(fm_nm_strip_quotes "$(fm_nm_field "$status_toon" head_sha)")
        pr_err=$(fm_nm_strip_quotes "$(fm_nm_field "$status_toon" error)")
        pr_err=${pr_err:0:160}
        printf 'head=%s\nkind=pr-not-opened\n' "$ACTUAL_SHA" > "$BLOCKER_FILE"
        echo "blocked [at=$now]: validated through push (head ${pushed:-$ACTUAL_SHA}); PR not opened${pr_err:+: $pr_err}; open it from the pushed branch and record it with bin/fm-pr-check.sh $TASK <url>, or fix the cause and retry with FM_DELIVER_RETRY=1" >> "$stat_file"
        dlog_note "$dlog" "Non-code failure (pr-not-opened); validated through push, PR not opened"
        report_herdr_deliver_state blocked "PR not opened" || true
        return 0
      fi
      if classify_blocker "$status_toon" "$dlog" "$log_offset"; then
        printf 'head=%s\nkind=%s\n' "$ACTUAL_SHA" "$BLOCKER_KIND" > "$BLOCKER_FILE"
        echo "blocked [at=$now]: $BLOCKER_TEXT; run not restarted" >> "$stat_file"
        dlog_note "$dlog" "Non-code failure ($BLOCKER_KIND); not restarting the run"
        report_herdr_deliver_state blocked "$BLOCKER_KIND" || true
      elif [[ -n "$outcome" ]]; then
        echo "blocked [at=$now]: outcome $outcome" >> "$stat_file"
        report_herdr_deliver_state blocked "outcome $outcome" || true
      fi
    fi
    return 0
  done
}

IR_ACTION=""
IR_IGNORE=""
IR_GIVEN=0
IR_IGNORED=0
IR_POLICY="warn"
IR_GATE_KEY="unknown"
IR_IDS=()
IR_REASONS=()
IR_FINAL_IDS=()
IR_FINAL_CHECKED=()
IR_FINAL_CLASS=()
IR_FINAL_REASONS=()
AR_IDS=()
AR_REASONS=()
AR_FINAL_IDS=()
AR_FINAL_CHECKED=()
AR_FINAL_CLASS=()
AR_FINAL_REASONS=()
_PARSED_REASON_ID=""
_PARSED_REASON_VAL=""
_SANITIZED_REASON=""

_reason_parse_kv() {  # <label> <ID:REASON>
  local label="$1" kv="$2" id reason
  if [[ "$kv" != *:* ]]; then
    echo "error: ${label} must be ID:REASON" >&2
    return 1
  fi
  id="${kv%%:*}"
  reason="${kv#*:}"
  if [[ ! "$id" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "error: invalid finding id '$id'" >&2
    return 1
  fi
  _PARSED_REASON_ID="$id"
  _PARSED_REASON_VAL="$reason"
}

_reason_sanitize() {  # <label> <id> <reason>
  local label="$1" id="$2" reason="$3"
  if [[ "$reason" == *[$'\001'-$'\010'$'\012'-$'\037'$'\177']* ]]; then
    echo "error: ${label} for '$id' contains invalid control characters" >&2
    return 1
  fi
  reason="${reason//$'\t'/ }"
  reason="${reason#"${reason%%[![:space:]]*}"}"
  reason="${reason%"${reason##*[![:space:]]}"}"
  if [[ "$reason" == *"[fm-deliver]"* ]]; then
    echo "error: ${label} for '$id' must not contain '[fm-deliver]'" >&2
    return 1
  fi
  if (( ${#reason} > 200 )); then
    echo "error: ${label} for '$id' exceeds 200 chars" >&2
    return 1
  fi
  _SANITIZED_REASON="$reason"
}

ir_add_kv() {  # <ID:REASON>
  local existing
  _reason_parse_kv "ignore-reason" "$1" || return 1
  for existing in "${IR_IDS[@]+"${IR_IDS[@]}"}"; do
    if [[ "$existing" == "$_PARSED_REASON_ID" ]]; then
      echo "error: duplicate ignore reason for '$_PARSED_REASON_ID'" >&2
      return 1
    fi
  done
  IR_IDS+=("$_PARSED_REASON_ID")
  IR_REASONS+=("$_PARSED_REASON_VAL")
}

ar_add_kv() {  # <ID:REASON>
  local existing
  _reason_parse_kv "approve-reason" "$1" || return 1
  for existing in "${AR_IDS[@]+"${AR_IDS[@]}"}"; do
    if [[ "$existing" == "$_PARSED_REASON_ID" ]]; then
      echo "error: duplicate approve reason for '$_PARSED_REASON_ID'" >&2
      return 1
    fi
  done
  AR_IDS+=("$_PARSED_REASON_ID")
  AR_REASONS+=("$_PARSED_REASON_VAL")
}

ir_read_reasons_file() {  # <path>
  local fpath="$1" sz line id reason existing
  if [[ -z "$fpath" ]]; then
    echo "error: ignore-reasons-file path is empty" >&2
    return 1
  fi
  if [[ -L "$fpath" ]]; then
    echo "error: ignore-reasons-file must not be a symlink: $fpath" >&2
    return 1
  fi
  if [[ ! -f "$fpath" || ! -r "$fpath" ]]; then
    echo "error: ignore-reasons-file is not a readable regular file: $fpath" >&2
    return 1
  fi
  sz=$(wc -c < "$fpath") || return 1
  if (( sz > 65536 )); then
    echo "error: ignore-reasons-file exceeds 64 KiB: $fpath" >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line//[[:space:]]/}" ]] && continue
    local trimmed_l="${line#"${line%%[![:space:]]*}"}"
    [[ "$trimmed_l" == \#* ]] && continue
    if [[ "$line" =~ ^([A-Za-z0-9_-]+)[[:space:]]+(.*)$ ]]; then
      id="${BASH_REMATCH[1]}"
      reason="${BASH_REMATCH[2]}"
    elif [[ "$line" =~ ^([^[:space:]]+)([[:space:]]+(.*))?$ ]]; then
      echo "error: invalid finding id '${BASH_REMATCH[1]}' in ignore-reasons-file" >&2
      return 1
    else
      continue
    fi
    for existing in "${IR_IDS[@]+"${IR_IDS[@]}"}"; do
      if [[ "$existing" == "$id" ]]; then
        echo "error: duplicate ignore reason for '$id'" >&2
        return 1
      fi
    done
    IR_IDS+=("$id")
    IR_REASONS+=("$reason")
  done < "$fpath"
}

ir_strip_token() {  # <token>
  local t="$1" prev=""
  while [[ "$t" != "$prev" ]]; do
    prev="$t"
    t="${t#[(\[\{\'\"}"
    t="${t%[)\]\}\'\",.;]}"
  done
  printf '%s' "$t"
}

ir_path_ok() {  # <P[:S[-E]]>
  local spec="$1" p="$1" s="" e="" has_range=0 wt_real target_real lines
  if [[ "$spec" =~ ^(.+):([0-9]+)(-([0-9]+))?$ ]]; then
    p="${BASH_REMATCH[1]}"
    s="${BASH_REMATCH[2]}"
    e="${BASH_REMATCH[4]:-$s}"
    has_range=1
  fi
  [[ -n "$p" && "$p" != /* ]] || return 1
  [[ "$p" != ".." && "$p" != ../* && "$p" != */../* && "$p" != */.. ]] || return 1
  wt_real=$(realpath -e "$WORKTREE" 2>/dev/null) || return 1
  target_real=$(realpath -e "$WORKTREE/$p" 2>/dev/null) || return 1
  [[ "$target_real" == "$wt_real/"* ]] || return 1
  if (( has_range )); then
    [[ -f "$target_real" ]] || return 1
    (( s >= 1 && s <= e )) || return 1
    lines=$(wc -l < "$target_real" 2>/dev/null) || return 1
    (( e <= lines )) || return 1
  fi
  return 0
}

ir_classify() {  # <reason> -> prints "<checked> <class>"
  local reason="$1" w0 w1 w2 rest t t_next
  local -a words=()
  if (( ${#reason} < 8 )); then
    printf 'none none\n'
    return 0
  fi
  read -r -a words <<<"$reason"
  (( ${#words[@]} > 0 )) || { printf 'none none\n'; return 0; }
  w0=$(ir_strip_token "${words[0]}")
  case "${w0,,}" in
    sha)
      w1=$(ir_strip_token "${words[1]:-}")
      if [[ "$w1" =~ ^[0-9a-fA-F]{7,40}$ && "$w1" =~ [0-9] ]] &&
        git -C "$WORKTREE" rev-parse --verify --quiet "${w1}^{commit}" >/dev/null 2>&1; then
        printf 'verified sha\n'
      else
        printf 'failed sha\n'
      fi
      return 0
      ;;
    path)
      w1=$(ir_strip_token "${words[1]:-}")
      if [[ -n "$w1" ]] && ir_path_ok "$w1"; then
        printf 'verified path\n'
      else
        printf 'failed path\n'
      fi
      return 0
      ;;
    count)
      w1=$(ir_strip_token "${words[1]:-}")
      w2=$(ir_strip_token "${words[2]:-}")
      if [[ "$w1" =~ ^[0-9]+$ && "$w2" =~ ^[A-Za-z] ]]; then
        printf 'syntax count\n'
      else
        printf 'failed count\n'
      fi
      return 0
      ;;
    run:*|cmd:*)
      rest="${w0#*:}"
      if [[ -n "$rest" || -n "${words[1]:-}" ]]; then
        printf 'syntax cmd\n'
      else
        printf 'failed cmd\n'
      fi
      return 0
      ;;
  esac
  local had_failed_sha=0 had_failed_path=0 had_count=0 idx=0
  while (( idx < ${#words[@]} )); do
    t=$(ir_strip_token "${words[$idx]}")
    if [[ -n "$t" ]]; then
      if [[ "$t" =~ ^[0-9a-fA-F]{7,40}$ && "$t" =~ [0-9] ]]; then
        if git -C "$WORKTREE" rev-parse --verify --quiet "${t}^{commit}" >/dev/null 2>&1; then
          printf 'verified sha\n'; return 0
        fi
        had_failed_sha=1
      elif [[ "$t" == */* && "$t" != http://* && "$t" != https://* ]]; then
        if ir_path_ok "$t"; then
          printf 'verified path\n'; return 0
        fi
        had_failed_path=1
      elif [[ "$t" == *.* && ! "$t" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        if ir_path_ok "$t"; then
          printf 'verified path\n'; return 0
        fi
      fi
      if [[ "$t" =~ ^[0-9]+$ ]] && (( idx + 1 < ${#words[@]} )); then
        t_next=$(ir_strip_token "${words[$((idx + 1))]}")
        [[ "$t_next" =~ ^[A-Za-z] ]] && had_count=1
      fi
    fi
    idx=$((idx + 1))
  done
  if (( had_count )); then printf 'syntax count\n'
  elif (( had_failed_sha )); then printf 'failed sha\n'
  elif (( had_failed_path )); then printf 'failed path\n'
  else printf 'none none\n'
  fi
}

ir_policy_read() {
  local cfg="$FM_CONFIG/ignore-reasons" val=""
  IR_POLICY="warn"
  [[ -n "$IR_IGNORE" || ${#AR_IDS[@]} -gt 0 ]] || return 0
  if [[ ! -e "$cfg" && ! -L "$cfg" ]]; then
    return 0
  fi
  if [[ -L "$cfg" || ! -f "$cfg" || ! -r "$cfg" ]]; then
    echo "error: invalid config/ignore-reasons '<non-regular>' (warn|require|off)" >&2
    return 1
  fi
  val=$(awk '/^[[:space:]]*(#|$)/ { next } { print $1; exit }' "$cfg" 2>/dev/null || true)
  case "$val" in
    warn|require|off) IR_POLICY="$val" ;;
    *)
      echo "error: invalid config/ignore-reasons '$val' (warn|require|off)" >&2
      return 1
      ;;
  esac
}

ir_validate_and_check() {
  local -a ignored_list=()
  local raw_ig id reason found idx chk cls bad_list=""
  IR_GIVEN=0
  IR_IGNORED=0
  IR_FINAL_IDS=()
  IR_FINAL_CHECKED=()
  IR_FINAL_CLASS=()
  IR_FINAL_REASONS=()
  AR_FINAL_IDS=()
  AR_FINAL_CHECKED=()
  AR_FINAL_CLASS=()
  AR_FINAL_REASONS=()

  if (( ${#IR_IDS[@]} > 0 )) && [[ "$IR_ACTION" != "fix" ]]; then
    echo "error: --ignore-reason requires --action fix (got '$IR_ACTION')" >&2
    return 1
  fi
  if (( ${#AR_IDS[@]} > 0 )) && [[ "$IR_ACTION" != "approve" ]]; then
    echo "error: --approve-reason requires --action approve (got '$IR_ACTION')" >&2
    return 1
  fi

  local IFS=','
  for raw_ig in $IR_IGNORE; do
    raw_ig="${raw_ig#"${raw_ig%%[![:space:]]*}"}"
    raw_ig="${raw_ig%"${raw_ig##*[![:space:]]}"}"
    [[ -n "$raw_ig" ]] && ignored_list+=("$raw_ig")
  done
  unset IFS

  for idx in "${!IR_IDS[@]}"; do
    id="${IR_IDS[$idx]}"
    reason="${IR_REASONS[$idx]}"
    found=0
    for raw_ig in "${ignored_list[@]+"${ignored_list[@]}"}"; do
      if [[ "$raw_ig" == "$id" ]]; then found=1; break; fi
    done
    if (( ! found )); then
      echo "error: ignore reason given for '$id' which is not in --ignore" >&2
      return 1
    fi
    _reason_sanitize "ignore reason" "$id" "$reason" || return 1
    IR_REASONS[idx]="$_SANITIZED_REASON"
  done

  for idx in "${!AR_IDS[@]}"; do
    id="${AR_IDS[$idx]}"
    reason="${AR_REASONS[$idx]}"
    _reason_sanitize "approve reason" "$id" "$reason" || return 1
    reason="$_SANITIZED_REASON"
    AR_REASONS[idx]="$reason"
    read -r chk cls < <(ir_classify "$reason")
    AR_FINAL_IDS+=("$id")
    AR_FINAL_CHECKED+=("$chk")
    AR_FINAL_CLASS+=("$cls")
    AR_FINAL_REASONS+=("$reason")
  done

  ir_policy_read || return 1
  [[ -n "$IR_IGNORE" && "$IR_POLICY" != "off" ]] || return 0

  for raw_ig in "${ignored_list[@]+"${ignored_list[@]}"}"; do
    IR_IGNORED=$((IR_IGNORED + 1))
    found=0
    for idx in "${!IR_IDS[@]}"; do
      if [[ "${IR_IDS[$idx]}" == "$raw_ig" ]]; then
        found=1
        reason="${IR_REASONS[$idx]}"
        IR_GIVEN=$((IR_GIVEN + 1))
        read -r chk cls < <(ir_classify "$reason")
        IR_FINAL_IDS+=("$raw_ig")
        IR_FINAL_CHECKED+=("$chk")
        IR_FINAL_CLASS+=("$cls")
        IR_FINAL_REASONS+=("$reason")
        break
      fi
    done
    if (( ! found )); then
      IR_FINAL_IDS+=("$raw_ig")
      IR_FINAL_CHECKED+=("none")
      IR_FINAL_CLASS+=("none")
      IR_FINAL_REASONS+=("(no reason)")
    fi
  done

  for idx in "${!IR_FINAL_IDS[@]}"; do
    id="${IR_FINAL_IDS[$idx]}"
    chk="${IR_FINAL_CHECKED[$idx]}"
    if [[ "$chk" == "none" || "$chk" == "failed" ]]; then
      if [[ "$IR_POLICY" == "require" ]]; then
        bad_list="${bad_list:+$bad_list, }${id}(${chk})"
      else
        echo "warning: ignored finding $id has no checkable reason (accepted: sha, path, run:/cmd:, count)" >&2
      fi
    fi
  done
  if [[ -n "$bad_list" ]]; then
    echo "error: config/ignore-reasons=require rejected: $bad_list" >&2
    return 1
  fi
}

ir_capture_gate_key() {
  local -a ir_open_keys=()
  local ir_k="" ir_step="" ir_prev=""
  while IFS= read -r ir_k; do
    [[ -n "$ir_k" ]] && ir_open_keys+=("$ir_k")
  done < <(open_gate_keys "$STATUS_FILE")
  for ir_k in "${NORM_ARGS[@]}"; do
    case "$ir_prev" in
      --step) ir_step="$ir_k"; ir_prev="" ;;
      *)
        case "$ir_k" in
          --step=*) ir_step="${ir_k#*=}" ;;
          --step) ir_prev="--step" ;;
        esac
        ;;
    esac
  done
  if (( ${#ir_open_keys[@]} == 1 )); then
    IR_GATE_KEY="${ir_open_keys[0]}"
  elif [[ -n "$ir_step" ]]; then
    IR_GATE_KEY="gate-$ir_step"
  else
    IR_GATE_KEY="unknown"
  fi
}

ir_log_ignored() {  # <drive_log>
  local dlog="$1" now idx
  now=$(date +%s)
  [[ "$IR_POLICY" != "off" ]] || return 0
  for idx in "${!IR_FINAL_IDS[@]}"; do
    dlog_note "$dlog" "Ignored finding '${IR_FINAL_IDS[$idx]}' at gate '${IR_GATE_KEY}' [at=${now}] checked=${IR_FINAL_CHECKED[$idx]} class=${IR_FINAL_CLASS[$idx]}: ${IR_FINAL_REASONS[$idx]}"
  done
  for idx in "${!AR_FINAL_IDS[@]}"; do
    dlog_note "$dlog" "Ignored finding '${AR_FINAL_IDS[$idx]}' at gate '${IR_GATE_KEY}' [at=${now}] checked=${AR_FINAL_CHECKED[$idx]} class=${AR_FINAL_CLASS[$idx]}: ${AR_FINAL_REASONS[$idx]}"
  done
}

NORM_ARGS=()
normalize_respond_args() {
  NORM_ARGS=()
  IR_ACTION=""
  IR_IGNORE=""
  IR_GIVEN=0
  IR_IGNORED=0
  IR_POLICY="warn"
  IR_GATE_KEY="unknown"
  IR_IDS=()
  IR_REASONS=()
  IR_FINAL_IDS=()
  IR_FINAL_CHECKED=()
  IR_FINAL_CLASS=()
  IR_FINAL_REASONS=()
  AR_IDS=()
  AR_REASONS=()
  AR_FINAL_IDS=()
  AR_FINAL_CHECKED=()
  AR_FINAL_CLASS=()
  AR_FINAL_REASONS=()
  if [[ $# -eq 0 ]]; then
    echo "error: fm-deliver.sh respond requires an action (approve, fix, or skip)" >&2
    return 1
  fi

  local -a tokens=()
  local a
  for a in "$@"; do
    if [[ "$a" == "--yes" || "$a" == "-y" || "$a" =~ ^--yes= ]]; then
      echo "error: --yes is banned in fm-deliver.sh respond" >&2
      return 1
    fi
  done

  if [[ $# -eq 1 && "$1" == *[[:space:]]* ]]; then
    if command -v python3 >/dev/null 2>&1; then
      while IFS= read -r -d '' a; do
        tokens+=("$a")
      done < <(python3 -c '
import shlex, sys
s = sys.argv[1]
try:
    parts = shlex.split(s)
except ValueError:
    parts = s.split()
for p in parts:
    sys.stdout.write(p + "\0")
' "$1")
    else
      read -r -a tokens <<<"$1"
    fi
  else
    tokens=("$@")
  fi

  (( ${#tokens[@]} > 0 )) || {
    echo "error: fm-deliver.sh respond requires an action (approve, fix, or skip)" >&2
    return 1
  }

  for a in "${tokens[@]}"; do
    if [[ "$a" == "--yes" || "$a" == "-y" || "$a" =~ ^--yes= ]]; then
      echo "error: --yes is banned in fm-deliver.sh respond" >&2
      return 1
    fi
  done

  if [[ "${tokens[0]}" == -* ]]; then
    local has_action="" ignore="" ignore_pos=-1 i=0 tok nxt
    while (( i < ${#tokens[@]} )); do
      tok="${tokens[$i]}"
      case "$tok" in
        --action=*)
          has_action="${tok#*=}"
          NORM_ARGS+=("$tok")
          ;;
        --action)
          (( i + 1 < ${#tokens[@]} )) || { echo "error: --action requires a value" >&2; return 1; }
          nxt="${tokens[$((i + 1))]}"
          has_action="$nxt"
          NORM_ARGS+=("$tok" "$nxt")
          i=$((i + 1))
          ;;
        --ignore=*)
          nxt="${tok#*=}"
          ignore="${ignore:+$ignore,}$nxt"
          if (( ignore_pos < 0 )); then
            ignore_pos=${#NORM_ARGS[@]}
            NORM_ARGS+=(--ignore "")
          fi
          ;;
        --ignore)
          (( i + 1 < ${#tokens[@]} )) || { echo "error: --ignore requires a value" >&2; return 1; }
          nxt="${tokens[$((i + 1))]}"
          ignore="${ignore:+$ignore,}$nxt"
          if (( ignore_pos < 0 )); then
            ignore_pos=${#NORM_ARGS[@]}
            NORM_ARGS+=(--ignore "")
          fi
          i=$((i + 1))
          ;;
        --ignore-reason=*)
          ir_add_kv "${tok#*=}" || return 1
          ;;
        --ignore-reason)
          (( i + 1 < ${#tokens[@]} )) || { echo "error: --ignore-reason requires ID:REASON" >&2; return 1; }
          ir_add_kv "${tokens[$((i + 1))]}" || return 1
          i=$((i + 1))
          ;;
        --ignore-reasons-file=*)
          ir_read_reasons_file "${tok#*=}" || return 1
          ;;
        --ignore-reasons-file)
          (( i + 1 < ${#tokens[@]} )) || { echo "error: --ignore-reasons-file requires PATH" >&2; return 1; }
          ir_read_reasons_file "${tokens[$((i + 1))]}" || return 1
          i=$((i + 1))
          ;;
        --approve-reason=*)
          ar_add_kv "${tok#*=}" || return 1
          ;;
        --approve-reason)
          (( i + 1 < ${#tokens[@]} )) || { echo "error: --approve-reason requires ID:REASON" >&2; return 1; }
          ar_add_kv "${tokens[$((i + 1))]}" || return 1
          i=$((i + 1))
          ;;
        *)
          NORM_ARGS+=("$tok")
          ;;
      esac
      i=$((i + 1))
    done
    case "$has_action" in
      approve|fix|skip) ;;
      *)
        echo "error: fm-deliver.sh respond requires --action approve|fix|skip" >&2
        return 1
        ;;
    esac
    if (( ignore_pos >= 0 )); then
      NORM_ARGS[ignore_pos + 1]="$ignore"
    fi
    IR_ACTION="$has_action"
    IR_IGNORE="$ignore"
    return 0
  fi

  local action="" findings="" ignore="" instructions="" reason="" step="" run_id="" wait_dur="" add_finding=""
  local i=0 tok key val clean_tok
  while (( i < ${#tokens[@]} )); do
    tok="${tokens[$i]}"
    clean_tok="${tok%;}"
    clean_tok="${clean_tok%,}"
    clean_tok="${clean_tok%:}"
    case "${clean_tok,,}" in
      approve|fix|skip)
        if [[ -n "$action" && "$action" != "${clean_tok,,}" ]]; then
          echo "error: conflicting actions in fm-deliver.sh respond ('$action' vs '${clean_tok,,}')" >&2
          return 1
        fi
        action="${clean_tok,,}"
        i=$((i + 1))
        continue
        ;;
      yes)
        echo "error: --yes is banned in fm-deliver.sh respond" >&2
        return 1
        ;;
    esac
    if [[ "$tok" == *=* ]]; then
      key="${tok%%=*}"
      val="${tok#*=}"
      val="${val%;}"
      case "${key,,}" in
        action)
          val="${val,,}"
          val="${val%,}"
          action="$val"
          ;;
        findings)
          while [[ "$val" == *, ]] && (( i + 1 < ${#tokens[@]} )) && [[ "${tokens[$((i + 1))]}" != *=* ]]; do
            i=$((i + 1))
            val="${val}${tokens[$i]%;}"
          done
          val="${val%,}"
          findings="${findings:+$findings,}$val"
          ;;
        ignore)
          while [[ "$val" == *, ]] && (( i + 1 < ${#tokens[@]} )) && [[ "${tokens[$((i + 1))]}" != *=* ]]; do
            i=$((i + 1))
            val="${val}${tokens[$i]%;}"
          done
          val="${val%,}"
          ignore="${ignore:+$ignore,}$val"
          ;;
        instructions)
          while (( i + 1 < ${#tokens[@]} )) && [[ "${tokens[$((i + 1))]}" != *=* ]]; do
            i=$((i + 1))
            val="${val} ${tokens[$i]}"
          done
          instructions="${val%;}"
          ;;
        reason)
          while (( i + 1 < ${#tokens[@]} )) && [[ "${tokens[$((i + 1))]}" != *=* ]]; do
            i=$((i + 1))
            val="${val} ${tokens[$i]}"
          done
          reason="${val%;}"
          ;;
        step) step="${val%;}" ;;
        run) run_id="${val%;}" ;;
        wait) wait_dur="${val%;}" ;;
        add-finding|add_finding) add_finding="${val%;}" ;;
        ignore-reason|ignore_reason|approve-reason|approve_reason)
          local nxt nxt_clean
          while (( i + 1 < ${#tokens[@]} )); do
            nxt="${tokens[$((i + 1))]}"
            [[ "$nxt" == *=* ]] && break
            if [[ -z "$action" ]]; then
              nxt_clean="${nxt%;}"
              nxt_clean="${nxt_clean%,}"
              nxt_clean="${nxt_clean%:}"
              case "${nxt_clean,,}" in
                approve|fix|skip|yes) break ;;
              esac
            fi
            i=$((i + 1))
            val="${val} ${nxt}"
          done
          if [[ "${key,,}" == approve* ]]; then
            ar_add_kv "${val%;}" || return 1
          else
            ir_add_kv "${val%;}" || return 1
          fi
          ;;
        ignore-reasons-file|ignore_reasons_file)
          ir_read_reasons_file "${val%;}" || return 1
          ;;
        yes)
          echo "error: --yes is banned in fm-deliver.sh respond" >&2
          return 1
          ;;
        *)
          if [[ "$key" == --* ]]; then
            echo "error: unrecognized respond field '$key' (quote reason values containing '=')" >&2
          else
            echo "error: unrecognized respond field '$key'" >&2
          fi
          return 1
          ;;
      esac
      i=$((i + 1))
      continue
    fi
    echo "error: unrecognized respond argument '$tok'" >&2
    return 1
  done

  case "$action" in
    approve|fix|skip) ;;
    *)
      echo "error: fm-deliver.sh respond requires action approve, fix, or skip" >&2
      return 1
      ;;
  esac

  NORM_ARGS=(--action "$action")
  [[ -n "$findings" ]] && NORM_ARGS+=(--findings "$findings")
  [[ -n "$ignore" ]] && NORM_ARGS+=(--ignore "$ignore")
  [[ -n "$instructions" ]] && NORM_ARGS+=(--instructions "$instructions")
  [[ -n "$reason" ]] && NORM_ARGS+=(--reason "$reason")
  [[ -n "$step" ]] && NORM_ARGS+=(--step "$step")
  [[ -n "$run_id" ]] && NORM_ARGS+=(--run "$run_id")
  [[ -n "$wait_dur" ]] && NORM_ARGS+=(--wait "$wait_dur")
  [[ -n "$add_finding" ]] && NORM_ARGS+=(--add-finding "$add_finding")
  IR_ACTION="$action"
  IR_IGNORE="$ignore"
  return 0
}

open_gate_keys() {
  local sfile="$1"
  awk -v target_keys="${FM_DELIVER_GATE_KEYS:-}" '
    BEGIN {
      n = split(target_keys, tarr, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        if (tarr[i] != "") want[tarr[i]] = 1
      }
      has_want = (target_keys != "")
    }
    /^[[:space:]]*needs-decision/ && /\[key=gate-[^]]+\]/ {
      gk = ""
      if (match($0, /\[key=gate-[^]]+\]/)) {
        gk = substr($0, RSTART + 5, RLENGTH - 6)
      }
      if (gk != "") {
        latest_key = gk
        resolved[gk] = 0
        if (!(gk in seen)) {
          seen[gk] = 1
          names[++count] = gk
        }
      }
    }
    /^[[:space:]]*resolved/ && /\[key=gate-[^]]+\]/ {
      gk = ""
      if (match($0, /\[key=gate-[^]]+\]/)) {
        gk = substr($0, RSTART + 5, RLENGTH - 6)
      }
      if (gk != "") {
        resolved[gk] = 1
      }
    }
    END {
      if (has_want) {
        for (i = 1; i <= count; i++) {
          k = names[i]
          if (want[k] && resolved[k] == 0) print k
        }
      } else if (latest_key != "" && resolved[latest_key] == 0) {
        print latest_key
      }
    }
  ' "$sfile"
}

# 0 only with positive evidence in status TOON $1 that the run moved past every
# gate still open in status file $2: it is executing, at a different gate, or finished.
respond_run_left_gate() {
  local st="$1" sfile="$2" step k
  [[ -n "$st" ]] || return 1
  if grep -q '^gate:' <<<"$st"; then
    step=$(awk '/^gate:/{flag=1;next}/^[^ ]/{flag=0}flag && /^[[:space:]]+step:/{print $2; exit}' <<<"$st")
    for k in $(open_gate_keys "$sfile"); do
      [[ "$k" == "gate-$step" || -z "$step" ]] && return 1
    done
    return 0
  fi
  [[ -z "$(fm_nm_field "$st" outcome)" ]] || return 0
  fm_nm_run_is_executing "$st" || grep -Eq '^[[:space:]]*awaiting_agent:' <<<"$st"
}

watch_run_in_background() {  # <log_offset> <reason>
  # shellcheck disable=SC2094 # the background watcher reads the drive-log slice and appends its own progress to it
  ( handle_gate_or_outcome "$WORKTREE" "$STATUS_FILE" "$DRIVE_LOG" "$1" ) </dev/null >> "$DRIVE_LOG" 2>&1 &
  dlog_note "$DRIVE_LOG" "$2; watching it in background (PID $!), logging to $DRIVE_LOG"
}

resolve_open_gate_if_present() {
  local sfile="$1" dlog="$2"
  shift 2

  local open_gate_key_list="" k
  open_gate_key_list=$(open_gate_keys "$sfile")
  [[ -n "$open_gate_key_list" ]] || return 0

  local action="" findings="" ignore="" note_override="" prev=""
  for arg in "$@"; do
    case "$prev" in
      --action) action="$arg"; prev="" ;;
      --findings) findings="$arg"; prev="" ;;
      --ignore) ignore="$arg"; prev="" ;;
      *)
        case "$arg" in
          --action=*) action="${arg#*=}" ;;
          --findings=*) findings="${arg#*=}" ;;
          --ignore=*) ignore="${arg#*=}" ;;
          --note=*) note_override="${arg#*=}" ;;
          --action|--findings|--ignore) prev="$arg" ;;
        esac
        ;;
    esac
  done

  local details=""
  if [[ -n "$findings" && -n "$ignore" ]]; then
    details="findings=$findings ignore=$ignore"
  elif [[ -n "$findings" ]]; then
    details="findings=$findings"
  elif [[ -n "$ignore" ]]; then
    details="ignore=$ignore"
  fi

  local note="${note_override:-firstmate responded ${action:-action}}"
  if [[ -n "$details" ]]; then
    note="$note $details"
  fi
  if (( IR_GIVEN > 0 )); then
    note="$note reasons=${IR_GIVEN}/${IR_IGNORED}"
  fi

  local now resolved_line
  local -a resolved_lines=()
  now=$(date +%s)
  for k in $open_gate_key_list; do
    resolved_line="resolved [at=$now] [key=${k}]: $note"
    resolved_lines+=("$resolved_line")
  done
  if [[ "${FM_DELIVER_SELF_ANNOUNCED:-0}" == "1" && -r "$SCRIPT_DIR/fm-wake-lib.sh" ]]; then
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    local app_rc=0
    fm_wake_status_append_self_announced "$FM_STATE" "$sfile" ${resolved_lines[@]+"${resolved_lines[@]}"} || app_rc=$?
    if [[ "$app_rc" -eq 2 ]]; then
      echo "error: could not append resolved lines to $sfile" >&2
      return 1
    fi
  else
    printf '%s\n' ${resolved_lines[@]+"${resolved_lines[@]}"} >> "$sfile"
  fi
  for k in $open_gate_key_list; do
    dlog_note "$dlog" "Resolved gate '${k}': $note"
  done
}

# Counts fix responds: one respond appends one contiguous run of
# `firstmate responded fix` lines sharing one stamp (one per closed gate key),
# so a run is one round. Only a line closing a key that a needs-decision line
# opened counts, so a replayed line adds nothing, and two responds in the same
# second still count as two because the gate reopens the key between them.
# Informational only: the escalation choice stays with the supervisor.
fix_round_count() {
  local sfile="$1" count=0
  if [[ -f "$sfile" ]]; then
    count=$(awk '
      /^[[:space:]]*needs-decision/ && match($0, /\[key=[^]]+\]/) {
        open[substr($0, RSTART, RLENGTH)] = 1
      }
      /^[[:space:]]*resolved/ && /: firstmate responded fix([[:space:]]|$)/ && match($0, /\[at=[0-9]+\]/) {
        stamp = substr($0, RSTART, RLENGTH)
        key = match($0, /\[key=[^]]+\]/) ? substr($0, RSTART, RLENGTH) : ""
        if (key in open) {
          delete open[key]
          if (!in_run || stamp != run_stamp) { n++; in_run = 1; run_stamp = stamp }
        }
        next
      }
      /^[[:space:]]*resolved/ && match($0, /\[key=[^]]+\]/) {
        delete open[substr($0, RSTART, RLENGTH)]
      }
      { in_run = 0 }
      END { print n + 0 }
    ' "$sfile" 2>/dev/null || true)
    count=${count:-0}
  fi
  printf '%s\n' "$count"
}

fix_ladder_threshold() {
  local dlog="${1:-}" cfg="${FM_CONFIG}/fix-ladder-rounds" raw="" val=""
  if [[ -e "$cfg" ]]; then
    raw=$(cat "$cfg" 2>/dev/null || true)
    val="${raw//[[:space:]]/}"
    if [[ "$val" =~ ^[1-9][0-9]?$ ]]; then
      printf '%s\n' "$val"
      return 0
    fi
    local raw_short="${raw//$'\n'/ }"
    raw_short="${raw_short:0:40}"
    local msg="fix-ladder-rounds: ignoring invalid value '${raw_short}'; using 2"
    if [[ -n "$dlog" ]]; then
      dlog_note "$dlog" "$msg"
    else
      printf 'fm-deliver: %s\n' "$msg" >&2
    fi
  fi
  printf '2\n'
}

queue_fix_ladder_wake() {  # <gate-step> <rounds> <drive-log>
  local key="fix-ladder:${TASK}:$1:$2" rc=0
  FM_STATE_OVERRIDE="$FM_STATE" STATE="$FM_STATE" FM_CONFIG_OVERRIDE="$FM_CONFIG" \
    bash -c '
      . "$1/fm-wake-lib.sh" || exit 1
      _fm_deliver_fix_ladder_absent() { ! fm_wake_queued_keys_locked check | grep -Fxq -- "$1"; }
      fm_wake_append_guarded _fm_deliver_fix_ladder_absent check "$2" "$3" "$2"
    ' _ "$SCRIPT_DIR" "$key" "check: fix-ladder ${TASK} gate=$1 rounds=$2" || rc=$?
  case "$rc" in
    0|3) ;;   # 3 = already queued and unacknowledged (dedup)
    *) dlog_note "$3" "fix-ladder wake not queued (rc=$rc); the needs-decision line still records the park" ;;
  esac
  return 0
}

case "$SUBCMD" in
  status)
    status_rc=0
    wt_unchanged "$WORKTREE" || exit 1
    ( cd "$WORKTREE" && no-mistakes axi status "$@" ) || status_rc=$?
    fix_rounds=$(fix_round_count "$STATUS_FILE")
    echo "fix_rounds: $fix_rounds"
    threshold=$(fix_ladder_threshold)
    if (( fix_rounds >= threshold )) && [[ -f "$STATUS_FILE" && -n "$(FM_DELIVER_GATE_KEYS='' open_gate_keys "$STATUS_FILE")" ]]; then
      echo "hint: $TASK has a gate open again after $fix_rounds fix rounds; consider moving up the fix ladder (spec review or stronger model)"
    fi
    exit "$status_rc"
    ;;
  sync)
    wt_unchanged "$WORKTREE" || exit 1
    sync_rc=0
    ( cd "$WORKTREE" && no-mistakes axi sync "$@" ) || sync_rc=$?
    if [[ -f "$STATUS_FILE" && -n "$(open_gate_keys "$STATUS_FILE")" ]] && nm_guard "$WORKTREE" "$STATUS_FILE"; then
      if respond_run_left_gate "$(cd "$WORKTREE" && no-mistakes axi status 2>/dev/null || true)" "$STATUS_FILE"; then
        resolve_open_gate_if_present "$STATUS_FILE" "$DRIVE_LOG" "--note=stale gate healed by sync: run already left gate" || true
        export_role_env
        watch_run_in_background "$(wc -c < "$DRIVE_LOG" 2>/dev/null || echo 0)" "Run left the healed gate"
      fi
    fi
    exit "$sync_rc"
    ;;
  respond)
    normalize_respond_args "$@"
    ir_validate_and_check || exit 1
    ir_capture_gate_key

    has_wait=0
    for arg in "${NORM_ARGS[@]}"; do
      case "$arg" in
        --wait|--wait=*) has_wait=1; break ;;
      esac
    done
    if [[ "${FM_DELIVER_FOREGROUND:-0}" != "1" && "$has_wait" -eq 0 ]]; then
      NORM_ARGS+=(--wait "${FM_DELIVER_RESPOND_WAIT:-30s}")
    fi

    export_role_env
    LOG_OFFSET=$(wc -c < "$DRIVE_LOG" 2>/dev/null || echo 0)
    dlog_note "$DRIVE_LOG" "Running respond in $WORKTREE: no-mistakes axi respond ${NORM_ARGS[*]}"
    respond_rc=0
    RESPOND_CHILD_PID=""
    # shellcheck disable=SC2329 # invoked via trap
    respond_on_signal() {
      local sig="$1" sig_rc=143
      [[ "$sig" == "INT" ]] && sig_rc=130
      trap - TERM INT
      if [[ -n "${RESPOND_CHILD_PID:-}" ]]; then
        kill "$RESPOND_CHILD_PID" 2>/dev/null || true
        wait "$RESPOND_CHILD_PID" 2>/dev/null || true
        RESPOND_CHILD_PID=""
      fi
      nm_guard "$WORKTREE" "$STATUS_FILE" || exit "$sig_rc"
      if respond_run_left_gate "$(cd "$WORKTREE" && no-mistakes axi status 2>/dev/null || true)" "$STATUS_FILE"; then
        dlog_note "$DRIVE_LOG" "respond interrupted ($sig) but the run left the answered gate; resolving it before exit"
        ir_log_ignored "$DRIVE_LOG" || true
        resolve_open_gate_if_present "$STATUS_FILE" "$DRIVE_LOG" "${NORM_ARGS[@]}" || true
        watch_run_in_background "$LOG_OFFSET" "Run left the answered gate after respond was interrupted"
      else
        dlog_note "$DRIVE_LOG" "respond interrupted ($sig); leaving the gate open"
      fi
      exit "$sig_rc"
    }
    # Responding can take a full fix round, so the tab shows working for it.
    report_herdr_deliver_state working "responding" || true
    nm_guard "$WORKTREE" "$STATUS_FILE" || exit 1
    trap 'respond_on_signal TERM' TERM
    trap 'respond_on_signal INT' INT
    ( cd "$WORKTREE" && exec no-mistakes axi respond "${NORM_ARGS[@]}" ) >> "$DRIVE_LOG" 2>&1 &
    RESPOND_CHILD_PID=$!
    wait "$RESPOND_CHILD_PID" || respond_rc=$?
    trap - TERM INT
    RESPOND_CHILD_PID=""
    if [[ "$respond_rc" -ne 0 ]]; then
      nm_guard "$WORKTREE" "$STATUS_FILE" || exit 1
      # An answer no-mistakes accepted can still exit nonzero, and the run then
      # advances unattended. Only a run that has demonstrably left the answered
      # gate is closed and driven on; otherwise the gate stays open.
      if respond_run_left_gate "$(cd "$WORKTREE" && no-mistakes axi status 2>/dev/null || true)" "$STATUS_FILE"; then
        dlog_note "$DRIVE_LOG" "respond exited $respond_rc but the run left the answered gate; resolving it and continuing"
      else
        dlog_note "$DRIVE_LOG" "respond failed (exit $respond_rc); leaving the gate open"
        report_herdr_deliver_state blocked "respond failed (exit $respond_rc)" || true
        exit "$respond_rc"
      fi
    fi
    ir_log_ignored "$DRIVE_LOG"
    resolve_rc=0
    resolve_open_gate_if_present "$STATUS_FILE" "$DRIVE_LOG" "${NORM_ARGS[@]}" || resolve_rc=$?
    if [[ "${FM_DELIVER_FOREGROUND:-0}" == "1" ]]; then
      handle_gate_or_outcome "$WORKTREE" "$STATUS_FILE" "$DRIVE_LOG" "$LOG_OFFSET"
    else
      nm_guard "$WORKTREE" "$STATUS_FILE" || exit 1
      post_status=$(cd "$WORKTREE" && no-mistakes axi status 2>/dev/null || true)
      if ! grep -q '^gate:' <<<"$post_status" &&
        { fm_nm_run_is_executing "$post_status" || grep -Eq '^[[:space:]]*awaiting_agent:' <<<"$post_status"; }; then
        watch_run_in_background "$LOG_OFFSET" "Run still executing after respond"
      else
        handle_gate_or_outcome "$WORKTREE" "$STATUS_FILE" "$DRIVE_LOG" "$LOG_OFFSET"
      fi
    fi
    exit "$resolve_rc"
    ;;
  run)
    if blocker_kind=$(recorded_blocker_for_head); then
      if [[ "${FM_DELIVER_RETRY:-0}" == 1 ]]; then
        rm -f "$BLOCKER_FILE"
      else
        echo "error: the last run stopped on a non-code failure ($blocker_kind); fix the cause and rerun with FM_DELIVER_RETRY=1 bin/fm-deliver.sh $TASK run rather than restarting from scratch" >&2
        exit 1
      fi
    fi
    if [[ "${1:-}" != "--background-worker" ]] && format_gate_failed_for_head; then
      if [[ "${FM_DELIVER_RETRY:-0}" == 1 ]]; then
        rm -f "$FORMAT_GATE_FILE"
      else
        echo "error: format/lint gate failed on head $ACTUAL_SHA; refusing 'done' until the builder fixes and recommits; FM_DELIVER_RETRY=1 only re-runs the check on this head (for a flaky failure or timeout), it does not bypass the gate" >&2
        exit 1
      fi
    fi
    if [[ "${1:-}" == "--background-worker" ]]; then
      shift
      INTENT="$1"
      shift
      RUN_EXTRA_ARGS=("$@")
      export_role_env
      LOG_OFFSET=$(wc -c < "$DRIVE_LOG" 2>/dev/null || echo 0)
      dlog_note "$DRIVE_LOG" "Starting axi run in $WORKTREE with intent: $INTENT"
      nm_guard "$WORKTREE" "$STATUS_FILE" || exit 1
      ( cd "$WORKTREE" && no-mistakes axi run --intent "$INTENT" "$@" ) >> "$DRIVE_LOG" 2>&1 || true
      handle_gate_or_outcome "$WORKTREE" "$STATUS_FILE" "$DRIVE_LOG" "$LOG_OFFSET"
      exit 0
    fi

    # Delivery-tab setup, identical for foreground and background runs: the
    # intent is built first so a brief that cannot be parsed leaves no tab
    # behind, the builder's agy is exited, the delivery tab takes over the
    # workspace and reports working, and only then may the exited builder
    # pane close.
    build_run_intent_and_args
    run_pool_builder_format_gate || exit 1
    release_pool_builder_slot
    open_progress_tab || true
    report_herdr_deliver_state working "running no-mistakes" || true
    close_exited_pool_builder_pane || true

    if [[ "${FM_DELIVER_FOREGROUND:-0}" == "1" ]]; then
      export_role_env
      LOG_OFFSET=$(wc -c < "$DRIVE_LOG" 2>/dev/null || echo 0)
      dnote "Running axi run in foreground..."
      nm_guard "$WORKTREE" "$STATUS_FILE" || exit 1
      ( cd "$WORKTREE" && no-mistakes axi run --intent "$INTENT" "${RUN_EXTRA_ARGS[@]}" ) >> "$DRIVE_LOG" 2>&1 || true
      handle_gate_or_outcome "$WORKTREE" "$STATUS_FILE" "$DRIVE_LOG" "$LOG_OFFSET"
    else
      "$0" "$TASK" run --background-worker "$INTENT" "${RUN_EXTRA_ARGS[@]}" </dev/null >> "$DRIVE_LOG" 2>&1 &
      BG_PID=$!
      dnote "Started no-mistakes axi run in background (PID $BG_PID), logging to $DRIVE_LOG"
    fi
    ;;
esac
