#!/usr/bin/env bash
# Behavior tests for per-project GitHub token scoping (config/project-gh-token)
# across fm-gh-token-lib.sh, fm-pr-check.sh, fm-pr-merge.sh, fm-pr-poll.sh,
# fm-watch.sh, and fm-contributions.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TOKEN_LIB="$ROOT/bin/fm-gh-token-lib.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"
PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
PR_POLL="$ROOT/bin/fm-pr-poll.sh"
CONTRIBUTIONS="$ROOT/bin/fm-contributions.sh"
BASE_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-gh-token-tests)

GLOBAL_TOKEN="ghp_global_ambient_0000"
BAYMAP_TOKEN="ghp_baymap_classic_9999"
ALT_TOKEN="ghp_alt_classic_7777"
PR_HEAD="1111111111111111111111111111111111111111"
NOW="2026-09-16T08:00:00Z"

# Shared gh/gh-axi probe + PR/contributions fixture mock. Logs each call's
# GH_TOKEN, FM_GH_TOKEN presence, and full argv to $FM_TEST_GH_LOG without ever
# printing the token to stdout/stderr.
install_probe_forges() {
  local case_dir=$1
  mkdir -p "$case_dir/fakebin" "$case_dir/forge"
  : > "$case_dir/gh.log"
  : > "$case_dir/gh-axi.log"

  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'token=%s fm_tok=%s fm_file=%s argv=%s\n' \
  "${GH_TOKEN:-<unset>}" "${FM_GH_TOKEN:-<unset>}" "${FM_GH_TOKEN_FILE:-<unset>}" "$*" \
  >> "$FM_TEST_GH_LOG"
head_sha=${FM_TEST_HEAD_SHA:-1111111111111111111111111111111111111111}
case "${1:-} ${2:-}" in
  "pr view")
    case " $* " in
      *statusCheckRollup*)
        cat <<JSON
{"state":"${FM_TEST_PR_STATE:-OPEN}","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"$head_sha","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}
JSON
        ;;
      *" --json isDraft "*)
        printf '{"isDraft":false}\n'
        ;;
      *" --json headRefOid "*)
        printf '%s\n' "$head_sha"
        ;;
      *" --json headRefOid,reviewDecision "*)
        jq -n --arg head "$head_sha" '{headRefOid:$head,reviewDecision:"APPROVED"}'
        ;;
      *" --json state --jq .state "*)
        printf '%s\n' "${FM_TEST_PR_STATE:-OPEN}"
        ;;
      *" --json title,body "*)
        printf '{"title":"Fixture PR","body":"Summary"}\n'
        ;;
      *" --json url "*)
        printf 'https://github.com/o/r/pull/8\n'
        ;;
      *)
        cat <<JSON
{"state":"${FM_TEST_PR_STATE:-OPEN}","headRefOid":"$head_sha"}
JSON
        ;;
    esac
    ;;
  "pr merge")
    printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}"
    ;;
  "api graphql"*)
    if printf '%s' "$*" | grep -q 'reviewThreads'; then
      printf '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}}]\n'
    else
      printf 'state=%s\nmerged=%s\nqueued=false\nbase=main\n' \
        "${FM_TEST_GQL_STATE:-MERGED}" "${FM_TEST_GQL_MERGED:-true}"
    fi
    ;;
  "api "*)
    case " $* " in
      *"/rules/branches/"*"merge_queue"*)
        printf '[]\n'
        ;;
      *"/rules/branches/"*)
        printf '[{"type":"deletion"}]\n'
        ;;
      *"/branches/"*)
        printf '{"name":"main","protected":false,"protection":{"enabled":false,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}\n'
        ;;
      *"/pulls/8 "*)
        jq -n --arg head "$head_sha" '{state:"open",user:{login:"author"},head:{sha:$head},draft:false,mergeable:true,merged_at:null}'
        ;;
      *"/issues/"*"/events"*)
        printf '[]\n'
        ;;
      *"/issues/"*"/comments"*)
        printf '[]\n'
        ;;
      *"/pulls/"*"/reviews"*)
        printf '[]\n'
        ;;
      *"/pulls/"*"/comments"*)
        printf '[]\n'
        ;;
      *"/commits/"*"/check-runs"*)
        printf '[{"check_runs":[{"name":"ci","id":1,"status":"completed","conclusion":"success","started_at":"2026-09-16T08:00:00Z"}]}]\n'
        ;;
      *"/commits/"*"/statuses"*)
        printf '[[]]\n'
        ;;
      *" repos/o/r "*)
        printf '{"permissions":{"push":false}}\n'
        ;;
      *)
        printf '[]\n'
        ;;
    esac
    ;;
  *)
    printf 'unexpected gh invocation: %s\n' "$*" >&2
    exit 1
    ;;
