#!/usr/bin/env bash
# Behavior tests for token-rate, progress, and repetition logging.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot)
HOME_DIR="$TMP/home"
STATE="$HOME_DIR/state"
CONFIG="$HOME_DIR/config"
CLAUDE_ROOT="$TMP/claude-projects"
PI_ROOT="$TMP/pi-sessions"
mkdir -p "$STATE" "$CONFIG" "$CLAUDE_ROOT" "$PI_ROOT"

# 1. Git worktree for Claude task
WT_CLAUDE="$TMP/wt-claude"
git init -q -b main "$WT_CLAUDE"
git -C "$WT_CLAUDE" config user.email "test@example.com"
git -C "$WT_CLAUDE" config user.name "Test"
printf 'base\n' > "$WT_CLAUDE/file.txt"
git -C "$WT_CLAUDE" add file.txt
git -C "$WT_CLAUDE" commit -q -m "initial"

cat > "$STATE/task-claude.meta" <<EOF
window=default:w1:p1
worktree=$WT_CLAUDE
harness=claude
model=claude-opus-4-6
kind=ship
spawn_gen=gen-claude-1
EOF
printf 'working [at=1000]: started\n' > "$STATE/task-claude.status"

CLAUDE_SLUG=$(printf '%s' "$WT_CLAUDE" | tr '/' '-')
mkdir -p "$CLAUDE_ROOT/$CLAUDE_SLUG"
CLAUDE_TRANSCRIPT="$CLAUDE_ROOT/$CLAUDE_SLUG/sess-1.jsonl"
cat > "$CLAUDE_TRANSCRIPT" <<'EOF'
{"type":"assistant","timestamp":"2026-11-30T10:00:00Z","message":{"id":"msg-1","usage":{"input_tokens":1000,"output_tokens":200,"cache_read_input_tokens":50,"cache_creation_input_tokens":10},"content":[{"type":"thinking","thinking":"plan"}]}}
{"type":"assistant","timestamp":"2026-11-30T10:00:01Z","message":{"id":"msg-1","usage":{"input_tokens":1000,"output_tokens":200,"cache_read_input_tokens":50,"cache_creation_input_tokens":10},"content":[{"type":"text","text":"working"}]}}
EOF

# 2. Pi task with repeated commands and tool errors
WT_PI="$TMP/wt-pi"
mkdir -p "$WT_PI"
cat > "$STATE/task-pi.meta" <<EOF
window=default:w1:p2
worktree=$WT_PI
harness=pi
model=deepseek-v4.1-flash
kind=ship
spawn_gen=gen-pi-1
EOF

