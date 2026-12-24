#!/usr/bin/env bash
# bin/fm-ci-detect.sh proposes whether a project clone has CI and whether its
# default branch declares no_ci: true, without touching the working tree or
# modifying the clone.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid

TMP_ROOT=$(fm_test_tmproot fm-ci-detect-tests)
DETECT="$ROOT/bin/fm-ci-detect.sh"

make_remote_and_clone() {  # <name> <origin_url> [default_branch]
  local name=$1 origin_url=$2 branch=${3:-main}
  local case_dir="$TMP_ROOT/$name"
  local work="$case_dir/seed"
  local bare="$case_dir/origin.git"
  local clone="$case_dir/clone"
  mkdir -p "$case_dir/fakebin" "$case_dir/home/config"
  git init -q --initial-branch="$branch" "$work"
  printf 'hello\n' > "$work/README.md"
  git -C "$work" add README.md
  git -C "$work" commit -q -m "init"
  git clone -q --bare "$work" "$bare"
  git clone -q "$bare" "$clone"
  git -C "$clone" remote set-url origin "$origin_url"
  git -C "$clone" remote set-head origin "$branch"
  : > "$case_dir/gh.log"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case " $* " in
  *"actions/workflows"*)
    [ -n "${FM_TEST_WF_FAIL:-}" ] && exit 1
    cat "$FM_TEST_WF_JSON"
    exit 0
    ;;
  *"/rules/branches/"*)
    [ -n "${FM_TEST_RULES_FAIL:-}" ] && exit 1
    cat "$FM_TEST_RULES_JSON"
    exit 0
    ;;
  *"/branches/"*)
    [ -n "${FM_TEST_BRANCH_FAIL:-}" ] && exit 1
    cat "$FM_TEST_BRANCH_JSON"
    exit 0
    ;;
  *" pr list "*)
    [ -n "${FM_TEST_PR_FAIL:-}" ] && exit 1
    cat "$FM_TEST_PR_JSON"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh"
  printf '{"workflows":[]}\n' > "$case_dir/wf.json"
  printf '{"name":"%s","protected":false}\n' "$branch" > "$case_dir/branch.json"
  printf '[]\n' > "$case_dir/rules.json"
  printf '[]\n' > "$case_dir/prs.json"
  printf '%s\n' "$case_dir"
}

run_detect() {  # <case_dir> <clone_path>
  local case_dir=$1 clone_path=$2
  PATH="$case_dir/fakebin:$PATH" \
  FM_HOME="$case_dir/home" \
  FM_CONFIG_OVERRIDE="$case_dir/home/config" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_WF_JSON="$case_dir/wf.json" \
  FM_TEST_BRANCH_JSON="$case_dir/branch.json" \
  FM_TEST_RULES_JSON="$case_dir/rules.json" \
  FM_TEST_PR_JSON="$case_dir/prs.json" \
  "$DETECT" "$clone_path"
}

commit_to_origin() {  # <case_dir> <relpath> <content>
  local case_dir=$1 relpath=$2 content=$3
  mkdir -p "$(dirname "$case_dir/seed/$relpath")"
  printf '%s' "$content" > "$case_dir/seed/$relpath"
  git -C "$case_dir/seed" add "$relpath"
  git -C "$case_dir/seed" commit -q -m "add $relpath"
  git -C "$case_dir/seed" push -q "$case_dir/origin.git" HEAD
  git -C "$case_dir/clone" fetch -q "$case_dir/origin.git" "refs/heads/main:refs/remotes/origin/main"
}

test_ci_none_and_declared() {
  local case_dir out
  # C1: GitHub origin, no CI file, all reads empty -> ci=none declared=no
  case_dir=$(make_remote_and_clone c1 "git@github.com:example/repo.git")
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C1 failed"
  assert_contains "$out" "ci=none declared=no " "C1 unexpected output: $out"
  assert_contains "$(cat "$case_dir/gh.log")" "--repo example/repo" "C1 must pass --repo"

  # C2: same with no_ci: true on default branch -> ci=none declared=yes
  case_dir=$(make_remote_and_clone c2 "https://github.com/example/repo.git")
  commit_to_origin "$case_dir" ".no-mistakes.yaml" $'no_ci: true\n'
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C2 failed"
  assert_contains "$out" "ci=none declared=yes " "C2 unexpected output: $out"
  pass "C1-C2: clean GitHub repos report ci=none with accurate declared flag"
}

test_ci_present_from_tracked_files_and_ignores_working_tree() {
  local case_dir out
  # C3: workflow file on default branch -> ci=present, no network call
  case_dir=$(make_remote_and_clone c3 "https://github.com/example/repo.git")
  commit_to_origin "$case_dir" ".github/workflows/ci.yml" $'name: ci\n'
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C3 failed"
  assert_contains "$out" "ci=present declared=no " "C3 unexpected output: $out"
  assert_contains "$out" ".github/workflows/ci.yml" "C3 must name workflow"
  [ ! -s "$case_dir/gh.log" ] || fail "C3 must make no network call"

  # C4: C3 + no_ci: true -> ci=present declared=yes
  commit_to_origin "$case_dir" ".no-mistakes.yaml" $'no_ci: true\n'
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C4 failed"
  assert_contains "$out" "ci=present declared=yes " "C4 unexpected output: $out"

  # C5: workflow or no_ci only on feature branch or uncommitted -> ignored
  case_dir=$(make_remote_and_clone c5 "https://github.com/example/repo.git")
  git -C "$case_dir/clone" checkout -q -b feature
  mkdir -p "$case_dir/clone/.github/workflows"
  printf 'name: feat\n' > "$case_dir/clone/.github/workflows/feat.yml"
  printf 'no_ci: true\n' > "$case_dir/clone/.no-mistakes.yaml"
  git -C "$case_dir/clone" add .github/workflows/feat.yml .no-mistakes.yaml
  git -C "$case_dir/clone" commit -q -m "feature"
  # Also add uncommitted file on working tree
  printf 'name: dirty\n' > "$case_dir/clone/.github/workflows/dirty.yml"
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C5 failed"
  assert_contains "$out" "ci=none declared=no " "C5 must ignore feature branch and working tree: $out"
  pass "C3-C5: tracked default-branch CI files and working-tree isolation"
}

