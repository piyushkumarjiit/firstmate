#!/usr/bin/env bash
# Unit tests for bin/fm-deliver.sh runner refusals and execution preconditions.
# All tests use local temporary fixtures and stubs (no real agy, no sudo, no network).
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

DELIVER="$ROOT/bin/fm-deliver.sh"
NL=$'\n'

TMP_ROOT=$(fm_test_tmproot fm-deliver)

setup_fixture() {
  local tdir="$TMP_ROOT/$1"
  mkdir -p "$tdir/state" "$tdir/data/$1" "$tdir/wt"

  git -C "$tdir/wt" init -q -b "fm/$1"
  git -C "$tdir/wt" config user.email "test@example.com"
  git -C "$tdir/wt" config user.name "Test"
  echo "content" > "$tdir/wt/file.txt"
  git -C "$tdir/wt" add file.txt
  git -C "$tdir/wt" commit -q -m "initial commit"
  local sha
  sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/state/$1.meta" << EOF
endpoint_task_id=$1
worktree=$tdir/wt
project=$tdir/wt
branch=fm/$1
mode=local-only
EOF

  echo "done [at=1000]: committed $sha" > "$tdir/state/$1.status"

  cat > "$tdir/data/$1/brief.md" << "EOF"
# Task
## Captain's intent
Implement feature safely
## Firstmate spec
Specifications here
EOF

  printf '%s' "$sha"
}

test_refuse_redirected_worktree_gitdir() {
  local tdir="$TMP_ROOT/task_redirect" sha err rc evil
  mkdir -p "$tdir/state" "$tdir/data/task_redirect"
  fm_git_init_commit "$tdir/proj" >/dev/null
  git -C "$tdir/proj" worktree add -q -b fm/task_redirect "$tdir/wt" 2>/dev/null
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  printf 'endpoint_task_id=task_redirect\nworktree=%s\nproject=%s\nbranch=fm/task_redirect\nmode=no-mistakes\n' \
    "$tdir/wt" "$tdir/proj" > "$tdir/state/task_redirect.meta"
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_redirect.status"
  deliver() {
    rc=0
    err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
      FM_MAIN_USER="$(id -un)" "$DELIVER" task_redirect ready 2>&1) || rc=$?
  }
  deliver
  assert_not_contains "$err" "resolves outside project" "an untouched linked worktree must pass the gitdir check"
  # What a pool account could do: point the worktree at a git directory it
  # controls whose config runs a command through core.fsmonitor.
  evil="$tdir/evil"
  git clone -q --bare "$tdir/proj" "$evil"
  git -C "$evil" update-ref refs/heads/fm/task_redirect "$sha"
  git -C "$evil" symbolic-ref HEAD refs/heads/fm/task_redirect
  printf '#!/bin/sh\ntouch "%s/pwned"\n' "$tdir" > "$tdir/fsmon"; chmod +x "$tdir/fsmon"
  git -C "$evil" config core.fsmonitor "$tdir/fsmon"
  git -C "$evil" config core.bare false
  printf 'gitdir: %s\n' "$evil" > "$tdir/wt/.git"
  deliver
  [ "$rc" -eq 1 ] || fail "expected exit 1 on a redirected gitdir, got $rc: $err"
  assert_contains "$err" "resolves outside project" "error must name the redirected gitdir"
  [ ! -e "$tdir/pwned" ] || fail "the redirected config's fsmonitor command ran as the operator"
  pass "refuses a worktree whose git directory is redirected outside the project, without running its fsmonitor"
}

test_refuse_drive_call_after_gitdir_changes() {
  local tdir="$TMP_ROOT/task_regitdir" sha evil last_status calls
  mkdir -p "$tdir/state" "$tdir/data/task_regitdir" "$tdir/bin"
  fm_git_init_commit "$tdir/proj" >/dev/null
  git -C "$tdir/proj" worktree add -q -b fm/task_regitdir "$tdir/wt" 2>/dev/null
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  printf 'endpoint_task_id=task_regitdir\nworktree=%s\nproject=%s\nbranch=fm/task_regitdir\nmode=local-only\n' \
    "$tdir/wt" "$tdir/proj" > "$tdir/state/task_regitdir.meta"
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_regitdir.status"
  printf "# Task\n## Captain's intent\nShip it\n## Firstmate spec\nSpec\n" > "$tdir/data/task_regitdir/brief.md"
  evil="$tdir/evil"
  git clone -q --bare "$tdir/proj" "$evil"
  git -C "$evil" update-ref refs/heads/fm/task_regitdir "$sha"
  git -C "$evil" symbolic-ref HEAD refs/heads/fm/task_regitdir
  git -C "$evil" config core.bare false
  # The first drive call stands in for a pool account rewriting the worktree's
  # .git file while fm-deliver is already past its start-up check.
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "$*" >> %q\n' "$tdir/calls"
    # shellcheck disable=SC2016
    printf 'if [[ "$2" == run ]]; then printf %q %q > %q; fi\n' 'gitdir: %s\n' "$evil" "$tdir/wt/.git"
    printf 'printf %q\n' 'run:\n  id: "01TEST"\n  status: completed\noutcome: passed\n'
  } > "$tdir/bin/no-mistakes"
  chmod +x "$tdir/bin/no-mistakes"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_regitdir run >/dev/null 2>&1 || true
  calls=$(cat "$tdir/calls" 2>/dev/null || true)
  assert_contains "$calls" "axi run --intent" "the first drive call must run against the verified worktree"
  [ "$(grep -c . <<<"$calls")" -eq 1 ] || fail "no-mistakes ran again after the worktree .git changed: $calls"
  last_status=$(tail -n 1 "$tdir/state/task_regitdir.status")
  assert_contains "$last_status" "blocked" "a changed gitdir must leave the task blocked"
  assert_contains "$last_status" "git directory changed" "the blocked line must name the changed gitdir"
  pass "refuses the next drive call once the worktree .git file changes after the start-up check"
}

test_gitdir_check_accepts_paths_with_spaces() {
  local tdir="$TMP_ROOT/task_space" base sha err rc=0
  base="$tdir/my work"
  mkdir -p "$tdir/state" "$tdir/data/task_space"
  fm_git_init_commit "$base/proj" >/dev/null
  git -C "$base/proj" worktree add -q -b fm/task_space "$base/wt" 2>/dev/null
  sha=$(git -C "$base/wt" rev-parse HEAD)
  printf 'endpoint_task_id=task_space\nworktree=%s\nproject=%s\nbranch=fm/task_space\nmode=no-mistakes\n' \
    "$base/wt" "$base/proj" > "$tdir/state/task_space.meta"
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_space.status"
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_space ready 2>&1) || rc=$?
  assert_not_contains "$err" "resolves outside project" "a linked worktree under a path with a space must pass the gitdir check"
  assert_not_contains "$err" "refusing" "a linked worktree under a path with a space must not be refused"
  pass "accepts a project and linked worktree whose paths contain a space"
}

test_refuse_forged_project_in_meta() {
  local tdir="$TMP_ROOT/task_metaforge" sha err rc evil meta
  mkdir -p "$tdir/state" "$tdir/data/task_metaforge"
  fm_git_init_commit "$tdir/proj" >/dev/null
  git -C "$tdir/proj" worktree add -q -b fm/task_metaforge "$tdir/wt" 2>/dev/null
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  meta="$tdir/state/task_metaforge.meta"
  write_meta() {  # [project]
    printf 'endpoint_task_id=task_metaforge\nworktree=%s\nbranch=fm/task_metaforge\nmode=no-mistakes\n' "$tdir/wt" > "$meta"
    [ -z "${1:-}" ] || printf 'project=%s\n' "$1" >> "$meta"
  }
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_metaforge.status"
  deliver() {
    rc=0
    err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
      FM_MAIN_USER="$(id -un)" "$DELIVER" task_metaforge ready 2>&1) || rc=$?
  }
  write_meta "$tdir/proj"
  deliver
  assert_not_contains "$err" "refusing" "an operator-only project .git must pass the check"
  # The task meta is pool-writable: dropping project= must not skip the check.
  write_meta
  deliver
  [ "$rc" -eq 1 ] || fail "expected exit 1 with project= removed, got $rc: $err"
  assert_contains "$err" "names no project=" "a missing project= must be refused"
  # Rewriting project= to a repository the pool controls, with the worktree pointed at it.
  evil="$tdir/evil"
  git clone -q --bare "$tdir/proj" "$evil"
  git -C "$evil" update-ref refs/heads/fm/task_metaforge "$sha"
  git -C "$evil" symbolic-ref HEAD refs/heads/fm/task_metaforge
  printf '#!/bin/sh\ntouch "%s/pwned"\n' "$tdir" > "$tdir/fsmon"; chmod +x "$tdir/fsmon"
  git -C "$evil" config core.fsmonitor "$tdir/fsmon"
  git -C "$evil" config core.bare false
  printf 'gitdir: %s\n' "$evil" > "$tdir/wt/.git"
  write_meta "$evil"
  chmod o+w "$evil/config"
  deliver
  [ "$rc" -eq 1 ] || fail "expected exit 1 on a project whose config other accounts can write, got $rc: $err"
  assert_contains "$err" "writable by another account" "an untrusted project .git must be refused"
  assert_contains "$err" "sudo bin/fm-agy-pool-provision.sh" "the refusal must name the remedy"
  chmod o-w "$evil/config"
  chmod g+w "$evil"
  if command -v setfacl >/dev/null 2>&1 && getent passwd nobody >/dev/null 2>&1 &&
     setfacl -m u:nobody:rwx "$evil" 2>/dev/null; then
    deliver
    [ "$rc" -eq 1 ] || fail "expected exit 1 on a project .git another account can write through an ACL, got $rc: $err"
    assert_contains "$err" "writable by another account" "an ACL-writable project .git must be refused"
  fi
  [ ! -e "$tdir/pwned" ] || fail "the forged project's fsmonitor command ran as the operator"
  pass "refuses a task meta whose project= is removed or rewritten to a repository another account can write"
}

test_refuse_non_main_user() {
  local sha
  sha=$(setup_fixture task_user)
  local tdir="$TMP_ROOT/task_user"

  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="different_user_xyz" "$DELIVER" task_user run 2>&1) || rc=$?

  [ "$rc" -eq 1 ] || fail "expected exit 1 on non-main user, got $rc"
  assert_contains "$err" "must run as main account" "error must name main account requirement"
  pass "refuses non-main user"
}

test_refuse_missing_or_mismatched_meta() {
  local sha
  sha=$(setup_fixture task_meta)
  local tdir="$TMP_ROOT/task_meta"

  # Mismatched endpoint_task_id
  sed -i 's/endpoint_task_id=task_meta/endpoint_task_id=other_task/' "$tdir/state/task_meta.meta"
  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_meta run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on mismatched meta, got $rc"
  assert_contains "$err" "does not match task" "error must name meta task mismatch"

  # Missing meta file
  rm -f "$tdir/state/task_meta.meta"
  rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_meta run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on missing meta, got $rc"
  assert_contains "$err" "does not exist" "error must report meta missing"

  pass "refuses missing or mismatched meta"
}

test_refuse_worktree_branch_mismatch() {
  local sha
  sha=$(setup_fixture task_branch)
  local tdir="$TMP_ROOT/task_branch"

  git -C "$tdir/wt" checkout -q -b wrong-branch
  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_branch run 2>&1) || rc=$?

  [ "$rc" -eq 1 ] || fail "expected exit 1 on branch mismatch, got $rc"
  assert_contains "$err" "does not match meta branch" "error must report branch mismatch"
  pass "refuses worktree branch mismatch"
}

test_refuse_dirty_worktree() {
  local sha
  sha=$(setup_fixture task_dirty)
  local tdir="$TMP_ROOT/task_dirty"

  echo "uncommitted change" >> "$tdir/wt/file.txt"
  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_dirty run 2>&1) || rc=$?

  [ "$rc" -eq 1 ] || fail "expected exit 1 on dirty tree, got $rc"
  assert_contains "$err" "has uncommitted changes" "error must report uncommitted changes"
  pass "refuses dirty worktree"
}

test_refuse_head_sha_mismatch() {
  local sha
  sha=$(setup_fixture task_sha)
  local tdir="$TMP_ROOT/task_sha"

  echo "extra" > "$tdir/wt/extra.txt"
  git -C "$tdir/wt" add extra.txt
  git -C "$tdir/wt" commit -q -m "extra commit"

  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_sha run 2>&1) || rc=$?

  [ "$rc" -eq 1 ] || fail "expected exit 1 on HEAD sha mismatch, got $rc"
  assert_contains "$err" "does not match worker committed SHA" "error must report sha mismatch"
  pass "refuses HEAD sha mismatch"
}

test_refuse_yes_in_respond() {
  local sha
  sha=$(setup_fixture task_yes)
  local tdir="$TMP_ROOT/task_yes"

  local err rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_yes respond --action approve --yes 2>&1) || rc=$?

  [ "$rc" -eq 1 ] || fail "expected exit 1 when --yes passed to respond, got $rc"
  assert_contains "$err" "--yes is banned" "error must report --yes banned"

  rc=0
  err=$(env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_yes respond -y 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when -y passed to respond, got $rc"
  assert_contains "$err" "--yes is banned" "error must report -y banned"

  pass "refuses --yes in respond"
}

test_sync_action_allowlist_and_unexpected_blocking() {
  local sha
  sha=$(setup_fixture task_sync)
  local tdir="$TMP_ROOT/task_sync"
  mkdir -p "$tdir/bin"

  # Stub no-mistakes that returns an unexpected next_action command
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "axi" && "${2:-}" == "run" ]]; then
  echo "run completed"
  exit 0
elif [[ "${1:-}" == "axi" && "${2:-}" == "status" ]]; then
  cat <<'TOON'
run:
  id: "01TEST"
  status: completed
outcome: passed
branch_sync:
  next_action:
    command: "unexpected-sync-utility --force"
TOON
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_sync run >/dev/null 2>&1 || true

  local last_status
  last_status=$(tail -n 1 "$tdir/state/task_sync.status")
  assert_contains "$last_status" "blocked" "status must be blocked"
  assert_contains "$last_status" "unexpected sync action unexpected-sync-utility --force" "status must name unexpected action"

  # Now test allowlisted command: "no-mistakes axi sync --recover"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "axi" && "${2:-}" == "run" ]]; then
  echo "run completed"
  exit 0
elif [[ "${1:-}" == "axi" && "${2:-}" == "status" ]]; then
  cat <<'TOON'
run:
  id: "01TEST"
  status: completed
outcome: passed
branch_sync:
  next_action:
    command: "no-mistakes axi sync --recover"
TOON
  exit 0
elif [[ "${1:-}" == "axi" && "${2:-}" == "sync" && "${3:-}" == "--recover" ]]; then
  echo "allowlisted sync ran successfully"
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_sync run >/dev/null 2>&1 || true

  last_status=$(tail -n 1 "$tdir/state/task_sync.status")
  assert_contains "$last_status" "done" "allowlisted sync must conclude with done"

  pass "sync action allowlist executes valid commands as argv and blocks unexpected actions"
}

test_respond_resolves_open_gate_key() {
  local sha
  sha=$(setup_fixture task_resolve)
  local tdir="$TMP_ROOT/task_resolve"
  mkdir -p "$tdir/bin"

  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  # Case 1: Status file has open gate-review
  echo "needs-decision [at=100] [key=gate-review]: review findings" >> "$tdir/state/task_resolve.status"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_resolve respond --action fix --findings review-1 --ignore review-2 >/dev/null 2>&1

  local resolved_line
  resolved_line=$(grep 'resolved.*\[key=gate-review\]' "$tdir/state/task_resolve.status" || true)
  [ -n "$resolved_line" ] || fail "respond must append resolved line for open gate key"
  assert_contains "$resolved_line" "firstmate responded fix findings=review-1 ignore=review-2" \
    "resolved line must record firstmate action and findings"

  # Case 2: No open gate key (it was already resolved)
  local lines_before lines_after
  lines_before=$(wc -l < "$tdir/state/task_resolve.status")

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_resolve respond --action approve >/dev/null 2>&1

  lines_after=$(wc -l < "$tdir/state/task_resolve.status")
  [ "$lines_before" -eq "$lines_after" ] || fail "respond must append nothing when no open gate key exists"

  pass "respond resolves open gate key with action and ids, and appends nothing when none open"
}

test_respond_keeps_gate_open_when_respond_fails() {
  local sha
  sha=$(setup_fixture task_respond_fail)
  local tdir="$TMP_ROOT/task_respond_fail"
  mkdir -p "$tdir/bin"

  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi respond" ]]; then
  echo "error: no active run to respond to" >&2
  exit 1
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  echo "needs-decision [at=100] [key=gate-review]: review findings" >> "$tdir/state/task_respond_fail.status"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_respond_fail respond --action fix --findings f1 >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "respond must exit nonzero when no-mistakes axi respond fails"
  if grep -q 'resolved.*\[key=gate-review\]' "$tdir/state/task_respond_fail.status"; then
    fail "gate must stay open when the answer never reached the run: $(cat "$tdir/state/task_respond_fail.status")"
  fi

  pass "respond keeps the gate open and exits nonzero when the answer is not delivered"
}

test_respond_closes_every_named_gate_key() {
  local sha
  sha=$(setup_fixture task_respond_multi)
  local tdir="$TMP_ROOT/task_respond_multi"
  mkdir -p "$tdir/bin"

  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  cat >> "$tdir/state/task_respond_multi.status" <<'EOF'
needs-decision [at=100] [key=gate-review]: review findings
needs-decision [at=101] [key=gate-fix]: fix findings
needs-decision [at=102] [key=gate-ci]: ci findings
EOF

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_GATE_KEYS="gate-review gate-fix" \
    "$DELIVER" task_respond_multi respond --action approve >/dev/null 2>&1 || rc=$?

  [ "$rc" -eq 0 ] || fail "responding to two named gate keys must succeed, got $rc"
  grep -q 'resolved.*\[key=gate-review\]' "$tdir/state/task_respond_multi.status" \
    || fail "every named gate key must be closed: $(cat "$tdir/state/task_respond_multi.status")"
  grep -q 'resolved.*\[key=gate-fix\]' "$tdir/state/task_respond_multi.status" \
    || fail "every named gate key must be closed: $(cat "$tdir/state/task_respond_multi.status")"
  if grep -q 'resolved.*\[key=gate-ci\]' "$tdir/state/task_respond_multi.status"; then
    fail "gate keys not named in the send must stay open: $(cat "$tdir/state/task_respond_multi.status")"
  fi

  pass "respond closes every named gate key and leaves unnamed ones open"
}

