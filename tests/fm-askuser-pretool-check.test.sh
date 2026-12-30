#!/usr/bin/env bash
# Behavior tests for the AskUserQuestion PreToolUse guard during stand-in and
# away mode, including delegation from bin/fm-subagent-pretool-check.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-askuser-pretool-check.sh"
SUBAGENT_CHECK="$ROOT/bin/fm-subagent-pretool-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-askuser-pretool-tests)
PRIMARY="$TMP_ROOT/primary"
STATE="$PRIMARY/state"
OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"

mkdir -p "$PRIMARY/bin" "$STATE"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q
git -C "$PRIMARY" config user.name fixture
git -C "$PRIMARY" config user.email fixture@example.test
git -C "$PRIMARY" add AGENTS.md
git -C "$PRIMARY" commit -qm fixture

ASK_PAYLOAD='{"tool_name":"AskUserQuestion","tool_input":{}}'

clean_state() {
  rm -f "$STATE/.standin" "$STATE/.afk" "$STATE/.afk-contract" "$STATE/.askuser-guard.log"
}

run_check() {
  local rc=0
  : > "$OUT"
  : > "$ERR"
  printf '%s' "$ASK_PAYLOAD" \
    | env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" "$@" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  return "$rc"
}

expect_allow() {
  local label=$1 rc=0
  shift
  run_check "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$label must allow (exit 0), got exit $rc: $(cat "$ERR")"
  [ ! -s "$OUT" ] || fail "$label allow wrote stdout: $(cat "$OUT")"
  [ ! -s "$ERR" ] || fail "$label allow wrote stderr: $(cat "$ERR")"
}

expect_deny() {
  local mode_label=$1 rc=0
  shift
  run_check "$@" || rc=$?
  [ "$rc" -eq 0 ] || fail "$mode_label deny must exit 0, got $rc: $(cat "$ERR")"
  [ ! -s "$ERR" ] || fail "$mode_label deny wrote stderr: $(cat "$ERR")"
  jq -e --arg mode "$mode_label" '
    .hookSpecificOutput.hookEventName == "PreToolUse"
    and .hookSpecificOutput.permissionDecision == "deny"
    and (.hookSpecificOutput.permissionDecisionReason
      | startswith("[askuser-guard]")
        and contains("plain text")
        and contains($mode))
  ' "$OUT" >/dev/null 2>&1 \
    || fail "$mode_label deny output did not match contract: $(cat "$OUT")"
}

test_no_records_allows() {
  clean_state
  expect_allow "no records"
  pass "allows silently when no stand-in or away record is present"
}

