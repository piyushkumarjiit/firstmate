#!/usr/bin/env bash
# Behavior tests for agy and codex local-only done-head latching in
# bin/fm-crew-state.sh.
#
# An agy pane can only ever classify busy agy-regex or unknown agy-regex, never
# idle, so a finished local-only agy ship must reach the guarded named-head
# done gate unconditionally without requiring config/done-head-latch. Codex
# (unknown codex-unverified) keeps its opt-in config/done-head-latch behaviour.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CREW_STATE="$ROOT/bin/fm-crew-state.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-done-latch)
fm_git_identity fmtest fmtest@example.invalid

make_repo_on_branch() {  # <dir> <branch>
  local dir=$1 branch=$2
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" commit -q --allow-empty -m init
  git -C "$dir" checkout -q -b "$branch"
  git -C "$dir" update-ref refs/remotes/origin/main "$(git -C "$dir" rev-parse HEAD)"
}

make_fakebin() {  # <dir> -> echoes fakebin path
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status) printf '%s\n' "${FM_FAKE_AXI_STATUS:-}" ;;
    esac
    ;;
  runs)
    printf '%s\n' "${FM_FAKE_RUNS_LIST:-}" ;;
  daemon)
    printf '%s\n' "  ● daemon running (pid 4242)" ;;
