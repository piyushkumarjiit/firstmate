#!/usr/bin/env bash
# tests/fm-herdr-labels.test.sh - opt-in Herdr space names, pane labels, and
# fm_line metadata via bin/fm-herdr-labels.sh against a scripted `herdr` CLI
# and fake backlog command, plus one real watcher poll.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$(dirname "${BASH_SOURCE[0]}")/herdr-test-safety.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }

herdr_forget_inherited_pane

TMP_ROOT=$(fm_test_tmproot fm-herdr-labels)
TOKEN_A='AbCdEfGhIjKlMnOpQrStUv'
TOKEN_B='ZyXwVuTsRqPoNmLkJiHgFe'

make_fake_bins() { # <dir> -> fakebin
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
{
  printf 'herdr'
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$FAKE_HERDR_LOG"
if [ -n "${FAKE_HERDR_HANG:-}" ]; then
  sleep "$FAKE_HERDR_HANG"
fi
case "$1 ${2:-}" in
  "workspace list")
    if [ -n "${FAKE_HERDR_WS_LIST_HANG:-}" ]; then
      sleep "$FAKE_HERDR_WS_LIST_HANG"
      printf 'herdr-done\x1fworkspace\x1flist\n' >> "$FAKE_HERDR_LOG"
    fi
    [ -z "${FAKE_WS_FAIL:-}" ] || exit 1
    cat "$FAKE_DIR/workspaces.json"
    ;;
  "tab list")
    [ -z "${FAKE_TAB_FAIL:-}" ] || exit 1
    cat "$FAKE_DIR/tabs.json"
    ;;
  "pane list")
    [ -z "${FAKE_PANE_FAIL:-}" ] || exit 1
    cat "$FAKE_DIR/panes.json"
    ;;
  "pane get")
    printf '{"result":{"pane":{"pane_id":"%s","tab_id":"w2:t2","workspace_id":"w2","agent_status":"working"}}}\n' "${3:-w2:p2}"
    ;;
  "status --json")
    printf '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}\n'
    ;;
  "workspace rename"|"workspace report-metadata"|"pane rename")
    ;;
  *) exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/fake-tasks" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_BACKLOG_FAIL:-}" ] || exit 1
cat "$FAKE_DIR/backlog.toon"
SH
  cat > "$fakebin/fm-deliver.sh" <<'SH'
#!/usr/bin/env bash
sleep 30
SH
  chmod +x "$fakebin/herdr" "$fakebin/fake-tasks" "$fakebin/fm-deliver.sh"
  printf '%s\n' "$fakebin"
}

new_home() {
  FAKE_DIR="$TMP_ROOT/$1"
  HOME_DIR="$FAKE_DIR/home"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data"
  FAKEBIN=$(make_fake_bins "$FAKE_DIR")
  FAKE_HERDR_LOG="$FAKE_DIR/herdr.log"
  : > "$FAKE_HERDR_LOG"
  printf '{"result":{"workspaces":[]}}\n' > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"tabs":[]}}\n' > "$FAKE_DIR/tabs.json"
  printf '{"result":{"panes":[]}}\n' > "$FAKE_DIR/panes.json"
  printf 'count: 0 of 0 total\ntasks[0]{id,state,kind,repo,title,hold_kind,hold_until,held}:\n' > "$FAKE_DIR/backlog.toon"
}

add_task() { # <id> <kind> <project-path> <workspace> [<status line> [<model>]]
  local id=$1 kind=$2 proj=$3 ws=$4 status=${5:-} model=${6:-gemini-4-hydrogen-medium}
  printf 'window=s1:%s:p2\nproject=%s\nkind=%s\nbackend=herdr\nmodel=%s\nherdr_session=s1\nherdr_workspace_id=%s\nherdr_tab_id=%s:t2\nherdr_pane_id=%s:p2\n' \
    "$ws" "$proj" "$kind" "$model" "$ws" "$ws" "$ws" > "$HOME_DIR/state/$id.meta"
  [ -z "$status" ] || printf '%s\n' "$status" > "$HOME_DIR/state/$id.status"
}

