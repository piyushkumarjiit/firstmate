#!/usr/bin/env bash
# Behavior tests for bin/fm-working-ledger.sh (PR 1: writer, Stop cadence,
# scrubber, mirror export consumption, fail-closed engine handling, atomic
# owner-only state files).
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LEDGER_BIN="$ROOT/bin/fm-working-ledger.sh"
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-working-ledger)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
trap fm_test_cleanup EXIT
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE CLAUDE_PROJECT_DIR FM_SUPERVISION_ENGINE_CLAUDE_BIN

PRIMARY_ROOT="$TMP_ROOT/primary"
mkdir -p "$PRIMARY_ROOT"
git init -q "$PRIMARY_ROOT"
: > "$PRIMARY_ROOT/AGENTS.md"
ln -s "$ROOT/bin" "$PRIMARY_ROOT/bin"

TODAY=$(date -u '+%Y-%m-%d')
OLD_DATE=$(python3 -I -c 'import datetime; print((datetime.date.today() - datetime.timedelta(days=5)).isoformat())')

make_home() {  # <name> [config content]
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  if [ "$#" -ge 2 ]; then
    printf '%s\n' "$2" > "$home/config/working-ledger"
  fi
  printf '%s\n' "$home"
}

as_session() {  # <home> <script>
  FM_HOME="$1" PRIMARY_ROOT="$PRIMARY_ROOT" LEDGER_BIN="$LEDGER_BIN" "$FAKE_CLAUDE" -c \
    'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; '"$2"
}

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# Write a stub Claude executable that logs stdin/argv and outputs canned JSON.
make_stub() {  # <path> <response-text> [extra-script]
  local path=$1 resp=$2 extra=${3:-}
  cat > "$path" <<EOF
#!/usr/bin/env bash
set -u
LOG_DIR="\$(dirname "\$0")"
printf '%s\n' "\$*" > "\$LOG_DIR/last.argv"
cat > "\$LOG_DIR/last.stdin"
if [ -f "\$LOG_DIR/calls" ]; then
  n=\$(cat "\$LOG_DIR/calls")
else
  n=0
fi
printf '%s\n' "\$((n + 1))" > "\$LOG_DIR/calls"
$extra
jq -cn --arg r "$resp" '{
  type: "result",
  subtype: "success",
  is_error: false,
  result: \$r,
  total_cost_usd: 0.0025,
  num_turns: 1,
  usage: {
    input_tokens: 1200,
    cache_read_input_tokens: 0,
    cache_creation_input_tokens: 0,
    output_tokens: 180
  }
}'
EOF
  chmod +x "$path"
}

SAMPLE_LEDGER="## Active Focus
- [${TODAY}] fm-demo: active task in flight.

## Recent Decisions & Rejections
- [${TODAY}] Chose deterministic prune - prevents stale resurrection.

## Open Threads
- [${TODAY}] Check trial cost daily.

## Pending Stow Candidates
- [${TODAY}] (learnings.md) Test stub writes canned JSON."

write_mirror_entries() {  # <home> <start-seq> <entries: tag|key|text ...>
  local home=$1 seq=$2
  shift 2
  local now
  now=$(date +%s)
  local item tag key text
  for item in "$@"; do
    tag="${item%%|*}"
    local rest="${item#*|}"
    key="${rest%%|*}"
    text="${rest#*|}"
    jq -cn --argjson seq "$seq" --argjson epoch "$now" --arg key "$key" --arg tag "$tag" --arg text "$text" \
      '{seq: $seq, epoch: $epoch, key: $key, id: ("id-" + ($seq | tostring)), tag: $tag, text: $text}'
    seq=$((seq + 1))
  done >> "$home/state/.host-mirror.jsonl"
}