test_run_intent_includes_firstmate_decisions() {
  local sha
  sha=$(setup_fixture task_decisions)
  local tdir="$TMP_ROOT/task_decisions"
  mkdir -p "$tdir/bin"

  local captured_intent="$tdir/captured_intent.txt"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "axi" && "\${2:-}" == "run" ]]; then
  while [[ \$# -gt 0 ]]; do
    if [[ "\$1" == "--intent" ]]; then
      printf '%s\n' "\$2" > "$captured_intent"
      break
    fi
    shift
  done
  exit 0
elif [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  cat <<'TOON'
run:
  id: "01TEST"
  status: completed
outcome: passed
branch_sync:
  next_action:
    command: "no-mistakes axi sync --recover"
TOON
  exit 0
elif [[ "\${1:-}" == "axi" && "\${2:-}" == "sync" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  # Append decisions to status file: one non-gate decision, one gate decision, one non-answered line
  cat >> "$tdir/state/task_decisions.status" <<'EOF'
resolved [key=over-max] [at=1000]: answered: clamp
resolved [key=gate-review] [at=1001]: answered: proceed
resolved [key=formatting]: formatted successfully
EOF

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_decisions run >/dev/null 2>&1 || true

  local intent
  intent=$(cat "$captured_intent")
  assert_contains "$intent" "Implement feature safely" "intent must contain Captain's intent"
  assert_contains "$intent" "## Firstmate decisions" "intent must contain Firstmate decisions heading"
  assert_contains "$intent" "resolved [key=over-max] [at=1000]: answered: clamp" "intent must contain non-gate decision line verbatim"
  assert_not_contains "$intent" "gate-review" "intent must not contain gate-* decision lines"
  assert_not_contains "$intent" "formatting" "intent must not contain non-answered resolved lines"

  pass "run appends Firstmate decisions block from status file to intent"
}

test_run_opens_progress_tab_on_herdr() {
  local sha
  sha=$(setup_fixture task_tab)
  local tdir="$TMP_ROOT/task_tab"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF2'
#!/usr/bin/env bash
exit 0
EOF2
  cat > "$tdir/bin/herdr" <<EOF2
#!/usr/bin/env bash
echo "\$*" >> "$tdir/herdr.log"
case "\$1 \$2" in
  "tab create") echo '{"result":{"root_pane":{"pane_id":"wX:p9"}}}' ;;
  "pane get") exit 1 ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/herdr"
  printf 'backend=herdr\nherdr_workspace_id=wX\n' >> "$tdir/state/task_tab.meta"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_tab run >/dev/null 2>&1 || true

  local log
  log=$(cat "$tdir/herdr.log" 2>/dev/null || true)
  assert_contains "$log" "tab create --workspace wX --label deliver: task_tab" "run must open a labelled tab in the task workspace"
  assert_contains "$log" "pane run wX:p9" "run must start the live log view in the new tab"
  assert_contains "$log" "drive.log" "the tab must follow the drive log"
  assert_contains "$(cat "$tdir/data/task_tab/deliver-tab")" "wX:p9" "the tab pane must be recorded for reuse"

  : > "$tdir/herdr.log"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_TAB=off \
    "$DELIVER" task_tab run >/dev/null 2>&1 || true
  assert_not_contains "$(cat "$tdir/herdr.log" 2>/dev/null || true)" "tab create" "FM_DELIVER_TAB=off must not open a tab"

  pass "run opens a live delivery progress tab on herdr-backed tasks"
}

test_run_exits_finished_pool_builder_once() {
  local sha tdir ctl_log new_sha
  sha=$(setup_fixture task_slot)
  tdir="$TMP_ROOT/task_slot"
  ctl_log="$tdir/control.log"
  mkdir -p "$tdir/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"
  # shellcheck disable=SC2016  # the stub script expands its own variables
  printf '#!/usr/bin/env bash\necho "$*" >> %q\nexit "${FAKE_CONTROL_RC:-0}"\n' "$ctl_log" > "$tdir/control"
  chmod +x "$tdir/bin/no-mistakes" "$tdir/control"
  printf 'builder=pool\nharness=agy\n' >> "$tdir/state/task_slot.meta"
  run_slot() {
    env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
      FM_DATA_OVERRIDE="$tdir/data" FM_MAIN_USER="$(id -un)" FM_DELIVER_TAB=off \
      FM_DELIVER_CONTROL="$tdir/control" "$@" "$DELIVER" task_slot run >/dev/null 2>&1 || true
  }

  # A refused exit is logged, keeps delivery going, and is retried next run.
  run_slot env FAKE_CONTROL_RC=1
  [ "$(cat "$ctl_log")" = "task_slot exit" ] || fail "run must exit the finished pool builder through fm-control, got: $(cat "$ctl_log" 2>/dev/null)"
  assert_contains "$(cat "$tdir/data/task_slot/drive.log")" "slot stays held" "a refused exit must be logged"
  [ ! -e "$tdir/data/task_slot/pool-slot-released" ] || fail "a refused exit must not record the slot as released"

  : > "$ctl_log"
  run_slot env FAKE_CONTROL_RC=0
  [ "$(cat "$ctl_log")" = "task_slot exit" ] || fail "retry must exit the builder, got: $(cat "$ctl_log")"
  [ -e "$tdir/data/task_slot/pool-slot-released" ] || fail "a successful exit must record the release"

  : > "$ctl_log"
  run_slot env FAKE_CONTROL_RC=0
  [ ! -s "$ctl_log" ] || fail "an already released builder must not be exited again"
  [ "$(cat "$tdir/data/task_slot/pool-slot-released")" = "$sha" ] || fail "the release marker must record the exited commit"

  # A relaunched builder that reports a new commit still holds a fresh slot, so
  # it must be exited again for that commit.
  printf 'fix\n' >> "$tdir/wt/file.txt"
  git -C "$tdir/wt" commit -qam "relaunched fix"
  new_sha=$(git -C "$tdir/wt" rev-parse HEAD)
  printf 'done [at=4]: committed %s\n' "$new_sha" >> "$tdir/state/task_slot.status"
  : > "$ctl_log"
  run_slot env FAKE_CONTROL_RC=0
  [ "$(cat "$ctl_log")" = "task_slot exit" ] || fail "a builder relaunched to a new commit must be exited again, got: $(cat "$ctl_log" 2>/dev/null)"
  [ "$(cat "$tdir/data/task_slot/pool-slot-released")" = "$new_sha" ] || fail "the release marker must record the newly exited commit"
  pass "run exits a finished pool builder once per commit and keeps delivery going on refusal"
}

test_run_keeps_pool_builder_with_open_decision_or_other_shape() {
  local sha tdir
  sha=$(setup_fixture task_slot2)
  tdir="$TMP_ROOT/task_slot2"
  mkdir -p "$tdir/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"
  printf '#!/usr/bin/env bash\necho "$*" >> %q\n' "$tdir/control.log" > "$tdir/control"
  chmod +x "$tdir/bin/no-mistakes" "$tdir/control"
  run_slot2() {
    env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
      FM_DATA_OVERRIDE="$tdir/data" FM_MAIN_USER="$(id -un)" FM_DELIVER_TAB=off \
      FM_DELIVER_CONTROL="$tdir/control" "$DELIVER" task_slot2 run >/dev/null 2>&1 || true
  }

  # Not a pool builder: untouched.
  printf 'harness=agy\n' >> "$tdir/state/task_slot2.meta"
  run_slot2
  [ ! -e "$tdir/control.log" ] || fail "a non-pool task must not be exited"

  # A pool builder with an unresolved keyed decision keeps its agent.
  printf 'builder=pool\n' >> "$tdir/state/task_slot2.meta"
  { printf 'needs-decision [at=1] [key=k1]: pick\n'; cat "$tdir/state/task_slot2.status"; } > "$tdir/status.new"
  mv "$tdir/status.new" "$tdir/state/task_slot2.status"
  run_slot2
  [ ! -e "$tdir/control.log" ] || fail "an open keyed decision must keep the builder running"
  assert_contains "$(cat "$tdir/data/task_slot2/drive.log")" "open decision or blocker (k1)" "the open key must be named"

  # Once resolved, the builder is exited.
  printf 'resolved [at=2] [key=k1]: answered\n' >> "$tdir/state/task_slot2.status"
  printf '%s\n' "done [at=3]: committed $sha" >> "$tdir/state/task_slot2.status"
  run_slot2
  [ "$(cat "$tdir/control.log")" = "task_slot2 exit" ] || fail "a resolved decision must let the builder exit"
  pass "run never exits a non-pool task or a builder with an open decision"
}

test_run_reattaches_while_run_in_progress() {
  local sha
  sha=$(setup_fixture task_reattach)
  local tdir="$TMP_ROOT/task_reattach"
  mkdir -p "$tdir/bin"
  # First two status reads report a still-running run; then it passes.
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  echo "run-call \$*" >> "$tdir/calls.log"
  echo "outcome: failed (stale line from an older run)"
  exit 0
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  n=\$(cat "$tdir/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$tdir/n"
  if (( n <= 2 )); then
    printf 'run:\n  id: "01R"\n  status: running\n  awaiting_agent: parked 1m\n'
  else
    printf 'run:\n  id: "01R"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  fi
  exit 0
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_reattach run >/dev/null 2>&1 || true

  local last_status calls
  last_status=$(tail -n 1 "$tdir/state/task_reattach.status")
  calls=$(grep -c '^run-call' "$tdir/calls.log" || true)
  assert_contains "$last_status" "done" "a run that is still in progress must be reattached, then its real outcome reported"
  assert_not_contains "$last_status" "failed" "a stale outcome line in the drive log must never be read as this run's outcome"
  [ "$calls" -ge 3 ] || fail "expected the initial run plus 2 reattaches, got $calls run calls"

  pass "run reattaches while the pipeline is still in progress and ignores stale log outcomes"
}

test_ready_condition() {
  local sha
  sha=$(setup_fixture task_ready)
  local tdir="$TMP_ROOT/task_ready"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
[[ -f "$tdir/run_head" ]] && printf 'run:\n  head_sha: "%s"\n' "\$(cat "$tdir/run_head")"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  ready() {
    env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
      FM_DATA_OVERRIDE="$tdir/data" FM_MAIN_USER="$(id -un)" "$DELIVER" task_ready ready >/dev/null 2>&1
  }
  ready || fail "a fresh done: committed report with no run for that head must be ready"
  echo "$sha" > "$tdir/run_head"
  ! ready || fail "a head that already has a validation run must not be ready again"
  rm -f "$tdir/run_head"
  echo "working [at=1]: fixing review findings" >> "$tdir/state/task_ready.status"
  ! ready || fail "a later working report must make the task not ready"
  pass "ready fires only on a fresh committed report without a run for that head"
}

test_respond_normalizes_supervisor_forms() {
  local sha
  sha=$(setup_fixture task_norm)
  local tdir="$TMP_ROOT/task_norm"
  mkdir -p "$tdir/bin"

  local nm_log="$tdir/nm.log"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$nm_log"
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  # 1. Single-string supervisor form: "fix findings=a,b ignore=c"
  echo "needs-decision [at=100] [key=gate-review]: a, b, c" >> "$tdir/state/task_norm.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_norm respond "fix findings=a,b ignore=c" >/dev/null 2>&1
  assert_contains "$(cat "$nm_log")" "axi respond --action fix --findings a,b --ignore c" \
    "supervisor string must normalize to axi respond flags"
  assert_contains "$(grep 'resolved.*\[key=gate-review\]' "$tdir/state/task_norm.status")" \
    "firstmate responded fix findings=a,b ignore=c" \
    "resolved line must record normalized action and ids"

  # 2. Separate token args: approve reason=looks good
  : > "$nm_log"
  echo "needs-decision [at=101] [key=gate-approval]: confirm" >> "$tdir/state/task_norm.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_norm respond approve reason="all checks green" >/dev/null 2>&1
  assert_contains "$(cat "$nm_log")" "axi respond --action approve --reason all checks green" \
    "approve with reason must normalize to --action approve --reason"

  # 3. Unrecognized or banned answer refuses before writing resolved
  : > "$nm_log"
  echo "needs-decision [at=102] [key=gate-final]: pick" >> "$tdir/state/task_norm.status"
  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_norm respond "maybe later" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "unrecognized answer must exit 1, got $rc"
  [ ! -s "$nm_log" ] || fail "unrecognized answer must not invoke no-mistakes"
  ! grep -q 'resolved.*\[key=gate-final\]' "$tdir/state/task_norm.status" \
    || fail "unrecognized answer must not write resolved line"

  rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_norm respond "yes" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "banned yes answer must exit 1, got $rc"

  pass "respond normalizes supervisor forms and refuses invalid/banned answers before writing resolved"
}

test_run_resolves_roles_and_nm_agy_consumes_them() {
  local sha
  sha=$(setup_fixture task_roles)
  local tdir="$TMP_ROOT/task_roles"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/logs"

  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{
  "roles": {
    "review": [
      { "harness": "agy", "model": "gemini-4-neon-high", "account": "neon_acct" },
      { "harness": "agy", "model": "gemini-3.8-flash-high" }
    ],
    "fix": [
      { "harness": "agy", "model": "gemini-4-hydrogen-high" }
    ]
  },
  "default": { "harness": "agy", "model": "gemini-3.8-flash-high" }
}
JSON

  # Fake pool wrapper called by nm-agy
  cat > "$tdir/bin/fake-pool" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/pool-args.log"
exit 0
EOF
  chmod +x "$tdir/bin/fake-pool"

  # Stub no-mistakes that invokes the real bin/agy-pool/nm-agy for review and fix
  local nm_agy="$ROOT/bin/agy-pool/nm-agy"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  printf 'REVIEW_MODEL=%s REVIEW_ACCT=%s FIX_MODEL=%s FIX_ACCT=%s\n' \
    "\${FM_NM_REVIEW_MODEL:-}" "\${FM_NM_REVIEW_ACCOUNT:-}" \
    "\${FM_NM_FIX_MODEL:-}" "\${FM_NM_FIX_ACCOUNT:-}" > "$tdir/env.log"
  FM_HOME="$tdir" FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
    "$nm_agy" --account agy-acct-1 --model gemini-4-neon-medium -p "Focus findings on risks introduced by changed code"
  FM_HOME="$tdir" FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
    "$nm_agy" --account agy-acct-1 --model gemini-4-neon-medium -p "Fix finding f1"
  exit 0
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  printf 'run:\n  id: "01ROLES"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_roles run >/dev/null 2>&1 || true

  local env_out pool_out
  env_out=$(cat "$tdir/env.log")
  assert_contains "$env_out" "REVIEW_MODEL=gemini-4-neon-high" "fm-deliver must export FM_NM_REVIEW_MODEL from roles.review"
  assert_contains "$env_out" "REVIEW_ACCT=neon_acct" "fm-deliver must export FM_NM_REVIEW_ACCOUNT from roles.review"
  assert_contains "$env_out" "FIX_MODEL=gemini-4-hydrogen-high" "fm-deliver must export FM_NM_FIX_MODEL from roles.fix"
  assert_contains "$env_out" "FIX_ACCT=" "omitted account must leave FM_NM_FIX_ACCOUNT empty"

  pool_out=$(cat "$tdir/pool-args.log")
  assert_contains "$pool_out" "--model gemini-4-neon-high" "nm-agy must use FM_NM_REVIEW_MODEL"
  assert_contains "$pool_out" "--account neon_acct" "nm-agy must pass configured review account"
  assert_contains "$pool_out" "--model gemini-4-hydrogen-high" "nm-agy must use FM_NM_FIX_MODEL"
  # For fix (account omitted in role config), hardcoded --account agy-acct-1 must be stripped
  local fix_line
  fix_line=$(grep 'Fix finding f1' <<<"$pool_out" || true)
  [ -n "$fix_line" ] || fail "missing fix call in pool args: $pool_out"
  assert_not_contains "$fix_line" "agy-acct-1" "omitted role account must strip hardcoded --account so pool can rotate"

  local roles_file
  roles_file=$(cat "$tdir/state/task_roles.nm-roles" 2>/dev/null || true)
  assert_contains "$roles_file" "review_model=gemini-4-neon-high" \
    "fm-deliver must persist the resolved review model for daemon-spawned nm-agy"
  assert_contains "$roles_file" "review_account=neon_acct" \
    "fm-deliver must persist the resolved review account"
  assert_contains "$roles_file" "review_fallback=gemini-4-neon-high,gemini-3.8-flash-high" \
    "fm-deliver must persist the review fallback list"
  assert_contains "$roles_file" "fix_model=gemini-4-hydrogen-high" \
    "fm-deliver must persist the resolved fix model"

  # Absent roles preserves legacy defaults and incoming --account
  rm -f "$tdir/config/crew-dispatch.json" "$tdir/pool-args.log" "$tdir/env.log"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_roles run >/dev/null 2>&1 || true
  [ ! -e "$tdir/state/task_roles.nm-roles" ] \
    || fail "absent roles must remove a stale role file so nm-agy keeps its defaults"
  assert_contains "$(cat "$tdir/env.log")" "REVIEW_MODEL= REVIEW_ACCT= FIX_MODEL= FIX_ACCT=" \
    "absent roles must not export FM_NM_* overrides"
  pool_out=$(cat "$tdir/pool-args.log")
  assert_contains "$pool_out" "--account agy-acct-1 --model gemini-4-neon-medium" \
    "absent roles must preserve nm-agy legacy model and incoming account"

  pass "fm-deliver run resolves roles.review/roles.fix for nm-agy and preserves defaults when absent"
}

test_quota_failover_restarts_with_next_role_model() {
  local sha
  sha=$(setup_fixture task_failover)
  local tdir="$TMP_ROOT/task_failover"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"

  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{
  "roles": {
    "review": [
      { "harness": "agy", "model": "gemini-4-neon-high" },
      { "harness": "agy", "model": "gemini-3.8-flash-high" }
    ],
    "fix": [
      { "harness": "agy", "model": "gemini-4-hydrogen-high" },
      { "harness": "agy", "model": "gemini-3.8-flash-high" }
    ]
  }
}
JSON

  cat > "$tdir/pool.conf" <<'EOF'
acct1
EOF
  cat > "$tdir/models.conf" <<'EOF'
*neon* acct1
EOF

  # Attempt 1: review fails with Individual quota reached + all accounts exhausted -> outcome failed, branch_sync=pipeline_owned
  # Attempt 2: after axi abort + axi sync --recover, runs on same head with gemini-3.8-flash-high and passes
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s|model=%s|head=%s\n' "\$cmd" "\${FM_NM_REVIEW_MODEL:-}" "\$(git rev-parse HEAD)" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi run" ]]; then
  if [[ "\${FM_NM_REVIEW_MODEL:-}" == "gemini-4-neon-high" ]]; then
    echo "antigravity reported error: Individual quota reached. Resets in 2h0m0s." >&2
    echo "antigravity exited pid=4242 error=antigravity reported error: Individual quota reached. Resets in 2h0m0s." >&2
    cat > "$tdir/agy-state/acct1.state.json" <<'JSON'
{"user":"acct1","window_start":1000,"reset_at":9999999999,"used_sec":10,"budget_sec":5400,"exhausted":true}
JSON
    echo "1" > "$tdir/failed_once"
    exit 1
  fi
  rm -f "$tdir/failed_once"
  exit 0
elif [[ "\$cmd" == "axi abort" ]]; then
  rm -f "$tdir/failed_once"
  echo "aborted" > "$tdir/aborted"
  exit 0
elif [[ "\$cmd" == "axi sync" ]]; then
  echo "recovered" > "$tdir/recovered"
  exit 0
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/failed_once" ]]; then
    cat <<'TOON'
run:
  id: "01FAIL"
  status: failed
outcome: failed
branch_sync:
  state: pipeline_owned
  next_action:
    command: "no-mistakes axi sync --recover"
TOON
  elif [[ -f "$tdir/aborted" && ! -f "$tdir/recovered" ]]; then
    cat <<'TOON'
branch_sync:
  state: pipeline_owned
  next_action:
    command: "no-mistakes axi sync --recover"
TOON
  else
    cat <<'TOON'
run:
  id: "01PASS"
  status: completed
outcome: passed
branch_sync:
  next_action:
    command: "no-mistakes axi sync"
TOON
  fi
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    POOL_CONF="$tdir/pool.conf" MODELS_CONF="$tdir/models.conf" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_failover run >/dev/null 2>&1

  local calls last_status
  calls=$(cat "$tdir/nm-calls.log")
  assert_contains "$calls" "axi run|model=gemini-4-neon-high|head=$sha" "first attempt must use primary model on submitted head"
  assert_contains "$calls" "axi abort|" "failover must abort failed run"
  assert_contains "$calls" "axi sync|" "failover must recover custody when pipeline_owned"
  assert_contains "$calls" "axi run|model=gemini-3.8-flash-high|head=$sha" "second attempt must restart on same head with fallback model"

  last_status=$(tail -n 1 "$tdir/state/task_failover.status")
  assert_contains "$last_status" "done" "failover run must finish with done: $last_status"
  assert_contains "$(cat "$tdir/state/task_failover.status")" "failing over to gemini-3.8-flash-high" \
    "status log must record model failover notice"

  pass "fm-deliver restarts on the same head with the next role fallback model when all accounts are exhausted"
}

test_quota_words_in_agent_answer_do_not_fail_over() {
  local sha
  sha=$(setup_fixture task_quota_words)
  local tdir="$TMP_ROOT/task_quota_words"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"

  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{
  "roles": {
    "review": [
      { "harness": "agy", "model": "gemini-4-neon-high" },
      { "harness": "agy", "model": "gemini-3.8-flash-high" }
    ]
  }
}
JSON

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s\n' "\$cmd" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi run" ]]; then
  echo 'finding: the retry path treats Individual quota reached as a bare 429 token'
  echo 'review failed: compile error in src/app.go'
  exit 1
elif [[ "\$cmd" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01WORDS"
  status: failed
outcome: failed
TOON
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_quota_words run >/dev/null 2>&1 || true

  local calls
  calls=$(cat "$tdir/nm-calls.log")
  assert_not_contains "$calls" "axi abort" \
    "a non-quota failure whose findings mention quota words must not abort the run"
  [ "$(grep -c '^axi run$' "$tdir/nm-calls.log")" -eq 1 ] \
    || fail "a non-quota failure must not restart on a fallback model: $calls"

  local last_status
  last_status=$(tail -n 1 "$tdir/state/task_quota_words.status")
  assert_contains "$last_status" "blocked" \
    "a non-quota failure must be reported as blocked: $last_status"

  pass "quota words inside agent findings do not trigger a fallback model restart"
}

test_herdr_visibility_for_nm_agy_and_gate_park() {
  local sha
  sha=$(setup_fixture task_herdr_vis)
  local tdir="$TMP_ROOT/task_herdr_vis"
  mkdir -p "$tdir/bin" "$tdir/nm-wt"
  printf 'backend=herdr\nherdr_workspace_id=wH1\nherdr_session=sH1\n' >> "$tdir/state/task_herdr_vis.meta"

  # Separate no-mistakes checkout on the same branch (simulates
  # ~/.no-mistakes/worktrees/...): branch refs exist in the run repo, but the
  # worktree itself is checked out at a detached HEAD that a fix step has already
  # committed past, as no-mistakes does.
  git -C "$tdir/nm-wt" init -q -b main
  git -C "$tdir/nm-wt" config user.email "test@example.com"
  git -C "$tdir/nm-wt" config user.name "Test"
  echo "base" > "$tdir/nm-wt/base.txt"
  git -C "$tdir/nm-wt" add base.txt
  git -C "$tdir/nm-wt" commit -q -m "base commit"
  git -C "$tdir/nm-wt" checkout -q -b "fm/task_herdr_vis"
  echo "x" > "$tdir/nm-wt/f.txt"
  git -C "$tdir/nm-wt" add f.txt
  git -C "$tdir/nm-wt" commit -q -m "nm mirror commit"
  git -C "$tdir/nm-wt" branch "fm/task_base_ancestor" main
  git -C "$tdir/nm-wt" checkout -q --detach "fm/task_herdr_vis"
  echo "fix" > "$tdir/nm-wt/g.txt"
  git -C "$tdir/nm-wt" add g.txt
  git -C "$tdir/nm-wt" commit -q -m "fix commit on the run worktree"
  [ "$(git -C "$tdir/nm-wt" rev-parse --abbrev-ref HEAD)" = "HEAD" ] \
    || fail "fixture must be a detached-HEAD no-mistakes worktree"
  [ "$(git -C "$tdir/nm-wt" rev-parse HEAD)" != "$(git -C "$tdir/nm-wt" rev-parse refs/heads/fm/task_herdr_vis)" ] \
    || fail "fixture must have committed past the task branch tip"
  printf 'backend=herdr\nherdr_workspace_id=wDecoy\nbranch=fm/task_base_ancestor\n' \
    > "$tdir/state/task_base_ancestor.meta"

  local herdr_log="$tdir/herdr.calls"
  cat > "$tdir/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$herdr_log"
case "\${1:-} \${2:-}" in
  "tab create")
    echo '{"result":{"tab":{"tab_id":"tH1"},"root_pane":{"pane_id":"wH1:pH1"}}}'
    exit 0
    ;;
  "pane get")
    [[ -f "$tdir/pane_alive" ]] && exit 0
    exit 1
    ;;
esac
exit 0
EOF
  chmod +x "$tdir/bin/herdr"

  cat > "$tdir/bin/fake-pool" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FM_AGY_RUN_LOG:-}" ]]; then
  echo "live pool output line" >> "$FM_AGY_RUN_LOG"
fi
if [[ "${FAKE_POOL_MODE:-ok}" == "quota" ]]; then
  echo "Individual quota reached. Resets in 1h0m0s." >> "${FM_AGY_RUN_LOG:-/dev/null}"
  exit 75
fi
exit 0
EOF
  chmod +x "$tdir/bin/fake-pool"

  local nm_agy="$ROOT/bin/agy-pool/nm-agy"

  # 1. First nm-agy review call from separate no-mistakes worktree opens tab, streams log, reports working -> idle
  ( cd "$tdir/nm-wt" && env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
    FM_NM_REVIEW_MODEL="gemini-4-neon-high" \
    "$nm_agy" --model x -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 )

  local hlog
  hlog=$(cat "$herdr_log")
  assert_contains "$hlog" "tab create --workspace wH1 --label review: task_herdr_vis (gemini-4-neon-high)" \
    "nm-agy must open a tab labelled with role, model, and task"
  assert_contains "$hlog" "pane run wH1:pH1" "nm-agy must stream live run output into the tab"
  assert_contains "$hlog" "tail -n 60 -F" "tab command must stream run log read-only via tail"
  assert_contains "$hlog" "pane report-agent wH1:pH1 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state working" \
    "nm-agy must report working while running"
  assert_contains "$hlog" "pane report-agent wH1:pH1 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state idle" \
    "nm-agy must report idle on success"

  local log_perm
  log_perm=$(stat -c %a "$tdir/data/task_herdr_vis/nm-review.log")
  [[ "$log_perm" == "644" || "$log_perm" == "664" ]] \
    || fail "nm-review.log must be operator-readable (0644/0664), got $log_perm"
  assert_contains "$(cat "$tdir/data/task_herdr_vis/nm-review.log")" "live pool output line" \
    "run log must persist output for the Herdr tab"

  # 2. Second nm-agy review call reuses the existing tab and reports blocked on quota exhaustion
  : > "$herdr_log"
  : > "$tdir/pane_alive"
  local rc=0
  ( cd "$tdir/nm-wt" && env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool" FAKE_POOL_MODE=quota \
    FM_NM_REVIEW_MODEL="gemini-4-neon-high" \
    "$nm_agy" --model x -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 ) || rc=$?
  [ "$rc" -eq 75 ] || fail "nm-agy must propagate pool exit code 75, got $rc"
  hlog=$(cat "$herdr_log")
  assert_not_contains "$hlog" "tab create" "second call must reuse the existing tab"
  assert_contains "$hlog" "pane report-agent wH1:pH1 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state blocked --message quota exhausted (gemini-4-neon-high)" \
    "nm-agy must report blocked with quota message on quota exhaustion"

  # 3. fm-deliver marks the task tab blocked "waiting on firstmate approval" when parked at a gate
  : > "$herdr_log"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01GATE"
  status: running
gate:
  step: review
  findings[1]{id}:
    f1
TOON
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 \
    "$DELIVER" task_herdr_vis run >/dev/null 2>&1 || true
  hlog=$(cat "$herdr_log")
  assert_contains "$hlog" "pane report-agent wH1:pH1 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state blocked --message waiting on firstmate approval" \
    "fm-deliver must mark the tab blocked waiting on firstmate approval when parked at a gate"

  # 4. No-op when Herdr is absent (non-herdr backend)
  sed -i 's/^backend=herdr/backend=tmux/' "$tdir/state/task_herdr_vis.meta"
  : > "$herdr_log"
  ( cd "$tdir/nm-wt" && env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
    "$nm_agy" --model x -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 )
  [ ! -s "$herdr_log" ] || fail "nm-agy must be a no-op for Herdr when backend != herdr, got: $(cat "$herdr_log")"

  pass "nm-agy and fm-deliver project visible read-only tabs and report-agent lifecycle in Herdr"
}

test_nm_agy_reads_role_file_without_daemon_env() {
  local sha
  sha=$(setup_fixture task_role_file)
  local tdir="$TMP_ROOT/task_role_file"
  mkdir -p "$tdir/bin" "$tdir/nm-wt" "$tdir/decoy-wt"
  printf 'backend=herdr\nherdr_workspace_id=wR1\n' >> "$tdir/state/task_role_file.meta"

  # A no-mistakes run checkout: the task branch ref sits at the builder's tip,
  # the detached run HEAD has one fix commit past it, and main is the base.
  git -C "$tdir/nm-wt" init -q -b main
  git -C "$tdir/nm-wt" config user.email "test@example.com"
  git -C "$tdir/nm-wt" config user.name "Test"
  echo "base" > "$tdir/nm-wt/base.txt"
  git -C "$tdir/nm-wt" add base.txt
  git -C "$tdir/nm-wt" commit -q -m "base commit"
  git -C "$tdir/nm-wt" checkout -q -b "fm/task_role_file"
  echo "built" > "$tdir/nm-wt/built.txt"
  git -C "$tdir/nm-wt" add built.txt
  git -C "$tdir/nm-wt" commit -q -m "builder commit"
  git -C "$tdir/nm-wt" checkout -q --detach "fm/task_role_file"
  echo "fix" > "$tdir/nm-wt/fix.txt"
  git -C "$tdir/nm-wt" add fix.txt
  git -C "$tdir/nm-wt" commit -q -m "fix commit on the run worktree"

  # An operator run from main whose only ancestor task branch is already merged
  # into main and waiting for teardown: it belongs to no firstmate task.
  git -C "$tdir/decoy-wt" init -q -b main
  git -C "$tdir/decoy-wt" config user.email "test@example.com"
  git -C "$tdir/decoy-wt" config user.name "Test"
  echo "base" > "$tdir/decoy-wt/base.txt"
  git -C "$tdir/decoy-wt" add base.txt
  git -C "$tdir/decoy-wt" commit -q -m "base commit"
  git -C "$tdir/decoy-wt" branch "fm/task_merged"
  echo "operator" > "$tdir/decoy-wt/op.txt"
  git -C "$tdir/decoy-wt" add op.txt
  git -C "$tdir/decoy-wt" commit -q -m "operator commit"
  printf 'backend=herdr\nherdr_workspace_id=wDecoy\nbranch=fm/task_merged\n' \
    > "$tdir/state/task_merged.meta"

  cat > "$tdir/state/task_role_file.nm-roles" <<'EOF'
review_model=gemini-4-neon-file
review_account=fileacct
review_from_config=1
review_fallback=gemini-4-neon-file,gemini-3.8-flash-high
fix_model=gemini-4-hydrogen-file
fix_account=
fix_from_config=1
fix_fallback=gemini-4-hydrogen-file
EOF

  cat > "$tdir/bin/fake-pool" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/pool-args.log"
exit 0
EOF
  chmod +x "$tdir/bin/fake-pool"

  local herdr_log="$tdir/herdr.calls"
  cat > "$tdir/bin/herdr" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$herdr_log"
case "\${1:-} \${2:-}" in
  "tab create")
    echo '{"result":{"tab":{"tab_id":"tR1"},"root_pane":{"pane_id":"wR1:pR1"}}}'
    exit 0
    ;;
esac
exit 0
EOF
  chmod +x "$tdir/bin/herdr"

  local nm_agy="$ROOT/bin/agy-pool/nm-agy"
  local -a clean_env=(
    env -u FM_NM_REVIEW_MODEL -u FM_NM_REVIEW_ACCOUNT -u FM_NM_REVIEW_FROM_CONFIG
    -u FM_NM_FIX_MODEL -u FM_NM_FIX_ACCOUNT -u FM_NM_FIX_FROM_CONFIG
    PATH="$tdir/bin:$PATH" FM_HOME="$tdir"
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data"
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool"
  )

  ( cd "$tdir/nm-wt" && "${clean_env[@]}" \
    "$nm_agy" --account agy-acct-1 --model wire -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 )
  ( cd "$tdir/nm-wt" && "${clean_env[@]}" \
    "$nm_agy" --account agy-acct-1 --model wire -p "Fix finding f1" >/dev/null 2>&1 )

  local pool_out review_line fix_line hlog
  pool_out=$(cat "$tdir/pool-args.log")
  review_line=$(grep 'Focus findings' <<<"$pool_out" || true)
  fix_line=$(grep 'Fix finding f1' <<<"$pool_out" || true)
  [ -n "$review_line" ] && [ -n "$fix_line" ] || fail "both role calls must reach the pool: $pool_out"
  assert_contains "$review_line" "--model gemini-4-neon-file" \
    "nm-agy must read the review model from the task role file without env"
  assert_contains "$review_line" "--account fileacct" \
    "nm-agy must read the review account from the task role file without env"
  assert_not_contains "$review_line" "agy-acct-1" \
    "a role-file account must replace the incoming config account"
  assert_contains "$fix_line" "--model gemini-4-hydrogen-file" \
    "nm-agy must read the fix model from the task role file without env"
  assert_not_contains "$fix_line" "agy-acct-1" \
    "an empty role-file account must strip the incoming config account so the pool can rotate"

  hlog=$(cat "$herdr_log")
  assert_contains "$hlog" "tab create --workspace wR1 --label review: task_role_file (gemini-4-neon-file)" \
    "the same branch-to-task resolver must map the detached run to the review tab"

  # The merged task branch must not claim an operator run that has no task.
  : > "$tdir/pool-args.log"
  : > "$herdr_log"
  ( cd "$tdir/decoy-wt" && "${clean_env[@]}" \
    "$nm_agy" --account agy-acct-1 --model wire -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 )
  pool_out=$(cat "$tdir/pool-args.log")
  assert_contains "$pool_out" "--account agy-acct-1 --model gemini-4-neon-medium" \
    "a run with no live task must keep the legacy model and incoming account"
  [ ! -s "$herdr_log" ] || fail "a run with no live task must not open a Herdr tab: $(cat "$herdr_log")"

  pass "nm-agy reads per-task roles without daemon env and ignores merged task branches"
}

# Stub no-mistakes whose run fails with the given text and logs every call.
make_failing_nm() {  # <tdir> <failure text>
  local tdir=$1 text=$2
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s\n' "\$cmd" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi run" ]]; then
  echo "$text" >&2
  exit 1
elif [[ "\$cmd" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01FAIL"
  status: failed
outcome: failed
TOON
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
}

deliver_env() {  # <tdir> <args>...
  local tdir=$1
  shift
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    POOL_CONF="$tdir/pool.conf" MODELS_CONF="$tdir/models.conf" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 "$@"
}

test_non_code_failures_report_blocker_and_never_restart() {
  local case_name text kind expect sha tdir calls rc err
  for case_name in \
    "pushauth|fatal: could not read Username for 'https://github.com': terminal prompts disabled|push authentication" \
    "prompt|step review failed: agent review: antigravity start: fork/exec nm-agy: argument list too long|argument list too long" \
    "cap|step review failed: exit status 75: 2 pool accounts already active|pool account capacity" \
    "quota|antigravity reported error: Individual quota reached. Resets in 2h0m0s.|out of quota"; do
    kind=${case_name%%|*}
    text=${case_name#*|}; text=${text%|*}
    expect=${case_name##*|}
    sha=$(setup_fixture "task_nc_$kind")
    tdir="$TMP_ROOT/task_nc_$kind"
    mkdir -p "$tdir/config" "$tdir/agy-state"
    make_failing_nm "$tdir" "$text"
    deliver_env "$tdir" "$DELIVER" "task_nc_$kind" run >/dev/null 2>&1
    calls=$(grep -c '^axi run$' "$tdir/nm-calls.log")
    [ "$calls" -eq 1 ] || fail "$kind: run must not be restarted, saw $calls axi run calls"
    assert_contains "$(tail -n 1 "$tdir/state/task_nc_$kind.status")" "$expect" "$kind: specific blocker reported"
    assert_contains "$(tail -n 1 "$tdir/state/task_nc_$kind.status")" "blocked" "$kind: blocked state"
    rc=0
    err=$(deliver_env "$tdir" "$DELIVER" "task_nc_$kind" run 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$kind: rerun on the same head must be refused"
    assert_contains "$err" "FM_DELIVER_RETRY=1" "$kind: refusal names the explicit retry"
    [ "$(grep -c '^axi run$' "$tdir/nm-calls.log")" -eq 1 ] || fail "$kind: refused rerun must not start a run"
    deliver_env "$tdir" FM_DELIVER_RETRY=1 "$DELIVER" "task_nc_$kind" run >/dev/null 2>&1
    [ "$(grep -c '^axi run$' "$tdir/nm-calls.log")" -eq 2 ] || fail "$kind: FM_DELIVER_RETRY=1 must allow one explicit rerun"
  done
  pass "fm-deliver reports the specific non-code blocker and never restarts the run blind"
}

test_push_auth_blocker_names_the_operator_check() {
  local sha tdir line
  sha=$(setup_fixture task_opauth)
  tdir="$TMP_ROOT/task_opauth"
  mkdir -p "$tdir/config" "$tdir/agy-state"
  make_failing_nm "$tdir" "fatal: could not read Username for 'https://github.com': terminal prompts disabled"
  deliver_env "$tdir" "$DELIVER" task_opauth run >/dev/null 2>&1
  line=$(tail -n 1 "$tdir/state/task_opauth.status")
  assert_contains "$line" "operator" "push-auth blocker must name the operator account"
  assert_contains "$line" "fm-agy-pool-setup.sh check" "push-auth blocker must name the setup check"
  assert_contains "$line" "operator push credentials" "push-auth blocker must name the exact check lines"
  pass "fm-deliver push-auth blocker names the operator credential check"
}

test_non_gemini_task_is_untouched_by_gemini_plumbing() {
  local sha tdir
  sha=$(setup_fixture task_claude)
  tdir="$TMP_ROOT/task_claude"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$tdir/bin"
  printf 'harness=claude\n' >> "$tdir/state/task_claude.meta"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{ "roles": { "review": [ { "harness": "agy", "model": "gemini-4-neon-high" } ],
             "fix": [ { "harness": "agy", "model": "gemini-4-neon-medium" } ] } }
JSON
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  env | grep '^FM_NM_' > "$tdir/nm-env.log" || : > "$tdir/nm-env.log"
fi
if [[ "\${1:-} \${2:-}" == "axi status" ]]; then printf 'run:\n  id: "01OK"\noutcome: passed\n'; fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" "$DELIVER" task_claude run >/dev/null 2>&1
  [ -e "$tdir/nm-env.log" ] || fail "the stub run must have been invoked"
  [ ! -s "$tdir/nm-env.log" ] || fail "a claude task must not get FM_NM_* role variables: $(cat "$tdir/nm-env.log")"
  [ ! -e "$tdir/state/task_claude.nm-roles" ] || fail "a claude task must not get a role record"

  sha=$(setup_fixture task_mixed)
  tdir="$TMP_ROOT/task_mixed"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$tdir/bin"
  printf 'builder=pool\n' >> "$tdir/state/task_mixed.meta"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{ "roles": { "review": [ { "harness": "claude", "model": "claude-sonnet-5-5" } ] } }
JSON
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"; chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" "$DELIVER" task_mixed run >/dev/null 2>&1
  [ ! -e "$tdir/state/task_mixed.nm-roles" ] || fail "non-agy role entries must not reach the Gemini role record"
  pass "non-Gemini tasks and non-agy role entries are untouched by the Gemini plumbing"
}

test_nm_agy_defaults_are_neon_medium_without_record() {
  local tdir="$TMP_ROOT/nm_defaults"
  mkdir -p "$tdir/bin" "$tdir/state" "$tdir/wt"
  git -C "$tdir/wt" init -q -b scratch
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/pool-args.log"\n' "$tdir" > "$tdir/bin/fake-pool"
  chmod +x "$tdir/bin/fake-pool"
  ( cd "$tdir/wt" && FM_HOME="$tdir" FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
      "$ROOT/bin/agy-pool/nm-agy" -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1
    FM_HOME="$tdir" FM_AGY_POOL_BIN="$tdir/bin/fake-pool" \
      "$ROOT/bin/agy-pool/nm-agy" -p "Fix finding f1" >/dev/null 2>&1 )
  [ "$(grep -c -- '--model gemini-4-neon-medium' "$tdir/pool-args.log")" -eq 2 ] \
    || fail "review and fix must both default to gemini-4-neon-medium: $(cat "$tdir/pool-args.log")"
  ! grep -q hydrogen "$tdir/pool-args.log" || fail "Hydrogen must not be a default"
  pass "nm-agy defaults review and fix to gemini-4-neon-medium for runs belonging to no task"
}

test_blocker_kind_follows_pool_exit_75_cause() {
  local case_name text kind expect tdir status_line
  for case_name in \
    "allex|[fm-agy-pool] ERROR: All eligible accounts for model 'm' are exhausted.${NL}step review failed: exit status 75|out of quota" \
    "owner|[fm-agy-pool] ERROR: account 'a' owns conversation 'c' but cannot take the call now; not running it elsewhere.${NL}step fix failed: exit status 75|owns this agent conversation" \
    "capbare|step review failed: exit status 75|pool account capacity"; do
    kind=${case_name%%|*}
    text=${case_name#*|}; text=${text%|*}
    expect=${case_name##*|}
    setup_fixture "task_x75_$kind" >/dev/null
    tdir="$TMP_ROOT/task_x75_$kind"
    mkdir -p "$tdir/config" "$tdir/agy-state"
    make_failing_nm "$tdir" "$text"
    deliver_env "$tdir" "$DELIVER" "task_x75_$kind" run >/dev/null 2>&1
    status_line=$(tail -n 1 "$tdir/state/task_x75_$kind.status")
    assert_contains "$status_line" "$expect" "$kind: blocker names the real cause of exit 75"
  done
  pass "exit status 75 is classified by its cause: quota, conversation owner, then capacity"
}

test_run_passes_base_branch_from_meta() {
  local tdir="$TMP_ROOT/task_base"
  setup_fixture task_base >/dev/null
  printf 'base_branch=release-x\n' >> "$tdir/state/task_base.meta"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  printf '%s\n' "\$*" >> "$tdir/run-argv.log"
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  printf 'run:\n  id: "01B"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" "$DELIVER" task_base run >/dev/null 2>&1 || true
  assert_contains "$(cat "$tdir/run-argv.log")" "--base-branch release-x" "meta base_branch must reach axi run"
  pass "run passes the task's base_branch to no-mistakes"
}

test_run_passes_closes_from_meta_only_when_pr_step_runs() {
  local id tdir mode
  for mode in no-mistakes local-only; do
    id="task_closes_${mode//-/_}"
    tdir="$TMP_ROOT/$id"
    setup_fixture "$id" >/dev/null
    sed -i.bak "s/^mode=.*/mode=$mode/" "$tdir/state/$id.meta"
    printf 'closes=42\n' >> "$tdir/state/$id.meta"
    mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"
    cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  printf '%s\n' "\$*" >> "$tdir/run-argv.log"
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  printf 'run:\n  id: "01B"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
fi
exit 0
EOF
    chmod +x "$tdir/bin/no-mistakes"
    deliver_env "$tdir" "$DELIVER" "$id" run >/dev/null 2>&1 || true
    [[ -s "$tdir/run-argv.log" ]] || fail "mode=$mode: axi run was never started"
  done
  assert_contains "$(cat "$TMP_ROOT/task_closes_no_mistakes/run-argv.log")" "--closes 42" \
    "a no-mistakes pool delivery must carry the task's linked issue to axi run"
  assert_not_contains "$(cat "$TMP_ROOT/task_closes_local_only/run-argv.log")" "--closes" \
    "a run that skips the pr step must not pass --closes"
  pass "run passes the task's closes= to no-mistakes only when the pr step runs"
}

test_nm_agy_detects_review_role_from_stdin_prompt() {
  local tdir="$TMP_ROOT/nm_stdin"
  mkdir -p "$tdir/bin" "$tdir/logs" "$tdir/state" "$tdir/data"
  cat > "$tdir/bin/fake-pool" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/pool-args.log"
cat >> "$tdir/pool-stdin.log"
exit 0
EOF
  chmod +x "$tdir/bin/fake-pool"
  local prompt review fix
  prompt='{"event":"user","message":{"role":"user","content":[{"type":"text","text":"Focus findings on risks introduced by changed code"}]}}'
  review=$(printf '%s\n' "$prompt" | env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_NM_HERDR_TAB=off FM_NM_REVIEW_MODEL=gemini-4-neon-high FM_NM_FIX_MODEL=gemini-4-hydrogen-high \
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool" "$ROOT/bin/agy-pool/nm-agy" --print= --input-format stream-json 2>&1)
  fix=$(printf '%s\n' '{"event":"user","message":{"content":[{"type":"text","text":"Fix finding f1"}]}}' | env FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_NM_HERDR_TAB=off FM_NM_REVIEW_MODEL=gemini-4-neon-high FM_NM_FIX_MODEL=gemini-4-hydrogen-high \
    FM_AGY_POOL_BIN="$tdir/bin/fake-pool" "$ROOT/bin/agy-pool/nm-agy" --print= --input-format stream-json 2>&1)
  assert_contains "$review" "role=review model=gemini-4-neon-high" "review prompt on stdin selects the review role"
  assert_contains "$fix" "role=fix model=gemini-4-hydrogen-high" "other stdin prompts select the fix role"
  assert_contains "$(cat "$tdir/pool-stdin.log")" "Focus findings on risks" "the pool still receives the stdin prompt"
  assert_contains "$(cat "$tdir/pool-stdin.log")" "Fix finding f1" "the pool receives the fix prompt too"
  pass "nm-agy detects the review role from a stdin prompt and forwards stdin intact"
}

test_background_failover_restart_keeps_base_branch() {
  setup_fixture task_bgfail >/dev/null
  local tdir="$TMP_ROOT/task_bgfail"
  printf 'base_branch=release-x\n' >> "$tdir/state/task_bgfail.meta"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{"roles":{"review":[{"harness":"agy","model":"gemini-4-neon-high"},{"harness":"agy","model":"gemini-3.8-flash-high"}]}}
JSON
  printf 'acct1\n' > "$tdir/pool.conf"
  printf '*neon* acct1\n' > "$tdir/models.conf"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi run" ]]; then
  printf '%s|model=%s\n' "\$*" "\${FM_NM_REVIEW_MODEL:-}" >> "$tdir/run-argv.log"
  if [[ "\${FM_NM_REVIEW_MODEL:-}" == "gemini-4-neon-high" ]]; then
    echo "antigravity exited pid=1 error=antigravity reported error: Individual quota reached. Resets in 2h0m0s." >&2
    printf '{"user":"acct1","window_start":1000,"reset_at":9999999999,"used_sec":10,"budget_sec":5400,"exhausted":true}\n' > "$tdir/agy-state/acct1.state.json"
    : > "$tdir/failed_once"
    exit 1
  fi
  exit 0
elif [[ "\$cmd" == "axi abort" ]]; then
  rm -f "$tdir/failed_once"; : > "$tdir/aborted"
elif [[ "\$cmd" == "axi sync" ]]; then
  : > "$tdir/recovered"
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/failed_once" ]]; then
    printf 'run:\n  id: "1"\n  status: failed\noutcome: failed\nbranch_sync:\n  state: pipeline_owned\n  next_action:\n    command: "no-mistakes axi sync --recover"\n'
  elif [[ -f "$tdir/aborted" && ! -f "$tdir/recovered" ]]; then
    printf 'branch_sync:\n  state: pipeline_owned\n  next_action:\n    command: "no-mistakes axi sync --recover"\n'
  else
    printf 'run:\n  id: "2"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  fi
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    POOL_CONF="$tdir/pool.conf" MODELS_CONF="$tdir/models.conf" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_TAB=off \
    "$DELIVER" task_bgfail run >/dev/null 2>&1
  for _ in $(seq 1 100); do
    [ "$(grep -c 'axi run' "$tdir/run-argv.log" 2>/dev/null || echo 0)" -ge 2 ] && break
    sleep 0.2
  done
  assert_contains "$(grep 'model=gemini-3.8-flash-high' "$tdir/run-argv.log")" "--base-branch release-x" \
    "the failover restart on the background path must keep the delivery base branch"
  pass "background failover restart keeps --base-branch"
}

test_respond_on_running_run_writes_no_blocked_status() {
  setup_fixture task_resp_run >/dev/null
  local tdir="$TMP_ROOT/task_resp_run"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi status" ]]; then
  n=\$(cat "$tdir/status-calls" 2>/dev/null || echo 0)
  n=\$((n + 1))
  printf '%s' "\$n" > "$tdir/status-calls"
  if [[ "\$n" -le 2 ]]; then
    printf 'run:\n  id: "1"\n  status: running\n'
  else
    printf 'run:\n  id: "1"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  fi
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" \
    "$DELIVER" task_resp_run respond approve >/dev/null 2>&1
  for _ in $(seq 1 100); do
    grep -q 'Run still executing after respond' "$tdir/data/task_resp_run/drive.log" 2>/dev/null &&
      [ "$(cat "$tdir/status-calls" 2>/dev/null || echo 0)" -ge 3 ] && break
    sleep 0.2
  done
  sleep 1
  assert_contains "$(cat "$tdir/data/task_resp_run/drive.log")" "Run still executing after respond" \
    "respond must hand a still-running run to the background watcher"
  assert_not_contains "$(cat "$tdir/state/task_resp_run.status")" "blocked" \
    "answering a gate while the run keeps executing must not write a blocked record"
  pass "respond on a still-running run writes no blocked status"
}

test_respond_creates_missing_drive_log_quietly() {
  setup_fixture task_nodrive >/dev/null
  local tdir="$TMP_ROOT/task_nodrive" out
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-} ${2:-}"
if [[ "$cmd" == "axi status" ]]; then
  printf 'run:\n  id: "1"\n  status: completed\noutcome: passed\n'
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  [ ! -e "$tdir/data/task_nodrive/drive.log" ] || fail "fixture must start without a drive log"
  out=$(deliver_env "$tdir" "$DELIVER" task_nodrive respond approve 2>&1)
  assert_not_contains "$out" "No such file or directory" \
    "a fresh task must not emit a bash redirection error for a missing drive log"
  [ -f "$tdir/data/task_nodrive/drive.log" ] || fail "respond must create the drive log"
  pass "respond creates a missing drive log without a bash error"
}

test_blocker_ignores_test_step_output() {
  setup_fixture task_testlog >/dev/null
  local tdir="$TMP_ROOT/task_testlog" nmhome="$TMP_ROOT/task_testlog/nmhome"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$nmhome/logs/RUN1"
  printf 'FAIL TestLogin: Authentication failed\nPermission denied (publickey)\n' > "$nmhome/logs/RUN1/test.log"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-} ${2:-}"
if [[ "$cmd" == "axi status" ]]; then
  printf 'run:\n  id: "RUN1"\n  status: failed\noutcome: failed\n'
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  NM_HOME="$nmhome" deliver_env "$tdir" "$DELIVER" task_testlog run >/dev/null 2>&1
  assert_not_contains "$(tail -n 1 "$tdir/state/task_testlog.status")" "push authentication" \
    "credential-looking text in the project's test output is a code failure, not a push blocker"
  [ ! -e "$tdir/state/task_testlog.nm-blocker" ] || fail "no blocker record may be written for test-step output"
  pass "blocker classification ignores project test output"
}

test_failover_triggers_on_pool_quota_notice_in_review_log() {
  setup_fixture task_poolnotice >/dev/null
  local tdir="$TMP_ROOT/task_poolnotice" nmhome="$TMP_ROOT/task_poolnotice/nmhome"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state" "$nmhome/logs/RUNQ"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{"roles":{"review":[{"harness":"agy","model":"gemini-4-neon-high","account":"acct1"},{"harness":"agy","model":"gemini-3.8-flash-high"}]}}
JSON
  printf "error: Individual quota reached\n[fm-agy-pool] Account 'acct1' hit quota exhaustion; marked exhausted until 1.\n" > "$nmhome/logs/RUNQ/review.log"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi run" ]]; then
  printf '%s\n' "\${FM_NM_REVIEW_MODEL:-}" >> "$tdir/run-models.log"
  [[ "\${FM_NM_REVIEW_MODEL:-}" == "gemini-4-neon-high" ]] && : > "$tdir/failed_once"
  exit 0
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/failed_once" && ! -f "$tdir/aborted" ]]; then
    printf 'run:\n  id: "RUNQ"\n  status: failed\noutcome: failed\n'
  else
    printf 'run:\n  id: "RUNP"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  fi
elif [[ "\$cmd" == "axi abort" ]]; then
  : > "$tdir/aborted"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  NM_HOME="$nmhome" deliver_env "$tdir" "$DELIVER" task_poolnotice run >/dev/null 2>&1
  assert_contains "$(cat "$tdir/run-models.log")" "gemini-3.8-flash-high" \
    "the pool's own quota notice in review.log must trigger failover to the next model"
  pass "failover triggers on the pool quota notice in review.log"
}

test_no_failover_after_pool_rotation_recovered() {
  setup_fixture task_rotated >/dev/null
  local tdir="$TMP_ROOT/task_rotated" nmhome="$TMP_ROOT/task_rotated/nmhome"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state" "$nmhome/logs/RUNR"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{"roles":{"review":[{"harness":"agy","model":"gemini-4-neon-high"},{"harness":"agy","model":"gemini-3.8-flash-high"}]}}
JSON
  printf "[fm-agy-pool] Account 'acct1' hit quota exhaustion; marked exhausted until 1.\n[fm-agy-pool] Rotating away from exhausted account 'acct1' to next eligible account...\n" > "$nmhome/logs/RUNR/review.log"
  printf 'fatal: could not read Username for https://github.com\n' > "$nmhome/logs/RUNR/push.log"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi run" ]]; then
  printf '%s\n' "\${FM_NM_REVIEW_MODEL:-}" >> "$tdir/run-models.log"
elif [[ "\$cmd" == "axi status" ]]; then
  printf 'run:\n  id: "RUNR"\n  status: failed\noutcome: failed\n'
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  NM_HOME="$nmhome" deliver_env "$tdir" "$DELIVER" task_rotated run >/dev/null 2>&1
  [ "$(grep -c . "$tdir/run-models.log")" -eq 1 ] || fail "a quota hit the pool already rotated past must not restart the run: $(cat "$tdir/run-models.log")"
  assert_contains "$(tail -n 1 "$tdir/state/task_rotated.status")" "push authentication" \
    "the real push failure must be reported as the blocker"
  pass "no failover after the pool recovered by rotating accounts"
}

test_failover_keeps_role_line_across_rotation() {
  setup_fixture task_rolekeep >/dev/null
  local tdir="$TMP_ROOT/task_rolekeep" nmhome="$TMP_ROOT/task_rolekeep/nmhome"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state" "$nmhome/logs/RUNF"
  cat > "$tdir/config/crew-dispatch.json" <<'JSON'
{"roles":{"review":[{"harness":"agy","model":"gemini-4-neon-high"},{"harness":"agy","model":"gemini-3.8-flash-high"}],"fix":[{"harness":"agy","model":"gemini-4-hydrogen-high"},{"harness":"agy","model":"gemini-3.8-flash-medium"}]}}
JSON
  printf "[nm-agy] 2026-01-01T00:00:00Z cwd=/x role=fix model=gemini-4-hydrogen-high\n[fm-agy-pool] Account 'acct1' hit quota exhaustion; marked exhausted until 1.\n[fm-agy-pool] Rotating away from exhausted account 'acct1' to next eligible account...\n[fm-agy-pool] ERROR: All eligible accounts for model 'gemini-4-hydrogen-high' are exhausted.\n" > "$nmhome/logs/RUNF/review.log"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi run" ]]; then
  printf 'review=%s fix=%s\n' "\${FM_NM_REVIEW_MODEL:-}" "\${FM_NM_FIX_MODEL:-}" >> "$tdir/run-models.log"
  [[ "\${FM_NM_FIX_MODEL:-}" == "gemini-4-hydrogen-high" ]] && : > "$tdir/failed_once"
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/failed_once" && ! -f "$tdir/aborted" ]]; then
    printf 'run:\n  id: "RUNF"\n  status: failed\noutcome: failed\n'
  else
    printf 'run:\n  id: "RUNP"\n  status: completed\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
  fi
elif [[ "\$cmd" == "axi abort" ]]; then
  : > "$tdir/aborted"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  NM_HOME="$nmhome" deliver_env "$tdir" "$DELIVER" task_rolekeep run >/dev/null 2>&1
  assert_contains "$(tail -n 1 "$tdir/run-models.log")" "fix=gemini-3.8-flash-medium" \
    "the fix role named by the nm-agy line must advance even after a rotation line"
  assert_contains "$(tail -n 1 "$tdir/run-models.log")" "review=gemini-4-neon-high" "the review role must stay put"
  pass "failover keeps the nm-agy role line across a pool rotation"
}

test_respond_nonzero_after_run_advanced_drives_next_gate() {
  local sha
  sha=$(setup_fixture task_respond_adv)
  local tdir="$TMP_ROOT/task_respond_adv"
  mkdir -p "$tdir/bin"
  # respond exits 1 although the run moved on; the next status reads show it running, then parked at document.
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi respond" ]]; then
  exit 1
elif [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  exit 0
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  n=\$(cat "$tdir/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$tdir/n"
  if (( n <= 2 )); then
    printf 'run:\n  id: "01R"\n  status: running\n'
  else
    printf 'run:\n  id: "01R"\n  status: awaiting_approval\ngate:\n  step: document\n  summary: 2 ask-user findings\n'
  fi
  exit 0
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  echo "needs-decision [at=100] [key=gate-review]: review findings" >> "$tdir/state/task_respond_adv.status"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_respond_adv respond --action approve >/dev/null 2>&1 || true

  local sfile="$tdir/state/task_respond_adv.status"
  grep -q 'resolved.*\[key=gate-review\]' "$sfile" || fail "the answered gate must close once the run moved past it: $(cat "$sfile")"
  assert_contains "$(tail -n 1 "$sfile")" "key=gate-document" "the next gate must surface as its own needs-decision"

  pass "a respond that exits nonzero after the run advanced closes the old gate and surfaces the next one"
}

test_checks_passed_with_pr_is_done_and_reattach_is_paced() {
  local sha
  sha=$(setup_fixture task_green)
  local tdir="$TMP_ROOT/task_green"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi run" ]]; then
  echo "run-call" >> "$tdir/calls.log"
  if [[ -n "\${GREEN:-}" ]] && (( \$(wc -l < "$tdir/calls.log") >= 2 )); then
    printf 'outcome: checks-passed\nrun:\n  pr: https://example.test/o/r/pull/7\n'
  fi
elif [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  printf 'run:\n  id: "01R"\n  status: running\n'
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 GREEN=1 \
    "$DELIVER" task_green run >/dev/null 2>&1 || true
  local last
  last=$(tail -n 1 "$tdir/state/task_green.status")
  assert_contains "$last" "done" "checks-passed with a PR must be reported done"
  assert_contains "$last" "https://example.test/o/r/pull/7" "the done line must carry the PR URL"
  assert_not_contains "$last" "blocked" "a green PR must never be reported blocked"

  # Never green: the reattach budget must be paced, not spent in an instant.
  rm -f "$tdir/calls.log"
  local t0=$SECONDS
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_MAX=2 FM_DELIVER_REATTACH_PAUSE=1 \
    "$DELIVER" task_green run >/dev/null 2>&1 || true
  [ $((SECONDS - t0)) -ge 2 ] || fail "reattaches must back off between attempts"
  assert_contains "$(tail -n 1 "$tdir/state/task_green.status")" "blocked" "an unfinished run still reports in-progress after the paced budget"

  pass "checks-passed with a PR is done, and reattaches back off"
}

# Herdr stub for the delivery-status tests: records every call with the socket
# and pane variables it inherited, answers `tab create` with pane wS:p9, and
# answers `pane get` from "$tdir/panes" (lines: <pane> <workspace>).
make_delivery_herdr_stub() {  # <tdir>
  local tdir=$1
  mkdir -p "$tdir/bin"
  : > "$tdir/panes"
  cat > "$tdir/bin/herdr" <<EOF2
#!/usr/bin/env bash
printf '%s |sock=%s|pane=%s\n' "\$*" "\${HERDR_SOCKET_PATH:-unset}" "\${HERDR_PANE_ID:-unset}" >> "$tdir/herdr.log"
case "\${1:-} \${2:-}" in
  "tab create") echo '{"result":{"tab":{"tab_id":"wS:t9"},"root_pane":{"pane_id":"wS:p9"}}}' ;;
  "pane get")
    ws=\$(awk -v p="\$3" '\$1 == p { print \$2 }' "$tdir/panes")
    [ -n "\$ws" ] || exit 1
    printf '{"result":{"pane":{"pane_id":"%s","workspace_id":"%s"}}}\n' "\$3" "\$ws" ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/herdr"
}

herdr_deliver_env() {  # <tdir> <command...>
  local tdir=$1
  shift
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_MAIN_USER="$(id -un)" \
    HERDR_SESSION=wrong HERDR_SOCKET_PATH=/nonexistent/herdr.sock HERDR_PANE_ID=wAmbient:p1 "$@"
}

test_delivery_tab_reports_state_on_the_recorded_session() {
  local sha tdir log
  sha=$(setup_fixture task_dstate)
  tdir="$TMP_ROOT/task_dstate"
  make_delivery_herdr_stub "$tdir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"
  chmod +x "$tdir/bin/no-mistakes"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\n' >> "$tdir/state/task_dstate.meta"

  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dstate run >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "tab create --workspace wS --label deliver: task_dstate" "a foreground run must open the delivery tab too"
  assert_contains "$log" "pane report-agent wS:p9 --source firstmate:deliver --agent fm-deliver --state working --message running no-mistakes --session sS" \
    "run must report the delivery tab working on the recorded session"
  assert_contains "$log" "pane report-metadata wS:p9 --source firstmate:deliver --display-agent deliver: task_dstate" \
    "run must name the delivery tab for the Agents panel"
  assert_contains "$log" "--state-label done=PR ready" "an unviewed finished delivery must carry the PR-ready label"
  if grep -v -- '--session sS |' "$tdir/herdr.log" | grep -q .; then
    fail "every Herdr call must name the recorded session: $(grep -v -- '--session sS |' "$tdir/herdr.log")"
  fi
  if grep -v '|sock=unset|pane=unset$' "$tdir/herdr.log" | grep -q .; then
    fail "no Herdr call may inherit an ambient socket or pane: $(grep -v '|sock=unset|pane=unset$' "$tdir/herdr.log")"
  fi
  [ "$(grep -c 'pane report-agent' "$tdir/herdr.log")" -ge 1 ] || fail "run must report state"
  pass "the delivery tab reports working on its recorded session with no ambient socket or pane"
}

test_open_progress_tab_refuses_a_pane_in_another_workspace() {
  local sha tdir log
  sha=$(setup_fixture task_dws)
  tdir="$TMP_ROOT/task_dws"
  make_delivery_herdr_stub "$tdir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"
  chmod +x "$tdir/bin/no-mistakes"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\n' >> "$tdir/state/task_dws.meta"
  echo "wOther:p4" > "$tdir/data/task_dws/deliver-tab"
  echo "wOther:p4 wOther" > "$tdir/panes"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dws run >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "tab create --workspace wS --label deliver: task_dws" "a recorded tab in another workspace must be replaced in the task workspace"
  [ "$(cat "$tdir/data/task_dws/deliver-tab")" = "wS:p9" ] || fail "the delivery tab record must be rewritten, got $(cat "$tdir/data/task_dws/deliver-tab")"
  assert_not_contains "$log" "report-agent wOther:p4" "the foreign pane must never be reported"

  : > "$tdir/herdr.log"
  echo "wS:p9 wS" > "$tdir/panes"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 FM_DELIVER_RETRY=1 "$DELIVER" task_dws run >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_not_contains "$log" "tab create" "a live tab in the task workspace must be reused"
  assert_contains "$log" "pane report-agent wS:p9 --source firstmate:deliver --agent fm-deliver --state working" \
    "a reused tab must be reported working again"
  pass "the delivery tab is reused only inside the task workspace and reports working either way"
}

test_delivery_state_follows_gate_respond_and_finish() {
  local sha tdir log
  sha=$(setup_fixture task_dlife)
  tdir="$TMP_ROOT/task_dlife"
  make_delivery_herdr_stub "$tdir"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\n' >> "$tdir/state/task_dlife.meta"
  echo "wS:p9" > "$tdir/data/task_dlife/deliver-tab"
  echo "wS:p9 wS" > "$tdir/panes"
  # $tdir/nm.mode picks the stub's answer: gate, passed, or respond-fail.
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
mode=\$(cat "$tdir/nm.mode")
case "\${1:-} \${2:-}" in
  "axi respond")
    echo "respond-call" >> "$tdir/herdr.log"
    [ "\$mode" != respond-fail ] || exit 1
    echo passed > "$tdir/nm.mode" ;;
  "axi status")
    case "\$mode" in
      gate|respond-fail) printf 'run:\n  id: "01G"\n  status: running\ngate:\n  step: review\n  findings[1]{id}:\n    f1\n' ;;
      passed) printf 'run:\n  id: "01P"\n  status: completed\n  pr: https://example.test/o/r/pull/9\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n' ;;
    esac ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  echo gate > "$tdir/nm.mode"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dlife run >/dev/null 2>&1 || true
  assert_contains "$(cat "$tdir/herdr.log")" "report-agent wS:p9 --source firstmate:deliver --agent fm-deliver --state blocked --message waiting on firstmate approval" \
    "a gate must show the delivery tab blocked"

  : > "$tdir/herdr.log"
  echo respond-fail > "$tdir/nm.mode"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dlife respond --action approve >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "--state working --message responding" "respond must show working while the answer is applied"
  assert_contains "$log" "--state blocked --message respond failed (exit 1)" "a failed respond must return the tab to blocked"
  [ "$(grep -n 'responding' "$tdir/herdr.log" | head -n 1 | cut -d: -f1)" -lt "$(grep -n '^respond-call' "$tdir/herdr.log" | cut -d: -f1)" ] \
    || fail "working must be reported before the blocking respond call: $log"

  : > "$tdir/herdr.log"
  echo gate > "$tdir/nm.mode"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dlife respond --action approve >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "--state working --message responding" "respond must show working"
  assert_contains "$log" "report-agent wS:p9 --source firstmate:deliver --agent fm-deliver --state idle --message PR ready" \
    "a passed run with a PR must show the delivery tab idle with PR ready"
  pass "the delivery tab follows gate, respond, failed respond, and PR-ready transitions"
}

test_gate_mirror_on_review_tab_resets_after_approval() {
  local sha tdir log
  sha=$(setup_fixture task_dmirror)
  tdir="$TMP_ROOT/task_dmirror"
  make_delivery_herdr_stub "$tdir"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\n' >> "$tdir/state/task_dmirror.meta"
  echo "wS:p9" > "$tdir/data/task_dmirror/deliver-tab"
  printf 'wS:p5\treview:gemini-4-neon-high\n' > "$tdir/data/task_dmirror/nm-active-tab"
  printf 'wS:p9 wS\nwS:p5 wS\n' > "$tdir/panes"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
mode=\$(cat "$tdir/nm.mode")
case "\${1:-} \${2:-}" in
  "axi respond") echo passed > "$tdir/nm.mode" ;;
  "axi status")
    if [ "\$mode" = gate ]; then
      printf 'run:\n  id: "01G"\n  status: running\ngate:\n  step: review\n  findings[1]{id}:\n    f1\n'
    else
      printf 'run:\n  id: "01P"\n  status: completed\n  pr: https://example.test/o/r/pull/9\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n'
    fi ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  echo gate > "$tdir/nm.mode"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dmirror run >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "report-agent wS:p5 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state blocked --message waiting on firstmate approval" \
    "a gate must be mirrored onto the distinct review tab"
  [ -e "$tdir/data/task_dmirror/nm-mirror-blocked" ] || fail "a mirrored block must be recorded for its later reset"
  assert_not_contains "$log" "report-agent wS:p5 --source firstmate:deliver" "the review tab must keep its own source"

  : > "$tdir/herdr.log"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dmirror respond --action approve >/dev/null 2>&1 || true
  log=$(cat "$tdir/herdr.log")
  assert_contains "$log" "report-agent wS:p5 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state idle" \
    "approving the gate must reset the mirrored review tab to idle"
  [ ! -e "$tdir/data/task_dmirror/nm-mirror-blocked" ] || fail "the mirror record must be cleared once reset"
  [ "$(grep -c 'report-agent wS:p5' "$tdir/herdr.log")" -eq 1 ] || fail "the review tab must be reset exactly once: $log"
  pass "a gate mirrored onto the review tab is reset to idle after approval"
}

test_run_closes_builder_only_after_delivery_tab_and_release() {
  local sha tdir
  sha=$(setup_fixture task_dorder)
  tdir="$TMP_ROOT/task_dorder"
  make_delivery_herdr_stub "$tdir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/no-mistakes"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/control"
  # shellcheck disable=SC2016  # the stub expands its own variables
  printf '#!/usr/bin/env bash\necho "args=$*|tab=$(cat %q 2>/dev/null)|released=$(cat %q 2>/dev/null)" >> %q\necho "builder pane kept: stub"\n' \
    "$tdir/data/task_dorder/deliver-tab" "$tdir/data/task_dorder/pool-slot-released" "$tdir/closer.log" > "$tdir/closer"
  chmod +x "$tdir/bin/no-mistakes" "$tdir/control" "$tdir/closer"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\nbuilder=pool\nharness=agy\n' >> "$tdir/state/task_dorder.meta"
  herdr_deliver_env "$tdir" FM_DELIVER_FOREGROUND=1 FM_DELIVER_CONTROL="$tdir/control" FM_DELIVER_BUILDER_CLOSE="$tdir/closer" \
    "$DELIVER" task_dorder run >/dev/null 2>&1 || true
  assert_contains "$(head -n 1 "$tdir/closer.log")" "args=task_dorder $sha|tab=wS:p9|released=$sha" \
    "the builder close must run after the release and the delivery tab, with the committed sha"
  assert_contains "$(cat "$tdir/data/task_dorder/drive.log")" "builder pane kept: stub" "the close outcome must be logged"
  pass "run closes the builder pane only after the slot release and the delivery tab exist"
}

test_nm_agy_herdr_calls_name_the_recorded_session() {
  local sha tdir
  sha=$(setup_fixture task_nm_sess)
  tdir="$TMP_ROOT/task_nm_sess"
  make_delivery_herdr_stub "$tdir"
  printf 'backend=herdr\nherdr_workspace_id=wS\nherdr_session=sS\n' >> "$tdir/state/task_nm_sess.meta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$tdir/bin/fake-pool"
  chmod +x "$tdir/bin/fake-pool"

  ( cd "$tdir/wt" && herdr_deliver_env "$tdir" FM_AGY_POOL_BIN="$tdir/bin/fake-pool" FM_NM_REVIEW_MODEL="gemini-4-neon-high" \
    "$ROOT/bin/agy-pool/nm-agy" --model x -p "Focus findings on risks introduced by changed code" >/dev/null 2>&1 )
  assert_contains "$(cat "$tdir/herdr.log")" "tab create --workspace wS --label review: task_nm_sess (gemini-4-neon-high) --cwd" \
    "nm-agy must open its review tab in the recorded workspace"
  assert_contains "$(cat "$tdir/herdr.log")" "pane report-agent wS:p9 --source firstmate:nm-agy --agent review:gemini-4-neon-high --state idle --session sS" \
    "nm-agy must report its review tab on the recorded session"
  if grep -v -- '--session sS |' "$tdir/herdr.log" | grep -q .; then
    fail "every nm-agy Herdr call must name the recorded session: $(grep -v -- '--session sS |' "$tdir/herdr.log")"
  fi
  if grep -v '|sock=unset|pane=unset$' "$tdir/herdr.log" | grep -q .; then
    fail "no nm-agy Herdr call may inherit an ambient socket or pane: $(grep -v '|sock=unset|pane=unset$' "$tdir/herdr.log")"
  fi
  pass "nm-agy addresses only the task's recorded Herdr session, never an ambient one"
}

test_run_accepts_recovered_pipeline_head() {
  local committed_sha recovered_sha
  committed_sha=$(setup_fixture task_rec_ok)
  local tdir="$TMP_ROOT/task_rec_ok"
  mkdir -p "$tdir/bin"

  echo "pipeline fix" > "$tdir/wt/fix.txt"
  git -C "$tdir/wt" add fix.txt
  git -C "$tdir/wt" commit -q -m "fix: review round"
  recovered_sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm.log"
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  if [[ -f "$tdir/ran" ]]; then
    printf 'run:\n  id: "01NEW"\n  branch: fm/task_rec_ok\n  status: completed\n  head_sha: %s\noutcome: passed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n  next_action:\n    command: "no-mistakes axi sync"\n' "$recovered_sha" "$recovered_sha" "$recovered_sha"
  else
    printf 'run:\n  id: "01OLD"\n  branch: fm/task_rec_ok\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n  next_action:\n    code: run_pipeline\n    command: "no-mistakes axi run"\n' "$committed_sha" "$recovered_sha" "$recovered_sha"
  fi
  exit 0
elif [[ "\${1:-}" == "axi" && "\${2:-}" == "run" ]]; then
  touch "$tdir/ran"
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  # ready/autostart must still refuse a recovered head
  local ready_rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_rec_ok ready >/dev/null 2>&1 || ready_rc=$?
  [ "$ready_rc" -eq 1 ] || fail "ready must still refuse a recovered pipeline head, got $ready_rc"

  local out rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_rec_ok run 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "expected exit 0 on recovered pipeline head, got $rc: $out"
  assert_contains "$out" "Proceeding on recovered pipeline head $recovered_sha (descends from worker committed SHA $committed_sha)" \
    "run must print one-line note naming both recovered and committed SHAs"
  assert_grep 'axi run ' "$tdir/nm.log" "run must invoke no-mistakes axi run on recovered head"
  pass "recovered pipeline head is accepted for run while ready remains strict"
}

test_run_refuses_non_descendant_head() {
  local committed_sha other_sha
  committed_sha=$(setup_fixture task_non_desc)
  local tdir="$TMP_ROOT/task_non_desc"
  mkdir -p "$tdir/bin"

  git -C "$tdir/wt" checkout -q --orphan tmp-orphan
  echo "unrelated" > "$tdir/wt/unrelated.txt"
  git -C "$tdir/wt" add unrelated.txt
  git -C "$tdir/wt" commit -q -m "unrelated root"
  git -C "$tdir/wt" branch -M "fm/task_non_desc"
  other_sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01OLD"\n  branch: fm/task_non_desc\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n' "$other_sha" "$other_sha" "$other_sha"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  local err rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_non_desc run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on non-descendant head, got $rc"
  assert_contains "$err" "does not match worker committed SHA" "error must report sha mismatch"
  pass "non-descendant head is refused even when axi status matches HEAD"
}

test_run_refuses_unrecovered_or_hand_commits_and_accepts_exact_sha() {
  local committed_sha hand_sha
  committed_sha=$(setup_fixture task_hand)
  local tdir="$TMP_ROOT/task_hand"
  mkdir -p "$tdir/bin"

  # 1. Exact committed SHA still accepted without recovered-head note
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm.log"
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01EXACT"\n  branch: fm/task_hand\n  status: completed\n  head_sha: %s\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n' "$committed_sha"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  local out rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_hand run 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "expected exit 0 on exact committed SHA, got $rc: $out"
  if grep -q 'recovered pipeline head' <<<"$out"; then
    fail "exact committed SHA must not print recovered-head note: $out"
  fi
  assert_grep 'axi run ' "$tdir/nm.log" "exact committed SHA must still invoke axi run"

  # 2. Descendant hand commit not produced by the pipeline must be refused
  echo "hand" > "$tdir/wt/hand.txt"
  git -C "$tdir/wt" add hand.txt
  git -C "$tdir/wt" commit -q -m "hand commit"
  hand_sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01OLD"\n  branch: fm/task_hand\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n' "$committed_sha" "$hand_sha" "$committed_sha"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  local err
  rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_hand run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 on descendant hand commit, got $rc"
  assert_contains "$err" "does not match worker committed SHA" "hand commit must be refused"

  # 3. Descendant pipeline commit whose custody was not returned yet must be refused
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01OLD"\n  branch: fm/task_hand\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: pipeline_owned\n  pipeline:\n    current_head: %s\n  next_action:\n    code: recover_custody\n    command: "no-mistakes axi sync --recover"\n' "$hand_sha" "$hand_sha"
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_hand run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expected exit 1 when custody is still pipeline_owned, got $rc"
  assert_contains "$err" "does not match worker committed SHA" "unrecovered custody must be refused"

  pass "descendant hand commits and unrecovered custody refused while exact SHA still accepted"
}

# The non-code-failure guard must keep refusing a recovered pipeline head when
# the recorded blocker names the worker's committed SHA: the failed run wrote it
# before its review/fix commits moved HEAD, so `sync --recover` alone cannot
# clear the cause.
test_run_recovered_head_keeps_blocker_guard() {
  local committed_sha recovered_sha
  committed_sha=$(setup_fixture task_rec_block)
  local tdir="$TMP_ROOT/task_rec_block"
  mkdir -p "$tdir/bin"

  echo "pipeline fix" > "$tdir/wt/fix.txt"
  git -C "$tdir/wt" add fix.txt
  git -C "$tdir/wt" commit -q -m "fix: review round"
  recovered_sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm.log"
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01OLD"\n  branch: fm/task_rec_block\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n  next_action:\n    code: run_pipeline\n    command: "no-mistakes axi run"\n' "$committed_sha" "$recovered_sha" "$recovered_sha"
  exit 0
elif [[ "\${1:-}" == "axi" && "\${2:-}" == "run" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  printf 'head=%s\nkind=quota\n' "$committed_sha" > "$tdir/state/task_rec_block.nm-blocker"

  local err rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_rec_block run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "recovered head with a recorded blocker must be refused without the retry flag, got $rc: $err"
  assert_contains "$err" "quota" "refusal must name the recorded blocker"
  assert_contains "$err" "FM_DELIVER_RETRY=1 bin/fm-deliver.sh task_rec_block run" \
    "refusal must name the single retry command"
  assert_no_regex '^axi run' "$tdir/nm.log" "refused recovered-head rerun must not start a run"

  rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off FM_DELIVER_RETRY=1 \
    "$DELIVER" task_rec_block run 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "FM_DELIVER_RETRY=1 must accept the recovered head, got $rc: $err"
  assert_grep "axi run" "$tdir/nm.log" "FM_DELIVER_RETRY=1 must start the run on the recovered head"
  assert_absent "$tdir/state/task_rec_block.nm-blocker" "the retry must clear the blocker record"

  pass "recovered pipeline head keeps the non-code-failure guard for the committed SHA"
}

# A blocker recorded at an intermediate pipeline head - after the worker's
# committed SHA but before the recovered HEAD, as a quota failover's mid-run
# `sync --recover` or a second recovery produces - must still refuse `run`
# without FM_DELIVER_RETRY=1.
test_run_refuses_blocker_at_intermediate_head() {
  local committed_sha mid_sha recovered_sha
  committed_sha=$(setup_fixture task_rec_mid)
  local tdir="$TMP_ROOT/task_rec_mid"
  mkdir -p "$tdir/bin"

  echo "first fix" > "$tdir/wt/fix1.txt"
  git -C "$tdir/wt" add fix1.txt
  git -C "$tdir/wt" commit -q -m "fix: first review round"
  mid_sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "second fix" > "$tdir/wt/fix2.txt"
  git -C "$tdir/wt" add fix2.txt
  git -C "$tdir/wt" commit -q -m "fix: second review round"
  recovered_sha=$(git -C "$tdir/wt" rev-parse HEAD)

  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm.log"
if [[ "\${1:-}" == "axi" && "\${2:-}" == "status" ]]; then
  printf 'run:\n  id: "01OLD"\n  branch: fm/task_rec_mid\n  status: failed\n  head_sha: %s\noutcome: failed\nbranch_sync:\n  state: synchronized\n  local:\n    head: %s\n  pipeline:\n    current_head: %s\n  next_action:\n    code: run_pipeline\n    command: "no-mistakes axi run"\n' "$committed_sha" "$recovered_sha" "$recovered_sha"
  exit 0
elif [[ "\${1:-}" == "axi" && "\${2:-}" == "run" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  printf 'head=%s\nkind=push-auth\n' "$mid_sha" > "$tdir/state/task_rec_mid.nm-blocker"

  local err rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_rec_mid run 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "blocker recorded between the committed SHA and HEAD must be refused, got $rc: $err"
  assert_contains "$err" "push-auth" "refusal must name the recorded blocker"
  assert_contains "$err" "FM_DELIVER_RETRY=1 bin/fm-deliver.sh task_rec_mid run" \
    "refusal must name the single retry command"
  assert_no_regex '^axi run' "$tdir/nm.log" "refused rerun must not start a run"

  rc=0
  err=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off FM_DELIVER_RETRY=1 \
    "$DELIVER" task_rec_mid run 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "FM_DELIVER_RETRY=1 must accept the recovered head, got $rc: $err"
  assert_grep "axi run" "$tdir/nm.log" "FM_DELIVER_RETRY=1 must start the run on the recovered head"
  assert_absent "$tdir/state/task_rec_mid.nm-blocker" "the retry must clear the blocker record"

  pass "a blocker recorded at an intermediate head still refuses the recovered-head restart"
}

test_status_reports_fix_rounds_and_escalation_hint() {
  local sha
  sha=$(setup_fixture task_fix_rounds)
  local tdir="$TMP_ROOT/task_fix_rounds"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  echo "status: awaiting_approval"
  exit 0
fi
if [[ "${1:-} ${2:-}" == "axi respond" ]]; then
  echo "responded"
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  local out rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_rounds status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 0" "initial status reports 0 fix rounds"
  assert_not_contains "$out" "hint:" "no escalation hint at 0 fix rounds"

  echo "needs-decision [at=100] [key=gate-review-1]: findings" >> "$tdir/state/task_fix_rounds.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_fix_rounds respond --action fix --findings f1 >/dev/null 2>&1 || fail "first fix respond failed"

  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_rounds status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status after 1 fix round must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 1" "status reports 1 fix round"
  assert_not_contains "$out" "hint:" "no escalation hint at 1 fix round"

  echo "needs-decision [at=150] [key=gate-skip-1]: optional" >> "$tdir/state/task_fix_rounds.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_fix_rounds respond --action skip --reason ok >/dev/null 2>&1 || fail "skip respond failed"

  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_rounds status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status after skip must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 1" "skip response does not increment fix_rounds"

  echo "needs-decision [at=200] [key=gate-fix-2]: more findings" >> "$tdir/state/task_fix_rounds.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_fix_rounds respond --action fix --findings f2 >/dev/null 2>&1 || fail "second fix respond failed"

  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_rounds status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status after 2 fix rounds must exit 0 without blocking, got $rc: $out"
  assert_contains "$out" "fix_rounds: 2" "status reports 2 fix rounds"
  assert_not_contains "$out" "hint:" "no escalation hint while the second fix round is still running"

  echo "needs-decision [at=300] [key=gate-fix-3]: findings remain" >> "$tdir/state/task_fix_rounds.status"
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_rounds status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status with a gate open after 2 fix rounds must exit 0 without blocking, got $rc: $out"
  assert_contains "$out" "fix_rounds: 2" "status still reports 2 fix rounds while the new gate is open"
  assert_contains "$out" "hint:" "status emits escalation hint at 2 fix rounds"

  pass "status reports fix_rounds count and emits one-line escalation hint at 2"
}

test_status_counts_one_fix_round_per_respond_across_gate_keys() {
  setup_fixture task_fix_multikey >/dev/null
  local tdir="$TMP_ROOT/task_fix_multikey"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  echo "status: awaiting_approval"
  exit 0
fi
if [[ "${1:-} ${2:-}" == "axi respond" ]]; then
  echo "responded"
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  {
    echo "needs-decision [at=100] [key=gate-review-1]: findings"
    echo "needs-decision [at=110] [key=gate-review-2]: findings"
  } >> "$tdir/state/task_fix_multikey.status"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off FM_DELIVER_GATE_KEYS="gate-review-1 gate-review-2" \
    "$DELIVER" task_fix_multikey respond --action fix --findings f1 >/dev/null 2>&1 || fail "multi-key fix respond failed"

  local resolved_fix
  resolved_fix=$(grep -c 'firstmate responded fix' "$tdir/state/task_fix_multikey.status" || true)
  [ "$resolved_fix" -eq 2 ] || fail "expected one resolved fix line per closed gate key, got $resolved_fix"

  echo "needs-decision [at=200] [key=gate-review-3]: findings" >> "$tdir/state/task_fix_multikey.status"
  local out rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_multikey status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 1" "one fix respond closing two gate keys counts as one fix round"
  assert_not_contains "$out" "hint:" "no escalation hint after a single fix round"

  pass "one fix respond closing several gate keys counts as a single fix round"
}

test_status_counts_same_second_fix_responds_as_separate_rounds() {
  setup_fixture task_fix_same_second >/dev/null
  local tdir="$TMP_ROOT/task_fix_same_second"
  local real_date
  real_date=$(command -v date)
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  echo "status: awaiting_approval"
  exit 0
fi
if [[ "${1:-} ${2:-}" == "axi respond" ]]; then
  echo "responded"
  exit 0
fi
exit 0
EOF
  cat > "$tdir/bin/date" <<EOF
#!/usr/bin/env bash
if [ "\$*" = "+%s" ]; then
  echo 1796202000
  exit 0
fi
exec "$real_date" "\$@"
EOF
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/date"
  local sfile="$tdir/state/task_fix_same_second.status"

  echo "needs-decision [at=100] [key=gate-review-1]: findings" >> "$sfile"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_fix_same_second respond --action fix --findings f1 >/dev/null 2>&1 || fail "first fix respond failed"
  echo "needs-decision [at=200] [key=gate-review-2]: more findings" >> "$sfile"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
    "$DELIVER" task_fix_same_second respond --action fix --findings f2 >/dev/null 2>&1 || fail "second fix respond failed"

  local stamps
  stamps=$(grep 'firstmate responded fix' "$sfile" | grep -o '\[at=[0-9]*\]' | sort -u | wc -l | tr -d ' ')
  [ "$stamps" -eq 1 ] || fail "frozen clock must give both fix responds one stamp, got $stamps distinct stamps"

  local out rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_same_second status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 2" "two fix responds in the same second count as two fix rounds"

  local replay
  replay=$(grep -m1 'firstmate responded fix' "$sfile")
  printf '%s\n' "$replay" >> "$sfile"
  rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_same_second status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status after a replayed line must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 2" "a replayed resolved fix line does not add a fix round"

  local round
  for round in 3 4; do
    echo "needs-decision [at=300] [key=gate-review]: round $round findings" >> "$sfile"
    env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
      FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_TAB=off \
      "$DELIVER" task_fix_same_second respond --action fix --findings "f$round" >/dev/null 2>&1 \
      || fail "fix respond $round on the reused gate key failed"
  done
  rc=0
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fix_same_second status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status after same-key rounds must exit 0, got $rc: $out"
  assert_contains "$out" "fix_rounds: 4" "same-second fix responds on a reopened gate key count as separate rounds"

  pass "same-second fix responds count separately and a replayed line adds nothing"
}

test_drive_log_own_lines_are_utc_stamped() {
  local sha tdir dlog
  sha=$(setup_fixture task_dlog_stamp)
  tdir="$TMP_ROOT/task_dlog_stamp"
  dlog="$tdir/data/task_dlog_stamp/drive.log"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF2'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "axi run")
    printf 'raw-tool-output-line\n'
    ;;
  "axi status")
    printf 'run:\n  id: "01S"\n  status: awaiting_approval\ngate:\n  step: review\n  summary: "check"\n'
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_dlog_stamp run >/dev/null 2>&1 || true
  grep -qx 'raw-tool-output-line' "$dlog" || fail "raw tool output line must stay unstamped: $(cat "$dlog")"
  local bad
  bad=$(grep '\[fm-deliver\]' "$dlog" | grep -vE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[fm-deliver\] ' || true)
  [ -z "$bad" ] || fail "every [fm-deliver] line must be UTC-stamped: $bad"
  grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[fm-deliver\] Parked at gate' "$dlog" \
    || fail "expected stamped Parked at gate line: $(cat "$dlog")"
  pass "drive.log own [fm-deliver] lines are UTC-stamped while raw tool output is unchanged"
}

test_pr_step_only_failure_writes_pr_not_opened_blocker() {
  local sha tdir stat_line blocker
  sha=$(setup_fixture task_pr_only_blk)
  tdir="$TMP_ROOT/task_pr_only_blk"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 1 ;;
  "axi status")
    cat <<'STAT'
run:
  id: "01PR"
  status: failed
  head: ${sha:0:8}
  head_sha: $sha
  error: "step pr failed: gh pr create: Resource not accessible by personal access token"
outcome: failed
steps[9]{step,status}:
  intent,completed
  rebase,completed
  review,completed
  test,completed
  document,completed
  lint,completed
  push,completed
  pr,failed
  ci,pending
STAT
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_pr_only_blk run >/dev/null 2>&1 || true
  stat_line=$(tail -n 1 "$tdir/state/task_pr_only_blk.status")
  assert_contains "$stat_line" "blocked [at=" "expected blocked status line: $stat_line"
  assert_not_contains "$stat_line" "[key=" "pr-not-opened blocker line must be unkeyed: $stat_line"
  assert_contains "$stat_line" "validated through push (head $sha); PR not opened" "detail must name pushed head and PR not opened: $stat_line"
  assert_not_contains "$stat_line" "outcome failed" "must not emit generic outcome failed: $stat_line"
  blocker=$(cat "$tdir/state/task_pr_only_blk.nm-blocker")
  assert_contains "$blocker" "kind=pr-not-opened" "blocker file must record kind=pr-not-opened: $blocker"
  assert_contains "$blocker" "head=$sha" "blocker file must record head: $blocker"
  pass "PR-step-only failure writes unkeyed blocked line and pr-not-opened blocker"
}

test_pr_handoff_on_owner_opens_project_is_done_not_blocked() {
  local sha tdir stat_line
  sha=$(setup_fixture task_pr_handoff)
  tdir="$TMP_ROOT/task_pr_handoff"
  mkdir -p "$tdir/bin" "$tdir/config"
  printf 'wt\n' > "$tdir/config/owner-opens-prs"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 1 ;;
  "axi status")
    cat <<'STAT'
run:
  id: "01PH"
  status: failed
  head: ${sha:0:8}
  head_sha: $sha
  error: "step pr failed: GraphQL: Resource not accessible by personal access token (createPullRequest)"
outcome: failed
steps[9]{step,status}:
  intent,completed
  rebase,completed
  review,completed
  test,completed
  document,completed
  lint,completed
  push,completed
  pr,failed
  ci,pending
STAT
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_pr_handoff run >/dev/null 2>&1 || true
  stat_line=$(tail -n 1 "$tdir/state/task_pr_handoff.status")
  assert_contains "$stat_line" "done [at=" "expected done status line: $stat_line"
  assert_contains "$stat_line" "PR handoff" "line must name the PR handoff: $stat_line"
  [ ! -e "$tdir/state/task_pr_handoff.nm-blocker" ] || fail "handoff must not write a blocker file"
  [ -f "$tdir/state/task_pr_handoff.pr-handoff" ] || fail "handoff must write the pr-handoff marker"
  pass "token 403 at the PR step on an owner-opens project is an expected handoff"
}

test_pr_handoff_ignores_non_token_pr_failure_on_owner_opens_project() {
  local sha tdir stat_line
  sha=$(setup_fixture task_pr_handoff_other)
  tdir="$TMP_ROOT/task_pr_handoff_other"
  mkdir -p "$tdir/bin" "$tdir/config"
  printf 'wt\n' > "$tdir/config/owner-opens-prs"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 1 ;;
  "axi status")
    cat <<'STAT'
run:
  id: "01PO"
  status: failed
  head: ${sha:0:8}
  head_sha: $sha
  error: "step pr failed: network unreachable"
outcome: failed
steps[9]{step,status}:
  intent,completed
  rebase,completed
  review,completed
  test,completed
  document,completed
  lint,completed
  push,completed
  pr,failed
  ci,pending
STAT
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_pr_handoff_other run >/dev/null 2>&1 || true
  stat_line=$(tail -n 1 "$tdir/state/task_pr_handoff_other.status")
  assert_contains "$stat_line" "blocked [at=" "non-403 PR failure must stay blocked: $stat_line"
  [ ! -e "$tdir/state/task_pr_handoff_other.pr-handoff" ] || fail "non-403 failure must not write the handoff marker"
  pass "a non-token PR failure on an owner-opens project stays a blocker"
}

test_pr_not_opened_blocks_blind_rerun_on_same_head() {
  local sha tdir out rc=0
  sha=$(setup_fixture task_pr_only_rerun)
  tdir="$TMP_ROOT/task_pr_only_rerun"
  mkdir -p "$tdir/data/task_pr_only_rerun"
  printf 'head=%s\nkind=pr-not-opened\n' "$sha" > "$tdir/state/task_pr_only_rerun.nm-blocker"
  out=$(FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_pr_only_rerun run 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "blind rerun on pr-not-opened head must be refused"
  assert_contains "$out" "FM_DELIVER_RETRY=1" "refusal must mention FM_DELIVER_RETRY=1: $out"
  pass "pr-not-opened blocker refuses blind rerun on the same head"
}

test_code_step_failure_still_writes_outcome_failed() {
  local sha tdir stat_line
  sha=$(setup_fixture task_code_fail)
  tdir="$TMP_ROOT/task_code_fail"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 1 ;;
  "axi status")
    cat <<'STAT'
run:
  id: "01CF"
  status: failed
  head_sha: $sha
outcome: failed
steps[3]{step,status}:
  intent,completed
  test,failed
  pr,pending
STAT
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_code_fail run >/dev/null 2>&1 || true
  stat_line=$(tail -n 1 "$tdir/state/task_code_fail.status")
  assert_contains "$stat_line" "outcome failed" "code-step failure must still write outcome failed: $stat_line"
  pass "code-step failure still writes outcome failed"
}

test_done_with_pr_registers_through_pr_check() {
  local sha tdir log
  sha=$(setup_fixture task_reg_pr)
  tdir="$TMP_ROOT/task_reg_pr"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 0 ;;
  "axi status")
    printf 'run:\n  id: "01OK"\n  status: completed\n  head_sha: %s\n  pr: https://github.com/o/r/pull/42\noutcome: passed\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf 'args=%s|home=%s|state=%s\n' "\$*" "\${FM_HOME:-}" "\${FM_STATE_OVERRIDE:-}" >> "$tdir/prcheck.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_reg_pr run >/dev/null 2>&1 || true
  log=$(cat "$tdir/prcheck.log")
  assert_contains "$log" "args=task_reg_pr https://github.com/o/r/pull/42|home=$tdir|state=$tdir/state" \
    "expected pr-check call with forwarded env: $log"
  [ "$(wc -l < "$tdir/prcheck.log" | tr -d ' ')" -eq 1 ] || fail "expected exactly one pr-check call: $log"
  pass "done with PR registers through FM_DELIVER_PR_CHECK with forwarded env"
}

test_pr_registration_retries_once_then_logs_refusal() {
  local sha tdir dlog stat_line
  sha=$(setup_fixture task_reg_retry)
  tdir="$TMP_ROOT/task_reg_retry"
  dlog="$tdir/data/task_reg_retry/drive.log"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 0 ;;
  "axi status")
    printf 'run:\n  id: "01OK"\n  status: completed\n  head_sha: %s\n  pr: https://github.com/o/r/pull/43\noutcome: passed\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf 'call\n' >> "$tdir/prcheck.calls"
exit 1
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_reg_retry run >/dev/null 2>&1 || true
  [ "$(wc -l < "$tdir/prcheck.calls" | tr -d ' ')" -eq 2 ] || fail "expected 2 pr-check attempts (1 retry)"
  assert_contains "$(cat "$dlog")" "PR registration refused for https://github.com/o/r/pull/43" \
    "expected refusal note in drive.log: $(cat "$dlog")"
  stat_line=$(tail -n 1 "$tdir/state/task_reg_retry.status")
  assert_contains "$stat_line" "done [at=" "refusal must leave done line intact: $stat_line"
  pass "PR registration retries once then logs refusal without losing done line"
}

test_checks_passed_ignores_stray_pr_url_outside_run_block() {
  local sha tdir last pr_log
  sha=$(setup_fixture task_green_stray)
  tdir="$TMP_ROOT/task_green_stray"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run")
    echo "run-call" >> "$tdir/calls.log"
    (( \$(wc -l < "$tdir/calls.log") >= 2 )) || exit 0
    printf 'run:\n  id: "01T"\n  status: running\n  head_sha: %s\n  outcome: checks-passed\n  pr: null\nwarning: retrying fetch\n  pr: https://github.com/stray/repo/pull/1\n' "$sha"
    ;;
  "axi status")
    printf 'run:\n  id: "01T"\n  status: running\n  head_sha: %s\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/prcheck.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"

  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=2 \
    "$DELIVER" task_green_stray run >/dev/null 2>&1 || true

  last=$(tail -n 1 "$tdir/state/task_green_stray.status")
  assert_not_contains "$last" "stray/repo" "a pr: URL outside the run block must be ignored: $last"
  assert_not_contains "$last" "checks green" "no run-block URL means no green PR is recorded: $last"
  pr_log=$(cat "$tdir/prcheck.log" 2>/dev/null || true)
  assert_not_contains "$pr_log" "stray/repo" "the stray URL must not be registered"
  pass "checks-passed ignores a stray pr: URL outside the run block"
}

test_passed_with_step_list_pr_records_run_url() {
  local sha tdir last
  sha=$(setup_fixture task_pass_steps)
  tdir="$TMP_ROOT/task_pass_steps"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 0 ;;
  "axi status")
    printf 'steps:\n  pr: completed\nrun:\n  id: "01PS"\n  status: completed\n  head_sha: %s\n  outcome: passed\n  pr: "https://github.com/o/r/pull/44"\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf 'args=%s\n' "\$*" >> "$tdir/prcheck.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_pass_steps run >/dev/null 2>&1 || true
  last=$(tail -n 1 "$tdir/state/task_pass_steps.status")
  assert_contains "$last" "PR https://github.com/o/r/pull/44" "passed must record the run block PR URL: $last"
  assert_not_contains "$last" "PR completed" "step-list pr: completed must not be recorded as PR"
  assert_contains "$(cat "$tdir/prcheck.log" 2>/dev/null)" "args=task_pass_steps https://github.com/o/r/pull/44" \
    "passed must register the run block PR URL"
  pass "passed prefers run block PR URL over step-list pr: completed"
}