add_v2_journal() { # <id> <workspace> [<token>]
  local tok=${3:-$TOKEN_A}
  printf 'version=2\ntask_id=%s\nprojection_id=%s\nhome=%s\nsession=s1\nworkspace_id=%s\ntab_id=%s:t2\npane_id=%s:p2\nparent_workspace_id=w1\nparent_label=firstmate\nworkspace_label=└ %s · p:%s\ntask_label=fm-%s\n' \
    "$1" "$tok" "$HOME_DIR" "$2" "$2" "$2" "$1" "$tok" "$1" > "$HOME_DIR/state/$1.herdr-presentation"
}

labels() {
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    PATH="$FAKEBIN:$PATH" FAKE_DIR="$FAKE_DIR" FAKE_HERDR_LOG="$FAKE_HERDR_LOG" \
    FM_HERDR_LABELS_TASKS_BIN="$FAKEBIN/fake-tasks" \
    "$ROOT/bin/fm-herdr-labels.sh" "$@"
}

calls() {
  tr '\037' ' ' < "$FAKE_HERDR_LOG"
}

writes() {
  grep -a -E "^herdr"$'\x1f'"(workspace|pane)"$'\x1f'"(rename|report-metadata)" "$FAKE_HERDR_LOG" | tr '\037' ' ' || true
}

test_setting_absent_or_off_makes_no_herdr_call() {
  new_home off
  add_task t1 ship /p/app w2 'working: go'
  labels sync || fail "sync with absent setting failed"
  [ ! -s "$FAKE_HERDR_LOG" ] || fail "absent setting called herdr: $(calls)"
  printf 'off\n' > "$HOME_DIR/config/herdr-labels"
  labels sync || fail "sync with off setting failed"
  [ ! -s "$FAKE_HERDR_LOG" ] || fail "off setting called herdr: $(calls)"
  pass "absent or off setting makes no Herdr call"
}

