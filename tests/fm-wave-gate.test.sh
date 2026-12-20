#!/usr/bin/env bash
# Tests for C7 deterministic CI-on-main wave gate (bin/fm-wave-gate.sh).
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
TASKS_AXI_BIN=$(command -v tasks-axi || true)
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-wave-gate)
# shellcheck disable=SC2034
CAPTAIN_HOLD="$ROOT/bin/fm-captain-hold.sh"
WAVE_GATE="$ROOT/bin/fm-wave-gate.sh"

make_wave_home() {
  local name=$1 home
  home=$(make_home "$name")
  mkdir -p "$home/config" "$home/state" "$home/data"
  printf 'backlog-backend=manual\n' > "$home/config/backlog"
  printf '%s\n' "$home"
}

make_gh_stub() {
  local dir=$1 state_dir=$2
  mkdir -p "$dir"
  cat > "$dir/gh" <<EOF
#!/usr/bin/env bash
set -eu
if [ "\${1:-}" = "api" ]; then
  paginate=0
  for arg in "\$@"; do [ "\$arg" != "--paginate" ] || paginate=1; done
  endpoint=\${!#}
  case "\$endpoint" in
    repos/org/app/pulls/10)
      cat "$state_dir/pr10.json"
      ;;
    "repos/org/app/actions/runs?head_sha="*)
      cat "$state_dir/runs.json"
      ;;
    repos/org/app/actions/runs/502/jobs*)
      cat "$state_dir/jobs-502.json"
      ;;
    repos/org/app/actions/runs/501/jobs*)
      cat "$state_dir/jobs.json"
      if [ "\$paginate" = 1 ] && [ -f "$state_dir/jobs-page2.json" ]; then
        cat "$state_dir/jobs-page2.json"
      fi
      ;;
    repos/org/app/compare/*)
      cat "$state_dir/compare.json"
      ;;
    *)
      echo "unexpected api endpoint: \$endpoint" >&2
      exit 1
      ;;
  esac
  exit 0
fi
exit 1
EOF
  chmod +x "$dir/gh"
}

seed_api_fixtures() {
  local d=$1
  mkdir -p "$d"
  cat > "$d/pr10.json" <<'JSON'
{"merged":true,"merge_commit_sha":"deadbeef111","merged_at":"2026-12-19T10:00:00Z","base":{"sha":"base000"}}
JSON
  cat > "$d/runs.json" <<'JSON'
{"workflow_runs":[{"id":501}]}
JSON
  cat > "$d/jobs.json" <<'JSON'
{"jobs":[{"name":"acceptance-e2e","status":"completed","conclusion":"success"}]}
JSON
  cat > "$d/compare.json" <<'JSON'
{"files":[{"filename":"src/app.py"}]}
JSON
}

test_wave_gate_passes_with_trailing_newline_charter_actions_api_and_compare_api() {
  local home api_dir stub_bin charter junit out show_next
  home=$(make_wave_home pass)
  api_dir="$TMP_ROOT/api-pass"
  stub_bin="$TMP_ROOT/bin-pass"
  seed_api_fixtures "$api_dir"
  make_gh_stub "$stub_bin" "$api_dir"

  charter="$TMP_ROOT/charter-pass.md"
  printf 'Wave 1 charter: ship feature X\n\n' > "$charter"
  run_captain "$home" hold charter-w1 --title "Approve Wave 1 charter" --reason "Sign charter" >/dev/null
  run_captain "$home" answer charter-w1 --decision-file "$charter" >/dev/null

  (cd "$home" && tasks-axi add w1-pr1 "Wave 1 PR 1" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-pr1.meta"
  (cd "$home" && tasks-axi add w2-next "Wave 2 task" --repo app --blocked-by w1-pr1) >/dev/null

  junit="$TMP_ROOT/junit-pass.xml"
  cat > "$junit" <<'XML'
<testsuite tests="3" failures="0" errors="0" skipped="0"></testsuite>
XML

  out=$(PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-w1 --job acceptance-e2e \
    --wave-tasks w1-pr1 --next-tasks w2-next --junit "$junit" \
    --test-paths "tests/acceptance/") || fail "wave gate failed on valid inputs"

  assert_contains "$out" "passed: app/w1" "missing pass output"
  [ -s "$home/state/wave-gate-app-w1.passed" ] || fail "missing .passed receipt"
  show_next=$(cd "$home" && tasks-axi show w2-next --full)
  assert_not_contains "$show_next" "blocked-by:w1-pr1" "w2-next was not unblocked"
  pass "wave gate passes with trailing-newline charter, Actions API, Compare API, and JUnit"
}

test_wave_gate_refuses_digest_mismatch_compare_test_tamper_and_vacuous_junit() {
  local home api_dir stub_bin charter junit rc
  home=$(make_wave_home refuse)
  api_dir="$TMP_ROOT/api-refuse"
  stub_bin="$TMP_ROOT/bin-refuse"
  seed_api_fixtures "$api_dir"
  make_gh_stub "$stub_bin" "$api_dir"

  charter="$TMP_ROOT/charter-refuse.md"
  printf 'Original charter\n' > "$charter"
  run_captain "$home" hold charter-r --title "Approve charter" --reason "Sign" >/dev/null
  run_captain "$home" answer charter-r --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-r "PR" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-r.meta"
  (cd "$home" && tasks-axi add w2-r "Next" --repo app) >/dev/null
  junit="$TMP_ROOT/junit-refuse.xml"
  cat > "$junit" <<'XML'
<testsuite tests="2" failures="0" errors="0" skipped="0"></testsuite>
XML

  # 1. Digest mismatch
  printf 'Tampered charter\n' > "$charter"
  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-r --job acceptance-e2e \
    --wave-tasks w1-r --next-tasks w2-r --junit "$junit" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "digest mismatch should fail"

  # Restore charter & reset failures, test 2. Compare freeze-violation
  printf 'Original charter\n' > "$charter"
  rm -f "$home/state/wave-gate-app-w1.failures"
  cat > "$api_dir/compare.json" <<'JSON'
{"files":[{"filename":"tests/acceptance/smoke.spec.ts"}]}
JSON
  rc=0
  local err_out
  err_out=$(PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-r --job acceptance-e2e \
    --wave-tasks w1-r --next-tasks w2-r --junit "$junit" \
    --test-paths "tests/acceptance/" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "compare freeze-violation should fail"
  assert_contains "$err_out" "freeze-violation" "missing freeze-violation message"

  # Restore compare & reset failures, test 3. Vacuous JUnit (tests=0)
  seed_api_fixtures "$api_dir"
  rm -f "$home/state/wave-gate-app-w1.failures"
  cat > "$junit" <<'XML'
<testsuite tests="0" failures="0" errors="0" skipped="0"></testsuite>
XML
  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-r --job acceptance-e2e \
    --wave-tasks w1-r --next-tasks w2-r --junit "$junit" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "vacuous JUnit should fail"

  pass "wave gate refuses digest mismatch, compare test tamper, and vacuous JUnit"
}

test_wave_gate_circuit_breaker_holds_after_two_consecutive_failures() {
  local home api_dir stub_bin charter rc show_next
  home=$(make_wave_home breaker)
  api_dir="$TMP_ROOT/api-breaker"
  stub_bin="$TMP_ROOT/bin-breaker"
  seed_api_fixtures "$api_dir"
  make_gh_stub "$stub_bin" "$api_dir"

  charter="$TMP_ROOT/charter-breaker.md"
  printf 'Breaker charter\n' > "$charter"
  run_captain "$home" hold charter-b --title "Approve charter" --reason "Sign" >/dev/null
  run_captain "$home" answer charter-b --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-b "PR" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-b.meta"
  (cd "$home" && tasks-axi add w2-b "Next" --repo app) >/dev/null

  # Force CI failure
  cat > "$api_dir/jobs.json" <<'JSON'
{"jobs":[{"name":"acceptance-e2e","status":"completed","conclusion":"failure"}]}
JSON

  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-b --job acceptance-e2e \
    --wave-tasks w1-b --next-tasks w2-b >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "first failure should exit 1 (got $rc)"

  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-b --job acceptance-e2e \
    --wave-tasks w1-b --next-tasks w2-b >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "second consecutive failure should exit 2 (got $rc)"

  show_next=$(cd "$home" && tasks-axi show w2-b --full)
  assert_contains "$show_next" "hold_kind: captain" "circuit breaker did not hold w2-b"
  pass "wave gate circuit breaker holds first next-task after two consecutive failures"
}

test_wave_gate_finds_required_job_on_a_later_jobs_page() {
  local home api_dir stub_bin charter junit out
  home=$(make_wave_home paged)
  api_dir="$TMP_ROOT/api-paged"
  stub_bin="$TMP_ROOT/bin-paged"
  seed_api_fixtures "$api_dir"
  cat > "$api_dir/jobs.json" <<'JSON'
{"total_count":2,"jobs":[{"name":"lint","status":"completed","conclusion":"success"}]}
JSON
  cat > "$api_dir/jobs-page2.json" <<'JSON'
{"total_count":2,"jobs":[{"name":"acceptance-e2e","status":"completed","conclusion":"success"}]}
JSON
  make_gh_stub "$stub_bin" "$api_dir"

  charter="$TMP_ROOT/charter-paged.md"
  printf 'Wave 1 charter: ship feature X\n' > "$charter"
  run_captain "$home" hold charter-w1 --title "Approve Wave 1 charter" --reason "Sign charter" >/dev/null
  run_captain "$home" answer charter-w1 --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-pr1 "Wave 1 PR 1" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-pr1.meta"
  (cd "$home" && tasks-axi add w2-next "Wave 2 task" --repo app --blocked-by w1-pr1) >/dev/null
  junit="$TMP_ROOT/junit-paged.xml"
  printf '<testsuite tests="3" failures="0" errors="0" skipped="0"></testsuite>\n' > "$junit"

  out=$(PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-w1 --job acceptance-e2e \
    --wave-tasks w1-pr1 --next-tasks w2-next --junit "$junit") \
    || fail "wave gate missed a required job listed on the second jobs page"
  assert_contains "$out" "passed: app/w1" "missing pass output for paged jobs"
  pass "wave gate reads every jobs page when looking for the required job"
}

test_wave_gate_unblocks_a_next_task_that_was_really_blocked_by_the_wave() {
  # Oracle: C7 says a passing gate only unblocks queued next-wave tasks. A next task
  # blocked by the wave PR task must be blocked before the gate and unblocked after it,
  # and the wave PR task itself must stay untouched (the gate never merges or closes it).
  local home api_dir stub_bin charter before after wave_after
  home=$(make_wave_home real-unblock)
  api_dir="$TMP_ROOT/api-real-unblock"
  stub_bin="$TMP_ROOT/bin-real-unblock"
  seed_api_fixtures "$api_dir"
  make_gh_stub "$stub_bin" "$api_dir"
  charter="$TMP_ROOT/charter-real-unblock.md"
  printf 'Wave 1 charter\n' > "$charter"
  run_captain "$home" hold charter-w1 --title "Approve Wave 1 charter" --reason "Sign charter" >/dev/null
  run_captain "$home" answer charter-w1 --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-pr1 "Wave 1 PR 1" --repo app) >/dev/null || fail "could not add w1-pr1"
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-pr1.meta"
  (cd "$home" && tasks-axi add w2-next "Wave 2 task" --repo app --blocked-by w1-pr1) >/dev/null \
    || fail "could not add a w2-next task blocked by w1-pr1"
  before=$(cd "$home" && tasks-axi show w2-next --full) || fail "w2-next does not exist before the gate"
  assert_contains "$before" "blocked: yes" "w2-next was not blocked before the gate"

  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-w1 --job acceptance-e2e \
    --wave-tasks w1-pr1 --next-tasks w2-next >/dev/null || fail "wave gate failed on valid inputs"

  after=$(cd "$home" && tasks-axi show w2-next --full) || fail "w2-next disappeared after the gate"
  assert_contains "$after" "blocked: no" "passing gate did not unblock w2-next"
  wave_after=$(cd "$home" && tasks-axi show w1-pr1 --full) || fail "w1-pr1 disappeared after the gate"
  assert_not_contains "$wave_after" "state: done" "wave gate closed the wave PR task"
  pass "wave gate unblocks a next task that was really blocked by the wave and leaves the wave task alone"
}

test_wave_gate_waits_without_counting_failure_while_ci_is_pending() {
  # Oracle: GitHub Actions job status values (queued, in_progress, completed) and a
  # run list that is still empty right after merge mean CI has not finished, not
  # that it failed. The gate must exit 3, leave the failure counter alone, and
  # never trip the two-failure captain hold, however many times it is retried.
  local home api_dir stub_bin charter rc case_name show_next
  home=$(make_wave_home pending)
  api_dir="$TMP_ROOT/api-pending"
  stub_bin="$TMP_ROOT/bin-pending"
  seed_api_fixtures "$api_dir"
  make_gh_stub "$stub_bin" "$api_dir"
  charter="$TMP_ROOT/charter-pending.md"
  printf 'Pending charter\n' > "$charter"
  run_captain "$home" hold charter-p --title "Approve charter" --reason "Sign" >/dev/null
  run_captain "$home" answer charter-p --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-p "PR" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-p.meta"
  (cd "$home" && tasks-axi add w2-p "Next" --repo app --blocked-by w1-p) >/dev/null

  for case_name in queued in_progress no-run; do
    seed_api_fixtures "$api_dir"
    case "$case_name" in
      no-run) printf '{"total_count":0,"workflow_runs":[]}\n' > "$api_dir/runs.json" ;;
      *) printf '{"workflow_runs":[{"id":501,"status":"%s"}]}\n' "$case_name" > "$api_dir/runs.json"
         printf '{"jobs":[{"name":"acceptance-e2e","status":"%s","conclusion":null}]}\n' "$case_name" > "$api_dir/jobs.json" ;;
    esac
    for _ in 1 2; do
      rc=0
      PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
        --charter "$charter" --charter-task charter-p --job acceptance-e2e \
        --wave-tasks w1-p --next-tasks w2-p >/dev/null 2>&1 || rc=$?
      [ "$rc" -eq 3 ] || fail "$case_name CI should exit 3 (pending), got $rc"
    done
    [ ! -s "$home/state/wave-gate-app-w1.failures" ] || fail "$case_name CI advanced the failure counter"
    [ ! -e "$home/state/wave-gate-app-w1.passed" ] || fail "$case_name CI wrote a pass receipt"
  done
  show_next=$(cd "$home" && tasks-axi show w2-p --full)
  assert_not_contains "$show_next" "hold_kind: captain" "pending CI captain-held the next task"
  assert_contains "$show_next" "blocked: yes" "pending CI unblocked the next task"
  pass "wave gate waits (exit 3) without counting queued, in-progress, or missing CI runs as failures"
}

test_wave_gate_counts_failure_when_an_unrelated_run_is_still_incomplete() {
  # Oracle: the gate is about the named --job. A completed acceptance-e2e with
  # conclusion=failure is a real CI failure even when another workflow run on the
  # same commit (for example a deploy waiting for environment approval, status
  # "waiting") has no such job. Exit 1 and a counter of 1, not a pending exit 3.
  local home api_dir stub_bin charter rc
  home=$(make_wave_home unrelated-pending)
  api_dir="$TMP_ROOT/api-unrelated-pending"
  stub_bin="$TMP_ROOT/bin-unrelated-pending"
  seed_api_fixtures "$api_dir"
  printf '{"workflow_runs":[{"id":502,"status":"waiting"},{"id":501,"status":"completed"}]}\n' > "$api_dir/runs.json"
  printf '{"jobs":[{"name":"deploy","status":"waiting","conclusion":null}]}\n' > "$api_dir/jobs-502.json"
  printf '{"jobs":[{"name":"acceptance-e2e","status":"completed","conclusion":"failure"}]}\n' > "$api_dir/jobs.json"
  make_gh_stub "$stub_bin" "$api_dir"
  charter="$TMP_ROOT/charter-unrelated-pending.md"
  printf 'Unrelated pending charter\n' > "$charter"
  run_captain "$home" hold charter-u --title "Approve charter" --reason "Sign" >/dev/null
  run_captain "$home" answer charter-u --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-u "PR" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-u.meta"
  (cd "$home" && tasks-axi add w2-u "Next" --repo app --blocked-by w1-u) >/dev/null

  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-u --job acceptance-e2e \
    --wave-tasks w1-u --next-tasks w2-u >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "failed job beside an unrelated incomplete run should exit 1, got $rc"
  [ "$(tr -dc '0-9' < "$home/state/wave-gate-app-w1.failures")" = 1 ] || fail "failure counter should be 1"
  pass "wave gate counts a failed job even while an unrelated run is still incomplete"
}

test_wave_gate_waits_when_the_jobs_request_fails_for_an_in_progress_run() {
  # Oracle: a transient forge API error says nothing about CI health. When the only
  # run on the merge commit is still in_progress and its jobs request errors, the
  # gate must wait (exit 3) and leave the failure counter untouched.
  local home api_dir stub_bin charter rc
  home=$(make_wave_home jobs-error)
  api_dir="$TMP_ROOT/api-jobs-error"
  stub_bin="$TMP_ROOT/bin-jobs-error"
  seed_api_fixtures "$api_dir"
  printf '{"workflow_runs":[{"id":503,"status":"in_progress"}]}\n' > "$api_dir/runs.json"
  make_gh_stub "$stub_bin" "$api_dir"
  charter="$TMP_ROOT/charter-jobs-error.md"
  printf 'Jobs error charter\n' > "$charter"
  run_captain "$home" hold charter-e --title "Approve charter" --reason "Sign" >/dev/null
  run_captain "$home" answer charter-e --decision-file "$charter" >/dev/null
  (cd "$home" && tasks-axi add w1-e "PR" --repo app) >/dev/null
  printf 'pr=https://github.com/org/app/pull/10\n' > "$home/state/w1-e.meta"
  (cd "$home" && tasks-axi add w2-e "Next" --repo app --blocked-by w1-e) >/dev/null

  rc=0
  PATH="$stub_bin:$PATH" FM_HOME="$home" "$WAVE_GATE" app w1 \
    --charter "$charter" --charter-task charter-e --job acceptance-e2e \
    --wave-tasks w1-e --next-tasks w2-e >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "jobs-request error on an in-progress run should exit 3, got $rc"
  [ ! -s "$home/state/wave-gate-app-w1.failures" ] || fail "jobs-request error advanced the failure counter"
  pass "wave gate waits when the jobs request fails for an in-progress run"
}

test_wave_gate_passes_with_trailing_newline_charter_actions_api_and_compare_api
test_wave_gate_finds_required_job_on_a_later_jobs_page
test_wave_gate_refuses_digest_mismatch_compare_test_tamper_and_vacuous_junit
test_wave_gate_circuit_breaker_holds_after_two_consecutive_failures
test_wave_gate_unblocks_a_next_task_that_was_really_blocked_by_the_wave
test_wave_gate_waits_without_counting_failure_while_ci_is_pending
test_wave_gate_counts_failure_when_an_unrelated_run_is_still_incomplete
test_wave_gate_waits_when_the_jobs_request_fails_for_an_in_progress_run

echo "# fm-wave-gate.test.sh: all assertions passed"
