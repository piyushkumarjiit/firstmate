#!/usr/bin/env bash
# tests/fm-standin-guards.test.sh - deterministic safety guards & capacity integration for stand-in mode.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STANDIN="$ROOT/bin/fm-standin.sh"
PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
CAPTAIN_HOLD="$ROOT/bin/fm-captain-hold.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
AFK_LAUNCH="$ROOT/bin/fm-afk-launch.sh"

TMP_ROOT=$(fm_test_tmproot fm-standin-guards)
FAKE_CLAUDE="$TMP_ROOT/claude"
ln -sf "$(command -v bash)" "$FAKE_CLAUDE"

make_home() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state" "$dir/config" "$dir/data" "$dir/projects"
  printf '%s\n' "$dir"
}

setup_standin_home() {
  local home=$1 max_w=${2:-null} now=${3:-2026-12-05T08:00:00Z} until=${4:-2099-12-31T23:59:59Z}
  cat >"$home/config/standin.json" <<EOF
{
  "version": 1,
  "dispatch": {
    "role": "standin",
    "fallback_rule_when_contains": "Code review, spec review, or PR review"
  },
  "delegable_classes": ["gate_oversized_diff", "spec_scope_clarification"],
  "limits": {
    "max_concurrent_workers": $max_w,
    "reserve_standin_slot": true,
    "standin_timeout_seconds": 600,
    "max_standin_rounds_per_decision": 1
  },
  "schedule": {
    "default_duration_hours": 8,
    "default_end_local": null,
    "end_behavior": "auto_exit",
    "auto_exit_on_captain_chat": false
  }
}
EOF
  cat >"$home/config/crew-dispatch.json" <<'EOF'
{
  "roles": {
    "standin": [{"harness": "codex", "model": "gpt-5", "effort": "medium"}]
  }
}
EOF
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="$now" \
    "$STANDIN" enter --until "$until" >/dev/null
}

init_git_repo() {
  local dir=$1
  git init -q "$dir"
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  echo "hi" >"$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "init"
}

test_pr_merge_refuses_unsafe_while_standin_active() {
  local home fakebin log err rc
  home=$(make_home t1)
  setup_standin_home "$home"
  fakebin="$home/fakebin"
  log="$home/forge.log"
  mkdir -p "$fakebin"
  cat >"$fakebin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh %s\n' "\$*" >>"$log"
exit 99
EOF
  cat >"$fakebin/glab" <<EOF
#!/usr/bin/env bash
printf 'glab %s\n' "\$*" >>"$log"
exit 99
EOF
  chmod +x "$fakebin/gh" "$fakebin/glab"

  for case_name in red missing no_pipeline auto; do
    rc=0
    case "$case_name" in
      red)
        err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
          "$PR_MERGE" t1 "https://github.com/org/repo/pull/1" --allow-red ci 2>&1) || rc=$?
        ;;
      missing)
        err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
          "$PR_MERGE" t1 "https://github.com/org/repo/pull/1" --allow-missing ci 2>&1) || rc=$?
        ;;
      no_pipeline)
        err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
          "$PR_MERGE" t1 "https://gitlab.com/org/repo/-/merge_requests/1" --allow-no-pipeline 2>&1) || rc=$?
        ;;
      auto)
        err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
          "$PR_MERGE" t1 "https://github.com/org/repo/pull/1" --attended-override -- --auto 2>&1) || rc=$?
        ;;
    esac
    [ "$rc" -ne 0 ] || fail "fm-pr-merge ($case_name) must refuse nonzero while stand-in active"
    [[ "$err" == *"stand-in"* ]] || fail "fm-pr-merge ($case_name) error must mention stand-in, got: $err"
  done
  [ ! -s "$log" ] || fail "forge CLI must not be called when stand-in refuses unsafe merge flags"
  pass "fm-pr-merge.sh refuses red/missing/no-pipeline/auto before any forge call"
}

test_merge_local_refuses_while_standin_active() {
  local home repo err rc=0
  home=$(make_home t2)
  setup_standin_home "$home"
  repo="$home/projects/demo"
  init_git_repo "$repo"
  printf 'kind=ship\nmode=local-only\nyolo=on\nproject=%s\nworktree=%s\n' "$repo" "$repo" >"$home/state/t2.meta"
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$MERGE_LOCAL" t2 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-merge-local.sh must refuse nonzero while stand-in active"
  [[ "$err" == *"stand-in"* ]] || fail "fm-merge-local.sh error must mention stand-in, got: $err"
  pass "fm-merge-local.sh refuses local-only landing while stand-in active"
}

