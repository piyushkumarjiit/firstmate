#!/usr/bin/env bash
# tests/fm-notify.test.sh - deterministic unit and integration tests for
# bin/fm-notify.sh, bin/fm-notify-lib.sh, and the ntfy lifecycle hooks.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/secondmate-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/secondmate-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-notify)

make_home() {
  local name=$1
  local h="$TMP_ROOT/$name"
  mkdir -p "$h/config" "$h/state" "$h/data"
  chmod 700 "$h/state" "$h/config"
  printf '%s\n' "$h"
}

write_ntfy_cfg() {
  local cfg_dir=$1
  shift
  local f="$cfg_dir/ntfy"
  {
    printf 'server=https://ntfy.sh\n'
    printf 'topic=fm-0123456789abcdef0123456789abcdef\n'
    printf 'enabled=true\n'
    printf 'batch_secs=0\n'
    for line in "$@"; do
      printf '%s\n' "$line"
    done
  } > "$f"
  chmod 600 "$f"
}

mock_last_field() {  # <log> <title|body>
  python3 -c '
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.strip()]
print(json.loads(lines[-1])[sys.argv[2]])
' "$1" "$2"
}

# 1. Default-off & opt-in
test_default_off() {
  local h mock_log rc=0
  h=$(make_home off)
  mock_log="$h/mock.jsonl"

  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Need decision" "" 0 || rc=$?
  [ "$rc" -eq 0 ] || fail "absent config/ntfy should exit 0"
  [ ! -s "$mock_log" ] || fail "absent config/ntfy should make 0 transport calls"

  write_ntfy_cfg "$h/config" "enabled=false"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Need decision" "" 0 || rc=$?
  [ "$rc" -eq 0 ] || fail "enabled=false should exit 0"
  [ ! -s "$mock_log" ] || fail "enabled=false should make 0 transport calls"

  write_ntfy_cfg "$h/config" "enabled=true" "posture_policy=always"
  FM_HOME="$h" FM_NTFY_DISABLED=1 FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Need decision" "" 0 || rc=$?
  [ "$rc" -eq 0 ] && [ ! -s "$mock_log" ] || fail "FM_NTFY_DISABLED=1 should suppress"

  pass "default-off and kill switch make zero transport calls"
}

# 2. Permission & config validation
test_config_validation() {
  local h rc=0
  h=$(make_home cfgval)

  write_ntfy_cfg "$h/config"
  chmod 644 "$h/config/ntfy"
  FM_HOME="$h" "$ROOT/bin/fm-notify.sh" doctor --offline >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "group/world-readable config/ntfy must be refused"

  chmod 600 "$h/config/ntfy"
  printf 'tk_secret_token_123456\n' > "$h/config/ntfy-token"
  chmod 644 "$h/config/ntfy-token"
  rc=0
  FM_HOME="$h" "$ROOT/bin/fm-notify.sh" doctor --offline >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "group/world-readable config/ntfy-token must be refused"
  chmod 600 "$h/config/ntfy-token"

  write_ntfy_cfg "$h/config" "topic=bad/topic!"
  rc=0
  FM_HOME="$h" "$ROOT/bin/fm-notify.sh" doctor --offline >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "invalid topic chars must be refused"

  write_ntfy_cfg "$h/config" "server=http://ntfy.sh"
  rc=0
  FM_HOME="$h" "$ROOT/bin/fm-notify.sh" doctor --offline >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "non-https remote server must be refused"

  write_ntfy_cfg "$h/config"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock "$ROOT/bin/fm-notify.sh" doctor >/dev/null || fail "valid config should pass doctor"

  pass "permission, topic, and HTTPS validation enforced"
}