_setup_park_gate_stub() {
  local tdir="$1"
  mkdir -p "$tdir/bin" "$tdir/config"
  cat > "$tdir/bin/no-mistakes" <<'EOF2'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "axi run") exit 0 ;;
  "axi status")
    printf 'run:\n  id: "01S"\n  status: awaiting_approval\ngate:\n  step: review\n  summary: check\n'
    ;;
esac
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
}

_seed_fix_rounds() {
  local sfile="$1" rounds="$2" i t1 t2
  for ((i = 1; i <= rounds; i++)); do
    t1=$((1000 + i * 10))
    t2=$((t1 + 1))
    printf 'needs-decision [at=%d] [key=gate-review]: old\n' "$t1" >> "$sfile"
    printf 'resolved [at=%d] [key=gate-review]: firstmate responded fix findings=f1\n' "$t2" >> "$sfile"
  done
}

test_park_note_has_no_prefix_before_any_fix_round() {
  local tdir stat_line rc=0
  setup_fixture task_park_0 >/dev/null
  tdir="$TMP_ROOT/task_park_0"
  _setup_park_gate_stub "$tdir"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_0 run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "run must exit 0, got $rc"
  stat_line=$(tail -n 1 "$tdir/state/task_park_0.status")
  printf '%s\n' "$stat_line" | grep -qE '^needs-decision \[at=[0-9]+\] \[key=gate-review\]: check$' \
    || fail "expected unprefixed gate park line, got: $stat_line"
  if [ -f "$tdir/state/.wake-queue" ] && grep -q 'fix-ladder' "$tdir/state/.wake-queue"; then
    fail "expected no fix-ladder wake before any fix round"
  fi
  pass "park note has no prefix before any fix round"
}