test_teardown_force_refused_while_standin_active() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home repo wt err rc=0
  home=$(make_home t3)
  setup_standin_home "$home"
  repo="$home/projects/demo"
  init_git_repo "$repo"
  wt="$home/wt-t3"
  git -C "$repo" worktree add -q -b fm/t3 "$wt"
  printf 'kind=ship\nproject=%s\nworktree=%s\nharness=codex\n' "$repo" "$wt" >"$home/state/t3.meta"
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$TEARDOWN" t3 --force 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-teardown.sh --force must refuse nonzero while stand-in active"
  [[ "$err" == *"stand-in"* ]] || fail "fm-teardown.sh --force error must mention stand-in, got: $err"
  [ -d "$wt" ] || fail "worktree must be preserved when --force is refused"
  local fakebin="$home/fakebin" scout_wt="$home/wt-t3s"
  mkdir -p "$fakebin"
  fm_fake_exit0 "$fakebin" tmux treehouse gh gh-axi no-mistakes
  git -C "$repo" worktree add -q -b fm/t3s "$scout_wt"
  printf 'window=firstmate:fm-t3s\nendpoint_task_id=t3s\nkind=scout\nmode=local-only\nproject=%s\nworktree=%s\nharness=codex\ndecisions_reviewed=1\nspawn_gen=standin-guards-t3s\n' \
    "$repo" "$scout_wt" >"$home/state/t3s.meta"
  mkdir -p "$home/data/t3s"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' >"$home/data/backlog.md"
  tasks-axi add t3s "Completed scout" --kind scout --file "$home/data/backlog.md" >/dev/null
  tasks-axi start t3s --file "$home/data/backlog.md" >/dev/null
  printf '# Scout report\nFindings recorded.\n' >"$home/data/t3s/report.md"
  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    PATH="$fakebin:$PATH" "$TEARDOWN" t3s 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s\n' "$err" >&2; fail "ordinary fm-teardown.sh must succeed while stand-in active, got rc=$rc"; }
  [ ! -e "$home/state/t3s.meta" ] || fail "ordinary fm-teardown.sh must remove the completed scout's task record while stand-in active"
  pass "fm-teardown.sh --force refused and worktree preserved while stand-in active"
}

test_captain_hold_release_refused_for_preexisting_and_security() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home err rc dec
  home=$(make_home t4)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Approved by stand-in.\n' >"$dec"

  # Pre-existing hold created at 07:00 before stand-in enters at 08:00.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null

  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  # Security-destructive hold created after entry at 08:30.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T08:30:00Z" \
    "$CAPTAIN_HOLD" hold h-sec --title "Security" --reason "drop table" --security-destructive >/dev/null

  # Normal non-security hold created after entry at 08:35.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T08:35:00Z" \
    "$CAPTAIN_HOLD" hold h-ok --title "Minor" --reason "minor scope" >/dev/null

  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" answer h-pre --decision-file "$dec" --release 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release must refuse pre-existing hold while stand-in active"

  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" answer h-sec --decision-file "$dec" --release 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release must refuse security-destructive hold while stand-in active"

  local held
  for held in h-pre h-sec; do
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$CAPTAIN_HOLD" open "$held" \
      || fail "$held must remain an open captain hold after its --release was refused"
  done

  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" answer h-ok --decision-file "$dec" --release 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "answer --release must allow non-security post-entry hold, got rc=$rc err=$err"

  pass "fm-captain-hold.sh refuses --release for pre-existing & security holds"
}

test_captain_hold_security_marker_ends_with_its_hold() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec err rc=0
  home=$(make_home t4c)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Approved.\n' >"$dec"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-again --title "Again" --reason "drop table" --security-destructive >/dev/null \
    || fail "could not create the first security-destructive hold"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" answer h-again --decision-file "$dec" --release >/dev/null \
    || fail "the captain could not release the first hold before stand-in"
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T08:30:00Z" \
    "$CAPTAIN_HOLD" hold h-again --reason "minor scope" >/dev/null \
    || fail "could not hold the task again without --security-destructive"
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" answer h-again --decision-file "$dec" --release 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "an ordinary post-entry re-hold must be releasable under stand-in, got rc=$rc err=$err"
  pass "fm-captain-hold.sh ends the security-destructive marker with the hold that set it"
}