# 3. Captain-level-only filtering (Requirement A) & No keyword guessing (Requirement B)
test_filtering_and_priority() {
  local h mock_log count
  h=$(make_home filter)
  mock_log="$h/mock.jsonl"
  write_ntfy_cfg "$h/config" "posture_policy=always"
  printf 'project=/tmp/shelfr\n' > "$h/state/t1.meta"

  # Raw worker signal wakes must NOT page
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake signal t1 "failed: build broke"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake signal t1 "blocked: missing dep"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake signal t1 "needs-decision: pick A or B"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake signal t1 "done: PR ready https://github.com/o/r/pull/1"

  # Routine stale wakes and non-captain check wakes must NOT page
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake stale t1 "demand-deep-inspection: stuck"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake stale t1 "dead-record: missing"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake check "inbox:1" "check: inbox:1 hello"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake heartbeat "" "beat"

  [ ! -s "$mock_log" ] || fail "raw worker signals, routine stale, and inbox checks must NOT page"

  # Wake-path captain events DO page
  printf 'NEEDS_GH_AUTH\n' > "$h/state/.startup-network.report"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake check startup-network "check: startup-network: finished (1)"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake stale t1 "stale: PERMANENTLY-WEDGED"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake check "secondmate" "check: secondmate m1 auto-relaunch failed after crash: exit 1"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t1:k1" "check: open decision overdue: t1 key=k1 opened=1000 age=3600s"

  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 4 ] || fail "expected 4 captain wake-path pages, got $count"

  # Keyword text on captain-hold must NOT raise priority to 5
  : > "$mock_log"
  rm -f "$h/state/.ntfy-dedupe.tsv"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Should we delete and force drop prod database credential?" "" 0
  grep -q '"priority":3' "$mock_log" || fail "free-text keywords must NOT raise priority to 5"

  # Explicit security_destructive flag DOES raise priority to 5
  rm -f "$h/state/.ntfy-dedupe.tsv"
  : > "$mock_log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Approve prod key rotation" "" 1
  grep -q '"priority":5' "$mock_log" || fail "explicit security_destructive flag must produce priority 5"
  grep -q '"class":"security_destructive"' "$mock_log" || fail "explicit security_destructive flag must set class"

  # Future --until suppresses captain-hold; yolo=on suppresses pr-ready
  : > "$mock_log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t2 "Later" "2099-12-31" 0
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/9" "on"
  [ ! -s "$mock_log" ] || fail "future --until and yolo=on must suppress paging"

  pass "captain-level filtering and explicit priority 5 verified"
}

# 4. Redaction, plain English (Requirement C), and strict mode
test_redaction_and_strict() {
  local h mock_log body_len
  h=$(make_home redact)
  mock_log="$h/mock.jsonl"
  write_ntfy_cfg "$h/config" "posture_policy=always"
  printf 'project=/home/alice/projects/baymap\n' > "$h/state/t2.meta"

  local long_tail
  long_tail=$(printf 'x%.0s' {1..600})
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t2 \
    $'needs-decision: [at=123] \033[31mtoken=tk_abcdefghij123456\033[0m ghp_1234567890abcdefghij123456 https://bob:s3cr3t@example.com /home/alice/secret '"$long_tail" "" 0

  if grep -qE 'tk_abcdefghij|ghp_1234567890|s3cr3t|/home/alice|needs-decision:|fm-0123456789abcdef' "$mock_log"; then
    fail "redaction failed or leaked secret/topic/raw verb"
  fi
  grep -q '"title":"\[FM\] Decision needed: baymap"' "$mock_log" || fail "expected plain-English project title"
  body_len=$(python3 -c 'import json,sys; print(len(json.loads(open(sys.argv[1]).readline())["body"].encode("utf-8")))' "$mock_log")
  [ "$body_len" -le 512 ] || fail "body exceeded 512 bytes: $body_len"

  # Strict mode
  : > "$mock_log"
  rm -f "$h/state/.ntfy-dedupe.tsv"
  write_ntfy_cfg "$h/config" "posture_policy=always" "redact_mode=strict" "label=ClientA"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t2 "https://github.com/secretorg/secretrepo/pull/77" "off"
  if grep -qE 'baymap|secretorg|secretrepo|pull/77' "$mock_log"; then
    fail "strict mode leaked project or URL"
  fi
  grep -q '"title":"\[ClientA\] Review ready"' "$mock_log" || fail "strict mode title mismatch"

  pass "redaction, 512-byte cap, plain English, and strict mode verified"
}