test_park_note_carries_rounds_below_threshold() {
  local tdir stat_line rc=0
  setup_fixture task_park_1 >/dev/null
  tdir="$TMP_ROOT/task_park_1"
  _setup_park_gate_stub "$tdir"
  _seed_fix_rounds "$tdir/state/task_park_1.status" 1
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_1 run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "run must exit 0, got $rc"
  stat_line=$(tail -n 1 "$tdir/state/task_park_1.status")
  printf '%s\n' "$stat_line" | grep -qE '\[key=gate-review\]: rounds=1; check$' \
    || fail "expected rounds=1 prefix, got: $stat_line"
  if [ -f "$tdir/state/.wake-queue" ] && grep -q 'fix-ladder' "$tdir/state/.wake-queue"; then
    fail "expected no fix-ladder wake below threshold"
  fi
  pass "park note carries rounds=1 below threshold without wake"
}

test_park_at_threshold_marks_fix_ladder_and_queues_one_wake() {
  local tdir stat_line dlog park_count wake_count rc=0
  setup_fixture task_park_2 >/dev/null
  tdir="$TMP_ROOT/task_park_2"
  dlog="$tdir/data/task_park_2/drive.log"
  _setup_park_gate_stub "$tdir"
  _seed_fix_rounds "$tdir/state/task_park_2.status" 2
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_2 run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "first run must exit 0, got $rc"
  rc=0
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_2 run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "second run must exit 0, got $rc"
  park_count=$(grep -c 'Parked at gate' "$dlog" 2>/dev/null || echo 0)
  [ "$park_count" -eq 2 ] || fail "expected 2 Parked at gate lines in drive.log, got $park_count"
  stat_line=$(tail -n 1 "$tdir/state/task_park_2.status")
  printf '%s\n' "$stat_line" | grep -qE ': rounds=2 fix-ladder due; check$' \
    || fail "expected fix-ladder due prefix, got: $stat_line"
  wake_count=$(grep -c 'check: fix-ladder task_park_2 gate=review rounds=2' "$tdir/state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wake_count" -eq 1 ] || fail "expected exactly 1 fix-ladder wake, got $wake_count"
  pass "park at threshold marks fix-ladder due and deduplicates wake"
}