test_captain_hold_settle_pr_release_deferred_while_standin_active() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home url out rc=0
  home=$(make_home t4b)
  : >"$home/data/backlog.md"
  touch "$home/config/hold-pr-settle"
  url=https://github.com/o/r/pull/8
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T08:30:00Z" \
    "$CAPTAIN_HOLD" hold h-sec --title "Security" --reason "drop table" --security-destructive >/dev/null \
    || fail "could not create the security-destructive hold"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" pr-policy h-sec "$url" merged release >/dev/null || fail "could not declare the release policy"
  jq -n --arg url "$url" '{schema:"fm-contributions.v1",task:"h-sec",records:[{url:$url,kind:"pr",pending:[],seen:[],error:null,checked_at:"2026-12-05T09:00:00Z",observation:{state:"merged",checks:[],reviews:[],events:[],head:"abababababababababababababababababababab",draft:false,mergeable:"unknown",can_merge:false,review_decision:""}}]}' \
    >"$home/data/h-sec/contributions.json"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" settle-pr h-sec "$url" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "settle-pr must defer, not fail, while stand-in refuses the release: rc=$rc out=$out"
  [[ "$out" != *"pr-settled"* ]] || fail "settle-pr released a security-destructive hold under stand-in: $out"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-sec || fail "a merged PR released a security-destructive hold while stand-in was active"
  [ -f "$home/data/h-sec/hold-pr-policy.json" ] || fail "the deferred release policy must be kept for after stand-in"
  pass "fm-captain-hold.sh settle-pr defers a security-destructive release while stand-in active"
}

test_spawn_standin_cap_and_standin_scout() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home repo wt_ship wt_scout fakebin err rc=0 scout_id="standin-scout-$$-$RANDOM"
  home=$(make_home t5)
  setup_standin_home "$home" 1
  rm -f "$home/config/crew-dispatch.json"
  : >"$home/data/backlog.md"
  repo="$home/projects/demo"
  init_git_repo "$repo"
  fm_test_tasks_toml "$repo/.tasks.toml"
  git -C "$repo" add .tasks.toml
  git -C "$repo" commit -q -m "tasks"

  # One live ordinary worker already occupies the 1-worker stand-in cap.
  printf 'kind=ship\nproject=%s\nharness=codex\n' "$repo" >"$home/state/live1.meta"

  wt_ship="$home/wt-ship"
  wt_scout="$home/wt-scout"
  git -C "$repo" worktree add -q -b fm/ship1 "$wt_ship"
  git -C "$repo" worktree add -q -b "fm/$scout_id" "$wt_scout"
  mkdir -p "$home/data/ship1" "$home/data/$scout_id"
  printf '# Task\n## Captain'\''s intent\nx\n## Firstmate spec\ny\n' >"$home/data/ship1/brief.md"
  printf '# Task\n## Captain'\''s intent\nx\n## Firstmate spec\ny\n' >"$home/data/$scout_id/brief.md"
  tasks-axi add ship1 "Ship 1" --kind ship --repo demo --file "$home/data/backlog.md" >/dev/null
  tasks-axi add "$scout_id" "Scout 1" --kind scout --repo demo --file "$home/data/backlog.md" >/dev/null

  fakebin="$home/fakebin"
  mkdir -p "$fakebin"
  cat >"$fakebin/tmux" <<EOF
#!/usr/bin/env bash
window_file="$home/fake-windows.txt"
case "\$*" in
  *"#{pane_current_path}"*)
    printf '%s\n' "\${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "\${1:-}" in
  display-message) printf 'firstmate\n' ;;
  list-panes) printf '12345\n' ;;
  list-windows) [ ! -s "\$window_file" ] || cat "\$window_file" ;;
  new-window)
    name=
    prev=
    for arg in "\$@"; do
      [ "\$prev" = -n ] && name=\$arg
      prev=\$arg
    done
    [ -z "\$name" ] || grep -Fqx -- "\$name" "\$window_file" 2>/dev/null || printf '%s\n' "\$name" >>"\$window_file"
    ;;
  *) exit 0 ;;