test_nine_state_rules() {
  local deliver_pid
  new_home states
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  # 1. YOU (captain hold), 2. VERIFY (live deliver), 3. STUCK (blocked),
  # 4. READY (scout done), 5. WAIT (needs-decision), 6. READY (ship done),
  # 7. STUCK (missing pane), 8. WORK (pane working), 9. IDLE (pane idle)
  add_task s-you ship /p/app w2 'working: go'
  add_task s-ver ship /p/app w3 'working: go'
  add_task s-stk ship /p/app w4 'blocked: stuck'
  add_task s-sct scout /p/app w5 'done: report ready'
  add_task s-wai ship /p/app w6 'needs-decision [key=k1]: pick'
  add_task s-rdy ship /p/app w7 'done: pushed abc123 checks green'
  add_task s-mis ship /p/app w8 'working: go'
  add_task s-wrk ship /p/app w9 'working: go'
  add_task s-idl ship /p/app w10 'working: go'
  cat > "$FAKE_DIR/backlog.toon" <<'EOF'
count: 9 of 9 total
tasks[9]{id,state,kind,repo,title,hold_kind,hold_until,held}:
  s-you,in_flight,ship,app,"task you",captain,"-",yes
  s-ver,in_flight,ship,app,"task ver","-","-",no
  s-stk,in_flight,ship,app,"task stk","-","-",no
  s-sct,in_flight,scout,app,"task sct","-","-",no
  s-wai,in_flight,ship,app,"task wai","-","-",no
  s-rdy,in_flight,ship,app,"task rdy","-","-",no
  s-mis,in_flight,ship,app,"task mis","-","-",no
  s-wrk,in_flight,ship,app,"task wrk","-","-",no
  s-idl,in_flight,ship,app,"task idl","-","-",no
EOF
  cat > "$FAKE_DIR/panes.json" <<'EOF'
{"result":{"panes":[
  {"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"},
  {"pane_id":"w3:p2","workspace_id":"w3","agent_status":"idle"},
  {"pane_id":"w4:p2","workspace_id":"w4","agent_status":"idle"},
  {"pane_id":"w5:p2","workspace_id":"w5","agent_status":"idle"},
  {"pane_id":"w6:p2","workspace_id":"w6","agent_status":"idle"},
  {"pane_id":"w7:p2","workspace_id":"w7","agent_status":"idle"},
  {"pane_id":"w9:p2","workspace_id":"w9","agent_status":"working"},
  {"pane_id":"w10:p2","workspace_id":"w10","agent_status":"idle"}
]}}
EOF
  "$FAKEBIN/fm-deliver.sh" s-ver run &
  deliver_pid=$!
  trap 'kill "$deliver_pid" 2>/dev/null || true' RETURN
  labels sync
  kill "$deliver_pid" 2>/dev/null || true
  wait "$deliver_pid" 2>/dev/null || true
  trap - RETURN
  local out
  out=$(writes)
  assert_contains "$out" "pane rename w2:p2 YOU app · build · hydrogen" "rule 1 YOU"
  assert_contains "$out" "pane rename w3:p2 VERIFY app · build · hydrogen" "rule 2 VERIFY"
  assert_contains "$out" "pane rename w4:p2 STUCK app · build · hydrogen" "rule 3 STUCK"
  assert_contains "$out" "pane rename w5:p2 READY app · scout · hydrogen" "rule 4 READY scout"
  assert_contains "$out" "pane rename w6:p2 WAIT app · build · hydrogen" "rule 5 WAIT"
  assert_contains "$out" "pane rename w7:p2 READY app · build · hydrogen" "rule 6 READY"
  assert_not_contains "$out" "pane rename w8:p2" "missing pane not in panes.json is skipped for rename (no crash)"
  assert_contains "$out" "pane rename w9:p2 WORK app · build · hydrogen" "rule 8 WORK"
  assert_contains "$out" "pane rename w10:p2 IDLE app · build · hydrogen" "rule 9 IDLE"
  # Also verify rule 7 (missing pane -> STUCK) on a space rename!
  new_home stuck-missing
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task s-mis2 ship /p/app w8 'working: go'
  add_v2_journal s-mis2 w8
  printf '{"result":{"workspaces":[{"workspace_id":"w8","label":"└ s-mis2 · p:%s"}]}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  labels sync
  assert_contains "$(writes)" "workspace rename w8 └ STUCK app · s-mis2 · hydrogen · p:$TOKEN_A" "rule 7 STUCK missing pane"
  pass "all nine state rules classify accurately"
}