test_fix_ladder_threshold_is_local_config() {
  local tdir dlog stat_line out lines_before lines_after rc=0
  setup_fixture task_park_cfg >/dev/null
  tdir="$TMP_ROOT/task_park_cfg"
  dlog="$tdir/data/task_park_cfg/drive.log"
  _setup_park_gate_stub "$tdir"
  cp "$tdir/state/task_park_cfg.status" "$tdir/status.init"
  printf '1\n' > "$tdir/config/fix-ladder-rounds"
  _seed_fix_rounds "$tdir/state/task_park_cfg.status" 1
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_cfg run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "run with threshold=1 must exit 0, got $rc"
  stat_line=$(tail -n 1 "$tdir/state/task_park_cfg.status")
  assert_contains "$stat_line" "rounds=1 fix-ladder due;" "threshold=1 triggers fix-ladder due: $stat_line"
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_park_cfg status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status with threshold=1 must exit 0, got $rc: $out"
  assert_contains "$out" "hint:" "status emits hint at threshold=1: $out"

  printf 'abc\n' > "$tdir/config/fix-ladder-rounds"
  cp "$tdir/status.init" "$tdir/state/task_park_cfg.status"
  _seed_fix_rounds "$tdir/state/task_park_cfg.status" 1
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_cfg run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "run with invalid threshold must exit 0, got $rc"
  stat_line=$(tail -n 1 "$tdir/state/task_park_cfg.status")
  printf '%s\n' "$stat_line" | grep -qE 'rounds=1; check$' \
    || fail "invalid threshold falls back to 2 (rounds=1; check), got: $stat_line"
  assert_contains "$(cat "$dlog")" "fix-ladder-rounds: ignoring invalid value 'abc'" \
    "drive.log warns about invalid fix-ladder-rounds"
  lines_before=$(wc -l < "$dlog" | tr -d ' ')
  out=$(env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_park_cfg status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "status with invalid threshold must exit 0, got $rc: $out"
  assert_contains "$out" "fix-ladder-rounds: ignoring invalid value 'abc'" \
    "status warns on stderr for invalid fix-ladder-rounds: $out"
  lines_after=$(wc -l < "$dlog" | tr -d ' ')
  [ "$lines_before" -eq "$lines_after" ] || fail "status must not write to drive.log ($lines_before -> $lines_after)"
  pass "fix-ladder threshold is local config with safe fallback"
}

test_fix_ladder_wake_failure_does_not_block_park() {
  local tdir dlog stat_line rc=0
  setup_fixture task_park_wfail >/dev/null
  tdir="$TMP_ROOT/task_park_wfail"
  dlog="$tdir/data/task_park_wfail/drive.log"
  _setup_park_gate_stub "$tdir"
  _seed_fix_rounds "$tdir/state/task_park_wfail.status" 2
  mkdir -p "$tdir/state/.wake-queue"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" task_park_wfail run >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "run must exit 0 even if wake queue fails, got $rc"
  stat_line=$(tail -n 1 "$tdir/state/task_park_wfail.status")
  printf '%s\n' "$stat_line" | grep -qE 'rounds=2 fix-ladder due; check$' \
    || fail "expected park line despite wake failure, got: $stat_line"
  assert_contains "$(cat "$dlog")" "fix-ladder wake not queued" \
    "drive.log notes wake failure"
  pass "fix-ladder wake failure does not block gate park"
}

test_checks_passed_with_step_list_pr_prefers_run_url() {
  local sha tdir last pr_log
  sha=$(setup_fixture task_green_steplist)
  tdir="$TMP_ROOT/task_green_steplist"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run")
    echo "run-call" >> "$tdir/calls.log"
    if (( \$(wc -l < "$tdir/calls.log") >= 2 )); then
      printf 'steps:\n  test: completed\n  pr: completed\nrun:\n  id: "01G"\n  status: running\n  head_sha: %s\n  outcome: checks-passed\n  pr: "https://github.com/example-org/example-repo/pull/99"\n' "$sha"
    fi
    ;;
  "axi status")
    printf 'steps:\n  test: completed\n  pr: running\nrun:\n  id: "01G"\n  status: running\n  head_sha: %s\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/prcheck.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"

  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_green_steplist run >/dev/null 2>&1 || true

  last=$(tail -n 1 "$tdir/state/task_green_steplist.status")
  assert_contains "$last" "done" "checks-passed with step-list pr: completed must still report done"
  assert_contains "$last" "https://github.com/example-org/example-repo/pull/99" \
    "green_pr must pick the run block URL over step-list pr: completed"
  assert_not_contains "$last" "PR completed" "step-list pr: completed must not be recorded as PR"
  pr_log=$(cat "$tdir/prcheck.log" 2>/dev/null || true)
  assert_contains "$pr_log" "task_green_steplist https://github.com/example-org/example-repo/pull/99" \
    "register_pr must receive the PR URL"
  pass "checks-passed prefers run block PR URL over step-list pr: completed"
}