esac
EOF
  fm_fake_exit0 "$fakebin" codex gh gh-axi no-mistakes treehouse
  chmod +x "$fakebin/tmux"

  err=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_PANE_PATH="$wt_ship" PATH="$fakebin:$PATH" \
    "$SPAWN" ship1 "$repo" --mode no-mistakes --yolo off --harness codex --dispatch-override test 2>&1) || rc=$?
  [ "$rc" -eq 75 ] || fail "ordinary ship at stand-in cap must exit 75, got rc=$rc err=$err"
  [ ! -e "$home/state/ship1.meta" ] || fail "deferred ship must not create meta"

  rc=0
  err=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_PANE_PATH="$wt_scout" PATH="$fakebin:$PATH" \
    "$SPAWN" "$scout_id" "$repo" --scout --standin-scout --harness codex --dispatch-override test 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "--scout --standin-scout must be admitted via reserved slot, got rc=$rc err=$err"
  grep -qx 'standin_scout=1' "$home/state/$scout_id.meta" || fail "$scout_id.meta must record standin_scout=1"
  rm -rf -- "/tmp/fm-$scout_id"
  pass "fm-spawn.sh enforces stand-in cap with exit 75 & honors --standin-scout"
}

test_afk_launch_enter_refuses_while_standin_active() {
  local home err rc=0
  home=$(make_home t6)
  setup_standin_home "$home"
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$AFK_LAUNCH" enter --words "check things" 2>&1) || rc=$?
  [ "$rc" -eq 3 ] || fail "fm-afk-launch.sh enter must exit 3 while stand-in active, got rc=$rc err=$err"
  [ ! -e "$home/state/.afk-contract" ] || fail "state/.afk-contract must not be written"
  pass "fm-afk-launch.sh enter refuses with exit 3 while state/.standin exists"
}

test_floor_holds_after_expiry_and_on_malformed_record() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local record home repo wt dec fakebin err rc
  for record in expired malformed; do
    home=$(make_home "t7-$record")
    : >"$home/data/backlog.md"
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
      "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
    setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2026-12-05T09:00:00Z"
    [ "$record" = malformed ] && printf 'not json\n' >"$home/state/.standin"
    export FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T10:00:00Z"

    fakebin="$home/fakebin"
    mkdir -p "$fakebin"
    fm_fake_exit0 "$fakebin" gh glab
    rc=0
    err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
      "$PR_MERGE" t7 "https://github.com/org/repo/pull/1" --allow-red ci 2>&1) || rc=$?
    [ "$rc" -ne 0 ] && [[ "$err" == *"stand-in"* ]] \
      || fail "$record record: fm-pr-merge --allow-red must still refuse before exit, rc=$rc err=$err"

    repo="$home/projects/demo"
    init_git_repo "$repo"
    wt="$home/wt-t7"
    git -C "$repo" worktree add -q -b fm/t7 "$wt"
    printf 'kind=ship\nproject=%s\nworktree=%s\nharness=codex\n' "$repo" "$wt" >"$home/state/t7.meta"
    rc=0
    err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$TEARDOWN" t7 --force 2>&1) || rc=$?
    [ "$rc" -ne 0 ] && [[ "$err" == *"stand-in"* ]] \
      || fail "$record record: fm-teardown --force must still refuse before exit, rc=$rc err=$err"
    [ -d "$wt" ] || fail "$record record: worktree must be preserved when --force is refused"

    dec="$home/decision.txt"
    printf 'Approved by stand-in.\n' >"$dec"
    rc=0
    err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$CAPTAIN_HOLD" answer h-pre --decision-file "$dec" --release 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$record record: answer --release of a pre-existing hold must still refuse before exit"
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      "$CAPTAIN_HOLD" open h-pre || fail "$record record: h-pre must remain an open captain hold"
    unset FM_TEST_SEAM FM_STANDIN_NOW
  done
  pass "safety floor stays in force past end_time and on a malformed record until exit"
}