# 5. Plain-English page text (Requirement C) for digest and alarm paths
test_plain_english_pages() {
  local h mock_log count title body
  h=$(make_home plain)
  mock_log="$h/mock.jsonl"
  printf 'project=/tmp/shelfr\n' > "$h/state/t2.meta"
  printf 'window=win-abc\nproject=/tmp/payouts\n' > "$h/state/w9.meta"

  # An overdue decision queued for the morning digest names the project, not the
  # internal task id, decision key, or age.
  write_ntfy_cfg "$h/config" "posture_policy=always" "quiet_hours=22:00-07:00" "tz=UTC" "batch_secs=300"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176800 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:billing" \
    "check: open decision overdue: t2 key=billing opened=1796173200 age=3600s"
  [ -s "$h/state/.ntfy-batch.jsonl" ] || fail "quiet hours should queue the overdue decision"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796198400 \
    "$ROOT/bin/fm-notify.sh" flush-batch || fail "flush-batch failed"
  body=$(mock_last_field "$mock_log" body)
  if printf '%s' "$body" | grep -qE 't2|billing|key=|age=|open decision'; then
    fail "morning summary leaked internal decision text: $body"
  fi
  printf '%s' "$body" | grep -q 'shelfr' || fail "morning summary should name the project: $body"

  # The wedge alarm states the captain-facing outcome, never the daemon summary,
  # marker path, or undelivered age. These pages are pinned to 09:00 UTC, outside
  # the configured quiet hours, so a priority 4 page sends rather than queueing
  # whatever the wall clock reads when the suite runs.
  : > "$mock_log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796202000 \
    "$ROOT/bin/fm-notify.sh" hook wedge-alarm daemon
  body=$(mock_last_field "$mock_log" body)
  if printf '%s' "$body" | grep -qE 'WEDGED|undelivered|900s|subsuper-inject-wedged'; then
    fail "wedge alarm leaked the daemon summary: $body"
  fi
  # A permanently-wedged task is named by its project, pages at P4 (not P5
  # supervisor stalled), and does not leak the worker window target.
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796202000 \
    "$ROOT/bin/fm-notify.sh" hook wake stale win-abc "stale: PERMANENTLY-WEDGED: FM_WEDGE_MAX_ESCALATIONS=3 reached"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected wedge alarm plus permanently-wedged page, got $count"
  title=$(mock_last_field "$mock_log" title)
  body=$(mock_last_field "$mock_log" body)
  local prio
  prio=$(mock_last_field "$mock_log" priority)
  [ "$prio" -eq 4 ] || fail "worker permanently-wedged page must be priority 4, got $prio"
  [ "$title" = "[FM] Task stuck: payouts" ] || fail "worker permanently-wedged title mismatch: $title"
  if printf '%s %s' "$title" "$body" | grep -qE 'win-abc|Supervisor stalled'; then
    fail "permanently-wedged page leaked window target or claimed supervisor stalled: $title / $body"
  fi
  printf '%s' "$body" | grep -q 'payouts' || fail "permanently-wedged page should name the project: $body"

  pass "digest and alarm pages use plain captain-facing wording"
}