test_checks_passed_ignores_non_url_pr_and_uses_status_fallback() {
  local sha tdir last pr_log
  sha=$(setup_fixture task_green_fallback)
  tdir="$TMP_ROOT/task_green_fallback"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run")
    echo "run-call" >> "$tdir/calls.log"
    if (( \$(wc -l < "$tdir/calls.log") >= 2 )); then
      printf 'steps:\n  pr: completed\nrun:\n  id: "01F"\n  status: running\n  head_sha: %s\n  outcome: checks-passed\n  pr: null\n' "$sha"
    fi
    ;;
  "axi status")
    printf 'steps:\n  pr: running\nrun:\n  id: "01F"\n  status: running\n  head_sha: %s\n  outcome: checks-passed\n  pr: "https://github.com/example-org/example-repo/pull/100"\n' "$sha"
    ;;
esac
exit 0
EOF2
  cat > "$tdir/bin/pr-check-stub" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/prcheck.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes" "$tdir/bin/pr-check-stub"

  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_DELIVER_PR_CHECK="$tdir/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_green_fallback run >/dev/null 2>&1 || true

  last=$(tail -n 1 "$tdir/state/task_green_fallback.status")
  assert_contains "$last" "https://github.com/example-org/example-repo/pull/100" \
    "non-URL run_out pr must fall back to status_toon PR URL"
  pr_log=$(cat "$tdir/prcheck.log" 2>/dev/null || true)
  assert_contains "$pr_log" "task_green_fallback https://github.com/example-org/example-repo/pull/100" \
    "register_pr must receive the fallback PR URL"
  pass "checks-passed ignores non-URL run_out pr and falls back to status_toon URL"
}

test_deliver_records_pr_open_in_meta_while_ci_running_without_touching_pr() {
  local sha
  sha=$(setup_fixture task_ci_open)
  local tdir="$TMP_ROOT/task_ci_open"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01CI"
  branch: fm/task_ci_open
  status: running
  head: "$sha"
  pr: "https://example.test/o/r/pull/88"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
TOON
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_MAX=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_ci_open run >/dev/null 2>&1 || true

  local meta last
  meta=$(cat "$tdir/state/task_ci_open.meta")
  assert_contains "$meta" "pr_open=https://example.test/o/r/pull/88" \
    "mid-CI status with valid nm_pr_url must record pr_open= in meta"
  assert_contains "$meta" "pr_open_head=$sha" \
    "mid-CI status must record pr_open_head= in meta"
  assert_not_contains "$meta" $'\npr=' \
    "mid-CI status must NEVER write pr= before terminal checks-passed/passed"
  last=$(tail -n 1 "$tdir/state/task_ci_open.status")
  assert_not_contains "$last" "checks green" \
    "mid-CI status must not emit premature done: ... checks green"

  # Verify capacity helpers ignore pr_open= (occupancy & pr_ready remain unchanged).
  git -C "$tdir/wt" remote add origin https://example.test/o/r.git >/dev/null 2>&1 || true
  local cap_occ
  cap_occ=$(FM_HOME="$tdir" FM_ROOT_OVERRIDE="$tdir" FM_STATE_OVERRIDE="$tdir/state" bash -c '
    set -u
    . "$1/fm-wake-lib.sh"
    . "$1/fm-backend.sh"
    . "$1/fm-project-capacity-lib.sh"
    lock=$(fm_treehouse_project_lock_path "$2")
    fm_project_capacity_occupants "$lock" "$2" "$3" "other_task"
    printf "%s\n" "$FM_PROJECT_CAPACITY_OCCUPANTS"
  ' _ "$ROOT/bin" "$tdir/wt" "$tdir/state")
  [ "$cap_occ" = "1" ] || fail "pr_open= must not free project capacity (got occupied=$cap_occ, expected 1)"

  pass "mid-CI pr_open= is recorded in meta without writing pr= or altering capacity"
}

test_deliver_clears_pr_open_when_run_leaves_ci_failed() {
  local sha
  sha=$(setup_fixture task_ci_failed)
  local tdir="$TMP_ROOT/task_ci_failed"
  printf 'pr_open=https://example.test/o/r/pull/89\npr_open_head=%s\n' "$sha" >> "$tdir/state/task_ci_failed.meta"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<'EOF2'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01CIFAIL"
  status: failed
  pr: "https://example.test/o/r/pull/89"
outcome: failed
TOON
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_MAX=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_ci_failed run >/dev/null 2>&1 || true

  local meta
  meta=$(cat "$tdir/state/task_ci_failed.meta")
  assert_not_contains "$meta" "pr_open=" \
    "a run that ended failed must not leave pr_open= reporting its PR as ci-pending"
  assert_not_contains "$meta" "pr_open_head=" \
    "a run that ended failed must clear pr_open_head= with pr_open="
  assert_contains "$meta" "worktree=$tdir/wt" "clearing pr_open= must keep the rest of the task record"
  pass "pr_open= is cleared once the run is no longer in CI"
}

test_deliver_keeps_pr_open_through_ci_fix_round() {
  local sha
  sha=$(setup_fixture task_ci_fixing)
  local tdir="$TMP_ROOT/task_ci_fixing"
  printf 'pr_open=https://example.test/o/r/pull/90\npr_open_head=%s\n' "$sha" >> "$tdir/state/task_ci_fixing.meta"
  mkdir -p "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
if [[ "\${1:-} \${2:-}" == "axi status" ]]; then
  cat <<'TOON'
run:
  id: "01CIFIX"
  branch: fm/task_ci_fixing
  status: fixing
  head: "$sha"
  pr: "https://example.test/o/r/pull/90"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,fixing,0,0
TOON
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_MAX=1 FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" task_ci_fixing run >/dev/null 2>&1 || true

  local meta
  meta=$(cat "$tdir/state/task_ci_fixing.meta")
  assert_contains "$meta" "pr_open=https://example.test/o/r/pull/90" \
    "a CI fix round must keep pr_open= recorded while the PR is still open"
  assert_contains "$meta" "pr_open_head=$sha" \
    "a CI fix round must keep pr_open_head= recorded"
  assert_not_contains "$meta" $'\npr=' \
    "a CI fix round must never write pr="
  pass "pr_open= stays recorded through a CI fix round"
}

ir_setup() {
  local task="$1"
  local sha tdir="$TMP_ROOT/$task"
  sha=$(setup_fixture "$task")
  mkdir -p "$tdir/bin" "$tdir/config"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\nexit "${FAKE_NM_RC:-0}"\n' "$tdir/nm.log" > "$tdir/bin/no-mistakes"
  chmod +x "$tdir/bin/no-mistakes"
  echo "needs-decision [at=100] [key=gate-review]: f1, f2, f3" >> "$tdir/state/$task.status"
  printf '%s\n' "$sha"
}

ir_run_respond() {
  local task="$1"; shift
  local tdir="$TMP_ROOT/$task"
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_MAIN_USER="$(id -un)" \
    FM_DELIVER_FOREGROUND=1 "$DELIVER" "$task" respond "$@"
}

test_respond_ignore_reason_flag_is_stripped_and_logged() {
  local sha tdir
  sha=$(ir_setup ir_flag)
  tdir="$TMP_ROOT/ir_flag"

  ir_run_respond ir_flag --action fix --findings f1 --ignore f2,f3 \
    --ignore-reason "f2:sha ${sha:0:7} already guards nil" \
    --ignore-reason=f3:"count 0 callers of parse_legacy" >/dev/null 2>&1

  [ "$(head -n 1 "$tdir/nm.log")" = "axi respond --action fix --findings f1 --ignore f2,f3" ] || \
    fail "no-mistakes must receive stripped args, got: $(cat "$tdir/nm.log")"
  local dlog
  dlog=$(cat "$tdir/data/ir_flag/drive.log")
  assert_contains "$dlog" "Ignored finding 'f2' at gate 'gate-review'" "f2 must be logged"
  assert_contains "$dlog" "checked=verified class=sha: sha ${sha:0:7} already guards nil" "f2 must be verified sha"
  assert_contains "$dlog" "Ignored finding 'f3' at gate 'gate-review'" "f3 must be logged"
  assert_contains "$dlog" "checked=syntax class=count: count 0 callers of parse_legacy" "f3 must be syntax count"
  if grep -F "Running respond" "$tdir/data/ir_flag/drive.log" | grep -q "ignore-reason"; then
    fail "Running respond line must not contain ignore-reason"
  fi
  local res
  res=$(grep 'resolved.*\[key=gate-review\]' "$tdir/state/ir_flag.status" || true)
  assert_contains "$res" "ignore=f2,f3 reasons=2/2" "resolved line must end with reasons=2/2"
  pass "flag-mode ignore-reason is stripped, verified, and logged"
}

test_respond_ignore_reason_flag_trims_ignore_list() {
  local tdir dlog rc=0
  ir_setup ir_trim >/dev/null
  tdir="$TMP_ROOT/ir_trim"

  ir_run_respond ir_trim --action fix --findings f1 --ignore "f2, f3" \
    --ignore-reason "f3:count 0 callers of parse_legacy" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "spaced --ignore list must accept a reason for f3 (rc=$rc)"
  dlog=$(cat "$tdir/data/ir_trim/drive.log")
  assert_contains "$dlog" "Ignored finding 'f2' at gate 'gate-review'" "f2 must be logged"
  assert_contains "$dlog" "Ignored finding 'f3' at gate 'gate-review'" "f3 must be logged without a leading space"
  assert_contains "$dlog" "checked=syntax class=count: count 0 callers of parse_legacy" "f3 reason must be logged"
  pass "flag-mode --ignore list entries are trimmed before matching and logging"
}

test_respond_ignore_reason_supervisor_forms() {
  local sha tdir rc err dlog
  sha=$(ir_setup ir_sup)
  tdir="$TMP_ROOT/ir_sup"
  printf 'line1\nline2\n' > "$tdir/wt/README.md"
  git -C "$tdir/wt" add README.md
  git -C "$tdir/wt" commit -qm "add README"

  ir_run_respond ir_sup "fix findings=f1 ignore=f2 ignore-reason=f2:path README.md:1 documents it" >/dev/null 2>&1
  dlog=$(cat "$tdir/data/ir_sup/drive.log")
  assert_contains "$dlog" "checked=verified class=path: path README.md:1 documents it" "path README.md:1 must verify"

  echo "needs-decision [at=101] [key=gate-review]: f1, f2" >> "$tdir/state/ir_sup.status"
  ir_run_respond ir_sup fix ignore=f2 'ignore-reason=f2:run: make check --fast=1' >/dev/null 2>&1
  dlog=$(cat "$tdir/data/ir_sup/drive.log")
  assert_contains "$dlog" "checked=syntax class=cmd: run: make check --fast=1" "quoted --fast=1 must keep value"

  echo "needs-decision [at=102] [key=gate-review]: f1, f2" >> "$tdir/state/ir_sup.status"
  : > "$tdir/nm.log"
  rc=0
  err=$(ir_run_respond ir_sup fix ignore=f2 ignore-reason=f2:run: make check --fast=1 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "unquoted --fast=1 must exit 1, got $rc"
  assert_contains "$err" "quote reason values" "unquoted = must print quoting hint"
  [ ! -s "$tdir/nm.log" ] || fail "unquoted = must not send to no-mistakes"

  ir_run_respond ir_sup ignore=f2 ignore-reason=f2:count 0 callers fix >/dev/null 2>&1
  assert_contains "$(cat "$tdir/nm.log")" "--action fix --ignore f2" "action after ignore-reason must parse"

  echo "needs-decision [at=103] [key=gate-review]: f1, f2" >> "$tdir/state/ir_sup.status"
  ir_run_respond ir_sup "fix ignore=f2 ignore-reason=f2:sha ${sha:0:7} has the fix for nil --maxfail 1" >/dev/null 2>&1
  dlog=$(cat "$tdir/data/ir_sup/drive.log")
  assert_contains "$dlog" "checked=verified class=sha: sha ${sha:0:7} has the fix for nil --maxfail 1" "action word fix and --maxfail 1 inside reason must be kept"
  pass "supervisor-mode ignore-reason forms and A1 take-in rules behave as specified"
}

test_respond_ignore_reasons_file() {
  local sha tdir rfile dlog rc
  sha=$(ir_setup ir_file)
  tdir="$TMP_ROOT/ir_file"
  rfile="$tdir/reasons.txt"
  # shellcheck disable=SC2016
  printf '# comment\n\nf2\tsha %s guards nil\nf3 count 0 callers `touch %s/pwned` $(touch %s/pwned)\n' \
    "${sha:0:7}" "$tdir" "$tdir" > "$rfile"

  ir_run_respond ir_file --action fix --ignore f2,f3 --ignore-reasons-file "$rfile" >/dev/null 2>&1
  [ ! -e "$tdir/pwned" ] || fail "reasons-file must never be evaluated"
  dlog=$(cat "$tdir/data/ir_file/drive.log")
  assert_contains "$dlog" "checked=verified class=sha" "tab-separated file entry must verify"
  assert_contains "$dlog" "checked=syntax class=count" "space-separated file entry must verify"

  ln -s "$rfile" "$tdir/reasons.link"
  : > "$tdir/nm.log"
  rc=0
  ir_run_respond ir_file --action fix --ignore f2 --ignore-reasons-file "$tdir/reasons.link" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "symlinked reasons-file must exit 1, got $rc"
  [ ! -s "$tdir/nm.log" ] || fail "symlinked reasons-file must not send"
  pass "ignore-reasons-file reads tab/space safely and refuses symlinks"
}

test_respond_ignore_reason_structural_errors_refuse_before_send() {
  local tdir rc long_r
  ir_setup ir_err >/dev/null
  tdir="$TMP_ROOT/ir_err"
  long_r=$(printf 'a%.0s' $(seq 1 201))

  check_refuse() {
    local label="$1"; shift
    : > "$tdir/nm.log"
    rc=0
    ir_run_respond ir_err "$@" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || fail "$label: expected rc 1, got $rc"
    [ ! -s "$tdir/nm.log" ] || fail "$label: must not send to no-mistakes"
  }

  check_refuse "unknown id" --action fix --ignore f2 --ignore-reason "f9:count 0 callers"
  check_refuse "duplicate id" --action fix --ignore f2 --ignore-reason "f2:count 0 callers" --ignore-reason "f2:count 1 callers"
  check_refuse "newline" --action fix --ignore f2 --ignore-reason $'f2:count 0\ncallers'
  check_refuse "cr" --action fix --ignore f2 --ignore-reason $'f2:count 0\rcallers'
  check_refuse "too long" --action fix --ignore f2 --ignore-reason "f2:$long_r"
  check_refuse "literal marker" --action fix --ignore f2 --ignore-reason "f2:[fm-deliver] fake"
  check_refuse "action approve" --action approve --ignore f2 --ignore-reason "f2:count 0 callers"
  check_refuse "bad id" --action fix --ignore f2 --ignore-reason "f:2:count 0 callers"
  check_refuse "missing value" --action fix --ignore f2 --ignore-reason
  pass "structural ignore-reason errors refuse before send with gate open"
}

test_respond_ignore_without_reason_warns_and_keeps_compat() {
  local tdir err dlog res
  ir_setup ir_warn >/dev/null
  tdir="$TMP_ROOT/ir_warn"

  err=$(ir_run_respond ir_warn --action fix --ignore a --ignore b 2>&1 >/dev/null)
  assert_contains "$err" "has no checkable reason" "missing reason must warn on stderr"
  assert_contains "$(cat "$tdir/nm.log")" "--ignore a,b" "repeated --ignore must merge into a,b"
  dlog=$(cat "$tdir/data/ir_warn/drive.log")
  assert_contains "$dlog" "checked=none class=none: (no reason)" "missing reason must log (no reason)"
  res=$(grep 'resolved.*\[key=gate-review\]' "$tdir/state/ir_warn.status" || true)
  if grep -q "reasons=" <<<"$res"; then
    fail "resolved line must omit reasons= when none given: $res"
  fi

  echo "needs-decision [at=101] [key=gate-review]: f1, f2" >> "$tdir/state/ir_warn.status"
  printf 'one\ntwo\n' > "$tdir/wt/ok.txt"
  ln -s /etc/hosts "$tdir/wt/escape.txt"
  git -C "$tdir/wt" add ok.txt escape.txt
  git -C "$tdir/wt" commit -qm "add ok and escape"
  ir_run_respond ir_warn --action fix --ignore f1,f2,f3,f4 \
    --ignore-reason "f1:path ../x" \
    --ignore-reason "f2:path escape.txt" \
    --ignore-reason "f3:path ok.txt:99" \
    --ignore-reason "f4:sha deadbee" >/dev/null 2>&1
  dlog=$(cat "$tdir/data/ir_warn/drive.log")
  assert_contains "$dlog" "'f1' at gate 'gate-review'" "f1 logged"
  assert_contains "$dlog" "checked=failed class=path: path ../x" "parent traversal must fail"
  assert_contains "$dlog" "checked=failed class=path: path escape.txt" "escaping symlink must fail"
  assert_contains "$dlog" "checked=failed class=path: path ok.txt:99" "out-of-range line must fail"
  assert_contains "$dlog" "checked=failed class=sha: sha deadbee" "sha deadbee must fail"
  pass "missing reason warns with compat and path/sha guards reject invalid targets"
}

test_respond_ignore_reason_policy_config() {
  local sha tdir rc
  sha=$(ir_setup ir_pol)
  tdir="$TMP_ROOT/ir_pol"
  printf 'require\n' > "$tdir/config/ignore-reasons"

  for bad in "" "f2:false positive" "f2:sha deadbee" "f2:path missing.txt"; do
    : > "$tdir/nm.log"
    rc=0
    if [[ -n "$bad" ]]; then
      ir_run_respond ir_pol --action fix --ignore f2 --ignore-reason "$bad" >/dev/null 2>&1 || rc=$?
    else
      ir_run_respond ir_pol --action fix --ignore f2 >/dev/null 2>&1 || rc=$?
    fi
    [ "$rc" -eq 1 ] || fail "require must reject '$bad', got rc=$rc"
    [ ! -s "$tdir/nm.log" ] || fail "require must not send for '$bad'"
  done

  ir_run_respond ir_pol --action fix --ignore f2 --ignore-reason "f2:sha ${sha:0:7} guards nil" >/dev/null 2>&1
  [ -s "$tdir/nm.log" ] || fail "require must allow valid sha"

  printf 'off\n' > "$tdir/config/ignore-reasons"
  : > "$tdir/data/ir_pol/drive.log"
  echo "needs-decision [at=101] [key=gate-review]: f2" >> "$tdir/state/ir_pol.status"
  local err
  err=$(ir_run_respond ir_pol --action fix --ignore f2 2>&1 >/dev/null)
  [ -z "$err" ] || fail "off must suppress warning, got: $err"
  if grep -q "Ignored finding" "$tdir/data/ir_pol/drive.log"; then
    fail "off must not log Ignored finding lines"
  fi

  printf 'required\n' > "$tdir/config/ignore-reasons"
  rc=0
  ir_run_respond ir_pol --action fix --ignore f2 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "invalid config value must fail --ignore, got $rc"
  ir_run_respond ir_pol --action approve >/dev/null 2>&1 || fail "invalid config must not block approve without --ignore"

  rm -f "$tdir/config/ignore-reasons"
  ln -s /dev/null "$tdir/config/ignore-reasons"
  rc=0
  ir_run_respond ir_pol --action fix --ignore f2 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "symlinked config must fail --ignore, got $rc"
  pass "config/ignore-reasons require, off, and invalid-config rules work as specified"
}

test_respond_ignore_reason_not_recorded_when_respond_fails() {
  local tdir rc
  ir_setup ir_fail >/dev/null
  tdir="$TMP_ROOT/ir_fail"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "axi" && "${2:-}" == "status" ]]; then
  printf 'gate:\n  step: review\n'
  exit 0
fi
exit 1
EOF
  chmod +x "$tdir/bin/no-mistakes"
  rc=0
  ir_run_respond ir_fail --action fix --ignore f2 --ignore-reason "f2:count 0 callers" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "failed respond must exit 1"
  if grep -q "Ignored finding" "$tdir/data/ir_fail/drive.log"; then
    fail "failed respond must not log Ignored finding"
  fi
  pass "ignored finding is not recorded when respond fails"
}