wait_for_file() {  # <path> <max-tenths>
  local path=$1 max=$2 i=0
  while [ "$i" -lt "$max" ]; do
    [ -f "$path" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_t1_inert_when_config_absent() {
  local home stub_dir stub out
  home=$(make_home t1-off)
  stub_dir="$TMP_ROOT/t1-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 1 "captain|s1|one" "captain|s1|two" "captain|s1|three"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" \
    "$LEDGER_BIN" update) || fail "update with config absent must exit 0"
  assert_equals "skipped:off" "$out" "update without config must report skipped:off"
  as_session "$home" '
    printf "{\"hook_event_name\":\"Stop\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' > "$home/hook.out" 2>&1 || fail "hook with config absent must exit 0"
  assert_equals "" "$(cat "$home/hook.out")" "hook without config must print nothing"
  [ ! -e "$home/state/working-ledger.md" ] || fail "must not create ledger when off"
  [ ! -e "$home/state/.working-ledger-cursor" ] || fail "must not create cursor when off"
  [ ! -e "$stub_dir/calls" ] || fail "stub must not be called when off"
  assert_equals "ABSENT" "$(FM_HOME="$home" "$LEDGER_BIN" show)" "show must print ABSENT"
  pass "T1: hook and update are inert when config/working-ledger is absent"
}

test_t2_t3_t4_captain_cadence_and_detach() {
  local home stub_dir stub
  home=$(make_home t2-t3 "")
  stub_dir="$TMP_ROOT/t2-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"

  # T2: 2 captain entries + 4 main entries (< default every-captain-turns=3) -> no call.
  write_mirror_entries "$home" 1 \
    "captain|s1|c1" "main|s1|m1" "main|s1|m2" \
    "captain|s1|c2" "main|s1|m3" "main|s1|m4"
  as_session "$home" '
    printf "{\"hook_event_name\":\"Stop\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' || fail "hook failed"
  [ ! -e "$stub_dir/calls" ] || fail "2 captain entries must not trigger default cadence=3"
  [ ! -e "$home/state/.working-ledger-cursor" ] || fail "cursor must remain absent"

  # T3: 3rd captain entry triggers detached update and writes mode 0600 ledger + cursor.
  write_mirror_entries "$home" 7 "captain|s1|c3"
  as_session "$home" '
    printf "{\"hook_event_name\":\"Stop\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' > "$home/hook3.out" || fail "hook failed on 3rd captain entry"
  assert_equals "" "$(cat "$home/hook3.out")" "Stop hook must print nothing"
  wait_for_file "$home/state/.working-ledger-cursor" 100 || fail "detached update did not finish"
  assert_equals "1" "$(cat "$stub_dir/calls")" "stub must be called once"
  assert_equals "600" "$(mode_of "$home/state/working-ledger.md")" "ledger must be mode 0600"
  assert_contains "$(cat "$home/state/working-ledger.md")" "<!-- working-ledger:" "ledger must start with script comment"
  assert_contains "$(cat "$home/state/working-ledger.md")" "cursor: 7" "ledger must record cursor 7"
  assert_equals "7" "$(cut -f1 "$home/state/.working-ledger-cursor")" "cursor file must record 7"
  assert_contains "$(cat "$stub_dir/last.argv")" "--permission-mode dontAsk" "engine must pass --permission-mode dontAsk"
  assert_contains "$(cat "$stub_dir/last.argv")" "--safe-mode" "engine must pass --safe-mode"
  assert_contains "$(cat "$stub_dir/last.stdin")" "c3" "dialog must be delivered on stdin"

  # T5: no new entries -> unchanged, stub not called again.
  local out5
  out5=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "unchanged" "$out5" "update with no new entries must report unchanged"
  assert_equals "1" "$(cat "$stub_dir/calls")" "stub must not be called when unchanged"

  # T4: detach timing with slow stub (sleep 5s, hook returns < 3s).
  local home4 stub4_dir stub4 t0 t1
  home4=$(make_home t4-detach "every-captain-turns=1")
  stub4_dir="$TMP_ROOT/t4-stub"; mkdir -p "$stub4_dir"
  stub4="$stub4_dir/claude"
  make_stub "$stub4" "$SAMPLE_LEDGER" "sleep 5"
  write_mirror_entries "$home4" 1 "captain|s1|slow turn"
  t0=$(date +%s)
  as_session "$home4" '
    printf "{\"hook_event_name\":\"Stop\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub4"'" "$LEDGER_BIN" hook claude
  ' > "$home4/hook.out" || fail "slow-stub hook failed"
  t1=$(date +%s)
  assert_equals "" "$(cat "$home4/hook.out")" "slow-stub hook must print nothing"
  [ $((t1 - t0)) -lt 3 ] || fail "hook blocked for $((t1 - t0))s instead of detaching"
  wait_for_file "$home4/state/.working-ledger-cursor" 150 || fail "detached slow update did not finish"

  pass "T2-T5: captain-turn cadence, detach timing, mode 0600, and unchanged skip work"
}

test_t6_cross_session_read() {
  local home stub_dir stub
  home=$(make_home t6-cross "")
  stub_dir="$TMP_ROOT/t6-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 1 "captain|key-one|alpha from session one" "captain|key-two|beta from session two"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  assert_contains "$(cat "$stub_dir/last.stdin")" "alpha from session one" "must include session one"
  assert_contains "$(cat "$stub_dir/last.stdin")" "beta from session two" "must include session two"
  pass "T6: update reads entries across multiple main-session keys"
}

test_t7_t8_scrubber_and_archive_redaction() {
  local sample out
  sample='gh=ghp_123456789012345678901234567890
sk=sk-ant-api03-abcdefghijklmnop1234
ya=ya29.a0AfH6SMBx1234567890abcdef
xai=xai-1234567890abcdefghijkl
gsk=gsk_1234567890abcdefghijkl
stripe=sk_live_1234567890abcdef
sbp=sbp_1234567890abcdefghijkl
pypi=pypi-1234567890abcdefghijkl
json={"api_key": "supersecretvalue123"}
quoted=PASSWORD="my secret pass phrase"
url_cred=https://alice:hunter2secret@example.com/repo
auth=Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U
sha40=77bc15ca84fee5b9ab066a1ed82f3303b008901a
sha64=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
pr_url=https://github.com/piyushkumarjiit/CI_Platform/pull/123
proj_path=/home/agentic/firstmate/projects/CI_Platform/src/index1
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
truncated-before-end'

  out=$(printf '%s\n' "$sample" | "$LEDGER_BIN" scrub) || fail "scrub failed"
  for secret in \
    "ghp_123456789012345678901234567890" \
    "sk-ant-api03-abcdefghijklmnop1234" \
    "ya29.a0AfH6SMBx1234567890abcdef" \
    "xai-1234567890abcdefghijkl" \
    "gsk_1234567890abcdefghijkl" \
    "sk_live_1234567890abcdef" \
    "sbp_1234567890abcdefghijkl" \
    "pypi-1234567890abcdefghijkl" \
    "supersecretvalue123" \
    "my secret pass phrase" \
    "hunter2secret" \
    "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" \
    "b3BlbnNzaC1rZXktdjEAAAAABG5vbmU"; do
    if printf '%s\n' "$out" | grep -qF "$secret"; then
      fail "scrub leaked secret: $secret"
    fi
  done
  assert_contains "$out" "[REDACTED]" "scrub must emit [REDACTED]"
  assert_contains "$out" "77bc15ca84fee5b9ab066a1ed82f3303b008901a" "40-hex git sha must survive"
  assert_contains "$out" "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" "64-hex digest must survive"
  assert_contains "$out" "https://github.com/piyushkumarjiit/CI_Platform/pull/123" "PR URL must survive"
  assert_contains "$out" "/home/agentic/firstmate/projects/CI_Platform/src/index1" "mixed-case project path must survive"

  # T8: stub echoes a ghp_ token in an OVERFLOW bullet (goes to archive) and a surviving bullet (goes to ledger).
  local home stub_dir stub bad_output
  home=$(make_home t8-scrub "")
  stub_dir="$TMP_ROOT/t8-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  bad_output="## Active Focus
- [${OLD_DATE}] leaked-old ghp_111111111111111111111111111111
- [${TODAY}] leaked-live ghp_222222222222222222222222222222

## Recent Decisions & Rejections

## Open Threads

## Pending Stow Candidates"
  make_stub "$stub" "$bad_output"
  write_mirror_entries "$home" 1 "captain|s1|hello"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  if grep -q "ghp_" "$home/state/working-ledger.md"; then
    fail "ledger leaked ghp_ token"
  fi
  if [ -f "$home/state/working-ledger-archive.md" ] && grep -q "ghp_" "$home/state/working-ledger-archive.md"; then
    fail "archive leaked ghp_ token from expired bullet"
  fi
  assert_contains "$(cat "$home/state/.working-ledger.log")" "redacted=" "log must record redacted= count"
  pass "T7-T8: scrubber catches all secret classes, spares hashes/URLs/paths, and scrubs archive-bound lines"
}

test_t9_t10_caps_ttl_and_model_omission() {
  local home stub_dir stub big_out i
  home=$(make_home t9-caps "cap-chars=3500")
  stub_dir="$TMP_ROOT/t9-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  big_out="## Active Focus"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    big_out="$big_out
- [${TODAY}] focus bullet $i $(printf 'x%.0s' {1..60})"
  done
  big_out="$big_out

## Recent Decisions & Rejections
- [${TODAY}] decision one

## Open Threads
- [${TODAY}] thread one

## Pending Stow Candidates
- [${TODAY}] (learnings.md) candidate one"
  make_stub "$stub" "$big_out"
  write_mirror_entries "$home" 1 "captain|s1|big update"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  local len af_count
  len=$(wc -m < "$home/state/working-ledger.md" | tr -d ' ')
  [ "$len" -le 3500 ] || fail "ledger exceeded cap-chars: $len"
  af_count=$(awk '/^## Active Focus$/{f=1;next} /^## /{f=0} f && /^- \[/{c++} END{print c+0}' "$home/state/working-ledger.md")
  assert_equals "5" "$af_count" "Active Focus must be capped at 5 bullets"
  [ -f "$home/state/working-ledger-archive.md" ] || fail "overflow bullets must be archived"

  # T10: TTL prune with no new entries.
  cat > "$home/state/working-ledger.md" <<EOF
<!-- working-ledger: context for continuity only -->
<!-- updated: 2026-12-01T00:00Z cursor: 1 reason: manual -->
## Active Focus
- [${OLD_DATE}] expired focus bullet
- [${TODAY}] fresh focus bullet

## Recent Decisions & Rejections

## Open Threads

## Pending Stow Candidates
EOF
  local out10
  out10=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "pruned" "$out10" "update with expired bullet and no new entries must report pruned"
  if grep -q "expired focus bullet" "$home/state/working-ledger.md"; then
    fail "expired bullet must be removed from ledger"
  fi
  assert_contains "$(cat "$home/state/working-ledger-archive.md")" "expired focus bullet" "expired bullet must be archived"

  # Q6: model-omitted bullet archived when stub omits a surviving pre-update bullet.
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 2 "captain|s1|next turn"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  assert_contains "$(cat "$home/state/working-ledger-archive.md")" "(model-omitted)" "model-omitted archive block must be written"
  assert_contains "$(cat "$home/state/working-ledger-archive.md")" "fresh focus bullet" "omitted bullet must be archived"

  pass "T9-T10 + Q6: section/file caps, TTL prune, and model-omission archive work"
}

test_t11_t12_t13_failure_and_locking() {
  local home stub_dir stub
  home=$(make_home t11-fail "timeout-seconds=10")
  stub_dir="$TMP_ROOT/t11-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 1 "captain|s1|seed"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  local orig_ledger orig_cursor
  orig_ledger=$(cat "$home/state/working-ledger.md")
  orig_cursor=$(cat "$home/state/.working-ledger-cursor")

  # T11: missing heading -> failed:invalid-output, ledger/cursor unchanged.
  write_mirror_entries "$home" 2 "captain|s1|bad output"
  make_stub "$stub" "## Active Focus
- [${TODAY}] only one section"
  local out11
  out11=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "failed:invalid-output" "$out11" "missing heading must fail closed"
  assert_equals "$orig_ledger" "$(cat "$home/state/working-ledger.md")" "ledger must stay byte-identical"
  assert_equals "$orig_cursor" "$(cat "$home/state/.working-ledger-cursor")" "cursor must not advance"

  # T12: stub exits 1 -> failed:engine.
  cat > "$stub" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$stub"
  local out12
  out12=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "failed:engine" "$out12" "engine exit 1 must report failed:engine"
  assert_equals "$orig_cursor" "$(cat "$home/state/.working-ledger-cursor")" "cursor must not advance on engine error"

  # Defect 6d: malformed JSON / empty .result fails closed.
  cat > "$stub" <<'EOF'
#!/usr/bin/env bash
printf '{"type":"result","subtype":"success","is_error":false,"result":"","total_cost_usd":0,"num_turns":1,"usage":{"input_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}\n'
EOF
  chmod +x "$stub"
  out12=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "failed:engine" "$out12" "empty .result must fail closed"

  # T13: lock held by live process -> skipped:busy.
  mkdir -p "$home/state/.working-ledger.lock"
  printf '%s\n' "$$" > "$home/state/.working-ledger.lock/pid"
  local out13
  out13=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update)
  assert_equals "skipped:busy" "$out13" "live lock must report skipped:busy"
  rm -rf "$home/state/.working-ledger.lock"

  pass "T11-T13 + Defect 6d: invalid headings, engine errors, empty result, and busy lock fail closed"
}

