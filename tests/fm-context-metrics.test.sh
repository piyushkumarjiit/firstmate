#!/usr/bin/env bash
# tests/fm-context-metrics.test.sh - bin/fm-context-metrics.sh: the frozen
# tool-output classifier, compactions per 24h, the lost-overnight-run and
# missed-escalation metrics, and the read-only guarantee, driven through the
# executable against a fixture transcript (tests/fixtures/context-metrics).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

METRICS="$ROOT/bin/fm-context-metrics.sh"
FIXTURE="$ROOT/tests/fixtures/context-metrics/transcript.jsonl"
TMP_ROOT=$(fm_test_tmproot fm-context-metrics-tests)
NOW=1797300000

make_world() {  # prints the world dir: home/state and transcripts/
  local w="$TMP_ROOT/world-$1"
  mkdir -p "$w/home/state" "$w/transcripts"
  cp "$FIXTURE" "$w/transcripts/main.jsonl"
  # A sidechain-only file and a non-jsonl file must not matter.
  : > "$w/transcripts/notes.txt"
  printf '%s\n' "$w"
}

write_state() {  # <world>
  local s="$1/home/state"
  # Task A: live NOW-79000 .. NOW-40000. Task B: unterminated, meta present.
  cat > "$s/task-a.status" <<EOF
working [at=$((NOW - 79000))]: started
paused [wait=job] [at=$((NOW - 60000))]: waiting
done [at=$((NOW - 40000))]: ready
EOF
  printf 'working [at=%s]: started\n' "$((NOW - 20000))" > "$s/task-b.status"
  : > "$s/task-b.meta"
  # Host log: a short gap with no live task, then a long gap with live task A,
  # then an open tail with live tasks.
  {
    printf '%s\tstart\tgen=g1\tprimary=claude\n' "$((NOW - 86000))"
    printf '%s\ttake-over\tarm=1\n' "$((NOW - 80000))"
    printf '%s\tstart\tgen=g2\tprimary=claude\n' "$((NOW - 50000))"
    printf '%s\tstart\tgen=g3\tprimary=claude\n' "$((NOW - 49000))"
    printf '%s\tpass-through\tstandin\tsignal: x\n' "$((NOW - 31000))"
    printf '%s\thandled\tturn=t1\tposture=standin\trc=0\treports=1\n' "$((NOW - 30000))"
    printf '%s\thandled\tturn=t2\tposture=attended\trc=0\treports=1\n' "$((NOW - 29000))"
    printf '%s\tpass-through\tstandin\tcheck: y\n' "$((NOW - 28000))"
    printf '%s\tpass-through\tattended\tmain-only\tcheck: z\n' "$((NOW - 27000))"
  } > "$s/.supervision-host.log"
}

run_metrics() {  # <world> <args...>
  local w=$1
  shift
  "$METRICS" --home "$w/home" --transcripts "$w/transcripts" --now "$NOW" "$@"
}

json_field() {  # <json-file> <python expression over d>
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}