# 6. Cross-hook deduplication (Requirement D) & priority escalation
test_cross_hook_dedupe() {
  local h mock_log count
  h=$(make_home dedupe)
  mock_log="$h/mock.jsonl"
  write_ntfy_cfg "$h/config" "posture_policy=always"
  printf 'project=shelfr\n' > "$h/state/t1.meta"

  # The same decision (same id+occurrence) re-reported by Hook B pages once,
  # even past 24h; a new occurrence on the same task id is a new decision and pages.
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10000 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Pick database engine" "" 0 "" 1
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10015 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Pick database engine" "" 0 "" 1
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=110000 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Pick database engine" "" 0 "" 1
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "re-notifying one decision (same occurrence, even >24h) should page once, got $count"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10005 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Approve rollout" "" 0 "" 2
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "a new captain-hold occurrence on the same task id must page, got $count"

  # Two distinct branch-captain verdicts for one task are distinct decisions and each page once
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10010 \
    "$ROOT/bin/fm-notify.sh" hook branch-captain t3 1 "Held for captain: pick database engine"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10012 \
    "$ROOT/bin/fm-notify.sh" hook branch-captain t3 1 "Held for captain: pick database engine"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 3 ] || fail "one branch verdict should page once, got $count"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10014 \
    "$ROOT/bin/fm-notify.sh" hook branch-captain t3 2 "Held for captain: choose rollout order"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 4 ] || fail "two distinct verdicts for one task should each page, got $count"

  # Two distinct decisions for one origin task are two decisions and each pages once
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10020 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1-decision-db "Pick database engine" "" 0 t1
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10030 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1-decision-cache "Pick cache engine" "" 0 t1
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 6 ] || fail "two decisions held for one origin should each page, got $count"

  # Two overdue decisions on one task are distinct decisions and each pages once
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10040 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:db" "check: open decision overdue: t2 key=db opened=1000 age=9040s"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10050 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:cache" "check: open decision overdue: t2 key=cache opened=1000 age=9050s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 8 ] || fail "two overdue decisions on one task should each page, got $count"

  # Priority escalation (P3 -> P5) bypasses cooldown
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10060 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t1 "Destructive migration approval" "" 1
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 9 ] || fail "priority escalation to P5 should bypass cooldown"

  # An overdue reminder must not page again for a decision that already paged and is still open,
  # even well past 24h (retained for 30 days).
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=17240 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:db" "check: open decision overdue: t2 key=db opened=1000 age=16240s"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=200000 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:db" "check: open decision overdue: t2 key=db opened=1000 age=199000s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 9 ] || fail "an open decision should not re-page on an overdue reminder, got $count"

  # PR reaching Hook C (pr-ready) and Hook D (branch-captain with same URL) pages ONCE
  : > "$mock_log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10070 \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/org/shelfr/pull/42" "off"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10080 \
    "$ROOT/bin/fm-notify.sh" hook branch-captain t1 2 "PR ready at https://github.com/org/shelfr/pull/42"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "PR across pr-ready and branch-captain should page once, got $count"

  # Away posture: the same PR must still page once, not escalate into a second page
  : > "$mock_log"
  rm -f "$h/state/.ntfy-dedupe.tsv"
  printf 'away\n' > "$h/state/.afk"
  write_ntfy_cfg "$h/config" "posture_policy=away_and_urgent"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10090 \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/org/shelfr/pull/43" "off"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10100 \
    "$ROOT/bin/fm-notify.sh" hook branch-captain t1 3 "PR ready at https://github.com/org/shelfr/pull/43"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "one PR away should page once, got $count"

  pass "cross-hook deduplication and priority escalation verified"
}

# D: one page per decision. The overdue hook's dedupe identity is the decision's
# opening, so repeat reminders for one open decision stay quiet while a later
# decision that reuses the same task and key is a new decision and pages.
test_overdue_decision_identity() {
  local h mock_log count
  h=$(make_home overdue-identity)
  mock_log="$h/mock.jsonl"
  write_ntfy_cfg "$h/config" "posture_policy=always"
  printf 'project=shelfr\n' > "$h/state/t2.meta"

  # First reminder for an unkeyed worker decision (the fold's `default` key).
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=10040 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:default" \
    "check: open decision overdue: t2 key=default opened=1000 age=9040s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "the first overdue decision did not page, got $count"

  # Later reminders for that still-open decision reuse the same opening.
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=17240 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:default" \
    "check: open decision overdue: t2 key=default opened=1000 age=16240s"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=200000 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:default" \
    "check: open decision overdue: t2 key=default opened=1000 age=199000s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "an open decision re-paged on later reminders, got $count"

  # The decision is answered, and days later the same task raises a new unkeyed
  # decision that lands on the same `default` key with a new opening time.
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=173000 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:default" \
    "check: open decision overdue: t2 key=default opened=172800 age=200s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "a new decision on the reused default key never paged, got $count"

  # An explicit key the worker reuses after a resolution is likewise a new
  # decision: its opening differs, so it pages.
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=173100 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:db" \
    "check: open decision overdue: t2 key=db opened=172800 age=300s"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=260000 \
    "$ROOT/bin/fm-notify.sh" hook wake check "open-decision:t2:db" \
    "check: open decision overdue: t2 key=db opened=259900 age=100s"
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 4 ] || fail "a reused explicit key never paged for its new decision, got $count"

  pass "overdue decision identity is its opening, so new decisions still page"
}