esac
SH

  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'token=%s fm_tok=%s fm_file=%s argv=%s\n' \
  "${GH_TOKEN:-<unset>}" "${FM_GH_TOKEN:-<unset>}" "${FM_GH_TOKEN_FILE:-<unset>}" "$*" \
  >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    printf 'pull_request:\n  number: 8\n  state: %s\n' "${FM_TEST_GH_AXI_STATE:-merged}"
    ;;
  *)
    printf 'state=%s\n' "${FM_TEST_GH_AXI_STATE:-merged}"
    ;;
esac
SH

  chmod +x "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-axi"
}

assert_all_log_tokens() {
  local log_file=$1 expected=$2 label=$3 count=0 line
  [ -s "$log_file" ] || fail "$label: expected at least one gh invocation in $log_file"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    count=$((count + 1))
    assert_contains "$line" "token=$expected " "$label (line $count)"
    assert_contains "$line" "fm_tok=<unset> " "$label leaked FM_GH_TOKEN (line $count)"
    assert_contains "$line" "fm_file=<unset> " "$label leaked FM_GH_TOKEN_FILE (line $count)"
    assert_not_contains "$line" "argv=*$expected" "$label passed token on argv"
  done < "$log_file"
}

make_pr_sandbox() {
  local name=$1 proj_name=$2
  local dir="$TMP_ROOT/$name"
  mkdir -p "$dir/config" "$dir/data" "$dir/state" "$dir/projects/$proj_name" "$dir/tokens"
  fm_test_tasks_toml "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  fm_git_init_commit "$dir/wt"
  git -C "$dir/wt" update-ref refs/remotes/origin/main "$(git -C "$dir/wt" rev-parse HEAD)"
  fm_write_meta "$dir/state/task-1.meta" \
    "window=fm-task-1" \
    "worktree=$dir/wt" \
    "project=$dir/projects/$proj_name" \
    "kind=ship" \
    "mode=no-mistakes"
  install_probe_forges "$dir"
  printf '%s\n' "$dir"
}