test_classifier_attributes_every_category_and_skips_sidechains_and_old_results() {
  local w out
  w=$(make_world classify)
  write_state "$w"
  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "metrics run failed"
  out="$w/out.json"
  assert_equals 100 "$(json_field "$out" "d['tool_output']['categories']['script_output']['chars']")" "compound command with a fleet script is script_output"
  assert_equals 40 "$(json_field "$out" "d['tool_output']['categories']['bash_data_read']['chars']")" "cat of data/ is bash_data_read and the sidechain copy is not counted"
  assert_equals 20 "$(json_field "$out" "d['tool_output']['categories']['bash_projects_read']['chars']")" "sed of projects/ is bash_projects_read"
  assert_equals 10 "$(json_field "$out" "d['tool_output']['categories']['transcripts']['chars']")" "tail of a .claude/projects transcript is transcripts, not projects"
  assert_equals 8 "$(json_field "$out" "d['tool_output']['categories']['bash_state_config_read']['chars']")" "grep of state/ is bash_state_config_read"
  assert_equals 6 "$(json_field "$out" "d['tool_output']['categories']['other_bash']['chars']")" "an ad-hoc python command is other_bash"
  assert_equals 30 "$(json_field "$out" "d['tool_output']['categories']['read_data']['chars']")" "Read of data/ with list content is read_data"
  assert_equals 4 "$(json_field "$out" "d['tool_output']['categories']['read_projects']['chars']")" "Read of projects/ is read_projects"
  assert_equals 2 "$(json_field "$out" "d['tool_output']['categories']['other_tool']['chars']")" "non Bash/Read tools are other_tool"
  assert_equals 220 "$(json_field "$out" "d['tool_output']['total_chars']")" "results outside the window are excluded from the total"
  assert_equals 1 "$(json_field "$out" "d['classifier_version']")" "the classifier version is reported"
  assert_equals 1 "$(json_field "$out" "d['transcripts']['files']")" "only *.jsonl files are read"
  pass "the frozen classifier attributes each result to one category and ignores sidechains and out-of-window results"
}

test_compactions_scale_to_24h_and_context_tokens_are_sampled() {
  local w out
  w=$(make_world compact)
  write_state "$w"
  run_metrics "$w" --hours 24 --json > "$w/a.json" || fail "24h run failed"
  run_metrics "$w" --hours 48 --json > "$w/b.json" || fail "48h run failed"
  out="$w/a.json"
  assert_equals 2 "$(json_field "$out" "d['compactions']['count']")" "two in-window compactions at 24h"
  assert_equals 2.0 "$(json_field "$out" "d['compactions']['per_24h']")" "24h window leaves the rate unscaled"
  assert_equals 1.0 "$(json_field "$w/b.json" "d['compactions']['per_24h']")" "a 48h window halves the per-24h rate"
  assert_equals 260000 "$(json_field "$out" "d['compactions']['median_pre_tokens']")" "median pre-compaction tokens"
  assert_equals 100002 "$(json_field "$out" "d['context_tokens']['median']")" "context per turn sums input, cache creation and cache read"
  pass "compactions per 24h scale with the window and context tokens come from message usage"
}

test_lost_overnight_run_needs_a_long_gap_overlapping_live_task_time() {
  local w out
  w=$(make_world lost)
  write_state "$w"
  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "metrics run failed"
  out="$w/out.json"
  assert_equals 2 "$(json_field "$out" "d['lost_overnight_runs']['count']")" "the long live gap and the open live tail are lost; the idle early gap is not"
  assert_equals "$((NOW - 80000))" "$(json_field "$out" "d['lost_overnight_runs']['gaps'][0]['from']")" "first lost gap starts at the take-over"
  assert_equals 29000 "$(json_field "$out" "d['lost_overnight_runs']['gaps'][0]['live_s']")" "live time counts only task A overlap"
  assert_equals True "$(json_field "$out" "d['lost_overnight_runs']['gaps'][1]['open']")" "the tail up to now is flagged open"
  # Without any live task the same host log loses nothing.
  rm -f "$w/home/state/task-a.status" "$w/home/state/task-b.status" "$w/home/state/task-b.meta"
  run_metrics "$w" --hours 24 --json > "$w/idle.json" || fail "idle run failed"
  assert_equals 0 "$(json_field "$w/idle.json" "d['lost_overnight_runs']['count']")" "gaps with no live task are not lost runs"
  pass "lost overnight run requires more than 30 minutes without start/take-over while a task was live"
}