# 6. Rate limiting, quiet hours, batching, and posture matrix
test_noise_control_and_posture() {
  local h mock_log count
  h=$(make_home noise)
  mock_log="$h/mock.jsonl"

  # Posture matrix: away_and_urgent (present suppresses P3, allows P4-5)
  write_ntfy_cfg "$h/config" "posture_policy=away_and_urgent"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/1" "off"
  [ ! -s "$mock_log" ] || fail "away_and_urgent while present should suppress P3"

  printf 'away\n' > "$h/state/.afk"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/2" "off"
  [ -s "$mock_log" ] || fail "away_and_urgent while /afk should allow P3"

  # Quiet hours & batching
  : > "$mock_log"
  rm -f "$h/state/.ntfy-dedupe.tsv" "$h/state/.ntfy-batch.jsonl" "$h/state/.ntfy-rate.log"
  write_ntfy_cfg "$h/config" "posture_policy=always" "quiet_hours=22:00-07:00" "tz=UTC" "batch_secs=300"
  # 2026-12-02T02:00:00Z = 1796176800 (inside 22:00-07:00 UTC)
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176800 \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/10" "off"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176810 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t2 "Pick option" "" 0
  [ ! -s "$mock_log" ] || fail "P3 during quiet hours must queue, not send"
  [ -s "$h/state/.ntfy-batch.jsonl" ] || fail "batch file should be populated"

  # P4 worker wedge queues during quiet hours (quiet_allow_high=false)
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176815 \
    "$ROOT/bin/fm-notify.sh" hook wake stale w-quiet "stale: PERMANENTLY-WEDGED: FM_WEDGE_MAX_ESCALATIONS=3 reached"
  [ ! -s "$mock_log" ] || fail "P4 worker wedge during quiet hours must queue, not wake captain"

  # P5 breaks through quiet hours
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176820 \
    "$ROOT/bin/fm-notify.sh" hook wedge-alarm daemon
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "P5 must send immediately during quiet hours"

  # Flush after quiet hours (2026-12-02T08:00:00Z = 1796198400)
  : > "$mock_log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796198400 \
    "$ROOT/bin/fm-notify.sh" flush-batch
  grep -q '"class":"away_waiting"' "$mock_log" && [ ! -s "$h/state/.ntfy-batch.jsonl" ] \
    || fail "flush-batch should emit summary and clear queue"

  # A rate-limited flush must keep its queued items for a later attempt
  : > "$mock_log"
  rm -f "$h/state/.ntfy-batch.jsonl" "$h/state/.ntfy-rate.log" "$h/state/.ntfy-dedupe.tsv"
  write_ntfy_cfg "$h/config" "posture_policy=always" "quiet_hours=22:00-07:00" "tz=UTC" "batch_secs=300" "rate_max_per_hour=1"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176800 \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/11" "off"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176810 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t2 "Pick option" "" 0
  [ -s "$h/state/.ntfy-batch.jsonl" ] || fail "quiet hours should queue the summary items"
  printf '%s\n' 1796198390 > "$h/state/.ntfy-rate.log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796198400 \
    "$ROOT/bin/fm-notify.sh" flush-batch
  [ -s "$h/state/.ntfy-batch.jsonl" ] || fail "a rate-limited flush must not drop queued items"
  rm -f "$h/state/.ntfy-rate.log"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796202000 \
    "$ROOT/bin/fm-notify.sh" flush-batch
  grep -q '"class":"away_waiting"' "$mock_log" && [ ! -s "$h/state/.ntfy-batch.jsonl" ] \
    || fail "the delayed flush should deliver the retained items and clear the queue"

  # An admitted flush is attempted once: a failed send must not requeue rows or spend another rate slot
  : > "$mock_log"
  rm -f "$h/state/.ntfy-batch.jsonl" "$h/state/.ntfy-rate.log" "$h/state/.ntfy-dedupe.tsv"
  write_ntfy_cfg "$h/config" "posture_policy=always" "quiet_hours=22:00-07:00" "tz=UTC" "batch_secs=300" \
    "server=https://127.0.0.1:1" "rate_max_per_hour=2"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176800 \
    "$ROOT/bin/fm-notify.sh" hook pr-ready t1 "https://github.com/o/r/pull/12" "off"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=1796176810 \
    "$ROOT/bin/fm-notify.sh" hook captain-hold t2 "Pick option" "" 0
  [ -s "$h/state/.ntfy-batch.jsonl" ] || fail "quiet hours should queue the summary items"
  FM_HOME="$h" FM_NTFY_RETRY_BACKOFF_SECS="0 0" FM_NTFY_NOW_EPOCH=1796198400 \
    "$ROOT/bin/fm-notify.sh" flush-batch || true
  [ ! -s "$h/state/.ntfy-batch.jsonl" ] || fail "an admitted flush must drop its rows even when the send fails"
  [ "$(wc -l < "$h/state/.ntfy-rate.log" | tr -d ' ')" -eq 1 ] \
    || fail "one failed flush attempt should spend exactly one rate slot"
  FM_HOME="$h" FM_NTFY_RETRY_BACKOFF_SECS="0 0" FM_NTFY_NOW_EPOCH=1796202000 \
    "$ROOT/bin/fm-notify.sh" flush-batch || true
  [ "$(wc -l < "$h/state/.ntfy-rate.log" | tr -d ' ')" -eq 1 ] \
    || fail "a cleared queue must not spend another rate slot"

  # Rate limit: max 2/hour
  : > "$mock_log"
  rm -f "$h/state/.ntfy-dedupe.tsv" "$h/state/.ntfy-rate.log" "$h/state/.ntfy-throttle-notice"
  write_ntfy_cfg "$h/config" "posture_policy=always" "rate_max_per_hour=2"
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=20000 \
    "$ROOT/bin/fm-notify.sh" send --class decision_needed --title "T1" --body "B1" --task a
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=20001 \
    "$ROOT/bin/fm-notify.sh" send --class decision_needed --title "T2" --body "B2" --task b
  FM_HOME="$h" FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log" FM_NTFY_NOW_EPOCH=20002 \
    "$ROOT/bin/fm-notify.sh" send --class decision_needed --title "T3" --body "B3" --task c
  # 2 real + 1 throttle notice = 3
  count=$(wc -l < "$mock_log" | tr -d ' ')
  [ "$count" -eq 3 ] || fail "expected 2 sends + 1 throttle notice, got $count"

  pass "posture matrix, quiet hours, batching, and rate limiting verified"
}