test_t14_t15_cursor_reset_and_gap() {
  local home stub_dir stub
  home=$(make_home t14-reset "")
  stub_dir="$TMP_ROOT/t14-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 1 "captain|s1|fresh mirror entry"
  printf '500\t1700000000\n' > "$home/state/.working-ledger-cursor"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  assert_contains "$(cat "$stub_dir/last.stdin")" "fresh mirror entry" "cursor reset must re-export from seq 0"
  assert_equals "1" "$(cut -f1 "$home/state/.working-ledger-cursor")" "cursor must advance to 1"

  # T15: gap when cursor < oldest-seq - 1.
  local home15
  home15=$(make_home t15-gap "")
  write_mirror_entries "$home15" 50 "captain|s1|after trim"
  printf '3\t1700000000\n' > "$home15/state/.working-ledger-cursor"
  FM_HOME="$home15" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" update >/dev/null
  assert_contains "$(cat "$stub_dir/last.stdin")" "(earlier dialog was trimmed before it reached the ledger)" "gap note must be prepended"
  assert_contains "$(cat "$home15/state/.working-ledger.log")" "gap" "log must record gap"
  pass "T14-T15: mirror reset and trimmed-gap detection work"
}

test_t16_and_claude_bin_precedence() {
  local home stub_dir stub
  home=$(make_home t16-scope "every-captain-turns=1")
  stub_dir="$TMP_ROOT/t16-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"
  write_mirror_entries "$home" 1 "captain|s1|unowned"

  # T16: no session lock owned -> hook no-op.
  printf '{"hook_event_name":"Stop"}' | FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" \
    FM_SUPERVISION_ENGINE_CLAUDE_BIN="$stub" "$LEDGER_BIN" hook claude || fail "unowned hook must exit 0"
  [ ! -e "$stub_dir/calls" ] || fail "unowned session must not invoke engine"

  # Q2: config/claude-bin honoured when FM_SUPERVISION_ENGINE_CLAUDE_BIN is unset.
  printf '%s\n' "$stub" > "$home/config/claude-bin"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$LEDGER_BIN" update >/dev/null
  assert_equals "1" "$(cat "$stub_dir/calls")" "config/claude-bin must be invoked"
  pass "T16 + Q2: unowned scope is ignored and config/claude-bin is honoured"
}