test_missed_escalation_is_a_host_handled_close_under_standin() {
  local w out
  w=$(make_world missed)
  write_state "$w"
  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "metrics run failed"
  out="$w/out.json"
  assert_equals 1 "$(json_field "$out" "d['missed_escalations']['count']")" "only the standin-posture handled close is missed"
  assert_equals 2 "$(json_field "$out" "d['missed_escalations']['standin_pass_throughs']")" "stand-in pass-throughs are counted for context"
  assert_equals "$((NOW - 30000))" "$(json_field "$out" "d['missed_escalations']['rows'][0]['at']")" "the row names the offending close"
  pass "a handled close under posture=standin is a missed escalation and pass-throughs are not"
}

test_text_report_and_usage_errors() {
  local w text rc
  w=$(make_world text)
  write_state "$w"
  text=$(run_metrics "$w" --hours 24) || fail "text run failed"
  assert_contains "$text" "classifier=v1" "text header names the classifier version"
  assert_contains "$text" "script_output" "text lists categories"
  assert_contains "$text" "lost overnight runs: 2" "text reports lost runs"
  assert_contains "$text" "missed escalations: 1" "text reports missed escalations"
  rc=0
  "$METRICS" --home "$w/home" --transcripts "$w/nope" > /dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "a missing transcript directory is a usage error"
  rc=0
  run_metrics "$w" --hours 0 > /dev/null 2>&1 || rc=$?
  assert_equals 2 "$rc" "a non-positive window is a usage error"
  assert_contains "$("$METRICS" --help)" "Usage:" "--help prints the header usage"
  pass "text output carries every metric and bad inputs exit 2"
}

test_run_never_writes_anything() {
  local w before after
  w=$(make_world readonly)
  write_state "$w"
  before=$(cd "$w" && find . -type f -exec cksum {} + | sort; find . -type f -exec stat -c '%n %Y' {} + | sort)
  run_metrics "$w" --hours 24 > /dev/null || fail "metrics run failed"
  run_metrics "$w" --hours 24 --json > /dev/null || fail "json run failed"
  after=$(cd "$w" && find . -type f -exec cksum {} + | sort; find . -type f -exec stat -c '%n %Y' {} + | sort)
  assert_equals "$before" "$after" "no file was created, changed or touched"
  pass "the metrics run leaves transcripts, state and the host log untouched"
}

test_long_healthy_park_reports_no_lost_gap_and_real_watch_gap_does() {
  local w out s
  w=$(make_world watch-park)
  s="$w/home/state"
  printf 'working [at=%s]: started\n' "$((NOW - 50000))" > "$s/task-p.status"
  : > "$s/task-p.meta"
  # Host log has only a single start at NOW-50000 (a long healthy park).
  printf '%s\tstart\tgen=g1\tprimary=claude\n' "$((NOW - 50000))" > "$s/.supervision-host.log"
  # Watcher cycles cover the entire park with no gap > 1800s.
  {
    printf 'arm_pid=101\twatcher_pid=201\torigin=spawned\tstarted_at=%s\tended_at=%s\texit_code=0\tsignal=none\treason=park\tbeacon_age=0\tlock_before=a\tlock_after=b\tsuccessor=none\n' "$((NOW - 50000))" "$((NOW - 25000))"
    printf 'arm_pid=102\twatcher_pid=202\torigin=spawned\tstarted_at=%s\tended_at=%s\texit_code=0\tsignal=none\treason=park\tbeacon_age=0\tlock_before=a\tlock_after=b\tsuccessor=none\n' "$((NOW - 25000))" "$NOW"
  } > "$s/.watch-cycle-exits.log"
  run_metrics "$w" --hours 24 --json > "$w/healthy.json" || fail "healthy park run failed"
  assert_equals 0 "$(json_field "$w/healthy.json" "d['lost_overnight_runs']['count']")" "a long healthy park covered by watcher cycles must report no lost gap"

  # Now leave a real 10000s unwatched gap between NOW-40000 and NOW-30000.
  {
    printf 'arm_pid=101\twatcher_pid=201\torigin=spawned\tstarted_at=%s\tended_at=%s\texit_code=0\tsignal=none\treason=park\tbeacon_age=0\tlock_before=a\tlock_after=b\tsuccessor=none\n' "$((NOW - 86400))" "$((NOW - 40000))"
    printf 'arm_pid=102\twatcher_pid=202\torigin=spawned\tstarted_at=%s\tended_at=%s\texit_code=0\tsignal=none\treason=park\tbeacon_age=0\tlock_before=a\tlock_after=b\tsuccessor=none\n' "$((NOW - 30000))" "$NOW"
  } > "$s/.watch-cycle-exits.log"
  run_metrics "$w" --hours 24 --json > "$w/gap.json" || fail "real gap run failed"
  out="$w/gap.json"
  assert_equals 1 "$(json_field "$out" "d['lost_overnight_runs']['count']")" "a real unwatched gap in watcher cycles must be reported"
  assert_equals "$((NOW - 40000))" "$(json_field "$out" "d['lost_overnight_runs']['gaps'][0]['from']")" "gap starts when watcher stopped"
  assert_equals "$((NOW - 30000))" "$(json_field "$out" "d['lost_overnight_runs']['gaps'][0]['to']")" "gap ends when watcher resumed"
  assert_equals 10000 "$(json_field "$out" "d['lost_overnight_runs']['gaps'][0]['live_s']")" "live_s measures live task overlap during the unwatched gap"
  pass "healthy long parks report no lost gap and real watcher-cycle gaps are reported"
}