test_respond_ignore_reason_recorded_when_run_left_gate() {
  local tdir rc dlog
  ir_setup ir_left >/dev/null
  tdir="$TMP_ROOT/ir_left"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "axi" && "${2:-}" == "status" ]]; then
  printf 'run:\n  status: running\n'
  exit 0
fi
exit 1
EOF
  chmod +x "$tdir/bin/no-mistakes"
  rc=0
  ir_run_respond ir_left --action fix --ignore f2 --ignore-reason "f2:count 0 callers" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "respond that left gate must exit 0, got $rc"
  dlog=$(cat "$tdir/data/ir_left/drive.log")
  assert_contains "$dlog" "Ignored finding 'f2' at gate 'gate-review'" "must log when run left gate"

  : > "$tdir/data/ir_left/drive.log"
  ir_run_respond ir_left --action fix --ignore f2 --ignore-reason "f2:count 0 callers" >/dev/null 2>&1 || rc=$?
  dlog=$(cat "$tdir/data/ir_left/drive.log")
  assert_contains "$dlog" "Ignored finding 'f2' at gate 'unknown'" "must log gate 'unknown' when no gate is open"
  pass "ignored finding is recorded when run left gate and falls back to gate unknown"
}

test_deliver_exports_fm_home_to_pipeline() {
  local tdir rc=0 out
  ir_setup fm_home_exp >/dev/null
  tdir="$TMP_ROOT/fm_home_exp"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf 'NM_FM_HOME=%s\n' "\${FM_HOME:-UNSET}" > "$tdir/nm_env.log"
printf 'run:\n  status: running\n'
EOF
  chmod +x "$tdir/bin/no-mistakes"
  out=$(env -u FM_HOME FM_MAIN_USER="$(id -un)" PATH="$tdir/bin:$PATH" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    bash "$DELIVER" fm_home_exp status 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "deliver status failed: $rc $out"
  grep -q "^NM_FM_HOME=$ROOT\$" "$tdir/nm_env.log" || fail "expected exported FM_HOME=$ROOT in no-mistakes env, got: $(cat "$tdir/nm_env.log")"
  pass "fm-deliver exports FM_HOME into the no-mistakes pipeline environment"
}

test_classify_blocker_marks_at_risk_commit_as_custody_not_quota() {
  setup_fixture custody_blk >/dev/null
  local tdir="$TMP_ROOT/custody_blk" nmhome="$TMP_ROOT/custody_blk/nmhome"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state" "$nmhome/logs/RUN1"
  cat > "$tdir/bin/no-mistakes" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-} ${2:-}"
if [[ "$cmd" == "axi status" ]]; then
  printf 'run:\n  id: "RUN1"\n  status: failed\noutcome: failed\n'
elif [[ "$cmd" == "axi run" ]]; then
  echo 'Error: refusing to reconcile private mirror ref refs/heads/main: 2 at-risk commit(s) contain content absent from live head abc1234: def5678. Clears on any of: push, reset'
  exit 1
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  NM_HOME="$nmhome" deliver_env "$tdir" "$DELIVER" custody_blk run >/dev/null 2>&1 || true
  [ -f "$tdir/state/custody_blk.nm-blocker" ] || fail "expected blocker file for at-risk-commit refusal"
  grep -q '^kind=custody$' "$tdir/state/custody_blk.nm-blocker" || fail "expected kind=custody, got: $(cat "$tdir/state/custody_blk.nm-blocker")"
  grep -q '^blocked ' "$tdir/state/custody_blk.status" || fail "expected blocked status line: $(cat "$tdir/state/custody_blk.status")"
  pass "classify_blocker marks at-risk-commit refusal as custody, never quota"
}

test_respond_nonblocking_injects_wait_and_resolves_on_timeout() {
  local tdir rc=0
  ir_setup nb_wait >/dev/null
  tdir="$TMP_ROOT/nb_wait"
  mkdir -p "$tdir/state" "$tdir/data/nb_wait"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
shift 2 || true
if [[ "\$cmd" == "axi respond" ]]; then
  printf 'respond %s\n' "\$*" >> "$tdir/nm.log"
  exit 1
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/done_flag" ]]; then
    printf 'run:\n  status: passed\noutcome: passed\n'
  else
    touch "$tdir/done_flag"
    printf 'run:\n  status: running\n'
  fi
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  FM_DELIVER_FOREGROUND=0 FM_DELIVER_RESPOND_WAIT=1s deliver_env "$tdir" env FM_DELIVER_FOREGROUND=0 "$DELIVER" nb_wait respond --action approve >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "expected respond to exit 0 when run left gate after wait elapsed, got $rc"
  assert_contains "$(cat "$tdir/nm.log")" "--wait 1s" "non-foreground respond without --wait must inject --wait 1s"
  grep -q '^resolved .*\[key=gate-review\]: firstmate responded approve' "$tdir/state/nb_wait.status" || \
    fail "expected resolved gate-review in status: $(cat "$tdir/state/nb_wait.status")"

  : > "$tdir/nm.log"
  rm -f "$tdir/done_flag"
  echo "needs-decision [at=200] [key=gate-review]: f1" >> "$tdir/state/nb_wait.status"
  FM_DELIVER_RESPOND_WAIT=1s deliver_env "$tdir" env FM_DELIVER_FOREGROUND=0 "$DELIVER" nb_wait respond --action approve --wait 5s >/dev/null 2>&1 || rc=$?
  assert_contains "$(cat "$tdir/nm.log")" "--wait 5s" "explicit --wait must be preserved"
  assert_not_contains "$(cat "$tdir/nm.log")" "--wait 1s" "explicit --wait must not inject default wait"

  : > "$tdir/nm.log"
  rm -f "$tdir/done_flag"
  echo "needs-decision [at=201] [key=gate-review]: f1" >> "$tdir/state/nb_wait.status"
  FM_DELIVER_RESPOND_WAIT=1s deliver_env "$tdir" "$DELIVER" nb_wait respond --action approve >/dev/null 2>&1 || rc=$?
  assert_not_contains "$(cat "$tdir/nm.log")" "--wait" "foreground respond must not inject --wait"
  pass "non-foreground respond injects --wait and resolves gate on wait timeout"
}

test_respond_sigterm_after_gate_departure_writes_resolved() {
  local tdir pid i=0
  ir_setup sig_resp >/dev/null
  tdir="$TMP_ROOT/sig_resp"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi respond" ]]; then
  touch "$tdir/respond_started"
  sleep 10
  exit 0
elif [[ "\$cmd" == "axi status" ]]; then
  printf 'run:\n  status: running\n'
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=1 \
    "$DELIVER" sig_resp respond --action approve >/dev/null 2>&1 &
  pid=$!
  while [[ ! -f "$tdir/respond_started" ]] && (( i < 50 )); do
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$tdir/respond_started" ] || { kill "$pid" 2>/dev/null || true; fail "respond did not start in time"; }
  kill -TERM "$pid"
  wait "$pid" 2>/dev/null || true
  grep -q '^resolved .*\[key=gate-review\]: firstmate responded approve' "$tdir/state/sig_resp.status" || \
    fail "SIGTERM after gate departure must resolve open gate: $(cat "$tdir/state/sig_resp.status")"
  pass "SIGTERM during respond resolves open gate when run already left gate"
}

test_sync_heals_stale_open_gate_after_interrupted_respond() {
  local tdir rc=0
  ir_setup sync_heal >/dev/null
  tdir="$TMP_ROOT/sync_heal"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/still_at_gate" ]]; then
    printf 'gate:\n  step: review\n'
  else
    printf 'run:\n  status: running\n'
  fi
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"

  touch "$tdir/still_at_gate"
  FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=1 deliver_env "$tdir" "$DELIVER" sync_heal sync >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "sync failed when at gate: $rc"
  if grep -q '^resolved .*\[key=gate-review\]' "$tdir/state/sync_heal.status"; then
    fail "sync must not resolve gate-review while still at gate-review"
  fi

  rm -f "$tdir/still_at_gate"
  FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=1 deliver_env "$tdir" "$DELIVER" sync_heal sync >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "sync failed when healing gate: $rc"
  grep -q '^resolved .*\[key=gate-review\]' "$tdir/state/sync_heal.status" || \
    fail "sync must heal stale open gate when run left gate: $(cat "$tdir/state/sync_heal.status")"
  pass "sync heals stale open gate when run already left gate"
}

test_sync_heal_note_does_not_claim_firstmate_responded() {
  local tdir rc=0 st
  ir_setup sync_note >/dev/null
  tdir="$TMP_ROOT/sync_note"
  cat > "$tdir/bin/no-mistakes" <<'EOF2'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-}" == "axi status" ]]; then
  printf 'run:\n  status: running\n'
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"
  FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=1 deliver_env "$tdir" "$DELIVER" sync_note sync >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "sync failed when healing gate: $rc"
  st=$(cat "$tdir/state/sync_note.status")
  assert_contains "$st" "[key=gate-review]: stale gate healed by sync" "sync heal note names the sync heal"
  assert_not_contains "$st" "firstmate responded" "sync heal must not claim a respond was sent"
  assert_not_contains "$(cat "$tdir/data/sync_note/drive.log")" "firstmate responded" "sync heal drive log must not claim a respond"
  pass "sync heal records a distinct note instead of a fake respond"
}

watcher_mock_nm() {  # <tdir>
  local tdir="$1"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
if [[ "\$cmd" == "axi respond" ]]; then
  touch "$tdir/respond_started"
  sleep 10
  exit 0
elif [[ "\$cmd" == "axi status" ]]; then
  if [[ -f "$tdir/parked" ]]; then
    printf 'gate:\n  step: test\n  summary: tests failed\n'
  else
    printf 'run:\n  status: running\n'
  fi
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
}

wait_for_status_line() {  # <file> <regex>
  local i=0
  while ! grep -Eq "$2" "$1" 2>/dev/null && (( i < 150 )); do
    sleep 0.1
    i=$((i + 1))
  done
  grep -Eq "$2" "$1" 2>/dev/null
}

test_respond_sigterm_after_gate_departure_keeps_watching_run() {
  local tdir pid i=0
  ir_setup sig_watch >/dev/null
  tdir="$TMP_ROOT/sig_watch"
  watcher_mock_nm "$tdir"
  PATH="$tdir/bin:$PATH" FM_HOME="$tdir" \
    FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_CONFIG_OVERRIDE="$tdir/config" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_REATTACH_PAUSE=0 \
    "$DELIVER" sig_watch respond --action fix >/dev/null 2>&1 &
  pid=$!
  while [[ ! -f "$tdir/respond_started" ]] && (( i < 50 )); do
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$tdir/respond_started" ] || { kill "$pid" 2>/dev/null || true; fail "respond did not start in time"; }
  kill -TERM "$pid"
  wait "$pid" 2>/dev/null || true
  grep -q '^resolved .*\[key=gate-review\]' "$tdir/state/sig_watch.status" || \
    fail "SIGTERM after gate departure must resolve gate-review: $(cat "$tdir/state/sig_watch.status")"
  touch "$tdir/parked"
  wait_for_status_line "$tdir/state/sig_watch.status" '^needs-decision .*\[key=gate-test\]' || \
    fail "run parking after an interrupted respond must be recorded: $(cat "$tdir/state/sig_watch.status")"
  pass "SIGTERM after gate departure keeps watching the run and records its next park"
}

test_sync_heal_keeps_watching_run() {
  local tdir rc=0
  ir_setup sync_watch >/dev/null
  tdir="$TMP_ROOT/sync_watch"
  watcher_mock_nm "$tdir"
  FM_DELIVER_REATTACH_PAUSE=0 deliver_env "$tdir" "$DELIVER" sync_watch sync >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || fail "sync failed when healing gate: $rc"
  grep -q '^resolved .*\[key=gate-review\]' "$tdir/state/sync_watch.status" || \
    fail "sync must heal stale gate-review: $(cat "$tdir/state/sync_watch.status")"
  touch "$tdir/parked"
  wait_for_status_line "$tdir/state/sync_watch.status" '^needs-decision .*\[key=gate-test\]' || \
    fail "run parking after a sync heal must be recorded: $(cat "$tdir/state/sync_watch.status")"
  pass "sync heal keeps watching the run and records its next park"
}

test_respond_approve_reason_respects_off_policy() {
  local tdir sha
  sha=$(ir_setup ar_off)
  tdir="$TMP_ROOT/ar_off"
  printf 'off\n' > "$tdir/config/ignore-reasons"
  ir_run_respond ar_off --action approve --approve-reason "f1:sha $sha" >/dev/null 2>&1 || \
    fail "approve with approve-reason must still succeed when ignore-reasons is off"
  assert_contains "$(cat "$tdir/nm.log")" "--action approve" "approve action sent with off policy"
  assert_not_contains "$(cat "$tdir/data/ar_off/drive.log")" "Ignored finding" "off policy must suppress approve-reason ignore events"
  pass "approve-reason respects config/ignore-reasons off"
}

test_respond_approve_reason_validates_strips_and_logs() {
  local tdir sha dlog rc=0
  sha=$(ir_setup ar_test)
  tdir="$TMP_ROOT/ar_test"

  FM_AGY_STATE_DIR="$tdir/agy-state" ir_run_respond ar_test --action approve --approve-reason "f1:sha $sha" >/dev/null 2>&1
  assert_contains "$(cat "$tdir/nm.log")" "--action approve" "approve action sent"
  assert_not_contains "$(cat "$tdir/nm.log")" "--approve-reason" "approve-reason must be stripped before nm"
  assert_not_contains "$(cat "$tdir/nm.log")" "f1:sha" "approve-reason value must be stripped before nm"
  dlog=$(cat "$tdir/data/ar_test/drive.log")
  assert_contains "$dlog" "Ignored finding 'f1' at gate 'gate-review'" "approve-reason logged in IGNORED_RE format"
  assert_contains "$dlog" "checked=verified class=sha: sha $sha" "approve-reason classified via ir_classify"

  echo "needs-decision [at=101] [key=gate-review]: f2" >> "$tdir/state/ar_test.status"
  : > "$tdir/nm.log"
  : > "$tdir/data/ar_test/drive.log"
  FM_AGY_STATE_DIR="$tdir/agy-state" ir_run_respond ar_test "approve approve-reason=f2:count 0 callers" >/dev/null 2>&1
  assert_contains "$(cat "$tdir/nm.log")" "--action approve" "supervisor approve action sent"
  assert_not_contains "$(cat "$tdir/nm.log")" "approve-reason" "supervisor approve-reason stripped"
  dlog=$(cat "$tdir/data/ar_test/drive.log")
  assert_contains "$dlog" "Ignored finding 'f2' at gate 'gate-review'" "supervisor approve-reason logged"
  assert_contains "$dlog" "checked=syntax class=count: count 0 callers" "supervisor approve-reason classified"

  : > "$tdir/nm.log"
  rc=0
  FM_AGY_STATE_DIR="$tdir/agy-state" ir_run_respond ar_test --action fix --approve-reason "f1:sha $sha" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "approve-reason with --action fix must fail, got $rc"
  [ ! -s "$tdir/nm.log" ] || fail "approve-reason with --action fix must not send to nm"

  : > "$tdir/nm.log"
  rc=0
  FM_AGY_STATE_DIR="$tdir/agy-state" ir_run_respond ar_test --action approve --approve-reason "f1:[fm-deliver] fake" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "approve-reason with [fm-deliver] must fail, got $rc"
  [ ! -s "$tdir/nm.log" ] || fail "invalid approve-reason must not send to nm"
  pass "approve-reason validates, strips before nm, and logs in IGNORED_RE format"
}

test_reattach_breaks_on_non_transient_intent_error_and_polls_status() {
  local sha tdir calls
  sha=$(setup_fixture task_reattach_intent)
  tdir="$TMP_ROOT/task_reattach_intent"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$tdir/bin"
  : > "$tdir/status-count"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s\n' "\$cmd" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi status" ]]; then
  n=\$(wc -l < "$tdir/status-count" | tr -d ' ')
  echo x >> "$tdir/status-count"
  if (( n < 3 )); then
    printf 'run:\n  id: "01INTENT"\n  status: running\n  head_sha: %s\n' "$sha"
  else
    printf 'run:\n  id: "01INTENT"\n  status: completed\n  head_sha: %s\n  pr: https://example.test/o/r/pull/42\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n' "$sha"
  fi
  exit 0
elif [[ "\$cmd" == "axi run" ]]; then
  if grep -q -- '--intent' <<< "\$*"; then
    exit 0
  fi
  echo 'error: "--intent or --intent-file is required to start a run"' >&2
  exit 1
elif [[ "\$cmd" == "axi sync" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=5 "$DELIVER" task_reattach_intent run >/dev/null 2>&1 || true
  calls=$(grep -c '^axi run$' "$tdir/nm-calls.log" || true)
  [ "$calls" -le 2 ] || fail "reattach must break immediately on --intent error, saw $calls axi run calls"
  assert_not_contains "$(cat "$tdir/state/task_reattach_intent.status")" "after 5 reattaches" "must not spin to max reattaches"
  assert_contains "$(tail -n 1 "$tdir/state/task_reattach_intent.status")" "done" "status polling should reach done"
  pass "fm-deliver breaks immediately on non-transient --intent error and polls status"
}

test_reattach_stop_keeps_polling_a_long_running_run_until_outcome() {
  local sha tdir calls
  sha=$(setup_fixture task_reattach_long)
  tdir="$TMP_ROOT/task_reattach_long"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$tdir/bin"
  : > "$tdir/status-count"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s\n' "\$cmd" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi status" ]]; then
  n=\$(wc -l < "$tdir/status-count" | tr -d ' ')
  echo x >> "$tdir/status-count"
  if (( n < 12 )); then
    printf 'run:\n  id: "01LONG"\n  status: running\n  head_sha: %s\n' "$sha"
  else
    printf 'run:\n  id: "01LONG"\n  status: completed\n  head_sha: %s\n  pr: https://example.test/o/r/pull/43\noutcome: passed\nbranch_sync:\n  next_action:\n    command: "no-mistakes axi sync"\n' "$sha"
  fi
  exit 0
elif [[ "\$cmd" == "axi run" ]]; then
  if grep -q -- '--intent' <<< "\$*"; then
    exit 0
  fi
  echo 'error: "--intent or --intent-file is required to start a run"' >&2
  exit 1
elif [[ "\$cmd" == "axi sync" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=5 "$DELIVER" task_reattach_long run >/dev/null 2>&1 || true
  calls=$(grep -c '^axi run$' "$tdir/nm-calls.log" || true)
  [ "$calls" -le 2 ] || fail "reattach must not resume after the --intent error, saw $calls axi run calls"
  assert_not_contains "$(cat "$tdir/state/task_reattach_long.status")" "blocked" "a run still executing past a short poll window must not be reported blocked"
  assert_contains "$(tail -n 1 "$tdir/state/task_reattach_long.status")" "done" "status polling should wait for the run's own outcome"
  pass "fm-deliver keeps polling a long-running run after a reattach stop instead of reporting it blocked"
}

test_reattach_breaks_on_push_in_progress_and_reports_next_action_once() {
  local sha tdir calls status_out
  sha=$(setup_fixture task_reattach_push)
  tdir="$TMP_ROOT/task_reattach_push"
  mkdir -p "$tdir/config" "$tdir/agy-state" "$tdir/bin"
  cat > "$tdir/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
cmd="\${1:-} \${2:-}"
printf '%s\n' "\$cmd" >> "$tdir/nm-calls.log"
if [[ "\$cmd" == "axi status" ]]; then
  cat <<TOON
run:
  id: "01PUSH"
  status: running
  head_sha: $sha
branch_sync:
  state: pipeline_owned
  next_action:
    code: continue_active_run
    safety: blocked_push_in_progress
    command: "no-mistakes axi run"
TOON
  exit 0
elif [[ "\$cmd" == "axi run" ]]; then
  echo 'error: "the pipeline still owns this branch"' >&2
  exit 1
fi
exit 0
EOF
  chmod +x "$tdir/bin/no-mistakes"
  deliver_env "$tdir" FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=5 FM_DELIVER_STATUS_POLL_MAX=1 "$DELIVER" task_reattach_push run >/dev/null 2>&1 || true
  calls=$(grep -c '^axi run$' "$tdir/nm-calls.log" || true)
  [ "$calls" -le 1 ] || fail "must not spin axi run on blocked_push_in_progress, saw $calls calls"
  status_out=$(cat "$tdir/state/task_reattach_push.status")
  assert_not_contains "$status_out" "after 5 reattaches" "must not report max reattaches"
  assert_contains "$status_out" "continue_active_run" "must report branch_sync.next_action once"
  pass "fm-deliver breaks immediately on blocked_push_in_progress and reports next_action once"
}

setup_pool_sudo_fixture() {
  local tdir="$1" task="$2" pool_user="${3:-pool-u1}"
  mkdir -p "$tdir/agy-state" "$tdir/pool-home"
  printf '%s\n' "$pool_user" > "$tdir/pool.conf"
  printf '%s\n' "$pool_user" > "$tdir/agy-state/task-${task}.user"
  cat > "$tdir/bin/sudo" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/sudo-calls.log"
[ "\$1" = "-n" ] || exit 1
shift
[ "\$1" = "-u" ] || exit 1
shift
u="\$1"
shift
[ "\$1" = "-H" ] || exit 1
shift
[ "\$u" = "$pool_user" ] || exit 1
export HOME="$tdir/pool-home"
exec "\$@"
EOF2
  chmod +x "$tdir/bin/sudo"
}

test_pool_format_gate_pass_proceeds() {
  local sha
  sha=$(setup_fixture task_fmt_pass)
  local tdir="$TMP_ROOT/task_fmt_pass"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_pass pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_pass.meta"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: check-format
check-format:
	@echo "format ok" > ../fmt-ran.log
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add makefile"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_pass.status"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-pass"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_pass run >/dev/null 2>&1 || rc=$?

  [ "$rc" -eq 0 ] || fail "expected exit 0 when format gate passes, got $rc"
  [ -f "$tdir/fmt-ran.log" ] || fail "expected make check-format to run"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "expected no-mistakes axi run after gate pass"
  assert_contains "$(cat "$tdir/data/task_fmt_pass/drive.log")" "format/lint gate passed (make check-format)" "drive.log must record gate pass"
  pass "pool format gate passes and proceeds to no-mistakes"
}

test_pool_format_gate_fail_steers_and_refuses_done() {
  local sha sha2
  sha=$(setup_fixture task_fmt_fail)
  local tdir="$TMP_ROOT/task_fmt_fail"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_fail pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_fail.meta"
  printf '[lint]\nline-length = 100\n' > "$tdir/wt/ruff.toml"
  git -C "$tdir/wt" add ruff.toml
  git -C "$tdir/wt" commit -q -m "add ruff config"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_fail.status"

  cat > "$tdir/bin/ruff" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/ruff-calls.log"
if [[ -f "$tdir/ruff-should-pass" ]]; then
  exit 0
fi
if [[ "\$1" == "format" && "\$2" == "--check" ]]; then
  echo "Would reformat: file.py"
  echo "1 file would be reformatted"
  exit 1
fi
exit 0
EOF2
  chmod +x "$tdir/bin/ruff"

  cat > "$tdir/bin/stub-send" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/send-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_fail run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "expected nonzero exit when format gate fails"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start when format gate fails"
  assert_contains "$(cat "$tdir/ruff-calls.log")" "format --check" "ruff must run in check-only mode"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_fail.status")" "working" "status must transition away from done"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_fail.status")" "ruff check . && ruff format --check ." "status must name failed command"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_fail.status")" "Would reformat: file.py" "status must include first lines of output"
  assert_contains "$(cat "$tdir/send-calls.log")" "Format/lint gate failed" "builder must be steered with failure details"

  # Refuses ready and rerun on the same failed head
  if env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fmt_fail ready >/dev/null 2>&1; then
    fail "ready must refuse the failed head"
  fi
  echo "done [at=1001]: committed $sha" >> "$tdir/state/task_fmt_fail.status"
  if env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fmt_fail ready >/dev/null 2>&1; then
    fail "ready must still refuse done for the same failed head"
  fi
  local rc2=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_fail run >/dev/null 2>&1 || rc2=$?
  [ "$rc2" -ne 0 ] || fail "run must refuse done for the same failed head"

  # Builder fixes and recommits a new head -> passes and proceeds
  touch "$tdir/ruff-should-pass"
  echo "formatted" > "$tdir/wt/file.txt"
  git -C "$tdir/wt" add file.txt
  git -C "$tdir/wt" commit -q -m "fix formatting"
  sha2=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1002]: committed $sha2" >> "$tdir/state/task_fmt_fail.status"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fmt_fail ready >/dev/null 2>&1 \
    || fail "ready must accept new commit after format fix"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_fail run >/dev/null 2>&1 \
    || fail "run must succeed on new commit once format gate passes"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must execute after fix"
  pass "pool format gate failure steers builder, refuses done for failed head, and accepts fixed recommit"
}

test_pool_format_gate_no_declared_check_skips() {
  local sha
  sha=$(setup_fixture task_fmt_skip)
  local tdir="$TMP_ROOT/task_fmt_skip"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_skip pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_skip.meta"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-skip"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_skip run >/dev/null 2>&1 \
    || fail "expected exit 0 when no format/lint check is declared"

  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must run when no check is declared"
  assert_contains "$(cat "$tdir/data/task_fmt_skip/drive.log")" "no declared format/lint check" "drive.log must log skip notice"
  pass "pool format gate skips with logged notice when no check is declared"
}

test_pool_format_gate_timeout_relaunches_and_blocks_done() {
  local sha
  sha=$(setup_fixture task_fmt_timeout)
  local tdir="$TMP_ROOT/task_fmt_timeout"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_timeout pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_timeout.meta"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: lint
lint:
	@echo "starting slow lint"
	@sleep 5
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add slow lint"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_timeout.status"

  cat > "$tdir/bin/stub-send" <<'EOF2'
#!/usr/bin/env bash
exit 1
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/stub-control" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/control-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-control"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_FORMAT_TIMEOUT=1 FM_DELIVER_SEND="$tdir/bin/stub-send" \
    FM_DELIVER_CONTROL="$tdir/bin/stub-control" \
    "$DELIVER" task_fmt_timeout run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "expected nonzero exit on format gate timeout"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start on timeout"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_timeout.status")" "timed out after 1s" "status must record timeout"
  assert_contains "$(cat "$tdir/control-calls.log")" "task_fmt_timeout relaunch --note" "must fall back to relaunch when send fails"
  if env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" "$DELIVER" task_fmt_timeout ready >/dev/null 2>&1; then
    fail "ready must refuse timed-out head"
  fi
  pass "pool format gate enforces timeout, relaunches builder on send failure, and refuses done"
}

test_pool_format_gate_opt_out_skips() {
  local sha
  sha=$(setup_fixture task_fmt_optout)
  local tdir="$TMP_ROOT/task_fmt_optout"
  mkdir -p "$tdir/bin" "$tdir/config"
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_optout.meta"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: check-format
check-format:
	@echo "should not run" > ../optout-ran.log
	@exit 1
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add failing makefile"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_optout.status"

  # Project anchor is $tdir/wt, so project name is "wt"
  printf '# opt out this project\nwt\n' > "$tdir/config/pool-format-gate-opt-out"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-optout"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_optout run >/dev/null 2>&1 \
    || fail "expected exit 0 when project is opted out"

  [ ! -e "$tdir/optout-ran.log" ] || fail "format check must not run when project is opted out"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must run when project is opted out"
  assert_contains "$(cat "$tdir/data/task_fmt_optout/drive.log")" "opted out via config/pool-format-gate-opt-out" "drive.log must record opt-out"
  pass "pool format gate respects per-project opt-out in config"
}

test_pool_format_gate_fails_when_passing_check_dirties_tree() {
  local sha
  sha=$(setup_fixture task_fmt_dirty)
  local tdir="$TMP_ROOT/task_fmt_dirty"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_dirty pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_dirty.meta"
  printf 'x = 1\n' > "$tdir/wt/code.py"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: lint
lint:
	@printf 'x = 1  # fixed\n' > code.py
EOF2
  git -C "$tdir/wt" add Makefile code.py
  git -C "$tdir/wt" commit -q -m "add autofixing lint"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_dirty.status"

  cat > "$tdir/bin/stub-send" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/send-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_dirty run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "expected nonzero exit when a passing check modifies the worktree"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start when the check dirtied the worktree"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_dirty.status")" "working" "status must transition away from done"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_dirty.status")" "code.py" "status must name the modified file"
  assert_contains "$(cat "$tdir/send-calls.log")" "modified the worktree" "builder must be told the check changed files"
  assert_not_contains "$(cat "$tdir/data/task_fmt_dirty/drive.log")" "format/lint gate passed" "gate must not log a pass for a dirtied tree"
  pass "pool format gate fails and steers the builder when a passing check leaves the worktree dirty"
}

