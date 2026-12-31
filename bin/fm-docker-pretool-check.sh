#!/usr/bin/env bash
# Stable PreToolUse transport for the docker-guard command policy.
#
# A careless machine-wide Docker cleanup under a firstmate session removes
# containers, volumes, or images that belong to other work on the host. This
# seatbelt denies `docker system prune`, `docker volume rm`, and forced
# `docker rm -f` of containers outside the agent's own compose project before
# the command runs. bin/fm-docker-command-policy.mjs is the sole owner of the
# block/allow decision; it reuses the shell classifier owned by
# bin/fm-arm-command-policy.mjs. This wrapper only gates task workers, acquires
# the harness payload, invokes that policy, and renders the established harness
# responses. It never executes, sources, evaluates, or expands the command.
# See docs/docker-guard.md for the complete contract.
#
# Usage:
#   <PreToolUse JSON on stdin> | bin/fm-docker-pretool-check.sh
#   bin/fm-docker-pretool-check.sh --command '<cmd>'
#
# Stdin mode extracts .toolCall.args.CommandLine / .toolCall.args.command, or
# .toolInput.command / .tool_input.command. CLI mode is used by OpenCode and Pi
# after their adapters extract the exact command string. --cursor selects
# Cursor's own deny rendering and marks this invocation as the Cursor
# registration rather than the Claude-settings duplicate Cursor also loads.
#
# Exit/output contract (identical shape to bin/fm-arm-pretool-check.sh):
#   ALLOW - exit 0 and no output.
#   DENY - exit 2, a Claude-shaped deny object on stderr, and a Grok-shaped
#          deny object on stdout unless --claude was supplied.
#   DENY, --cursor - exit 0 and Cursor's own decision object on stdout.
#   DENY, --agy - exit 0 and Antigravity's decision object on stdout.
#   INERT - task workers carrying FM_TASK_ID: exit 0 with no output.
#   FAIL OPEN - malformed or empty stdin, missing jq for stdin transport,
#               missing Node or policy owner, or an invalid policy response.
#
# Claude requires stdout to remain empty on deny.
# Codex blocks on exit 2 and displays stderr.
# Grok consumes the stdout decision object.
# OpenCode and Pi consume exit 2 plus stderr.
# Cursor consumes the stdout decision object.
# Antigravity (agy) consumes the stdout decision object.
set -u

CMD=""
CMD_SET=0
CLAUDE_MODE=0
CURSOR_MODE=0
AGY_MODE=0

usage() {
  cat <<'USAGE'
Usage: fm-docker-pretool-check.sh [--command <cmd>] [--claude|--cursor|--agy]

With no --command, reads a PreToolUse-style JSON payload on stdin (Grok
toolInput.command, Antigravity toolCall.args.CommandLine/command, or
Claude/Codex tool_input.command).
Denies machine-wide Docker cleanup: docker system prune, docker volume rm or
remove, and docker rm/container rm -f of containers outside the active compose
project's own names. Compose-scoped commands under $COMPOSE_PROJECT_NAME are
allowed. Silent no-op for task workers carrying FM_TASK_ID.
Exits 0 to allow and 2 to deny; --cursor and --agy deny with exit 0 and their
own decision JSON on stdout. Malformed transport and an unavailable classifier
runtime fail open.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --command)
      [ "$#" -gt 1 ] || { echo "error: --command requires a value" >&2; exit 2; }
      CMD=$2
      CMD_SET=1
      shift 2
      ;;
    --command=*)
      CMD=${1#--command=}
      CMD_SET=1
      shift
      ;;
    --claude)
      CLAUDE_MODE=1
      shift
      ;;
    --cursor)
      CURSOR_MODE=1
      shift
      ;;
    --agy)
      AGY_MODE=1
      shift
      ;;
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

[ -z "${FM_TASK_ID:-}" ] || exit 0

if [ "$CMD_SET" -eq 0 ]; then
  PAYLOAD=$(cat 2>/dev/null || true)
  [ -n "$PAYLOAD" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/fm-hook-host-lib.sh"
  if [ "$CURSOR_MODE" -eq 0 ] && [ "$AGY_MODE" -eq 0 ] && fm_hook_payload_is_foreign_host "$PAYLOAD"; then
    exit 0
  fi
  CMD=$(printf '%s' "$PAYLOAD" | jq -r '(.toolCall.args.CommandLine // .toolCall.args.command // .toolInput.command // .tool_input.command // empty)' 2>/dev/null) || exit 0
fi

[ -n "$CMD" ] || exit 0

# Strict-superset prefilter (transport only; owns zero classification
# semantics). Strip syntax bytes that the classifier joins within a shell word
# before looking for docker, so ordinary quoted or escaped fragments cannot hide
# a deniable cleanup from the policy owner. A quoting-decoder marker - a $ next
# to a single quote (ANSI-C $'...') or double quote (bash locale $"...") -
# delegates too, because the classifier decodes those and can reconstruct docker
# from bytes this substring test cannot see. This marker set is COUPLED to the
# classifier's decoder set in bin/fm-arm-command-policy.mjs: adding a new form
# the classifier decodes requires extending it here as well.
PREFILTER=$CMD
PREFILTER=${PREFILTER//\\/}
PREFILTER=${PREFILTER//\"/}
PREFILTER=${PREFILTER//\'/}
PREFILTER=${PREFILTER//$'\n'/}
PREFILTER=${PREFILTER//$'\r'/}
case "$CMD" in
  *"\$'"*|*'$"'*) ;;
  *)
    case "$PREFILTER" in
      *docker*) ;;
      *) exit 0 ;;
    esac
    ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || exit 0
FM_ROOT=${FM_ROOT_OVERRIDE:-$(CDPATH='' cd -- "$SCRIPT_DIR/.." 2>/dev/null && pwd -P)} || exit 0

POLICY="$FM_ROOT/bin/fm-docker-command-policy.mjs"
command -v node >/dev/null 2>&1 || exit 0
[ -f "$POLICY" ] || exit 0

POLICY_OUTPUT=$(node "$POLICY" --home "$FM_ROOT" --command "$CMD" 2>/dev/null) || exit 0
[ -n "$POLICY_OUTPUT" ] || exit 0

TAB=$(printf '\t')
DECISION=${POLICY_OUTPUT%%"$TAB"*}
[ "$DECISION" = "deny" ] || exit 0
REST=${POLICY_OUTPUT#*"$TAB"}
[ "$REST" != "$POLICY_OUTPUT" ] || exit 0
CODE=${REST%%"$TAB"*}
REASON=${REST#*"$TAB"}
[ -n "$CODE" ] && [ -n "$REASON" ] && [ "$REASON" != "$REST" ] || exit 0

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

DETAIL="[$CODE] $REASON"
ESCAPED=$(json_escape "$DETAIL")
if [ "$CURSOR_MODE" -eq 1 ]; then
  printf '{"permission":"deny","user_message":"%s"}\n' "$ESCAPED"
  exit 0
fi
if [ "$AGY_MODE" -eq 1 ]; then
  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg r "$DETAIL" '{decision:"deny",reason:$r}'
  else
    printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
  fi
  exit 0
fi
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$ESCAPED" >&2
[ "$CLAUDE_MODE" -eq 1 ] || printf '{"decision":"deny","reason":"%s"}\n' "$ESCAPED"
exit 2