test_decision_waits_report_long_open_decisions() {
  local w s out text
  w=$(make_world waits-long)
  s="$w/home/state"
  printf 'kind=ship\n' > "$s/A.meta"
  printf 'needs-decision [at=%d] [key=gate-review]: f\n' "$((NOW - 20400))" > "$s/A.status"
  printf 'kind=ship\n' > "$s/B.meta"
  printf 'needs-decision [at=%d] [key=k1]: p\nresolved [at=%d] [key=k1]: ok\n' "$((NOW - 5000))" "$((NOW - 4400))" > "$s/B.status"
  printf 'kind=ship\n' > "$s/C.meta"
  printf 'needs-decision [at=%d] [key=captain-hold-c-1]: x\n' "$((NOW - 30000))" > "$s/C.status"

  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 2 "$(json_field "$out" "d['decision_waits']['count']")" "count excludes captain-hold"
  assert_equals 1 "$(json_field "$out" "d['decision_waits']['open_now']")" "only A is open"
  assert_equals 1 "$(json_field "$out" "d['decision_waits']['over_threshold']")" "only A exceeds 1800s"
  assert_equals 20400 "$(json_field "$out" "d['decision_waits']['max_wait_s']")" "max_wait_s is A"
  assert_equals "A" "$(json_field "$out" "d['decision_waits']['max_task']")" "max_task is A"
  assert_equals "A" "$(json_field "$out" "d['decision_waits']['rows'][0]['task']")" "rows[0] is A"
  assert_equals 0 "$(json_field "$out" "sum(1 for r in d['decision_waits']['rows'] if r['task'] == 'C')")" "no row for C"
  text=$(run_metrics "$w" --hours 24) || fail "text run failed"
  assert_contains "$text" "decision waits: 2" "text reports 2 decision waits"
  pass "decision waits report long open decisions and exclude captain-hold"
}

test_decision_waits_follow_the_shared_fold() {
  local w s out
  w=$(make_world waits-fold)
  s="$w/home/state"
  printf 'kind=ship\n' > "$s/S.meta"
  printf 'needs-decision [at=%d] [key=k1]: p\ndone [at=%d]: ok\n' "$((NOW - 5000))" "$((NOW - 1000))" > "$s/S.status"
  printf 'kind=secondmate\n' > "$s/M.meta"
  printf 'blocked [at=%d] [key=k2]: p\ndone [at=%d]: ok\n' "$((NOW - 4000))" "$((NOW - 1000))" > "$s/M.status"

  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 1 "$(json_field "$out" "d['decision_waits']['open_now']")" "ship done clears, secondmate done keeps open"
  assert_equals "M" "$(json_field "$out" "d['decision_waits']['rows'][0]['task']")" "open row is M"
  pass "decision waits follow the shared fold"
}