esac
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
[ "${FM_FAKE_TMUX_UNREADABLE:-0}" = 1 ] && { printf 'no current client\n' >&2; exit 1; }
case "${1:-}" in
  list-windows)
    sed -n 's/^window=[^:]*://p' "${FM_STATE_OVERRIDE:?}"/*.meta 2>/dev/null ;;
  display-message)
    printf '%%1\n' ;;
  capture-pane)
    printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux"
  printf '%s\n' "$fb"
}

setup_local_only_case() {  # <name> <id> <harness> <status-line> -> echoes case dir
  local d
  d="$TMP_ROOT/$1"
  mkdir -p "$d/state" "$d/config"
  make_repo_on_branch "$d/wt" "fm/$2"
  git -C "$d/wt" commit -q --allow-empty -m 'finished fix'
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/$2.meta" "window=fm:fm-$2" "worktree=$d/wt" "project=$d/wt" \
    "kind=ship" "mode=local-only" "harness=$3"
  printf '%s\n' "$4" > "$d/state/$2.status"
  printf '%s\n' "$d"
}

run_crew_state() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" "$CREW_STATE" "$2"
}

test_agy_local_only_done_latches_head_without_switch() {
  local d sha out
  d=$(setup_local_only_case agy-done agydone agy 'done: ready in branch fm/agydone')
  sha=$(git -C "$d/wt" rev-parse HEAD)
  out=$(run_crew_state "$d" agydone)
  assert_contains "$out" "state: done" "a proven agy local-only done must read done without config/done-head-latch"
  assert_contains "$out" "source: status-log" "the done verdict comes from the status log"
  assert_contains "$out" "harness state unavailable (unknown agy-regex)" \
    "the agy pane must still be named unverified"
  [ "$(grep '^local_done_head=' "$d/state/agydone.meta")" = "local_done_head=$sha" ] \
    || fail "a proven agy local-only done must latch its head: $(cat "$d/state/agydone.meta")"
  FM_STATE_OVERRIDE="$d/state" FM_ROOT_OVERRIDE="$d" bash -c \
    '. "$1/bin/fm-dod-lib.sh"; [ "$(fm_dod_local_done_head "$2")" = "$3" ]' \
    _ "$ROOT" "$d/state/agydone.meta" "$sha" \
    || fail "the latched head must be the one the landing guard reads"
  pass "a proven agy local-only done reads done and latches its head without config/done-head-latch"
}

test_agy_dirty_worktree_after_done_stays_unknown() {
  local d sha out
  d=$(setup_local_only_case agy-dirty agydirty agy 'done: ready in branch fm/agydirty')
  sha=$(git -C "$d/wt" rev-parse HEAD)
  printf 'edit in progress\n' > "$d/wt/new-file.txt"
  out=$(run_crew_state "$d" agydirty)
  assert_contains "$out" "state: unknown" "a dirty agy tree after done: must not read done"
  assert_contains "$out" "source: pane" "a dirty agy tree keeps the pane source"
  assert_contains "$out" "work resumed after done" "a dirty agy tree names the resumed work"
  ! grep -q '^local_done_head=' "$d/state/agydirty.meta" \
    || fail "a dirty agy tree must not latch a head"

  rm -f "$d/wt/new-file.txt"
  out=$(run_crew_state "$d" agydirty)
  assert_contains "$out" "state: done" "a clean agy tree with done: last reads done"
  [ "$(grep '^local_done_head=' "$d/state/agydirty.meta")" = "local_done_head=$sha" ] \
    || fail "a clean agy tree must latch its head: $(cat "$d/state/agydirty.meta")"
  pass "a dirty agy tree does not latch and cleaning it latches"
}

test_agy_later_status_line_after_done_stays_unknown() {
  local d out
  d=$(setup_local_only_case agy-newer agynewer agy 'done: ready in branch fm/agynewer')
  printf 'picking the review notes back up\n' >> "$d/state/agynewer.status"
  out=$(run_crew_state "$d" agynewer)
  assert_contains "$out" "state: unknown" "an agy status line newer than done: must not read done"
  assert_contains "$out" "source: pane" "a newer agy status line keeps the pane source"
  assert_contains "$out" "work resumed after done" "a newer agy status line names the resumed work"
  ! grep -q '^local_done_head=' "$d/state/agynewer.meta" \
    || fail "a newer agy status line must not latch a head"
  pass "an agy worker with a later status line stays unknown and latches nothing"
}

test_agy_unproven_done_stays_unknown() {
  local d out
  d=$(setup_local_only_case agy-unproven agyunproven agy 'done: ready in branch fm/agyunproven')
  make_repo_on_branch "$d/proj" main
  fm_write_meta "$d/state/agyunproven.meta" "window=fm:fm-agyunproven" "worktree=$d/wt" \
    "project=$d/proj" "kind=ship" "mode=local-only" "harness=agy"
  out=$(run_crew_state "$d" agyunproven)
  assert_contains "$out" "state: unknown" "an unproven agy done must not read done"
  assert_contains "$out" "source: pane" "an unproven agy done keeps the pane source"
  assert_contains "$out" "done claim refused: named head" "the refusal reason is named"
  ! grep -q '^local_done_head=' "$d/state/agyunproven.meta" \
    || fail "an unproven agy done must not latch a head"
  pass "an unproven agy done stays unknown and names the refusal"
}

test_agy_direct_pr_done_stays_unknown() {
  local d out
  d=$(setup_local_only_case agy-pr agypr agy 'done: ready in branch fm/agypr')
  fm_write_meta "$d/state/agypr.meta" "window=fm:fm-agypr" "worktree=$d/wt" "project=$d/wt" \
    "kind=ship" "mode=direct-PR" "harness=agy"
  out=$(run_crew_state "$d" agypr)
  assert_contains "$out" "state: unknown" "an agy direct-PR done must keep the unknown pane reading"
  assert_contains "$out" "source: pane" "an agy direct-PR done keeps the pane source"
  assert_not_contains "$out" "done claim refused" "an agy direct-PR done is not judged by the gate"
  assert_not_contains "$out" "work resumed after done" "an agy direct-PR done is not judged at all"
  ! grep -q '^local_done_head=' "$d/state/agypr.meta" \
    || fail "an agy direct-PR done must not latch a head"
  pass "an agy ship outside local-only mode keeps the unknown pane reading"
}

test_codex_behaviour_unchanged() {
  local d sha out
  d=$(setup_local_only_case codex-off codexoff codex 'done: ready in branch fm/codexoff')
  sha=$(git -C "$d/wt" rev-parse HEAD)
  out=$(run_crew_state "$d" codexoff)
  assert_contains "$out" "state: unknown" "without config/done-head-latch a Codex done stays unknown"
  assert_contains "$out" "source: pane" "without the switch the pane source is kept"
  assert_not_contains "$out" "done claim refused" "without the switch the done claim is not judged"
  ! grep -q '^local_done_head=' "$d/state/codexoff.meta" \
    || fail "without the switch no head may be latched"

  : > "$d/config/done-head-latch"
  out=$(run_crew_state "$d" codexoff)
  assert_contains "$out" "state: done" "with config/done-head-latch a proven Codex done reads done"
  assert_contains "$out" "source: status-log" "the Codex done verdict comes from the status log"
  assert_contains "$out" "harness state unavailable (unknown codex-unverified)" \
    "the Codex pane must still be named unverified"
  [ "$(grep '^local_done_head=' "$d/state/codexoff.meta")" = "local_done_head=$sha" ] \
    || fail "with the switch a proven Codex done must latch its head: $(cat "$d/state/codexoff.meta")"
  pass "Codex opt-in behaviour is unchanged"
}

test_agy_local_only_done_latches_head_without_switch
test_agy_dirty_worktree_after_done_stays_unknown
test_agy_later_status_line_after_done_stays_unknown
test_agy_unproven_done_stays_unknown
test_agy_direct_pr_done_stays_unknown
test_codex_behaviour_unchanged

echo "all fm-agy-done-latch tests passed"