test_lib_scoped_token_and_trim() {
  local dir out
  dir="$TMP_ROOT/lib-scoped"
  mkdir -p "$dir/config" "$dir/tokens"
  printf '  %s \t\n\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
  cat > "$dir/config/project-gh-token" <<EOF
# per-project GitHub tokens
other-proj   $dir/tokens/other.pat
baymap       $dir/tokens/baymap.pat
EOF

  out=$(GH_TOKEN="$GLOBAL_TOKEN" bash -c '
    set -eu
    . "$1"
    # Probe command prints env state and argv cleanly using distinct labels.
    baymap_out=$(fm_gh_exec "$2" "$3" bash -c '\''printf "in_tok=%s|fm_tok=%s|fm_file=%s|args=%s\n" "${GH_TOKEN:-}" "${FM_GH_TOKEN:-unset}" "${FM_GH_TOKEN_FILE:-unset}" "$*"'\'' _ probe --flag)
    after_parent="caller_tok=${GH_TOKEN:-}|caller_fm=${FM_GH_TOKEN:-unset}|caller_file=${FM_GH_TOKEN_FILE:-unset}"
    unconf_out=$(fm_gh_exec "$2" "unconfigured-proj" bash -c '\''printf "unconf_tok=%s\n" "${GH_TOKEN:-}"'\'')
    printf "%s\n%s\n%s\n" "$baymap_out" "$after_parent" "$unconf_out"
  ' _ "$TOKEN_LIB" "$dir/config" "$dir/projects/baymap/") \
    || fail "fm_gh_exec failed for configured and unconfigured projects: $out"

  assert_contains "$out" "in_tok=$BAYMAP_TOKEN|fm_tok=unset|fm_file=unset|args=probe --flag" \
    "configured project must receive trimmed GH_TOKEN inside child command only"
  assert_contains "$out" "caller_tok=$GLOBAL_TOKEN|caller_fm=unset|caller_file=unset" \
    "caller GH_TOKEN must stay untouched and helper vars unset after fm_gh_exec"
  assert_contains "$out" "unconf_tok=$GLOBAL_TOKEN" \
    "unconfigured project after configured project must keep ambient global GH_TOKEN"
  pass "configured project supplies trimmed GH_TOKEN only to that command without mutating caller or unconfigured commands"
}

test_lib_absent_config_preserves_global() {
  local dir out
  dir="$TMP_ROOT/lib-absent"
  mkdir -p "$dir/config"
  out=$(GH_TOKEN="$GLOBAL_TOKEN" bash -c '
    set -eu
    . "$1"
    fm_gh_token_validate "$2" "baymap"
    fm_gh_exec "$2" "baymap" bash -c '\''printf "tok=%s\n" "${GH_TOKEN:-}"'\''
  ' _ "$TOKEN_LIB" "$dir/config") || fail "absent config should succeed with global token: $out"
  assert_equals "tok=$GLOBAL_TOKEN" "$out" "absent config/project-gh-token must keep global GH_TOKEN"
  pass "absent config/project-gh-token preserves global token unchanged"
}

test_lib_invalid_configs_fail_closed() {
  local dir probe_ran err rc
  dir="$TMP_ROOT/lib-errors"
  mkdir -p "$dir/config" "$dir/tokens"
  probe_ran="$dir/probe-ran"

  run_exec_expect_fail() {
    local label=$1 secret_to_hide=${2:-}
    rm -f "$probe_ran"
    rc=0
    err=$(GH_TOKEN="$GLOBAL_TOKEN" FM_TEST_RAN="$probe_ran" bash -c '
      . "$1"
      fm_gh_exec "$2" "baymap" touch "$FM_TEST_RAN"
    ' _ "$TOKEN_LIB" "$dir/config" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$label: expected nonzero exit, got 0"
    assert_absent "$probe_ran" "$label: must fail closed without running command or falling back to global token"
    assert_not_contains "$err" "$GLOBAL_TOKEN" "$label: stderr leaked global token"
    if [ -n "$secret_to_hide" ]; then
      assert_not_contains "$err" "$secret_to_hide" "$label: stderr leaked project token"
    fi
  }

  # 1. Missing token file.
  printf 'baymap %s\n' "$dir/tokens/does-not-exist.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "missing token file"
  assert_contains "$err" "does not exist" "missing token file error should be clear"

  # 2. Empty and whitespace-only token files.
  : > "$dir/tokens/empty.pat"
  printf 'baymap %s\n' "$dir/tokens/empty.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "empty token file"
  assert_contains "$err" "empty" "empty token file error should be clear"

  printf '  \t \n\n' > "$dir/tokens/blank.pat"
  printf 'baymap %s\n' "$dir/tokens/blank.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "whitespace-only token file"
  assert_contains "$err" "empty" "whitespace-only token file error should be clear"

  # 3. Multi-line and internal-whitespace token files (without leaking content).
  printf '%s\n%s\n' "$BAYMAP_TOKEN" "extra-line" > "$dir/tokens/multiline.pat"
  printf 'baymap %s\n' "$dir/tokens/multiline.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "multi-line token file" "$BAYMAP_TOKEN"
  assert_contains "$err" "single-line" "multi-line token file error should be clear"

  printf '%s oops\n' "$BAYMAP_TOKEN" > "$dir/tokens/spaces.pat"
  printf 'baymap %s\n' "$dir/tokens/spaces.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "internal-whitespace token file" "$BAYMAP_TOKEN"
  assert_contains "$err" "whitespace" "internal-whitespace token file error should be clear"

  # 4. Unreadable token file (when non-root) and directory as token file.
  printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/unreadable.pat"
  if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$dir/tokens/unreadable.pat"
    printf 'baymap %s\n' "$dir/tokens/unreadable.pat" > "$dir/config/project-gh-token"
    run_exec_expect_fail "unreadable token file" "$BAYMAP_TOKEN"
    assert_contains "$err" "unreadable" "unreadable token file error should be clear"
    chmod 600 "$dir/tokens/unreadable.pat"
  fi
  mkdir -p "$dir/tokens/dir.pat"
  printf 'baymap %s\n' "$dir/tokens/dir.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "directory token path"

  # 5. Relative token path, duplicate project, malformed entry.
  printf 'baymap tokens/rel.pat\n' > "$dir/config/project-gh-token"
  run_exec_expect_fail "relative token path"
  assert_contains "$err" "absolute" "relative path error should be clear"

  printf 'baymap %s\nbaymap %s\n' "$dir/tokens/unreadable.pat" "$dir/tokens/unreadable.pat" > "$dir/config/project-gh-token"
  run_exec_expect_fail "duplicate project"
  assert_contains "$err" "a second time" "duplicate project error should be clear"

  printf 'baymap\n' > "$dir/config/project-gh-token"
  run_exec_expect_fail "malformed line"
  assert_contains "$err" "must be" "malformed line error should be clear"

  pass "invalid, missing, empty, unreadable, multi-line, and malformed token configs fail closed cleanly"
}

test_pr_check_scoped_token() {
  local dir other_dir bad_dir url rc err
  url="https://github.com/o/r/pull/8"

  # Configured project uses its token on all gh/gh-axi reads (including --baseline).
  dir=$(make_pr_sandbox prcheck-baymap baymap)
  printf '  %s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
  printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$dir/config/project-gh-token"
  err=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-1 "$url" 2>&1) || fail "fm-pr-check.sh failed for configured project: $err"
  assert_all_log_tokens "$dir/gh.log" "$BAYMAP_TOKEN" "fm-pr-check gh (configured)"
  assert_not_contains "$err" "$BAYMAP_TOKEN" "fm-pr-check output leaked token"
  assert_no_grep "$BAYMAP_TOKEN" "$dir/state/task-1.check.sh" "poll script leaked token"

  # Unconfigured project keeps global token.
  other_dir=$(make_pr_sandbox prcheck-other otherproj)
  printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$other_dir/config/project-gh-token"
  err=$(PATH="$other_dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$other_dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$other_dir/state" FM_DATA_OVERRIDE="$other_dir/data" FM_CONFIG_OVERRIDE="$other_dir/config" \
    FM_TEST_GH_LOG="$other_dir/gh.log" FM_TEST_GH_AXI_LOG="$other_dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-1 "$url" 2>&1) || fail "fm-pr-check.sh failed for unconfigured project: $err"
  assert_all_log_tokens "$other_dir/gh.log" "$GLOBAL_TOKEN" "fm-pr-check gh (unconfigured)"

  # Configured project with empty token file errors clearly without calling gh.
  bad_dir=$(make_pr_sandbox prcheck-bad baymap)
  : > "$bad_dir/tokens/empty.pat"
  printf 'baymap %s\n' "$bad_dir/tokens/empty.pat" > "$bad_dir/config/project-gh-token"
  rc=0
  err=$(PATH="$bad_dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$bad_dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$bad_dir/state" FM_DATA_OVERRIDE="$bad_dir/data" FM_CONFIG_OVERRIDE="$bad_dir/config" \
    FM_TEST_GH_LOG="$bad_dir/gh.log" FM_TEST_GH_AXI_LOG="$bad_dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-1 "$url" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-pr-check.sh should fail when configured token file is empty"
  assert_contains "$err" "empty" "fm-pr-check empty token error should be clear"
  [ ! -s "$bad_dir/gh.log" ] || fail "fm-pr-check called gh despite invalid token file: $(cat "$bad_dir/gh.log")"

  pass "fm-pr-check.sh scopes project token per command, preserves global unconfigured, and fails closed"
}

test_pr_merge_scoped_token() {
  local dir other_dir bad_dir url rc out
  url="https://github.com/o/r/pull/8"

  # Configured project uses its token on verify, required checks, merge, and outcome.
  dir=$(make_pr_sandbox prmerge-baymap baymap)
  printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
  printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$dir/config/project-gh-token"
  out=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_MERGE" task-1 "$url" 2>&1) || fail "fm-pr-merge.sh failed for configured project: $out"
  assert_all_log_tokens "$dir/gh.log" "$BAYMAP_TOKEN" "fm-pr-merge gh (configured)"
  assert_not_contains "$out" "$BAYMAP_TOKEN" "fm-pr-merge output leaked token"
  assert_no_grep "$BAYMAP_TOKEN" "$dir/state/task-1.meta" "task meta leaked token"

  # Unconfigured project keeps global token.
  other_dir=$(make_pr_sandbox prmerge-other otherproj)
  printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$other_dir/config/project-gh-token"
  out=$(PATH="$other_dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$other_dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$other_dir/state" FM_DATA_OVERRIDE="$other_dir/data" FM_CONFIG_OVERRIDE="$other_dir/config" \
    FM_TEST_GH_LOG="$other_dir/gh.log" FM_TEST_GH_AXI_LOG="$other_dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_MERGE" task-1 "$url" 2>&1) || fail "fm-pr-merge.sh failed for unconfigured project: $out"
  assert_all_log_tokens "$other_dir/gh.log" "$GLOBAL_TOKEN" "fm-pr-merge gh (unconfigured)"

  # Configured project with missing token file fails closed before calling gh.
  bad_dir=$(make_pr_sandbox prmerge-bad baymap)
  printf 'baymap %s\n' "$bad_dir/tokens/missing.pat" > "$bad_dir/config/project-gh-token"
  rc=0
  out=$(PATH="$bad_dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$bad_dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$bad_dir/state" FM_DATA_OVERRIDE="$bad_dir/data" FM_CONFIG_OVERRIDE="$bad_dir/config" \
    FM_TEST_GH_LOG="$bad_dir/gh.log" FM_TEST_GH_AXI_LOG="$bad_dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_MERGE" task-1 "$url" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-pr-merge.sh should fail when configured token file is missing"
  assert_contains "$out" "does not exist" "fm-pr-merge missing token error should be clear"
  [ ! -s "$bad_dir/gh.log" ] || fail "fm-pr-merge called gh despite missing token file: $(cat "$bad_dir/gh.log")"

  pass "fm-pr-merge.sh scopes project token per command, preserves global unconfigured, and fails closed"
}

test_pr_poll_and_watch_scoped_token() {
  local dir url out err rc
  url="https://github.com/o/r/pull/8"

  dir=$(make_pr_sandbox prpoll-watch baymap)
  printf '%s\n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
  printf '%s\n' "$ALT_TOKEN" > "$dir/tokens/alt.pat"
  cat > "$dir/config/project-gh-token" <<EOF
baymap $dir/tokens/baymap.pat
badproj $dir/tokens/empty.pat
EOF
  : > "$dir/tokens/empty.pat"

  # Register PR for baymap so state/task-1.check.sh and state/task-1.meta have pr=.
  PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-1 "$url" >/dev/null || fail "initial fm-pr-check failed"

  # 1. Standalone 0-arg <id>.check.sh invocation resolves task-1.meta project.
  : > "$dir/gh.log"
  out=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    bash "$dir/state/task-1.check.sh") || fail "standalone check.sh failed: $out"
  assert_equals "" "$out" "standalone open PR poll output should be empty"
  assert_all_log_tokens "$dir/gh.log" "$BAYMAP_TOKEN" "standalone task-1.check.sh"

  # 2. Bounded bin/fm-watch.sh sweep runs configured + unconfigured tasks
  # cleanly via validated poll without cross-contaminating GH_TOKEN.
  printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/tmux"
  chmod +x "$dir/fakebin/tmux"
  fm_write_meta "$dir/state/task-2.meta" \
    "window=fm-task-2" \
    "worktree=$dir/wt" \
    "project=$dir/projects/unconf" \
    "kind=ship" \
    "mode=no-mistakes"
  PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-2 "$url" >/dev/null || fail "task-2 fm-pr-check failed"

  : > "$dir/gh.log"
  rm -f "$dir/state/.last-check" "$dir/state/contributions.check.sh" "$dir/state/contributions.check-trust"
  perl -MPOSIX=WNOHANG -MTime::HiRes=time,sleep -e '
    my ($stop, $left, @cmd) = @ARGV;
    my $pid = fork; die unless defined $pid;
    if (!$pid) { exec @cmd }
    my $last = time;
    while (waitpid($pid, WNOHANG) == 0) {
      my $now = time; $left -= ($now - $last); $last = $now;
      if (-e $stop && $left > 0.2) { $left = 0.2; }
      if ($left <= 0) { kill "TERM", $pid; waitpid $pid, 0; exit 0; }
      sleep 0.02;
    }
  ' "$dir/state/.last-check" 15 \
    env -u FM_TEST_WATCH_STOP_WHEN PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$ROOT/bin/fm-watch.sh" >/dev/null 2>"$dir/watch.err" || fail "bounded fm-watch sweep failed: $(cat "$dir/watch.err")"

  assert_present "$dir/state/.last-check" "fm-watch should complete check sweep"
  local line1 line2
  line1=$(sed -n '1p' "$dir/gh.log")
  line2=$(sed -n '2p' "$dir/gh.log")
  [ -n "$line1" ] || fail "watch did not call gh; wake=$(cat "$dir/state/.wake-queue" 2>/dev/null || true); triage=$(cat "$dir/state/.watch-triage.log" 2>/dev/null || true); err=$(cat "$dir/watch.err" 2>/dev/null || true)"
  assert_contains "$line1" "token=$BAYMAP_TOKEN " "watch task-1 used baymap token"
  assert_contains "$line2" "token=$GLOBAL_TOKEN " "watch task-2 kept global token"

  # 3. Configured project with empty token file errors clearly in both standalone
  # fm-pr-poll.sh and fm-watch.sh without falling back to global token.
  printf '%s\n' "$ALT_TOKEN" > "$dir/tokens/empty.pat"
  fm_write_meta "$dir/state/task-bad.meta" \
    "window=fm-task-bad" \
    "worktree=$dir/wt" \
    "project=$dir/projects/badproj" \
    "kind=ship" \
    "mode=no-mistakes"
  PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$PR_CHECK" task-bad "$url" >/dev/null || fail "task-bad fm-pr-check setup failed"
  : > "$dir/tokens/empty.pat"
  rm -f "$dir/state/task-1.check.sh" "$dir/state/task-1.pr-poll" \
        "$dir/state/task-2.check.sh" "$dir/state/task-2.pr-poll" \
        "$dir/state/contributions.check.sh" "$dir/state/contributions.check-trust" \
        "$dir/state/.last-check" "$dir/state/.watch-triage.log" \
        "$dir/state/.watcher-down" "$dir/state/.guard-watcher-stale-banner"

  : > "$dir/gh.log"
  rc=0
  err=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    bash "$dir/state/task-bad.check.sh" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "standalone check.sh should error on empty token file (got: $err)"
  assert_contains "$err" "empty" "standalone check.sh empty token error should be clear"
  [ ! -s "$dir/gh.log" ] || fail "standalone check.sh called gh despite empty token file"

  perl -MPOSIX=WNOHANG -MTime::HiRes=time,sleep -e '
    my ($stop, $left, @cmd) = @ARGV;
    my $pid = fork; die unless defined $pid;
    if (!$pid) { exec @cmd }
    my $last = time;
    while (waitpid($pid, WNOHANG) == 0) {
      my $now = time; $left -= ($now - $last); $last = $now;
      if (-e $stop && $left > 0.2) { $left = 0.2; }
      if ($left <= 0) { kill "TERM", $pid; waitpid $pid, 0; exit 0; }
      sleep 0.02;
    }
  ' "$dir/state/.last-check" 15 \
    env -u FM_TEST_WATCH_STOP_WHEN PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$ROOT/bin/fm-watch.sh" >/dev/null 2>"$dir/watch-bad.err" || fail "bounded bad fm-watch sweep failed: $(cat "$dir/watch-bad.err")"
  [ -f "$dir/state/.watch-triage.log" ] || fail "missing triage log; err=$(cat "$dir/watch-bad.err" 2>/dev/null || true); wake=$(cat "$dir/state/.wake-queue" 2>/dev/null || true); ls=$(ls -la "$dir/state")"
  assert_grep "empty" "$dir/state/.watch-triage.log" "watch triage log should record token error"
  [ ! -s "$dir/gh.log" ] || fail "watch called gh despite empty token file: $(cat "$dir/gh.log")"

  pass "fm-pr-poll.sh and fm-watch.sh scope project token, preserve global unconfigured, and fail closed"
}

test_contributions_scoped_token() {
  local dir url out rc err
  url="https://github.com/o/r/pull/8"

  make_contrib_home() {
    local cname=$1 pname=$2
    local cdir="$TMP_ROOT/$cname"
    mkdir -p "$cdir/config" "$cdir/data" "$cdir/state" "$cdir/projects" "$cdir/tokens"
    fm_test_tasks_toml "$cdir/.tasks.toml"
    fm_git_init_commit "$cdir/projects/$pname"
    git -C "$cdir/projects/$pname" remote add origin "https://github.com/o/r.git"
    printf -- '# Backlog\n\n## Queued\n\n- [ ] delivery - Ship %s (repo: %s) (kind: ship)\n' \
      "$url" "$pname" > "$cdir/data/backlog.md"
    install_probe_forges "$cdir"
    # Fake tmux/no-mistakes so arm works hermetically.
    printf '#!/bin/sh\nexit 1\n' > "$cdir/fakebin/tmux"
    printf '#!/bin/sh\nexit 0\n' > "$cdir/fakebin/no-mistakes"
    chmod +x "$cdir/fakebin/tmux" "$cdir/fakebin/no-mistakes"
    printf '%s\n' "$cdir"
  }

  # 1. Configured project via repo origin & backlog (repo: baymap): poll and armed check script.
  dir=$(make_contrib_home contrib-baymap baymap)
  printf ' %s \n' "$BAYMAP_TOKEN" > "$dir/tokens/baymap.pat"
  printf 'baymap %s\n' "$dir/tokens/baymap.pat" > "$dir/config/project-gh-token"

  out=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_PROJECTS_OVERRIDE="$dir/projects" \
    FM_CONTRIBUTIONS_NOW="$NOW" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$CONTRIBUTIONS" poll 2>&1) || fail "fm-contributions.sh poll failed: $out"
  assert_all_log_tokens "$dir/gh.log" "$BAYMAP_TOKEN" "fm-contributions poll (configured)"
  assert_not_contains "$out" "$BAYMAP_TOKEN" "fm-contributions poll leaked token"

  : > "$dir/gh.log"
  (
    cd "$dir"
    PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
      FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
      FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
      FM_CONFIG_OVERRIDE="$dir/config" FM_PROJECTS_OVERRIDE="$dir/projects" \
      FM_CONTRIBUTIONS_NOW="$NOW" \
      FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
      "$CONTRIBUTIONS" arm >/dev/null
  ) || fail "fm-contributions.sh arm failed"
  assert_present "$dir/state/contributions.check.sh" "contributions.check.sh should be written"
  assert_no_grep "$BAYMAP_TOKEN" "$dir/state/contributions.check.sh" "contributions.check.sh leaked token"

  out=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_CONTRIBUTIONS_NOW="$NOW" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$dir/state/contributions.check.sh" 2>&1) || fail "contributions.check.sh failed: $out"
  assert_all_log_tokens "$dir/gh.log" "$BAYMAP_TOKEN" "contributions.check.sh (configured)"
  assert_not_contains "$out" "$BAYMAP_TOKEN" "contributions.check.sh output leaked token"

  # 2. Unconfigured project uses global token.
  dir=$(make_contrib_home contrib-other otherproj)
  printf 'baymap %s\n' "/tmp/nonexistent-unrelated.pat" > "$dir/config/project-gh-token"
  out=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_PROJECTS_OVERRIDE="$dir/projects" \
    FM_CONTRIBUTIONS_NOW="$NOW" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$CONTRIBUTIONS" poll 2>&1) || fail "fm-contributions.sh unconfigured poll failed: $out"
  assert_all_log_tokens "$dir/gh.log" "$GLOBAL_TOKEN" "fm-contributions poll (unconfigured)"

  # 3. Configured project with empty token file errors clearly without calling gh.
  dir=$(make_contrib_home contrib-bad baymap)
  : > "$dir/tokens/empty.pat"
  printf 'baymap %s\n' "$dir/tokens/empty.pat" > "$dir/config/project-gh-token"
  rc=0
  err=$(PATH="$dir/fakebin:$BASE_PATH" GH_TOKEN="$GLOBAL_TOKEN" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_PROJECTS_OVERRIDE="$dir/projects" \
    FM_CONTRIBUTIONS_NOW="$NOW" \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_HEAD_SHA="$PR_HEAD" \
    "$CONTRIBUTIONS" poll 2>&1) || rc=$?
  # observe() records per-item error or fails cleanly; verify gh was never called with fallback.
  [ ! -s "$dir/gh.log" ] || fail "fm-contributions called gh despite empty token file: $(cat "$dir/gh.log")"
  if [ "$rc" -eq 0 ]; then
    assert_grep "empty" "$dir/data/delivery/contributions.json" \
      "fm-contributions must record clear token error when poll catches error"
  else
    assert_contains "$err" "empty" "fm-contributions empty token error should be clear"
  fi

  pass "fm-contributions.sh poll and contributions.check.sh scope project token and fail closed"
}

fm_test_run \
  test_lib_scoped_token_and_trim \
  test_lib_absent_config_preserves_global \
  test_lib_invalid_configs_fail_closed \
  test_pr_check_scoped_token \
  test_pr_merge_scoped_token \
  test_pr_poll_and_watch_scoped_token \
  test_contributions_scoped_token