PI_SLUG="--$(printf '%s' "${WT_PI#/}" | tr '/' '-')--"
mkdir -p "$PI_ROOT/$PI_SLUG"
PI_SESSION="$PI_ROOT/$PI_SLUG/2026-11-30T10-00-00Z_abc.jsonl"
{
  for i in 1 2 3 4 5; do
    printf '{"type":"message","id":"a%s","timestamp":"2026-11-30T10:0%s:00Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"c%s","name":"bash","arguments":{"command":"pytest -q"}}],"usage":{"input":100,"output":20,"cacheRead":0,"cacheWrite":0,"totalTokens":120,"cost":{"total":0.001}}}}\n' "$i" "$i" "$i"
    printf '{"type":"message","id":"r%s","timestamp":"2026-11-30T10:0%s:05Z","message":{"role":"toolResult","toolCallId":"c%s","toolName":"bash","isError":true,"content":[{"type":"text","text":"exit code 1"}]}}\n' "$i" "$i" "$i"
  done
} > "$PI_SESSION"

# 3. Agy task (no readable usage source -> must be unmeasured, never 0)
WT_AGY="$TMP/wt-agy"
mkdir -p "$WT_AGY"
cat > "$STATE/task-agy.meta" <<EOF
window=default:w1:p3
worktree=$WT_AGY
harness=agy
model=gemini-4-hydrogen-medium
kind=ship
spawn_gen=gen-agy-1
EOF

# 4. Codex task backed by LiteLLM spend log
WT_CODEX="$TMP/wt-codex"
mkdir -p "$WT_CODEX"
cat > "$STATE/task-codex.meta" <<EOF
window=default:w1:p4
worktree=$WT_CODEX
harness=codex
model=gpt-5.4
kind=ship
spawn_gen=gen-codex-1
EOF

LITELLM_LOG="$TMP/litellm-spend.jsonl"
cat > "$LITELLM_LOG" <<'EOF'
{"task":"task-codex","prompt_tokens":2500,"completion_tokens":450,"spend":0.012}
{"task":"other-task","prompt_tokens":9999,"completion_tokens":999,"spend":0.99}
EOF

# 5. Secondmate meta (must be excluded from task sampling)
cat > "$STATE/sm-one.meta" <<EOF
window=default:w2:p1
worktree=$TMP/sm-home
harness=pi
kind=secondmate
spawn_gen=gen-sm-1
EOF

cat > "$CONFIG/token-rate.json" <<EOF
{
  "logging": true,
  "sample_interval_seconds": 300,
  "window_seconds": 600,
  "repetition": {
    "window_seconds": 900,
    "repeat_limit": 5
  },
  "litellm_spend_log": "$LITELLM_LOG"
}
EOF

T0=1796033100  # 2026-11-30T10:05:00Z (within 15 min of 10:01..10:05)
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T0"

[ -s "$STATE/token-rate.jsonl" ] || fail "token-rate.jsonl was not written"

# Advance Claude transcript, git commit, and status line, then sample 5 min later
cat >> "$CLAUDE_TRANSCRIPT" <<'EOF'
{"type":"assistant","timestamp":"2026-11-30T10:08:00Z","message":{"id":"msg-2","usage":{"input_tokens":3000,"output_tokens":600,"cache_read_input_tokens":300,"cache_creation_input_tokens":40},"content":[{"type":"text","text":"second"}]}}
{"type":"assistant","timestamp":"2026-11-30T10:08:01Z","message":{"id":"msg-2","usage":{"input_tokens":3000,"output_tokens":600,"cache_read_input_tokens":300,"cache_creation_input_tokens":40},"content":[{"type":"tool_use","id":"tool-1","name":"bash","input":{"command":"pytest -q"}}]}}
EOF
printf 'changed\n' >> "$WT_CLAUDE/file.txt"
git -C "$WT_CLAUDE" add file.txt
git -C "$WT_CLAUDE" commit -q -m "progress commit"
printf 'done [at=1300]: tests pass\n' >> "$STATE/task-claude.status"

T1=$((T0 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T1"

# Verify parsed records
python3 - "$STATE/token-rate.jsonl" <<'PY' || fail "sample assertions failed"
import json
import sys

rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert all(r["task"] != "sm-one" for r in rows), "secondmate must be excluded"

claude_rows = [r for r in rows if r["task"] == "task-claude"]
assert len(claude_rows) == 2
c0, c1 = claude_rows
assert c0["usage"]["status"] == "measured"
assert c0["usage"]["source"] == "claude-transcript"
assert c0["usage"]["input_tokens"] == 1000
assert c0["usage"]["output_tokens"] == 200
assert c0["usage"]["cache_read_tokens"] == 50
assert c0["usage"]["cache_creation_tokens"] == 10
assert c0["usage"]["total_tokens"] == 1200
assert c0["usage"]["total_tokens_including_cache"] == 1260
assert c0["rate"]["input_per_window"] is None
assert c0["rate"]["total_including_cache_per_window"] is None
assert c0["progress"]["new_commits"] is None
assert c0["progress"]["status_delta_lines"] is None
assert c0["progress"]["test_changed"] is None
assert c0["progress"]["made_progress"] is None

assert c1["usage"]["input_tokens"] == 4000
assert c1["usage"]["output_tokens"] == 800
assert c1["usage"]["cache_read_tokens"] == 350
assert c1["usage"]["cache_creation_tokens"] == 50
assert c1["usage"]["total_tokens"] == 4800
assert c1["usage"]["total_tokens_including_cache"] == 5200
assert c1["rate"]["input_per_window"] == 6000.0
assert c1["rate"]["output_per_window"] == 1200.0
assert c1["rate"]["cache_read_per_window"] == 600.0
assert c1["rate"]["cache_creation_per_window"] == 80.0
assert c1["rate"]["total_per_window"] == 7200.0
assert c1["rate"]["total_including_cache_per_window"] == 7880.0
assert c1["rate"]["delta_cache_read"] == 300
assert c1["rate"]["delta_cache_creation"] == 40
assert c1["rate"]["delta_total_including_cache"] == 3940
assert c1["progress"]["new_commits"] == 1
assert c1["progress"]["status_delta_lines"] == 1
assert c1["progress"]["test_result"] == "passed"
assert c1["progress"]["test_changed"] is True
assert c1["progress"]["made_progress"] is True

pi_rows = [r for r in rows if r["task"] == "task-pi"]
assert len(pi_rows) == 2
p0 = pi_rows[0]
assert p0["usage"]["status"] == "measured"
assert p0["usage"]["source"] == "pi-session"
assert p0["usage"]["input_tokens"] == 500
assert p0["usage"]["output_tokens"] == 100
assert p0["usage"]["total_tokens_including_cache"] == 600
assert p0["progress"]["made_progress"] is None
assert p0["repetition"]["has_repetition"] is True
assert p0["repetition"]["repeated_commands"][0]["count"] == 5
assert p0["repetition"]["repeated_errors"][0]["count"] == 5

agy_rows = [r for r in rows if r["task"] == "task-agy"]
assert len(agy_rows) == 2
for a in agy_rows:
    assert a["usage"]["status"] == "unmeasured"
    assert a["usage"]["input_tokens"] is None
    assert a["usage"]["output_tokens"] is None
    assert a["usage"]["total_tokens"] is None
    assert a["usage"]["total_tokens_including_cache"] is None
    assert a["rate"]["input_per_window"] is None
    assert a["rate"]["cache_read_per_window"] is None
    assert a["rate"]["total_including_cache_per_window"] is None
assert agy_rows[0]["progress"]["made_progress"] is None

codex_rows = [r for r in rows if r["task"] == "task-codex"]
assert codex_rows[0]["usage"]["status"] == "measured"
assert codex_rows[0]["usage"]["source"] == "litellm-spend-log"
assert codex_rows[0]["usage"]["input_tokens"] == 2500
assert codex_rows[0]["usage"]["output_tokens"] == 450
assert codex_rows[0]["usage"]["total_tokens"] == 2950
assert codex_rows[0]["usage"]["total_tokens_including_cache"] == 2950
assert codex_rows[0]["rate"]["total_including_cache_per_window"] is None
PY
pass "Claude, Pi, LiteLLM, unmeasured agy, progress, and repetition logging verified"

# 6. Verify repeated content-block lines for the same message do not
# double-count usage across samples, and old repetitions expire
cat >> "$CLAUDE_TRANSCRIPT" <<'EOF'
{"type":"assistant","timestamp":"2026-11-30T10:10:00Z","message":{"id":"msg-2","usage":{"input_tokens":3000,"output_tokens":600,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"content":[{"type":"text","text":"still working"}]}}
EOF
T2=$((T0 + 1200))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T2"

python3 - "$STATE/token-rate.jsonl" <<'PY' || fail "repetition window and dedupe assertions failed"
import json
import sys

rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
pi_rows = [r for r in rows if r["task"] == "task-pi"]
assert pi_rows[-1]["repetition"]["has_repetition"] is False
claude_rows = [r for r in rows if r["task"] == "task-claude"]
assert claude_rows[-1]["usage"]["input_tokens"] == 4000
assert claude_rows[-1]["usage"]["output_tokens"] == 800
assert claude_rows[-1]["usage"]["cache_read_tokens"] == 350
assert claude_rows[-1]["usage"]["cache_creation_tokens"] == 50
assert claude_rows[-1]["usage"]["total_tokens_including_cache"] == 5200
assert claude_rows[-1]["rate"]["total_including_cache_per_window"] == 0.0
assert claude_rows[-1]["progress"]["made_progress"] is False
PY
pass "Repetition window expiry and repeated-message dedupe verified"

# 7. Verify a transcript change records a baseline without resetting cumulative counters
CLAUDE_TRANSCRIPT_2="$CLAUDE_ROOT/$CLAUDE_SLUG/sess-2.jsonl"
rm -f "$CLAUDE_TRANSCRIPT"
cat > "$CLAUDE_TRANSCRIPT_2" <<'EOF'
{"type":"assistant","timestamp":"2026-11-30T10:20:00Z","message":{"id":"msg-3","usage":{"input_tokens":500,"output_tokens":100,"cache_read_input_tokens":20,"cache_creation_input_tokens":5},"content":[{"type":"text","text":"new session"}]}}
EOF
T3=$((T2 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T3"

T4=$((T3 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T4"

python3 - "$STATE/token-rate.jsonl" <<'PY' || fail "transcript-change baseline assertions failed"
import json
import sys

rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
claude_rows = [r for r in rows if r["task"] == "task-claude"]
changed, settled = claude_rows[-2], claude_rows[-1]
assert changed["usage"]["input_tokens"] == 4500
assert changed["usage"]["output_tokens"] == 900
assert changed["usage"]["cache_read_tokens"] == 370
assert changed["usage"]["cache_creation_tokens"] == 55
assert changed["usage"]["total_tokens"] == 5400
assert changed["usage"]["total_tokens_including_cache"] == 5825
assert changed["rate"]["input_per_window"] is None
assert changed["rate"]["total_including_cache_per_window"] is None
assert changed["progress"]["new_commits"] is None
assert changed["progress"]["status_delta_lines"] is None
assert changed["progress"]["test_changed"] is None
assert changed["progress"]["made_progress"] is None
assert settled["usage"]["input_tokens"] == 4500
assert settled["rate"]["input_per_window"] == 0.0
assert settled["rate"]["total_including_cache_per_window"] == 0.0
assert settled["progress"]["made_progress"] is False
PY
pass "Transcript-change baseline and cumulative counters verified"

# 8. Verify the token-rate log rotates instead of growing without bound
python3 - "$STATE/token-rate.jsonl" <<'PY'
import sys

with open(sys.argv[1], "wb") as fh:
    fh.truncate(40 * 1024 * 1024)
PY
T5=$((T4 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T5"
[ -s "$STATE/token-rate.jsonl.1" ] || fail "oversized token-rate.jsonl was not rotated"
[ -s "$STATE/token-rate.jsonl" ] || fail "token-rate.jsonl was not recreated after rotation"
pass "Token-rate log rotation verified"

# 9. Verify an oversized transcript line does not stall incremental reading
WT_OVERSIZED="$TMP/wt-oversized"
mkdir -p "$WT_OVERSIZED"
cat > "$STATE/task-oversized.meta" <<EOF
window=default:w1:p9
worktree=$WT_OVERSIZED
harness=claude
model=claude-opus-4-6
kind=ship
spawn_gen=gen-oversized-1
EOF
OVERSIZED_SLUG=$(printf '%s' "$WT_OVERSIZED" | tr '/' '-')
mkdir -p "$CLAUDE_ROOT/$OVERSIZED_SLUG"
OVERSIZED_TRANSCRIPT="$CLAUDE_ROOT/$OVERSIZED_SLUG/sess-big.jsonl"
python3 - "$OVERSIZED_TRANSCRIPT" <<'PY'
import sys

with open(sys.argv[1], "wb") as fh:
    fh.write(b"x" * (3 * 1024 * 1024))
    fh.write(b"\n")
    fh.write(b'{"type":"assistant","timestamp":"2026-11-30T10:30:00Z","message":{"id":"msg-big","usage":{"input_tokens":111,"output_tokens":22,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"content":[]}}\n')
PY
T6=$((T5 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T6"
T7=$((T6 + 300))
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
python3 "$ROOT/bin/fm-token-rate-sample.py" --state-dir "$STATE" --config-dir "$CONFIG" --now "$T7"

python3 - "$STATE/token-rate.jsonl" <<'PY' || fail "oversized transcript line stalled incremental reading"
import json
import sys

rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
oversized_rows = [r for r in rows if r["task"] == "task-oversized"]
assert len(oversized_rows) == 2
for r in oversized_rows:
    assert r["usage"]["status"] == "measured"
    assert r["usage"]["input_tokens"] == 111
    assert r["usage"]["output_tokens"] == 22
PY
pass "Oversized transcript line skipped without stalling"

# 10. Verify fm_token_rate_tick never emits wakes and logging:false is respected
# shellcheck source=bin/fm-token-rate-lib.sh
. "$ROOT/bin/fm-token-rate-lib.sh"
FM_CLAUDE_TRANSCRIPT_ROOT="$CLAUDE_ROOT" \
FM_PI_SESSION_ROOT="$PI_ROOT" \
fm_token_rate_tick "$STATE" "$CONFIG" "$ROOT/bin"
[ ! -e "$STATE/.wake-queue" ] || fail "fm_token_rate_tick must never emit wakes"

printf '{"logging":false}\n' > "$CONFIG/token-rate.json"
lines_before=$(wc -l < "$STATE/token-rate.jsonl")
fm_token_rate_tick "$STATE" "$CONFIG" "$ROOT/bin"
lines_after=$(wc -l < "$STATE/token-rate.jsonl")
[ "$lines_before" -eq "$lines_after" ] || fail "logging:false must not append records"
pass "fm_token_rate_tick emits no wakes and honors logging:false"
