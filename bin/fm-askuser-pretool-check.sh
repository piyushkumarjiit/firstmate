#!/usr/bin/env bash
# PreToolUse guard that denies Claude's AskUserQuestion picker while stand-in
# mode or away mode is active.
#
# In the 2026-12-30 overnight hang, a Claude primary blocked inside
# AskUserQuestion while stand-in mode was active and supervision stayed off
# until someone answered the interactive picker. Denying the tool forces the
# primary to put questions in plain text (or record a blocking decision with
# bin/fm-captain-hold.sh hold) and keep the turn moving.
#
# Activating records in $STATE (checked in order, first match wins):
#   1. state/.afk when fm_afk_mode prints "away" (quiet allows).
#   2. state/.afk-contract when fm_afk_contract_away_present is true (quiet allows).
#   3. state/.standin when fm_standin_active is true (expired allows).
#
# Scope:
#   Only genuine primary homes (and marked secondmate homes) are guarded via
#   fm_primary_scope_matches. Crewmate task worktrees, FM_TASK_ID sessions, and
#   non-firstmate repos exit 0 silently.
#
# Exit/output contract:
#   ALLOW / INERT - exit 0 with no output on stdout or stderr.
#   CHECK ERROR   - append "<epoch> allow: <reason>" to $STATE/.askuser-guard.log
#                   and exit 0 with no output (fail open).
#   DENY          - exit 0 with one JSON object on stdout:
#                   {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#                    "permissionDecision":"deny","permissionDecisionReason":"..."}}
#
# Unlike sibling guards (bin/fm-subagent-pretool-check.sh,
# bin/fm-cd-pretool-check.sh) which exit 2 with stderr, AskUserQuestion requires
# permissionDecision "deny" and permissionDecisionReason on stdout with exit 0
# so Claude Code surfaces the reason directly to the model.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-askuser-pretool-check.sh
set -u

usage() {
  cat <<'EOF'
Usage: fm-askuser-pretool-check.sh

Reads and drains PreToolUse JSON on stdin, then denies AskUserQuestion when
stand-in mode or away mode is active in a genuine firstmate primary home.
Quiet mode, expired stand-in records, crewmate sessions (FM_TASK_ID or linked
task worktrees), and check errors all allow (exit 0 with no output).
On deny, writes a Claude PreToolUse permissionDecision JSON object to stdout
and exits 0.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

cat >/dev/null 2>&1 || true

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" 2>/dev/null || exit 0
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

log_check_error() {
  local epoch
  epoch=$(date +%s 2>/dev/null || printf '0')
  printf '%s allow: %s\n' "$epoch" "$1" >> "$STATE/.askuser-guard.log" 2>/dev/null || true
}

ACTIVE=""
CHECK_ERR=""

if [ -e "$STATE/.afk" ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  if . "$SCRIPT_DIR/fm-wake-lib.sh" 2>/dev/null; then
    if [ "$(fm_afk_mode "$STATE")" = "away" ]; then
      ACTIVE="away mode"
    fi
  else
    CHECK_ERR="failed to source fm-wake-lib.sh"
  fi
fi

if [ -z "$ACTIVE" ] && [ -f "$STATE/.afk-contract" ]; then
  # shellcheck source=bin/fm-afk-contract.sh
  if . "$SCRIPT_DIR/fm-afk-contract.sh" 2>/dev/null; then
    if fm_afk_contract_away_present "$STATE"; then
      ACTIVE="away mode"
    fi
  else
    CHECK_ERR=${CHECK_ERR:-"failed to source fm-afk-contract.sh"}
  fi
fi

if [ -z "$ACTIVE" ] && [ -f "$STATE/.standin" ]; then
  # shellcheck source=bin/fm-standin-lib.sh
  if . "$SCRIPT_DIR/fm-standin-lib.sh" 2>/dev/null; then
    if fm_standin_active "$STATE"; then
      ACTIVE="stand-in mode"
    elif ! fm_standin_expired "$STATE"; then
      CHECK_ERR=${CHECK_ERR:-"unreadable or invalid .standin"}
    fi
  else
    CHECK_ERR=${CHECK_ERR:-"failed to source fm-standin-lib.sh"}
  fi
fi

if [ -z "$ACTIVE" ]; then
  if [ -n "$CHECK_ERR" ]; then
    log_check_error "$CHECK_ERR"
  fi
  exit 0
fi

REASON="[askuser-guard] AskUserQuestion is disabled while $ACTIVE is on: an interactive picker holds this turn open, and fleet supervision stays off until someone answers it. Do not retry this tool. Put the question to the captain in plain text in your reply instead (when it is a captain decision that must wait, record it with bin/fm-captain-hold.sh hold), and keep working on everything that does not depend on the answer."

if command -v jq >/dev/null 2>&1; then
  jq -cn --arg r "$REASON" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
else
  ESCAPED=$(printf '%s' "$REASON" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' ')
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$ESCAPED"
fi
exit 0