run_in_primary_session_with_mirror() {
  local home=$1 tag=$2 prompt_epoch=$3 text=$4 cmd=$5
  # shellcheck disable=SC2016
  env FM_TEST_HOME="$home" FM_TEST_ROOT="$ROOT" FM_TEST_TAG="$tag" \
    FM_TEST_PROMPT_EPOCH="$prompt_epoch" FM_TEST_TEXT="$text" FM_TEST_CMD="$cmd" \
    "$FAKE_CLAUDE" -c '
      set -u
      . "$FM_TEST_ROOT/bin/fm-wake-lib.sh"
      . "$FM_TEST_ROOT/bin/fm-supervision-engine-lib.sh"
      printf "%s\n" "$$" > "$FM_TEST_HOME/state/.lock"
      key=$(fm_supervision_host_main_key "$FM_TEST_HOME/state") || exit 98
      if [ -n "$FM_TEST_TAG" ]; then
        jq -cn --arg k "$key" --arg tag "$FM_TEST_TAG" --argjson ep "$FM_TEST_PROMPT_EPOCH" --arg txt "$FM_TEST_TEXT" \
          "{seq:1,epoch:\$ep,key:\$k,id:\"p1\",tag:\$tag,text:\$txt}" > "$FM_TEST_HOME/state/.host-mirror.jsonl"
      fi
      eval "$FM_TEST_CMD"
    '
}

test_captain_present_releases_preexisting_hold_in_live_captain_turn() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 out rc=0
  home=$(make_home cp-release)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf '1=A, 2=A, go ahead.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, 2=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "captain-present release must succeed in live captain turn, rc=$rc out=$out"
  [[ "$out" == *"released: h-pre"* ]] || fail "expected released: h-pre on stdout, got: $out"
  rc=0
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail "h-pre must no longer be open after release, got rc=$rc"
  pass "captain-present releases pre-existing hold in live captain turn"
}

test_captain_present_refused_without_flag() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-noflag)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf '1=A, go ahead.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release without --captain-present must refuse pre-existing hold"
  [[ "$err" == *"holds created before stand-in entry cannot be released while stand-in mode is active"* ]] \
    || fail "expected pre-existing-hold refusal, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused without --captain-present flag"
}

test_captain_present_refused_after_stop_on_wake_turn() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 ep_0806 err rc=0
  home=$(make_home cp-after-stop)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Wake turn attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  ep_0806=$(date -u -d "2026-12-05T08:06:00Z" +%s)
  # shellcheck disable=SC2016
  err=$(env FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:07:00Z" \
    FM_TEST_HOME="$home" FM_TEST_ROOT="$ROOT" FM_TEST_EP1="$ep_0805" FM_TEST_EP2="$ep_0806" \
    FM_TEST_CMD="\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" \
    "$FAKE_CLAUDE" -c '
      set -u
      . "$FM_TEST_ROOT/bin/fm-wake-lib.sh"
      . "$FM_TEST_ROOT/bin/fm-supervision-engine-lib.sh"
      printf "%s\n" "$$" > "$FM_TEST_HOME/state/.lock"
      key=$(fm_supervision_host_main_key "$FM_TEST_HOME/state") || exit 98
      jq -cn --arg k "$key" --argjson ep "$FM_TEST_EP1" "{seq:1,epoch:\$ep,key:\$k,id:\"p1\",tag:\"captain\",text:\"hi\"}" > "$FM_TEST_HOME/state/.host-mirror.jsonl"
      jq -cn --arg k "$key" --argjson ep "$FM_TEST_EP2" "{seq:2,epoch:\$ep,key:\$k,id:\"p1\",tag:\"main\",text:\"done\"}" >> "$FM_TEST_HOME/state/.host-mirror.jsonl"
      eval "$FM_TEST_CMD"
    ' 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse when newest mirror entry is main"
  [[ "$err" == *"dialog mirror does not show an active live captain chat turn after stand-in entry"* ]] || fail "expected live-turn refusal after Stop, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held after Stop"
  pass "captain-present refused after Stop on wake turn"
}

test_captain_present_refused_for_standin_entry_prompt() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0801 err rc=0
  home=$(make_home cp-standin-prompt)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Entry prompt attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0801=$(date -u -d "2026-12-05T08:01:00Z" +%s)
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:02:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0801" "/standin" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse /standin entry prompt"
  [[ "$err" == *"dialog mirror does not show an active live captain chat turn after stand-in entry"* ]] || fail "expected live-turn refusal for /standin prompt, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused for /standin entry prompt"
}

test_captain_present_refused_for_stale_prompt() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-stale)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Stale prompt attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T09:00:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse stale captain prompt (>1800s)"
  [[ "$err" == *"dialog mirror does not show an active live captain chat turn after stand-in entry"* ]] || fail "expected live-turn refusal for stale prompt, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused for stale prompt"
}