# 7. Loopback HTTP reliability & non-blocking hook
test_http_reliability() {
  local h srv_dir port pid rc=0
  h=$(make_home http)
  srv_dir="$h/srv"
  mkdir -p "$srv_dir"

  cat > "$srv_dir/server.py" <<'PY'
import http.server, sys, time

mode_file = sys.argv[1]
log_file = sys.argv[2]

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open(mode_file) as f:
            mode = f.read().strip()
        with open(log_file, "a") as f:
            f.write(f"{self.path} {mode}\n")
        if mode == "500":
            self.send_response(500); self.end_headers()
        elif mode == "429":
            self.send_response(429); self.send_header("Retry-After", "0"); self.end_headers()
        elif mode == "403":
            self.send_response(403); self.end_headers()
        else:
            self.send_response(200); self.end_headers()
    def log_message(self, *args):
        pass

s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[3], "w") as f:
    f.write(str(s.server_address[1]))
s.serve_forever()
PY

  printf '200\n' > "$srv_dir/mode"
  python3 "$srv_dir/server.py" "$srv_dir/mode" "$srv_dir/hits.log" "$srv_dir/port" &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true' RETURN

  local wait_i=0
  while [ ! -s "$srv_dir/port" ] && [ "$wait_i" -lt 40 ]; do
    sleep 0.05
    wait_i=$((wait_i + 1))
  done
  port=$(cat "$srv_dir/port")
  [ -n "$port" ] || fail "loopback server did not start"

  write_ntfy_cfg "$h/config" "server=http://127.0.0.1:$port" "posture_policy=always"
  printf 'tk_testtoken123456\n' > "$h/config/ntfy-token"
  chmod 600 "$h/config/ntfy-token"

  FM_HOME="$h" FM_NTFY_RETRY_BACKOFF_SECS="0 0" "$ROOT/bin/fm-notify.sh" test >/dev/null || fail "HTTP 200 test failed"

  # 500 retries 3 times
  : > "$srv_dir/hits.log"
  printf '500\n' > "$srv_dir/mode"
  rc=0
  FM_HOME="$h" FM_NTFY_RETRY_BACKOFF_SECS="0 0" "$ROOT/bin/fm-notify.sh" test >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] && [ "$(wc -l < "$srv_dir/hits.log" | tr -d ' ')" -eq 3 ] || fail "HTTP 500 should attempt 3 times"

  # 403 does NOT retry
  : > "$srv_dir/hits.log"
  printf '403\n' > "$srv_dir/mode"
  rc=0
  FM_HOME="$h" FM_NTFY_RETRY_BACKOFF_SECS="0 0" "$ROOT/bin/fm-notify.sh" test >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] && [ "$(wc -l < "$srv_dir/hits.log" | tr -d ' ')" -eq 1 ] || fail "HTTP 403 must not retry"

  # Audit log must never contain topic or token
  if grep -qE 'fm-0123456789abcdef|tk_testtoken123456' "$h/state/ntfy-log.jsonl"; then
    fail "audit log leaked topic or token"
  fi

  kill "$pid" 2>/dev/null || true
  trap - RETURN
  pass "loopback HTTP retries, 403 no-retry, and secret-free audit log verified"
}

