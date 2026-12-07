#!/usr/bin/env bash
# Spawn notice when a no-mistakes ship target lacks .no-mistakes.yaml or .factory/gates.yaml.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

BRIEF="$ROOT/bin/fm-brief.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-no-mistakes-config-notice)

make_case() {
  local name=$1 id=$2 mode=$3 content
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJECT_DIR="$CASE_DIR/project"
  POOL_DIR="$CASE_DIR/pool"
  FAKEBIN_DIR=$(make_spawn_fakebin "$CASE_DIR/fake")
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config"
  printf 'codex\n' > "$HOME_DIR/config/crew-harness"
  printf -- '- project [%s] - fixture (added 2026-01-01)\n' "$mode" > "$HOME_DIR/data/projects.md"
  touch "$HOME_DIR/state/.last-watcher-beat"
  git init --quiet -b main "$PROJECT_DIR"
  printf 'base\n' > "$PROJECT_DIR/README.md"
  git -C "$PROJECT_DIR" add README.md
  git -C "$PROJECT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git -C "$PROJECT_DIR" worktree add --quiet --detach "$POOL_DIR" "$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  FM_HOME="$HOME_DIR" "$BRIEF" "$id" project --mode "$mode" >/dev/null \
    || fail "the brief for $id should scaffold"
  content=$(cat "$HOME_DIR/data/$id/brief.md")
  content=${content//'{TASK}'/Test config notice.}
  content=${content//'{FIRSTMATE_SPEC}'/Exercise the spawn notice.}
  printf '%s\n' "$content" > "$HOME_DIR/data/$id/brief.md"
}

run_spawn() {  # <id> <args...>
  local id=$1
  shift
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*' \
    fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" "$id" "$PROJECT_DIR" "$@"
}

test_warns_when_both_files_missing_in_no_mistakes() {
  local id=nm-cfg-both out status
  make_case both "$id" no-mistakes
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "missing config must not block spawn"$'\n'"$out"
  assert_contains "$out" "lacks .no-mistakes.yaml, .factory/gates.yaml" "notice must name both missing files"
  pass "fm-spawn: warns without blocking when both .no-mistakes.yaml and .factory/gates.yaml are missing"
}

test_warns_only_for_missing_file() {
  local id=nm-cfg-one out status
  make_case one "$id" no-mistakes
  touch "$PROJECT_DIR/.no-mistakes.yaml"
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "partial config must not block spawn"$'\n'"$out"
  assert_contains "$out" "lacks .factory/gates.yaml" "notice must name missing .factory/gates.yaml"
  assert_not_contains "$out" "lacks .no-mistakes.yaml" "notice must not name present .no-mistakes.yaml"
  pass "fm-spawn: warns only for the missing file"
}

test_silent_when_both_present_or_non_no_mistakes() {
  local id=nm-cfg-ok out status
  make_case ok "$id" no-mistakes
  touch "$PROJECT_DIR/.no-mistakes.yaml"
  mkdir -p "$PROJECT_DIR/.factory"
  touch "$PROJECT_DIR/.factory/gates.yaml"
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "present config must launch"$'\n'"$out"
  assert_not_contains "$out" "lacks " "no notice when both files exist"

  id=nm-cfg-dpr
  make_case dpr "$id" direct-PR
  out=$(run_spawn "$id" --mode direct-PR --yolo off)
  status=$?
  expect_code 0 "$status" "direct-PR must launch without config"$'\n'"$out"
  assert_not_contains "$out" "lacks " "no notice for direct-PR mode"
  pass "fm-spawn: no notice when both files exist or mode is not no-mistakes"
}

test_warns_when_both_files_missing_in_no_mistakes
test_warns_only_for_missing_file
test_silent_when_both_present_or_non_no_mistakes

echo "# all fm-spawn-no-mistakes-config-notice tests passed"