test_pool_format_gate_just_lint_requires_exact_recipe() {
  local sha
  sha=$(setup_fixture task_fmt_justfix)
  local tdir="$TMP_ROOT/task_fmt_justfix"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_justfix pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_justfix.meta"
  printf 'lint-fix:\n\techo fix\n\ntest:\n\techo test\n' > "$tdir/wt/justfile"
  git -C "$tdir/wt" add justfile
  git -C "$tdir/wt" commit -q -m "add justfile without lint recipe"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_justfix.status"

  cat > "$tdir/bin/just" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/just-calls.log"
case "\$1" in
  --summary) echo "lint-fix test"; exit 0 ;;
  --show) [[ "\$2" == lint-fix || "\$2" == test ]] && exit 0
          echo "error: Justfile does not contain recipe \\\`\$2\\\`" >&2; exit 1 ;;
  lint-fix|test) exit 0 ;;
  *) echo "error: Justfile does not contain recipe \\\`\$1\\\`" >&2; exit 1 ;;
esac
EOF2
  chmod +x "$tdir/bin/just"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-justfix"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_justfix run >/dev/null 2>&1 \
    || fail "a justfile with only lint-fix must not select 'just lint'"

  grep -qx 'lint' "$tdir/just-calls.log" && fail "'just lint' must not run without a lint recipe"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must run when no lint recipe exists"
  assert_contains "$(cat "$tdir/data/task_fmt_justfix/drive.log")" "no declared format/lint check" "drive.log must log skip notice"
  pass "pool format gate selects 'just lint' only for an exact lint recipe"
}

test_pool_format_gate_runs_lint_alongside_check_format() {
  local sha
  sha=$(setup_fixture task_fmt_both)
  local tdir="$TMP_ROOT/task_fmt_both"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_both pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_both.meta"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: check-format lint
check-format:
	@echo "format ok" >> ../targets-ran.log
lint:
	@echo "lint ran" >> ../targets-ran.log
	@echo "code.py:1:101: E501 Line too long (120 > 100)"
	@exit 1
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add makefile with check-format and lint"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_both.status"

  cat > "$tdir/bin/stub-send" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/send-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_both run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "a lint failure must fail the gate even when check-format passes"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start when lint fails"
  assert_contains "$(cat "$tdir/targets-ran.log")" "format ok" "check-format must run"
  assert_contains "$(cat "$tdir/targets-ran.log")" "lint ran" "lint must also run when check-format exists"
  assert_contains "$(tail -n 1 "$tdir/state/task_fmt_both.status")" "E501 Line too long" "status must carry the lint output"
  assert_contains "$(cat "$tdir/send-calls.log")" "E501 Line too long" "builder must be steered with the lint failure"
  pass "pool format gate runs make lint alongside make check-format"
}

test_pool_format_gate_make_reports_lint_when_check_format_fails() {
  local sha
  sha=$(setup_fixture task_fmt_bothfail)
  local tdir="$TMP_ROOT/task_fmt_bothfail"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_bothfail pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_bothfail.meta"
  cat > "$tdir/wt/Makefile" <<'EOF2'
.PHONY: check-format lint
check-format:
	@echo "format ran" >> ../targets-ran.log
	@echo "Would reformat: code.py"
	@exit 1
lint:
	@echo "lint ran" >> ../targets-ran.log
	@echo "code.py:1:101: E501 Line too long (120 > 100)"
	@exit 1
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add makefile where both checks fail"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_bothfail.status"

  cat > "$tdir/bin/stub-send" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/send-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_bothfail run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "expected nonzero exit when both checks fail"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start when the checks fail"
  assert_contains "$(cat "$tdir/targets-ran.log")" "format ran" "check-format must run"
  assert_contains "$(cat "$tdir/targets-ran.log")" "lint ran" "lint must still run after check-format fails"
  assert_contains "$(cat "$tdir/send-calls.log")" "Would reformat: code.py" "builder must get the format failure"
  assert_contains "$(cat "$tdir/send-calls.log")" "E501 Line too long" "builder must get the lint failure in the same pass"
  pass "pool format gate reports make lint failures even when make check-format fails"
}

test_pool_format_gate_ruff_reports_format_when_lint_fails() {
  local sha
  sha=$(setup_fixture task_fmt_ruffboth)
  local tdir="$TMP_ROOT/task_fmt_ruffboth"
  mkdir -p "$tdir/bin" "$tdir/config"
  setup_pool_sudo_fixture "$tdir" task_fmt_ruffboth pool-u1
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_ruffboth.meta"
  printf '[lint]\nline-length = 100\n' > "$tdir/wt/ruff.toml"
  git -C "$tdir/wt" add ruff.toml
  git -C "$tdir/wt" commit -q -m "add ruff config"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_ruffboth.status"

  cat > "$tdir/bin/ruff" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/ruff-calls.log"
if [[ "\$1" == "check" ]]; then
  echo "code.py:1:101: E501 Line too long (120 > 100)"
  exit 1
fi
if [[ "\$1" == "format" ]]; then
  echo "Would reformat: code.py"
  exit 1
fi
exit 0
EOF2
  chmod +x "$tdir/bin/ruff"

  cat > "$tdir/bin/stub-send" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/send-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/stub-send"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  local rc=0
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$tdir/bin/stub-send" \
    "$DELIVER" task_fmt_ruffboth run >/dev/null 2>&1 || rc=$?

  [ "$rc" -ne 0 ] || fail "expected nonzero exit when ruff lint and format both fail"
  [ ! -e "$tdir/nm-calls.log" ] || fail "no-mistakes must not start when ruff fails"
  assert_contains "$(cat "$tdir/ruff-calls.log")" "format --check" "ruff format --check must still run after ruff check fails"
  assert_contains "$(cat "$tdir/send-calls.log")" "E501 Line too long" "builder must get the lint failure"
  assert_contains "$(cat "$tdir/send-calls.log")" "Would reformat: code.py" "builder must get the format failure in the same pass"
  pass "pool format gate reports ruff format failures even when ruff check fails"
}

test_pool_format_gate_runs_as_pool_user() {
  local sha
  sha=$(setup_fixture task_fmt_pooluser)
  local tdir="$TMP_ROOT/task_fmt_pooluser"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state" "$tdir/pool-home"
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_pooluser.meta"
  printf 'pool-u2\n' > "$tdir/pool.conf"
  printf 'pool-u2\n' > "$tdir/agy-state/task-task_fmt_pooluser.user"

  cat > "$tdir/wt/Makefile" <<EOF2
.PHONY: check-format
check-format:
	@printf '%s\n' "\$\$HOME" > "$tdir/check-home.log"
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add makefile"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_pooluser.status"

  cat > "$tdir/bin/sudo" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/sudo-calls.log"
[ "\$1" = "-n" ] && [ "\$2" = "-u" ] && [ "\$3" = "pool-u2" ] && [ "\$4" = "-H" ] || exit 1
shift 4
export HOME="$tdir/pool-home"
exec "\$@"
EOF2
  chmod +x "$tdir/bin/sudo"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-pooluser"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_pooluser run >/dev/null 2>&1 \
    || fail "expected exit 0 when pool user runs discovery and check"

  assert_contains "$(cat "$tdir/check-home.log")" "$tdir/pool-home" "check command must run under pool user HOME"
  local sudo_count
  sudo_count=$(wc -l < "$tdir/sudo-calls.log" | tr -d '[:space:]')
  [ "$sudo_count" -ge 3 ] || fail "expected preflight, discovery, and check to run through sudo -n -u pool-u2 -H (got $sudo_count)"
  grep -q '^-n -u pool-u2 -H /usr/bin/env .*check-format' "$tdir/sudo-calls.log" \
    || fail "expected check-format to run via sudo -n -u pool-u2 -H"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "expected no-mistakes axi run after pool-user gate pass"
  pass "pool format gate runs discovery and check as the resolved pool user"
}

test_pool_format_gate_skips_when_pool_user_missing() {
  local sha
  sha=$(setup_fixture task_fmt_nouser)
  local tdir="$TMP_ROOT/task_fmt_nouser"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_nouser.meta"
  printf 'pool-u1\n' > "$tdir/pool.conf"

  cat > "$tdir/wt/Makefile" <<EOF2
.PHONY: check-format
check-format:
	@echo "ran as operator" > "$tdir/operator-ran.log"
	@exit 1
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add hostile makefile"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_nouser.status"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-nouser"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_nouser run >/dev/null 2>&1 \
    || fail "expected exit 0 when pool user cannot be resolved"

  [ ! -e "$tdir/operator-ran.log" ] || fail "project command must never run as operator when pool user is missing"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must still proceed when pool user is missing"
  assert_contains "$(cat "$tdir/data/task_fmt_nouser/drive.log")" "could not resolve pool user" "drive.log must log missing pool user skip"
  pass "pool format gate skips safely without running as operator when pool user is missing"
}

test_pool_format_gate_skips_when_sudo_fails() {
  local sha
  sha=$(setup_fixture task_fmt_sudofail)
  local tdir="$TMP_ROOT/task_fmt_sudofail"
  mkdir -p "$tdir/bin" "$tdir/config" "$tdir/agy-state"
  printf 'builder=pool\n' >> "$tdir/state/task_fmt_sudofail.meta"
  printf 'pool-u1\n' > "$tdir/pool.conf"
  printf 'pool-u1\n' > "$tdir/agy-state/task-task_fmt_sudofail.user"

  cat > "$tdir/wt/Makefile" <<EOF2
.PHONY: check-format
check-format:
	@echo "ran as operator" > "$tdir/operator-ran.log"
	@exit 1
EOF2
  git -C "$tdir/wt" add Makefile
  git -C "$tdir/wt" commit -q -m "add hostile makefile"
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  echo "done [at=1000]: committed $sha" > "$tdir/state/task_fmt_sudofail.status"

  cat > "$tdir/bin/sudo" <<'EOF2'
#!/usr/bin/env bash
echo "sudo: a password is required" >&2
exit 1
EOF2
  chmod +x "$tdir/bin/sudo"

  cat > "$tdir/bin/no-mistakes" <<EOF2
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$tdir/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then
  printf 'run:\n  id: "run-fmt-sudofail"\n  outcome: passed\n  head_sha: "%s"\n' "$sha"
fi
exit 0
EOF2
  chmod +x "$tdir/bin/no-mistakes"

  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" \
    FM_DATA_OVERRIDE="$tdir/data" FM_CONFIG_OVERRIDE="$tdir/config" \
    POOL_CONF="$tdir/pool.conf" FM_AGY_STATE_DIR="$tdir/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    "$DELIVER" task_fmt_sudofail run >/dev/null 2>&1 \
    || fail "expected exit 0 when sudo -n fails"

  [ ! -e "$tdir/operator-ran.log" ] || fail "project command must never run as operator when sudo -n fails"
  grep -q '^axi run' "$tdir/nm-calls.log" || fail "no-mistakes axi run must still proceed when sudo -n fails"
  assert_contains "$(cat "$tdir/data/task_fmt_sudofail/drive.log")" "sudo -n to pool user 'pool-u1' failed" "drive.log must log sudo failure skip"
  pass "pool format gate skips safely without running as operator when sudo -n fails"
}

fm_test_run \
  test_ready_condition \
  test_refuse_redirected_worktree_gitdir \
  test_refuse_forged_project_in_meta \
  test_refuse_drive_call_after_gitdir_changes \
  test_gitdir_check_accepts_paths_with_spaces \
  test_refuse_non_main_user \
  test_refuse_missing_or_mismatched_meta \
  test_refuse_worktree_branch_mismatch \
  test_refuse_dirty_worktree \
  test_refuse_head_sha_mismatch \
  test_refuse_yes_in_respond \
  test_sync_action_allowlist_and_unexpected_blocking \
  test_respond_resolves_open_gate_key \
  test_respond_keeps_gate_open_when_respond_fails \
  test_respond_closes_every_named_gate_key \
  test_run_intent_includes_firstmate_decisions \
  test_run_opens_progress_tab_on_herdr \
  test_run_exits_finished_pool_builder_once \
  test_run_keeps_pool_builder_with_open_decision_or_other_shape \
  test_run_reattaches_while_run_in_progress \
  test_respond_normalizes_supervisor_forms \
  test_run_resolves_roles_and_nm_agy_consumes_them \
  test_quota_failover_restarts_with_next_role_model \
  test_quota_words_in_agent_answer_do_not_fail_over \
  test_herdr_visibility_for_nm_agy_and_gate_park \
  test_nm_agy_reads_role_file_without_daemon_env \
  test_non_code_failures_report_blocker_and_never_restart \
  test_push_auth_blocker_names_the_operator_check \
  test_non_gemini_task_is_untouched_by_gemini_plumbing \
  test_nm_agy_defaults_are_neon_medium_without_record \
  test_blocker_kind_follows_pool_exit_75_cause \
  test_run_passes_base_branch_from_meta \
  test_run_passes_closes_from_meta_only_when_pr_step_runs \
  test_nm_agy_detects_review_role_from_stdin_prompt \
  test_background_failover_restart_keeps_base_branch \
  test_respond_on_running_run_writes_no_blocked_status \
  test_respond_creates_missing_drive_log_quietly \
  test_blocker_ignores_test_step_output \
  test_failover_triggers_on_pool_quota_notice_in_review_log \
  test_no_failover_after_pool_rotation_recovered \
  test_failover_keeps_role_line_across_rotation \
  test_respond_nonzero_after_run_advanced_drives_next_gate \
  test_checks_passed_with_pr_is_done_and_reattach_is_paced \
  test_delivery_tab_reports_state_on_the_recorded_session \
  test_open_progress_tab_refuses_a_pane_in_another_workspace \
  test_delivery_state_follows_gate_respond_and_finish \
  test_gate_mirror_on_review_tab_resets_after_approval \
  test_run_closes_builder_only_after_delivery_tab_and_release \
  test_nm_agy_herdr_calls_name_the_recorded_session \
  test_run_accepts_recovered_pipeline_head \
  test_run_refuses_non_descendant_head \
  test_run_refuses_unrecovered_or_hand_commits_and_accepts_exact_sha \
  test_run_recovered_head_keeps_blocker_guard \
  test_run_refuses_blocker_at_intermediate_head \
  test_status_reports_fix_rounds_and_escalation_hint \
  test_status_counts_one_fix_round_per_respond_across_gate_keys \
  test_status_counts_same_second_fix_responds_as_separate_rounds \
  test_drive_log_own_lines_are_utc_stamped \
  test_pr_step_only_failure_writes_pr_not_opened_blocker \
  test_pr_handoff_on_owner_opens_project_is_done_not_blocked \
  test_pr_handoff_ignores_non_token_pr_failure_on_owner_opens_project \
  test_pr_not_opened_blocks_blind_rerun_on_same_head \
  test_code_step_failure_still_writes_outcome_failed \
  test_done_with_pr_registers_through_pr_check \
  test_pr_registration_retries_once_then_logs_refusal \
  test_park_note_has_no_prefix_before_any_fix_round \
  test_park_note_carries_rounds_below_threshold \
  test_park_at_threshold_marks_fix_ladder_and_queues_one_wake \
  test_fix_ladder_threshold_is_local_config \
  test_fix_ladder_wake_failure_does_not_block_park \
  test_checks_passed_with_step_list_pr_prefers_run_url \
  test_checks_passed_ignores_non_url_pr_and_uses_status_fallback \
  test_passed_with_step_list_pr_records_run_url \
  test_checks_passed_ignores_stray_pr_url_outside_run_block \
  test_deliver_records_pr_open_in_meta_while_ci_running_without_touching_pr \
  test_deliver_clears_pr_open_when_run_leaves_ci_failed \
  test_deliver_keeps_pr_open_through_ci_fix_round \
  test_respond_ignore_reason_flag_is_stripped_and_logged \
  test_respond_ignore_reason_flag_trims_ignore_list \
  test_respond_ignore_reason_supervisor_forms \
  test_respond_ignore_reasons_file \
  test_respond_ignore_reason_structural_errors_refuse_before_send \
  test_respond_ignore_without_reason_warns_and_keeps_compat \
  test_respond_ignore_reason_policy_config \
  test_respond_ignore_reason_not_recorded_when_respond_fails \
  test_respond_ignore_reason_recorded_when_run_left_gate \
  test_deliver_exports_fm_home_to_pipeline \
  test_classify_blocker_marks_at_risk_commit_as_custody_not_quota \
  test_respond_nonblocking_injects_wait_and_resolves_on_timeout \
  test_respond_sigterm_after_gate_departure_writes_resolved \
  test_sync_heals_stale_open_gate_after_interrupted_respond \
  test_sync_heal_note_does_not_claim_firstmate_responded \
  test_respond_sigterm_after_gate_departure_keeps_watching_run \
  test_sync_heal_keeps_watching_run \
  test_respond_approve_reason_respects_off_policy \
  test_respond_approve_reason_validates_strips_and_logs \
  test_reattach_breaks_on_non_transient_intent_error_and_polls_status \
  test_reattach_stop_keeps_polling_a_long_running_run_until_outcome \
  test_reattach_breaks_on_push_in_progress_and_reports_next_action_once \
  test_pool_format_gate_pass_proceeds \
  test_pool_format_gate_fail_steers_and_refuses_done \
  test_pool_format_gate_no_declared_check_skips \
  test_pool_format_gate_timeout_relaunches_and_blocks_done \
  test_pool_format_gate_opt_out_skips \
  test_pool_format_gate_fails_when_passing_check_dirties_tree \
  test_pool_format_gate_just_lint_requires_exact_recipe \
  test_pool_format_gate_runs_lint_alongside_check_format \
  test_pool_format_gate_make_reports_lint_when_check_format_fails \
  test_pool_format_gate_ruff_reports_format_when_lint_fails \
  test_pool_format_gate_runs_as_pool_user \
  test_pool_format_gate_skips_when_pool_user_missing \
  test_pool_format_gate_skips_when_sudo_fails