test_order_and_edge_cases() {
  local p1 p2 p3
  new_home order
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task o-you-deliver ship /p/app w2 'working: go'
  add_task o-resp-gate ship /p/app w3 'needs-decision [key=g1]: pick'
  add_task o-run-blocked ship /p/app w4 'blocked: old'
  add_task o-open-gate ship /p/app w5 'needs-decision [key=g2]: pick'
  add_task o-future-hold ship /p/app w6 'working: go'
  add_task o-committed ship /p/app w7 'done: committed abc'
  add_task o-pushed ship /p/app w8 'done: pushed def'
  add_task o-scout-link scout /p/app w9 'done: see https://example.com'
  add_task o-held-green ship /p/app w10 'done: PR https://example.com checks green'
  cat > "$FAKE_DIR/backlog.toon" <<'EOF'
count: 9 of 9 total
tasks[9]{id,state,kind,repo,title,hold_kind,hold_until,held}:
  o-you-deliver,in_flight,ship,app,"o1",captain,"-",yes
  o-resp-gate,in_flight,ship,app,"o2","-","-",no
  o-run-blocked,in_flight,ship,app,"o3","-","-",no
  o-open-gate,in_flight,ship,app,"o4","-","-",no
  o-future-hold,in_flight,ship,app,"o5",captain,"2099-12-31",yes
  o-committed,in_flight,ship,app,"o6","-","-",no
  o-pushed,in_flight,ship,app,"o7","-","-",no
  o-scout-link,in_flight,scout,app,"o8","-","-",no
  o-held-green,in_flight,ship,app,"o9",external,"-",yes
EOF
  cat > "$FAKE_DIR/panes.json" <<'EOF'
{"result":{"panes":[
  {"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"},
  {"pane_id":"w3:p2","workspace_id":"w3","agent_status":"idle"},
  {"pane_id":"w4:p2","workspace_id":"w4","agent_status":"idle"},
  {"pane_id":"w5:p2","workspace_id":"w5","agent_status":"idle"},
  {"pane_id":"w6:p2","workspace_id":"w6","agent_status":"working"},
  {"pane_id":"w7:p2","workspace_id":"w7","agent_status":"idle"},
  {"pane_id":"w8:p2","workspace_id":"w8","agent_status":"idle"},
  {"pane_id":"w9:p2","workspace_id":"w9","agent_status":"idle"},
  {"pane_id":"w10:p2","workspace_id":"w10","agent_status":"idle"}
]}}
EOF
  "$FAKEBIN/fm-deliver.sh" o-you-deliver run & p1=$!
  "$FAKEBIN/fm-deliver.sh" o-resp-gate respond & p2=$!
  "$FAKEBIN/fm-deliver.sh" o-run-blocked run & p3=$!
  trap 'kill "$p1" "$p2" "$p3" 2>/dev/null || true' RETURN
  labels sync
  kill "$p1" "$p2" "$p3" 2>/dev/null || true
  wait "$p1" "$p2" "$p3" 2>/dev/null || true
  trap - RETURN
  local out
  out=$(writes)
  assert_contains "$out" "pane rename w2:p2 YOU app · build · hydrogen" "owner hold beats live delivery"
  assert_contains "$out" "pane rename w3:p2 VERIFY app · build · hydrogen" "live respond with open gate is VERIFY"
  assert_contains "$out" "pane rename w4:p2 VERIFY app · build · hydrogen" "live run with old blocked is VERIFY"
  assert_contains "$out" "pane rename w5:p2 WAIT app · build · hydrogen" "open gate with no process is WAIT"
  assert_contains "$out" "pane rename w6:p2 WAIT app · build · hydrogen" "future owner hold is WAIT"
  assert_contains "$out" "pane rename w7:p2 WAIT app · build · hydrogen" "done committed is WAIT"
  assert_contains "$out" "pane rename w8:p2 READY app · build · hydrogen" "done pushed is READY"
  assert_contains "$out" "pane rename w9:p2 READY app · scout · hydrogen" "finished scout with link is READY"
  assert_contains "$out" "pane rename w10:p2 WAIT app · build · hydrogen" "held task with checks green is WAIT"
  pass "state precedence and edge cases match spec"
}

test_back_with_builder_is_work_not_stuck() {
  new_home back-builder
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t-back ship /p/app w2 'working: fixing review'
  mkdir -p "$HOME_DIR/data/t-back"
  printf 'w2:p9\n' > "$HOME_DIR/data/t-back/deliver-tab"
  printf '{"result":{"panes":[{"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"},{"pane_id":"w2:p9","workspace_id":"w2","agent_status":"idle"}]}}\n' > "$FAKE_DIR/panes.json"
  labels sync
  assert_contains "$(writes)" "pane rename w2:p2 WORK app · build · hydrogen" "back with builder is WORK"
  pass "task back with builder after delivery is WORK, not STUCK"
}