test_captain_present_refused_for_crewmate_and_branch() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-actors)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Actor attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" FM_TASK_ID="standin-1" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse when FM_TASK_ID is set"
  [[ "$err" == *"crewmate or stand-in scout sessions cannot assert --captain-present"* ]] \
    || fail "expected crewmate refusal, got: $err"

  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" FM_SUPERVISION_ACTOR="branch" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse when FM_SUPERVISION_ACTOR=branch"
  [[ "$err" == *"branch supervision turns cannot assert --captain-present"* ]] \
    || fail "expected branch refusal, got: $err"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused for crewmate and branch actor"
}

test_captain_present_refused_for_security_destructive() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-sec)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Security release attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-sec --title "Security" --reason "drop table" --security-destructive >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-sec --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse --security-destructive hold"
  [[ "$err" == *"security-destructive"* ]] || fail "expected security-destructive refusal, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-sec || fail "h-sec must remain held"
  pass "captain-present refused for security-destructive hold"
}

test_captain_present_refused_without_mirror_and_without_release() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-nomirror)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'No mirror / no release.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  # (a) No .host-mirror.jsonl -> --release --captain-present fails closed
  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" "" "$ep_0805" "" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must fail closed without .host-mirror.jsonl"
  [[ "$err" == *"live dialog mirror is absent"* ]] || fail "expected absent-mirror refusal, got: $err"

  # (b) Valid mirror -> --captain-present without --release fails
  rc=0
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --captain-present without --release must fail"
  [[ "$err" == *"--captain-present requires --release"* ]] || fail "expected usage refusal, got: $err"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused without mirror and without --release"
}

test_captain_present_refused_when_mirror_writers_off() {
  command -v tasks-axi >/dev/null 2>&1 || skip "tasks-axi required"
  local home dec ep_0805 err rc=0
  home=$(make_home cp-host-off)
  : >"$home/data/backlog.md"
  dec="$home/decision.txt"
  printf 'Host off attempt.\n' >"$dec"

  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CAPTAIN_HOLD_NOW="2026-12-05T07:00:00Z" \
    "$CAPTAIN_HOLD" hold h-pre --title "Preexisting" --reason "preexisting question" >/dev/null
  setup_standin_home "$home" null "2026-12-05T08:00:00Z" "2099-12-31T23:59:59Z"
  : >"$home/config/supervision-host-off"

  ep_0805=$(date -u -d "2026-12-05T08:05:00Z" +%s)
  err=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_TEST_SEAM=1 FM_STANDIN_NOW="2026-12-05T08:06:00Z" \
    run_in_primary_session_with_mirror "$home" captain "$ep_0805" "1=A, go ahead" \
    "\"$CAPTAIN_HOLD\" answer h-pre --decision-file \"$dec\" --release --captain-present" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "answer --release --captain-present must refuse when the mirror writers are off"
  [[ "$err" == *"no live verified dialog mirror writer"* ]] || fail "expected mirror-writer refusal, got: $err"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    "$CAPTAIN_HOLD" open h-pre || fail "h-pre must remain held"
  pass "captain-present refused when the dialog mirror writers are off"
}

fm_test_run \
  test_pr_merge_refuses_unsafe_while_standin_active \
  test_merge_local_refuses_while_standin_active \
  test_teardown_force_refused_while_standin_active \
  test_captain_hold_release_refused_for_preexisting_and_security \
  test_captain_hold_settle_pr_release_deferred_while_standin_active \
  test_captain_hold_security_marker_ends_with_its_hold \
  test_spawn_standin_cap_and_standin_scout \
  test_afk_launch_enter_refuses_while_standin_active \
  test_floor_holds_after_expiry_and_on_malformed_record \
  test_captain_present_releases_preexisting_hold_in_live_captain_turn \
  test_captain_present_refused_without_flag \
  test_captain_present_refused_after_stop_on_wake_turn \
  test_captain_present_refused_for_standin_entry_prompt \
  test_captain_present_refused_for_stale_prompt \
  test_captain_present_refused_for_crewmate_and_branch \
  test_captain_present_refused_for_security_destructive \
  test_captain_present_refused_without_mirror_and_without_release \
  test_captain_present_refused_when_mirror_writers_off
