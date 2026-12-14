#!/usr/bin/env bash
# Opt-in credentialed live guard for the working-ledger hook events
# (bin/fm-working-ledger.sh hook claude). Proves against the real installed
# Claude Code that PreCompact fires with a `trigger` for a submitted /compact,
# that SessionEnd fires with `reason=clear` before SessionStart source=clear,
# and that a child detached by a SessionEnd hook survives /quit.
# The project is an isolated temp directory; no live home or session is touched.
# Refresh the dated record in docs/verification/supervision.md by running:
#   FM_WORKING_LEDGER_LIVE_E2E=1 bash tests/fm-working-ledger-live-e2e.test.sh
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_WORKING_LEDGER_LIVE_E2E claude tmux

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-ledger-live.XXXXXX")
SESSION="fmledgerlive$$"
trap 'tmux kill-session -t "$SESSION" 2>/dev/null || true; rm -rf "$LAB"' EXIT
CLAUDE_VERSION=$(claude --version 2>/dev/null || printf 'unknown')
EVENTS="$LAB/events.log"
mkdir -p "$LAB/project/.claude"

cat > "$LAB/project/.claude/hook.sh" <<SH
#!/usr/bin/env bash
P=\$(cat)
printf '%s\n' "\$P" | jq -c '{e: .hook_event_name, trigger: (.trigger // null), reason: (.reason // null), source: (.source // null)}' >> "$EVENTS"
if [ "\$(printf '%s' "\$P" | jq -r .hook_event_name)" = SessionEnd ]; then
  # Detach exactly as bin/fm-working-ledger.sh does: own process group, stdio detached.
  set -m
  nohup bash -c 'sleep 4; echo survived > "\$1"' _ "$LAB/survivor" >/dev/null 2>&1 </dev/null &
fi
exit 0
SH
chmod +x "$LAB/project/.claude/hook.sh"
HOOK="\"$LAB/project/.claude/hook.sh\""
cat > "$LAB/project/.claude/settings.json" <<JSON
{"hooks":{
  "PreCompact":[{"hooks":[{"type":"command","command":$(printf '%s' "$HOOK" | jq -Rs .)}]}],
  "SessionEnd":[{"hooks":[{"type":"command","command":$(printf '%s' "$HOOK" | jq -Rs .)}]}],
  "SessionStart":[{"hooks":[{"type":"command","command":$(printf '%s' "$HOOK" | jq -Rs .)}]}]
}}
JSON

pane() { tmux capture-pane -t "$SESSION" -p 2>/dev/null; }
submit() { tmux send-keys -t "$SESSION" -l "$1"; sleep 0.5; tmux send-keys -t "$SESSION" Enter; }
wait_event() {  # <jq-filter> <seconds>
  local i=0
  while [ "$i" -lt "$2" ]; do
    jq -e "$1" "$EVENTS" >/dev/null 2>&1 && return 0
    sleep 1; i=$((i + 1))
  done
  return 1
}

# Honour the home's config/claude-bin (a gateway wrapper) so auth matches the primary.
CLAUDE_BIN=${FM_WORKING_LEDGER_LIVE_CLAUDE_BIN:-}
if [ -z "$CLAUDE_BIN" ] && [ -f "${FM_HOME:-$HOME/firstmate}/config/claude-bin" ]; then CLAUDE_BIN=$(head -n 1 "${FM_HOME:-$HOME/firstmate}/config/claude-bin"); fi
[ -n "$CLAUDE_BIN" ] && [ -x "$CLAUDE_BIN" ] || CLAUDE_BIN=claude
tmux new-session -d -s "$SESSION" -x 200 -y 50 -c "$LAB/project" "$CLAUDE_BIN --model haiku"
i=0
while [ "$i" -lt 30 ]; do
  if pane | grep -q 'Yes, I trust this folder'; then tmux send-keys -t "$SESSION" Down; sleep 0.3; tmux send-keys -t "$SESSION" Enter; sleep 2; fi
  jq -e 'select(.e=="SessionStart")' "$EVENTS" >/dev/null 2>&1 && break
  sleep 1; i=$((i + 1))
done
wait_event 'select(.e=="SessionStart")' 30 || fail "claude $CLAUDE_VERSION never fired SessionStart (pane: $(pane | tail -5))"

submit 'Reply with the single word ok.'
sleep 15
# L1: /compact -> PreCompact with a trigger, then SessionStart source=compact.
submit '/compact'
wait_event 'select(.e=="PreCompact" and .trigger=="manual")' 90 \
  || fail "claude $CLAUDE_VERSION: PreCompact with trigger=manual was not recorded after /compact"
wait_event 'select(.e=="SessionStart" and .source=="compact")' 60 \
  || fail "claude $CLAUDE_VERSION: SessionStart source=compact did not follow PreCompact"

# L2: /clear -> SessionEnd reason=clear before SessionStart source=clear.
submit '/clear'
wait_event 'select(.e=="SessionStart" and .source=="clear")' 60 \
  || fail "claude $CLAUDE_VERSION: SessionStart source=clear was not recorded after /clear"
end_line=$(grep -n '"e":"SessionEnd".*"reason":"clear"' "$EVENTS" | head -1 | cut -d: -f1)
start_line=$(grep -n '"source":"clear"' "$EVENTS" | head -1 | cut -d: -f1)
[ -n "$end_line" ] || fail "claude $CLAUDE_VERSION: SessionEnd reason=clear was not recorded"
[ "$end_line" -lt "$start_line" ] || fail "claude $CLAUDE_VERSION: SessionEnd did not precede SessionStart on /clear"

# L3: a child detached by SessionEnd survives /quit.
rm -f "$LAB/survivor"
submit '/exit'
i=0
while [ "$i" -lt 20 ] && [ ! -f "$LAB/survivor" ]; do sleep 1; i=$((i + 1)); done
[ -f "$LAB/survivor" ] || fail "claude $CLAUDE_VERSION: the SessionEnd-detached child did not survive exit"

printf 'ok - working-ledger live hooks: PreCompact(manual), SessionEnd(clear) before SessionStart(clear), detached child survives exit (claude %s)\n' "$CLAUDE_VERSION"