test_names_and_cleanup_token_acceptance() {
  local repo_dir plan_out line space_name tok
  new_home names
  repo_dir="$TMP_ROOT/shelfr"
  git init -q "$repo_dir"
  git -C "$repo_dir" remote add origin "https://github.com/org/baymap.git"
  add_task n1 ship "$repo_dir" w2 'working: go' 'claude-opus-5-6'
  add_task n2 ship /p/proj w3 'working: go' 'gemini-4-hydrogen-medium'
  add_task n3 ship /p/proj w4 'working: go' 'openai/gpt-5.4-high'
  cat > "$FAKE_DIR/backlog.toon" <<'EOF'
count: 3 of 3 total
tasks[3]{id,state,kind,repo,title,hold_kind,hold_until,held}:
  n1,in_flight,ship,shelfr,"BayMap: fix, \"Backup: x\" · part\n... (truncated, 99 chars)",external,"-",yes
  n2,in_flight,ship,proj,"proj: normal title","-","-",no
  n3,in_flight,ship,proj,"","-","-",no
EOF
  plan_out=$(labels plan)
  assert_contains "$plan_out" "└ WAIT baymap · fix, Backup x part · opus-5.6 · p:<token>" "shelfr->baymap, cleaned title, opus-5.6"
  assert_contains "$plan_out" "└ IDLE proj · normal title · hydrogen · p:<token>" "dropped leading proj: and gemini-4-hydrogen-medium"
  assert_contains "$plan_out" "└ IDLE proj · n3 · gpt-5.4 · p:<token>" "empty title falls back to task id"

  # Pass every finished space name through real fm_herdr_cleanup_title_token
  while IFS= read -r line; do
    space_name=$(printf '%s' "$line" | cut -f3)
    space_name=${space_name//<token>/$TOKEN_A}
    tok=$(FM_HERDR_SESSION_CLEANUP_SOURCE_ONLY=1 bash -c '. "$0/bin/fm-herdr-session-cleanup.sh"; fm_herdr_cleanup_title_token "$1"' "$ROOT" "$space_name") \
      || fail "fm_herdr_cleanup_title_token rejected finished space name: $space_name"
    [ "$tok" = "$TOKEN_A" ] || fail "wrong token extracted: $tok"
  done <<EOF
$plan_out
EOF
  pass "name normalization and fm_herdr_cleanup_title_token acceptance"
}

test_title_keeps_words_that_only_start_with_the_project() {
  local plan_out
  new_home title-boundary
  add_task b1 ship /p/app w2 'working: go'
  add_task b2 ship /p/app w3 'working: go'
  add_task b3 ship /p/app w4 'working: go'
  add_task b4 ship /p/web w5 'working: go'
  cat > "$FAKE_DIR/backlog.toon" <<'EOF'
count: 4 of 4 total
tasks[4]{id,state,kind,repo,title,hold_kind,hold_until,held}:
  b1,in_flight,ship,app,"Apply retry to sync","-","-",no
  b2,in_flight,ship,app,"Apple: fix","-","-",no
  b3,in_flight,ship,app,"app fix login","-","-",no
  b4,in_flight,ship,web,"Webhook retries","-","-",no
EOF
  plan_out=$(labels plan)
  assert_contains "$plan_out" "└ IDLE app · Apply retry to sync · hydrogen · p:<token>" "app does not strip Apply"
  assert_contains "$plan_out" "└ IDLE app · Apple: fix · hydrogen · p:<token>" "app does not strip Apple:"
  assert_contains "$plan_out" "└ IDLE app · fix login · hydrogen · p:<token>" "app followed by a space is stripped"
  assert_contains "$plan_out" "└ IDLE web · Webhook retries · hydrogen · p:<token>" "web does not strip Webhook"
  pass "title keeps words that only start with the project name"
}

test_default_model_shows_the_harness() {
  local plan_out
  new_home default-model
  add_task d1 ship /p/app w2 'working: go' default
  printf 'harness=codex\n' >> "$HOME_DIR/state/d1.meta"
  plan_out=$(labels plan)
  assert_contains "$plan_out" "IDLE app · build · codex" "a task on its harness's default model is named by its harness"
  pass "a default model shows the harness as the agent"
}

test_log_panes_and_pane_driven_states() {
  local out
  new_home log-panes
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task l-log ship /p/app w2 'paused: waiting'
  add_task l-blk ship /p/app w3 'working: go'
  mkdir -p "$HOME_DIR/data/l-log"
  printf 'w2:p7\n' > "$HOME_DIR/data/l-log/deliver-tab"
  printf 'w2:p8\tl-log\n' > "$HOME_DIR/data/l-log/nm-review-tab"
  printf 'w2:p9\n' > "$HOME_DIR/data/l-log/nm-fix-tab"
  cat > "$FAKE_DIR/tabs.json" <<'EOF'
{"result":{"tabs":[
  {"tab_id":"w2:t8","workspace_id":"w2","label":"review: l-log (gemini-4-neon-high)"},
  {"tab_id":"w2:t9","workspace_id":"w2","label":"fix: l-log"}
]}}
EOF
  cat > "$FAKE_DIR/panes.json" <<'EOF'
{"result":{"panes":[
  {"pane_id":"w2:p2","tab_id":"w2:t2","workspace_id":"w2","agent_status":"working"},
  {"pane_id":"w2:p7","tab_id":"w2:t7","workspace_id":"w2","agent_status":"idle"},
  {"pane_id":"w2:p8","tab_id":"w2:t8","workspace_id":"w2","agent_status":"idle"},
  {"pane_id":"w2:p9","tab_id":"w2:t9","workspace_id":"w2","agent_status":"idle"},
  {"pane_id":"w3:p2","tab_id":"w3:t2","workspace_id":"w3","agent_status":"blocked"}
]}}
EOF
  labels sync
  out=$(writes)
  assert_contains "$out" "pane rename w2:p2 WORK app · build · hydrogen --session s1" "paused with a working pane is WORK"
  assert_contains "$out" "pane rename w2:p7 WORK app · deliver --session s1" "deliver pane carries no agent"
  assert_contains "$out" "pane rename w2:p8 WORK app · review · neon --session s1" "review pane names the model in its tab name"
  assert_contains "$out" "pane rename w2:p9 WORK app · fix --session s1" "fix pane without a model leaves the agent off"
  assert_contains "$out" "pane rename w3:p2 STUCK app · build · hydrogen --session s1" "a blocked pane is STUCK"
  pass "log panes and pane-driven states are labelled"
}

test_status_verbs_outrank_a_blocked_or_missing_pane() {
  local out
  new_home pane-precedence
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task p-done ship /p/app w2 'done: pushed abc' 'claude-sonnet-5-5'
  add_task p-wait ship /p/app w3 'paused: waiting' 'claude-opus-5-6'
  cat > "$FAKE_DIR/panes.json" <<'EOF'
{"result":{"panes":[
  {"pane_id":"w2:p2","tab_id":"w2:t2","workspace_id":"w2","agent_status":"blocked"},
  {"pane_id":"w3:p2","tab_id":"w3:t2","workspace_id":"w3","agent_status":"blocked"}
]}}
EOF
  labels sync
  out=$(writes)
  assert_contains "$out" "pane rename w2:p2 READY app · build · sonnet-5.5 --session s1" "done with a blocked pane is READY, sonnet-5-5 shown as sonnet-5.5"
  assert_contains "$out" "pane rename w3:p2 WAIT app · build · opus-5.6 --session s1" "paused with a blocked pane is WAIT"
  new_home pane-precedence-missing
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task p-gone ship /p/app w4 'done: pushed def'
  add_v2_journal p-gone w4
  printf '{"result":{"workspaces":[{"workspace_id":"w4","label":"└ p-gone · p:%s"}]}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  labels sync
  assert_contains "$(writes)" "workspace rename w4 └ READY app · p-gone · hydrogen · p:$TOKEN_A" "done with a missing pane is READY"
  pass "status verbs outrank a blocked or missing pane"
}

test_second_pass_with_matching_values_makes_no_write() {
  new_home idempotent
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t1 ship /p/app w2 'working: go'
  add_v2_journal t1 w2
  printf '{"result":{"workspaces":[{"workspace_id":"w2","label":"└ WORK app · t1 · hydrogen · p:%s","tokens":{"fm_line":"hydrogen · t1"}}],"matched":true}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"panes":[{"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working","label":"WORK app · build · hydrogen"}]}}\n' > "$FAKE_DIR/panes.json"
  labels sync
  [ -z "$(writes)" ] || fail "idempotent sync made write calls: $(writes)"
  pass "matching live values make no write call"
}

test_failed_list_or_first_backlog_read_makes_no_write() {
  new_home fail-reads
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t1 ship /p/app w2 'working: go'
  add_v2_journal t1 w2
  printf '{"result":{"workspaces":[{"workspace_id":"w2","label":"└ t1 · p:%s"}]}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"panes":[{"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"}]}}\n' > "$FAKE_DIR/panes.json"
  FAKE_PANE_FAIL=1 labels sync
  [ -z "$(writes)" ] || fail "failed pane list made write calls: $(writes)"
  new_home fail-backlog
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t1 ship /p/app w2 'working: go'
  add_v2_journal t1 w2
  printf '{"result":{"workspaces":[{"workspace_id":"w2","label":"└ t1 · p:%s"}]}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"panes":[{"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"}]}}\n' > "$FAKE_DIR/panes.json"
  FAKE_BACKLOG_FAIL=1 labels sync
  [ -z "$(writes)" ] || fail "failed first backlog read made write calls: $(writes)"
  pass "failed list or first backlog read makes no write call"
}

test_shared_space_foreign_token_foreign_pane_and_no_tab_rename() {
  new_home isolation
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t-shared ship /p/app w1 'working: go'
  add_task t-foreign ship /p/app w2 'working: go'
  add_v2_journal t-foreign w2 "$TOKEN_B"
  mkdir -p "$HOME_DIR/data/t-shared"
  printf 'w9:p9\n' > "$HOME_DIR/data/t-shared/deliver-tab"
  printf '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate"},{"workspace_id":"w2","label":"└ t-foreign · p:%s"}]}}\n' "$TOKEN_A" > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"panes":[{"pane_id":"w1:p2","workspace_id":"w1","agent_status":"working"},{"pane_id":"w9:p9","workspace_id":"w9","agent_status":"idle"}]}}\n' > "$FAKE_DIR/panes.json"
  labels sync
  local out
  out=$(writes)
  assert_contains "$out" "pane rename w1:p2 WORK app · build · hydrogen" "shared-space task gets pane label"
  assert_not_contains "$out" "workspace rename" "shared space and foreign token space never renamed"
  assert_not_contains "$out" "w9:p9" "pane in another space never renamed"
  assert_not_contains "$(calls)" "tab rename" "no call ever contains tab rename"
  pass "shared spaces, foreign tokens, foreign panes, and tab names stay untouched"
}