test_ci_present_from_github_api_and_active_filtering() {
  local case_dir out
  # C6: disabled/dependabot workflows ignored; active workflow -> ci=present
  case_dir=$(make_remote_and_clone c6 "https://github.com/example/repo.git")
  printf '{"workflows":[{"state":"disabled_manually","path":".github/workflows/old.yml"},{"state":"active","path":"dynamic/dependabot/dependabot-updates"}]}\n' > "$case_dir/wf.json"
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C6 disabled-only failed"
  assert_contains "$out" "ci=none declared=no " "C6 disabled/dependabot workflows must not count: $out"

  printf '{"workflows":[{"state":"active","path":"dynamic/codeql/codeql-analysis"}]}\n' > "$case_dir/wf.json"
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C6 active failed"
  assert_contains "$out" "ci=present declared=no " "C6 active workflow must report present: $out"

  # C7: required check -> ci=present
  case_dir=$(make_remote_and_clone c7 "https://github.com/example/repo.git")
  printf '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"}]}}]\n' > "$case_dir/rules.json"
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C7 failed"
  assert_contains "$out" "ci=present declared=no " "C7 required check must report present: $out"

  # C8: recent PR with check -> ci=present
  case_dir=$(make_remote_and_clone c8 "https://github.com/example/repo.git")
  printf '[{"statusCheckRollup":[{"name":"external-ci"}]}]\n' > "$case_dir/prs.json"
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C8 failed"
  assert_contains "$out" "ci=present declared=no " "C8 recent PR check must report present: $out"
  pass "C6-C8: API-based CI detection and active workflow filtering"
}

test_ci_unknown_and_errors() {
  local case_dir out rc
  # C9: each of the three reads failing -> ci=unknown
  for kind in wf branch pr; do
    case_dir=$(make_remote_and_clone "c9-$kind" "https://github.com/example/repo.git")
    case "$kind" in
      wf) out=$(FM_TEST_WF_FAIL=1 run_detect "$case_dir" "$case_dir/clone") ;;
      branch) out=$(FM_TEST_BRANCH_FAIL=1 run_detect "$case_dir" "$case_dir/clone") ;;
      pr) out=$(FM_TEST_PR_FAIL=1 run_detect "$case_dir" "$case_dir/clone") ;;
    esac
    assert_contains "$out" "ci=unknown " "C9-$kind must return unknown: $out"
  done

  # C10: GitLab origin with .gitlab-ci.yml -> present; without -> unknown
  case_dir=$(make_remote_and_clone c10a "https://gitlab.example/group/proj.git")
  commit_to_origin "$case_dir" ".gitlab-ci.yml" $'stages: [test]\n'
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C10a failed"
  assert_contains "$out" "ci=present declared=no " "C10a GitLab with config must report present: $out"

  case_dir=$(make_remote_and_clone c10b "https://gitlab.example/group/proj.git")
  out=$(run_detect "$case_dir" "$case_dir/clone") || fail "C10b failed"
  assert_contains "$out" "ci=unknown declared=no " "C10b GitLab without config must report unknown: $out"

  # C11: no origin / missing origin/HEAD -> unknown
  local no_orig="$TMP_ROOT/c11-no-origin"
  git init -q "$no_orig"
  out=$("$DETECT" "$no_orig") || fail "C11 failed"
  assert_contains "$out" "ci=unknown declared=unknown " "C11 must report unknown: $out"

  # C12: missing directory; non-git directory -> exit 2
  set +e
  out=$("$DETECT" "$TMP_ROOT/does-not-exist" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "C12 missing dir expected exit 2, got $rc"

  mkdir -p "$TMP_ROOT/plain-dir"
  set +e
  out=$("$DETECT" "$TMP_ROOT/plain-dir" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "C12 non-git dir expected exit 2, got $rc"

  # C13: clone unchanged
  case_dir=$(make_remote_and_clone c13 "https://github.com/example/repo.git")
  local before after
  before=$(git -C "$case_dir/clone" status --porcelain)
  run_detect "$case_dir" "$case_dir/clone" >/dev/null || fail "C13 failed"
  after=$(git -C "$case_dir/clone" status --porcelain)
  [ "$before" = "$after" ] || fail "C13 modified clone"
  pass "C9-C13: unknown states, error exits, and read-only guarantee"
}

test_ci_none_and_declared
test_ci_present_from_tracked_files_and_ignores_working_tree
test_ci_present_from_github_api_and_active_filtering
test_ci_unknown_and_errors