# 8. AFK contract, wedge-alarm, and secondmate non-inheritance
test_integrations() {
  local h
  h=$(make_home integ)

  # AFK contract without ntfy -> none
  FM_HOME="$h" "$ROOT/bin/fm-afk-contract.sh" enter --words "test" >/dev/null
  [ "$(FM_HOME="$h" "$ROOT/bin/fm-afk-contract.sh" field reach_channels)" = "none" ] || fail "expected reach_channels=none"

  # AFK contract with active ntfy -> ntfy, accurate announcement without hold-for-return-only
  write_ntfy_cfg "$h/config"
  local afk_out afk_readback
  afk_out=$(FM_HOME="$h" "$ROOT/bin/fm-afk-contract.sh" enter --words "test")
  [ "$(FM_HOME="$h" "$ROOT/bin/fm-afk-contract.sh" field reach_channels)" = "ntfy" ] || fail "expected reach_channels=ntfy"
  printf '%s\n' "$afk_out" | grep -q 'ntfy phone paging is active; decisions, reviews and urgent alerts reach your phone\.' \
    || fail "AFK announcement with ntfy has wrong reach text: $afk_out"
  if printf '%s\n' "$afk_out" | grep -q 'hold-for-return only\.'; then
    fail "AFK announcement with ntfy must drop 'hold-for-return only.': $afk_out"
  fi
  afk_readback=$(FM_HOME="$h" "$ROOT/bin/fm-afk-contract.sh" readback)
  if printf '%s\n' "$afk_readback" | grep -q 'hold-for-return only\.'; then
    fail "AFK readback with ntfy must drop 'hold-for-return only.': $afk_readback"
  fi

  # Secondmate non-inheritance
  local items
  items=$(
    # shellcheck source=bin/fm-config-inherit-lib.sh
    . "$ROOT/bin/fm-config-inherit-lib.sh"
    fm_config_inherit_items
  ) || fail "fm_config_inherit_items failed"
  if printf '%s\n' "$items" | grep -Eq '^(ntfy|ntfy-token)$'; then
    fail "config/ntfy and config/ntfy-token must NOT be inherited by secondmates"
  fi

  # Dry-run and status CLI
  write_ntfy_cfg "$h/config"
  local dry_out status_out
  dry_out=$(FM_HOME="$h" "$ROOT/bin/fm-notify.sh" test --dry-run) || fail "dry-run failed"
  printf '%s\n' "$dry_out" | grep -q 'DRY_RUN verdict=would_send' || fail "dry-run missing verdict"
  if printf '%s\n' "$dry_out" | grep -q 'fm-0123456789abcdef'; then
    fail "dry-run leaked topic"
  fi
  status_out=$(FM_HOME="$h" "$ROOT/bin/fm-notify.sh" status) || fail "status failed"
  printf '%s\n' "$status_out" | grep -q 'enabled: true' || fail "status missing enabled: true"

  # Wedge-alarm ntfy directive in fm-supervise-daemon.sh
  local alarm_log="$h/alarm.log"
  cat > "$h/alarm-rec.sh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "$1" "$2" >> "${FM_ALARM_REC_LOG}"
SH
  chmod +x "$h/alarm-rec.sh"
  (
    # shellcheck disable=SC2030,SC2031
    export FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config"
    export FM_WEDGE_ALARM_CHANNEL="ntfy" FM_WEDGE_ALARM_EXEC="$h/alarm-rec.sh" FM_ALARM_REC_LOG="$alarm_log"
    # shellcheck source=bin/fm-supervise-daemon.sh
    . "$ROOT/bin/fm-supervise-daemon.sh"
    wedge_alarm_notify "away-mode wedged" "$h/state/.subsuper-inject-wedged"
  ) || fail "wedge_alarm_notify failed"
  grep -q '^ntfy|away-mode wedged$' "$alarm_log" || fail "wedge_alarm_notify did not fire ntfy channel"

  # The default ntfy fallback runs bin/fm-notify.sh itself (no notifier seam), so a
  # broken hook invocation must surface here instead of crashing the daemon later.
  local mock_log="$h/wedge-mock.jsonl"
  : > "$mock_log"
  (
    # shellcheck disable=SC2030,SC2031
    export FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_CONFIG_OVERRIDE="$h/config"
    export FM_NTFY_TRANSPORT=mock FM_NTFY_MOCK_LOG="$mock_log"
    # shellcheck source=bin/fm-supervise-daemon.sh
    . "$ROOT/bin/fm-supervise-daemon.sh"
    FM_WEDGE_ALARM_EXEC='' FM_WEDGE_ALARM_CHANNEL="ntfy" \
      wedge_alarm_notify "away-mode escalations WEDGED 900s undelivered - see $h/state/.subsuper-inject-wedged" \
        "$h/state/.subsuper-inject-wedged"
  ) || fail "wedge_alarm_notify ntfy fallback failed"
  grep -q '"class":"wedge_alarm"' "$mock_log" \
    || fail "wedge_alarm_notify ntfy fallback did not page"
  local alarm_body
  alarm_body=$(mock_last_field "$mock_log" body)
  if printf '%s' "$alarm_body" | grep -qE 'WEDGED|undelivered|900s|subsuper-inject-wedged'; then
    fail "wedge_alarm_notify ntfy fallback leaked the daemon summary: $alarm_body"
  fi

  pass "AFK contract, secondmate non-inheritance, CLI status/dry-run, and wedge-alarm verified"
}

fm_test_run \
  test_default_off \
  test_config_validation \
  test_filtering_and_priority \
  test_redaction_and_strict \
  test_plain_english_pages \
  test_cross_hook_dedupe \
  test_overdue_decision_identity \
  test_noise_control_and_posture \
  test_http_reliability \
  test_integrations