test_w1_w3_precompact_and_sessionend_events() {
  local home stub_dir stub i
  home=$(make_home w1 "every-captain-turns=50")
  stub_dir="$TMP_ROOT/w1-stub"; mkdir -p "$stub_dir"
  stub="$stub_dir/claude"
  make_stub "$stub" "$SAMPLE_LEDGER"

  # W3: no entries -> neither event updates.
  as_session "$home" '
    printf "{\"hook_event_name\":\"PreCompact\",\"trigger\":\"auto\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
    printf "{\"hook_event_name\":\"SessionEnd\",\"reason\":\"clear\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' || fail "hooks with no entries must exit 0"
  [ ! -e "$stub_dir/calls" ] || fail "no entries must not trigger an update"

  # W1: one main entry (below the Stop cadence) is enough for PreCompact.
  write_mirror_entries "$home" 1 "main|s1|only a main turn"
  as_session "$home" '
    printf "{\"hook_event_name\":\"Stop\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' || fail "Stop hook failed"
  [ ! -e "$stub_dir/calls" ] || fail "Stop must keep its captain cadence"
  as_session "$home" '
    printf "{\"hook_event_name\":\"PreCompact\",\"trigger\":\"auto\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' > "$home/pc.out" || fail "PreCompact hook failed"
  assert_equals "" "$(cat "$home/pc.out")" "PreCompact must print nothing"
  wait_for_file "$home/state/.working-ledger.log" 100 || fail "PreCompact update did not finish"
  assert_contains "$(cat "$home/state/.working-ledger.log")" "precompact-auto" "log must carry the precompact-auto reason"

  # W2: SessionEnd reason is recorded.
  write_mirror_entries "$home" 2 "captain|s1|one more"
  as_session "$home" '
    printf "{\"hook_event_name\":\"SessionEnd\",\"reason\":\"clear\"}" | FM_ROOT_OVERRIDE="$PRIMARY_ROOT" FM_SUPERVISION_ENGINE_CLAUDE_BIN="'"$stub"'" "$LEDGER_BIN" hook claude
  ' > "$home/se.out" || fail "SessionEnd hook failed"
  assert_equals "" "$(cat "$home/se.out")" "SessionEnd must print nothing"
  i=0
  while [ "$i" -lt 100 ] && ! grep -q 'sessionend-clear' "$home/state/.working-ledger.log" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(cat "$home/state/.working-ledger.log")" "sessionend-clear" "log must carry sessionend-clear"
  pass "W1-W3: PreCompact and SessionEnd detach an update on any new entry with their reason"
}