test_hanging_herdr_exits_0_and_lock_skips_second_pass() {
  new_home hang
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  add_task t1 ship /p/app w2 'working: go'
  local t0 t1
  t0=$(date +%s)
  FAKE_HERDR_HANG=20 FM_HERDR_TASK_TIMEOUT=1 labels sync || fail "hanging herdr sync did not exit 0"
  t1=$(date +%s)
  [ $((t1 - t0)) -lt 10 ] || fail "hanging herdr sync exceeded 10s limit ($((t1 - t0))s)"

  # Second pass exits at once while lock is held
  mkdir -p "$HOME_DIR/state/.herdr-labels.lock"
  printf '%s\n' "$$" > "$HOME_DIR/state/.herdr-labels.lock/pid"
  : > "$FAKE_HERDR_LOG"
  labels sync || fail "locked sync did not exit 0"
  [ ! -s "$FAKE_HERDR_LOG" ] || fail "locked sync called herdr"
  rmdir "$HOME_DIR/state/.herdr-labels.lock" 2>/dev/null || rm -rf "$HOME_DIR/state/.herdr-labels.lock"
  pass "hanging herdr exits 0 inside limit and lock skips concurrent pass"
}

test_watcher_poll_writes_label_and_beat_advances_while_herdr_hangs() {
  local watcher status deadline beat1
  new_home watcher
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  touch "$HOME_DIR/state/.last-watcher-beat"
  add_task web-run ship /p/app w2 'working: go'
  printf '{"result":{"workspaces":[{"workspace_id":"w2","label":"firstmate"}]}}\n' > "$FAKE_DIR/workspaces.json"
  printf '{"result":{"panes":[{"pane_id":"w2:p2","workspace_id":"w2","agent_status":"working"}]}}\n' > "$FAKE_DIR/panes.json"
  fm_test_track_watcher_state "$HOME_DIR/state"
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    PATH="$FAKEBIN:$PATH" FAKE_DIR="$FAKE_DIR" FAKE_HERDR_LOG="$FAKE_HERDR_LOG" \
    FM_HERDR_LABELS_TASKS_BIN="$FAKEBIN/fake-tasks" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$ROOT/bin/fm-watch.sh" > "$FAKE_DIR/watcher.log" 2>&1 &
  watcher=$!
  deadline=$((SECONDS + 30))
  while [ "$SECONDS" -lt "$deadline" ] && kill -0 "$watcher" 2>/dev/null; do
    if writes | grep -q 'pane rename w2:p2 WORK app · build · hydrogen'; then
      break
    fi
    sleep 0.1
  done
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  wait "$watcher" || true
  assert_contains "$(writes)" "pane rename w2:p2 WORK app · build · hydrogen" "watcher poll wrote pane label"

  # Beat keeps advancing while herdr hangs
  local advances=0 prev_beat cur_beat
  new_home watcher-hang
  printf 'on\n' > "$HOME_DIR/config/herdr-labels"
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  touch "$HOME_DIR/state/.last-watcher-beat"
  add_task web-run ship /p/app w2
  fm_test_track_watcher_state "$HOME_DIR/state"
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    PATH="$FAKEBIN:$PATH" FAKE_DIR="$FAKE_DIR" FAKE_HERDR_LOG="$FAKE_HERDR_LOG" \
    FM_HERDR_LABELS_TASKS_BIN="$FAKEBIN/fake-tasks" \
    FAKE_HERDR_WS_LIST_HANG=25 FM_HERDR_TASK_TIMEOUT=25 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$ROOT/bin/fm-watch.sh" > "$FAKE_DIR/watcher.log" 2>&1 &
  watcher=$!
  deadline=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$deadline" ] && kill -0 "$watcher" 2>/dev/null; do
    if grep -a -q "^herdr"$'\x1f'"workspace"$'\x1f'"list" "$FAKE_HERDR_LOG" 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
  grep -a -q "^herdr"$'\x1f'"workspace"$'\x1f'"list" "$FAKE_HERDR_LOG" 2>/dev/null \
    || fail "label pass never started workspace list"
  beat1=$(stat -c %Y "$HOME_DIR/state/.last-watcher-beat" 2>/dev/null || stat -f %m "$HOME_DIR/state/.last-watcher-beat")
  prev_beat=$beat1
  deadline=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$deadline" ]; do
    cur_beat=$(stat -c %Y "$HOME_DIR/state/.last-watcher-beat" 2>/dev/null || stat -f %m "$HOME_DIR/state/.last-watcher-beat" || echo 0)
    if [ "$cur_beat" -gt "$prev_beat" ]; then
      if grep -a -q "^herdr-done"$'\x1f'"workspace"$'\x1f'"list" "$FAKE_HERDR_LOG" 2>/dev/null; then
        fail "hanging workspace list already finished before beat advanced twice"
      fi
      advances=$((advances + 1))
      prev_beat=$cur_beat
      [ "$advances" -ge 2 ] && break
    fi
    sleep 0.2
  done
  if grep -a -q "^herdr-done"$'\x1f'"workspace"$'\x1f'"list" "$FAKE_HERDR_LOG" 2>/dev/null; then
    fail "hanging workspace list finished while checking watcher beat"
  fi
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  wait "$watcher" || true
  [ "$advances" -ge 2 ] || fail "watcher beat stalled while herdr hung ($beat1 -> $prev_beat, advances=$advances)"
  pass "watcher poll writes label and beat advances while herdr hangs"
}

test_setting_absent_or_off_makes_no_herdr_call
test_nine_state_rules
test_order_and_edge_cases
test_back_with_builder_is_work_not_stuck
test_names_and_cleanup_token_acceptance
test_title_keeps_words_that_only_start_with_the_project
test_default_model_shows_the_harness
test_log_panes_and_pane_driven_states
test_status_verbs_outrank_a_blocked_or_missing_pane
test_second_pass_with_matching_values_makes_no_write
test_failed_list_or_first_backlog_read_makes_no_write
test_shared_space_foreign_token_foreign_pane_and_no_tab_rename
test_hanging_herdr_exits_0_and_lock_skips_second_pass
test_watcher_poll_writes_label_and_beat_advances_while_herdr_hangs