test_active_standin_denies() {
  local future
  clean_state
  future=$(($(date +%s) + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$STATE/.standin"
  expect_deny "stand-in mode"
  pass "denies AskUserQuestion while stand-in mode is active"
}

test_expired_standin_allows_silently() {
  local now future
  clean_state
  now=$(date +%s)
  printf '{"version":1,"end_epoch":%s}\n' "$((now - 60))" > "$STATE/.standin"
  expect_allow "past end_epoch standin"
  [ ! -e "$STATE/.askuser-guard.log" ] || fail "expired standin must not log"

  future=$((now + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$STATE/.standin"
  expect_allow "FM_STANDIN_NOW past end_epoch" FM_TEST_SEAM=1 FM_STANDIN_NOW="$((future + 10))"
  [ ! -e "$STATE/.askuser-guard.log" ] || fail "seam-expired standin must not log"
  pass "allows silently when stand-in is expired"
}

test_away_afk_flag_denies() {
  clean_state
  printf 'away\n' > "$STATE/.afk"
  expect_deny "away mode"

  printf '1700000000\n' > "$STATE/.afk"
  expect_deny "away mode"
  pass "denies AskUserQuestion for away and legacy bare-epoch .afk flags"
}

test_quiet_afk_flag_allows() {
  clean_state
  printf 'quiet\n' > "$STATE/.afk"
  expect_allow "quiet .afk flag"
  pass "allows silently when .afk is in quiet mode"
}

test_away_and_quiet_contract() {
  clean_state
  cat > "$STATE/.afk-contract" <<'EOF'
version: 1
mode: away
EOF
  expect_deny "away mode"

  cat > "$STATE/.afk-contract" <<'EOF'
version: 1
mode: quiet
EOF
  expect_allow "quiet .afk-contract"
  pass "denies away .afk-contract and allows quiet .afk-contract"
}

test_crewmate_sessions_are_inert() {
  local future child="$TMP_ROOT/child" rc=0
  clean_state
  future=$(($(date +%s) + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$STATE/.standin"

  expect_allow "FM_TASK_ID set" FM_TASK_ID=x

  git -C "$PRIMARY" worktree add -q -b fixture-child "$child"
  mkdir -p "$child/bin" "$child/state"
  printf '# fixture\n' > "$child/AGENTS.md"
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$child/state/.standin"
  : > "$OUT"
  : > "$ERR"
  printf '%s' "$ASK_PAYLOAD" \
    | FM_ROOT_OVERRIDE="$child" FM_HOME="$child" FM_STATE_OVERRIDE="$child/state" \
      "$CHECK" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "linked task worktree must allow, got exit $rc"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "linked task worktree wrote output"
  pass "crewmate sessions (FM_TASK_ID and linked task worktree) are inert"
}

test_other_home_records_do_not_leak() {
  local other="$TMP_ROOT/other" future
  clean_state
  mkdir -p "$other/state"
  future=$(($(date +%s) + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$other/state/.standin"
  printf 'away\n' > "$other/state/.afk"
  expect_allow "other home active records"
  pass "records in another home's state dir do not affect this home"
}

test_unreadable_standin_allows_and_logs() {
  local lines
  clean_state
  printf 'not json\n' > "$STATE/.standin"
  expect_allow "unreadable .standin"
  [ -f "$STATE/.askuser-guard.log" ] || fail "unreadable .standin must write .askuser-guard.log"
  lines=$(wc -l < "$STATE/.askuser-guard.log" | tr -d ' ')
  [ "$lines" -eq 1 ] || fail "expected 1 log line, got $lines"
  grep -q 'allow:' "$STATE/.askuser-guard.log" || fail "log line missing 'allow:': $(cat "$STATE/.askuser-guard.log")"
  pass "unreadable .standin allows and logs to .askuser-guard.log"
}

test_subagent_check_delegates_askuser_and_preserves_other_tools() {
  local future rc=0
  clean_state
  future=$(($(date +%s) + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$STATE/.standin"

  : > "$OUT"; : > "$ERR"
  printf '%s' "$ASK_PAYLOAD" \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$SUBAGENT_CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "delegated AskUserQuestion deny must exit 0, got $rc"
  [ ! -s "$ERR" ] || fail "delegated AskUserQuestion deny wrote stderr: $(cat "$ERR")"
  jq -e '.hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | contains("stand-in mode"))' "$OUT" >/dev/null 2>&1 \
    || fail "delegated AskUserQuestion deny output mismatch: $(cat "$OUT")"

  rc=0; : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$SUBAGENT_CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "non-AskUserQuestion Bash must allow, got exit $rc"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "Bash allow wrote output"

  rc=0; : > "$OUT"; : > "$ERR"
  printf '%s' '{"tool_name":"Agent","tool_input":{"prompt":"go"}}' \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      "$SUBAGENT_CHECK" --claude > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 2 ] || fail "Agent through fm-subagent-pretool-check.sh must still deny with exit 2, got $rc"
  [ ! -s "$OUT" ] || fail "Agent deny wrote stdout"
  pass "fm-subagent-pretool-check.sh delegates AskUserQuestion and leaves other tools unchanged"
}

test_registered_hook_denies_through_settings() {
  local cmd future rc=0
  clean_state
  future=$(($(date +%s) + 3600))
  printf '{"version":1,"end_epoch":%s}\n' "$future" > "$STATE/.standin"

  cmd=$(jq -r '.hooks.PreToolUse[] | select(.matcher == ".*") | .hooks[0].command' "$ROOT/.claude/settings.json")
  [ -n "$cmd" ] || fail "missing .* PreToolUse hook in .claude/settings.json"

  : > "$OUT"; : > "$ERR"
  printf '%s' "$ASK_PAYLOAD" \
    | env -u FM_TASK_ID -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME \
      CLAUDE_PROJECT_DIR="$ROOT" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      bash -c "$cmd" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "registered hook deny must exit 0, got $rc"
  jq -e '.hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | contains("stand-in mode"))' "$OUT" >/dev/null 2>&1 \
    || fail "registered hook did not emit deny decision: $(cat "$OUT")"

  rc=0; : > "$OUT"; : > "$ERR"
  printf '%s' "$ASK_PAYLOAD" \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME \
      FM_TASK_ID=x CLAUDE_PROJECT_DIR="$ROOT" FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STATE_OVERRIDE="$STATE" \
      bash -c "$cmd" > "$OUT" 2> "$ERR" || rc=$?
  [ "$rc" -eq 0 ] || fail "registered hook with FM_TASK_ID must exit 0, got $rc"
  [ ! -s "$OUT" ] && [ ! -s "$ERR" ] || fail "registered hook with FM_TASK_ID wrote output"
  pass "registered PreToolUse hook denies AskUserQuestion during stand-in and allows under FM_TASK_ID"
}

test_no_records_allows
test_active_standin_denies
test_expired_standin_allows_silently
test_away_afk_flag_denies
test_quiet_afk_flag_allows
test_away_and_quiet_contract
test_crewmate_sessions_are_inert
test_other_home_records_do_not_leak
test_unreadable_standin_allows_and_logs
test_subagent_check_delegates_askuser_and_preserves_other_tools
test_registered_hook_denies_through_settings