test_w4_reload_budget_and_gates() {
  local home out day now h n
  day=$(date -u '+%Y-%m-%d'); now=$(date -u '+%Y-%m-%dT%H:%MZ')
  home=$(make_home w4)
  printf '<!-- working-ledger: x -->\n<!-- updated: %s cursor: 1 reason: stop -->\n## Active Focus\n- [%s] a\n' "$now" "$day" > "$home/state/working-ledger.md"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload) || fail "reload must exit 0"
  assert_equals "" "$out" "reload without config must print nothing"
  printf 'reemit-chars=400\n' > "$home/config/working-ledger"
  {
    printf '<!-- working-ledger: x -->\n<!-- updated: %s cursor: 1 reason: stop -->\n' "$now"
    for h in "Active Focus" "Recent Decisions & Rejections" "Open Threads" "Pending Stow Candidates"; do
      printf '## %s\n' "$h"
      for n in 1 2 3 4; do printf -- '- [%s] %s item %s xxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' "$day" "$h" "$n"; done
      printf '\n'
    done
  } > "$home/state/working-ledger.md"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --budget 500 --no-wait)
  [ "${#out}" -le 500 ] || fail "reload output ${#out} exceeds budget 500"
  assert_contains "$out" "more ledger lines not shown" "over-budget reload must print the pointer"
  assert_contains "$out" "Active Focus item 1" "the first bullet must be kept"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --reemit --no-wait)
  [ "${#out}" -le 400 ] || fail "reemit reload ${#out} exceeds reemit-chars 400"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --budget 5000 --no-wait)
  assert_not_contains "$out" "more ledger lines not shown" "a fitting ledger prints no pointer"
  sed -i 's/updated: [^ ]*/updated: garbage/' "$home/state/working-ledger.md"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --no-wait)
  assert_contains "$out" "stale" "unparseable updated must fail to the stale pointer"
  printf '<!-- working-ledger: x -->\n<!-- updated: %s cursor: 1 reason: stop -->\n## Active Focus\n- [2020-01-01] ancient\n' "$now" > "$home/state/working-ledger.md"
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --no-wait)
  assert_equals "" "$out" "a ledger with only expired bullets prints nothing"
  pass "W4: reload honors budget, pointer reserve, gates, and display-time TTL"
}