test_decision_waits_skip_unstamped_and_keyless() {
  local w s out text
  w=$(make_world waits-skip)
  s="$w/home/state"
  printf 'kind=ship\n' > "$s/U.meta"
  printf 'needs-decision [key=k]: unstamped\nneeds-decision [at=%d]: keyless\n' "$((NOW - 5000))" > "$s/U.status"

  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 0 "$(json_field "$out" "d['decision_waits']['count']")" "count is 0"
  assert_equals 0 "$(json_field "$out" "d['decision_waits']['max_wait_s']")" "max_wait_s is 0"
  assert_equals True "$(json_field "$out" "d['decision_waits']['max_task'] is None")" "max_task is None"
  text=$(run_metrics "$w" --hours 24) || fail "text run failed"
  assert_contains "$text" "decision waits: 0" "text reports 0 decision waits"
  assert_not_contains "$text" "None" "text does not print None"
  pass "decision waits skip unstamped and keyless lines"
}

test_decision_waits_respect_state_override() {
  local w out
  w=$(make_world waits-state)
  mkdir -p "$w/alt-state"
  printf 'kind=ship\n' > "$w/alt-state/x.meta"
  printf 'needs-decision [at=%d] [key=k]: p\n' "$((NOW - 3000))" > "$w/alt-state/x.status"
  run_metrics "$w" --hours 24 --state "$w/alt-state" --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 1 "$(json_field "$out" "d['decision_waits']['count']")" "state override is respected"
  pass "decision waits respect --state override"
}

test_decision_wait_closed_after_pinned_now_counts_as_open() {
  local w s out
  w=$(make_world waits-future)
  s="$w/home/state"
  printf 'kind=ship\n' > "$s/F.meta"
  printf 'needs-decision [at=%d] [key=k]: p\nresolved [at=%d] [key=k]: ok\n' "$((NOW - 4000))" "$((NOW + 100))" > "$s/F.status"
  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 1 "$(json_field "$out" "d['decision_waits']['open_now']")" "closed after now counts as open"
  assert_equals True "$(json_field "$out" "d['decision_waits']['rows'][0]['closed'] is None")" "closed is None when open at now"
  pass "decision wait closed after pinned now counts as open"
}

test_metrics_version_is_reported() {
  local w out text
  w=$(make_world metrics-ver)
  write_state "$w"
  run_metrics "$w" --hours 24 --json > "$w/out.json" || fail "json run failed"
  out="$w/out.json"
  assert_equals 2 "$(json_field "$out" "d['metrics_version']")" "metrics_version is 2"
  assert_equals 1 "$(json_field "$out" "d['classifier_version']")" "classifier_version is 1"
  text=$(run_metrics "$w" --hours 24) || fail "text run failed"
  assert_contains "$text" "classifier=v1" "text contains classifier=v1"
  assert_contains "$text" "metrics=v2" "text contains metrics=v2"
  pass "metrics_version=2 and classifier_version=1 are reported"
}

test_classifier_attributes_every_category_and_skips_sidechains_and_old_results
test_compactions_scale_to_24h_and_context_tokens_are_sampled
test_lost_overnight_run_needs_a_long_gap_overlapping_live_task_time
test_missed_escalation_is_a_host_handled_close_under_standin
test_text_report_and_usage_errors
test_run_never_writes_anything
test_long_healthy_park_reports_no_lost_gap_and_real_watch_gap_does
test_decision_waits_report_long_open_decisions
test_decision_waits_follow_the_shared_fold
test_decision_waits_skip_unstamped_and_keyless
test_decision_waits_respect_state_override
test_decision_wait_closed_after_pinned_now_counts_as_open
test_metrics_version_is_reported