test_working_ledger_reload_annotates_done_only_bullets_and_preserves_mixed_and_decisions() {
  local home now today out
  home=$(make_home reload-annotate "enabled")
  mkdir -p "$home/data"
  now=$(date -u +%Y-%m-%dT%H:%MZ)
  today=$(date -u +%Y-%m-%d)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] fm-open-one - Still running (repo: alpha) (kind: ship)

## Queued

## Done
- [x] fm-done-one - Finished task (repo: alpha) (kind: ship) (done 2026-07-19)
EOF
  cat > "$home/state/working-ledger.md" <<EOF
<!-- working-ledger: x -->
<!-- updated: $now cursor: 1 reason: stop -->
## Active Focus
- [$today] Ship fm-done-one before anything else.
- [$today] Coordinate fm-done-one with fm-open-one today.
## Recent Decisions & Rejections
- [$today] Approved fm-done-one design choice.
EOF
  out=$(FM_HOME="$home" "$LEDGER_BIN" reload --no-wait)
  assert_contains "$out" "Ship fm-done-one before anything else. [closed in backlog]" \
    "done-only bullet in Active Focus must be annotated [closed in backlog]"
  assert_not_contains "$out" "Coordinate fm-done-one with fm-open-one today. [closed in backlog]" \
    "mixed done+open bullet must survive unannotated"
  assert_contains "$out" "Coordinate fm-done-one with fm-open-one today." \
    "mixed done+open bullet must be preserved"
  assert_not_contains "$out" "Approved fm-done-one design choice. [closed in backlog]" \
    "Recent Decisions & Rejections must never be annotated"
  assert_contains "$out" "Approved fm-done-one design choice." \
    "Recent Decisions & Rejections must be preserved"
  pass "W5: reload annotates done-only Active Focus/Open Threads bullets and preserves mixed and decision bullets"
}

test_t1_inert_when_config_absent
test_t2_t3_t4_captain_cadence_and_detach
test_t6_cross_session_read
test_t7_t8_scrubber_and_archive_redaction
test_t9_t10_caps_ttl_and_model_omission
test_t11_t12_t13_failure_and_locking
test_t14_t15_cursor_reset_and_gap
test_t16_and_claude_bin_precedence
test_w1_w3_precompact_and_sessionend_events
test_w4_reload_budget_and_gates
test_working_ledger_reload_annotates_done_only_bullets_and_preserves_mixed_and_decisions
