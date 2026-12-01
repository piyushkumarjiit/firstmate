#!/usr/bin/env bash
# Live lab guard for the pool delivery tab (bin/fm-deliver.sh,
# bin/fm-pool-builder-close.sh, bin/fm-session-start.sh, bin/fm-spawn.sh
# --relaunch, and bin/fm-teardown.sh) against a real Herdr server.
#
# Usage: tests/live/fm-herdr-deliver-tab.live.sh
#
# Every Herdr call, from this script and from the Firstmate scripts it drives,
# goes through bin/fm-herdr-lab.sh against one named, non-default lab session:
# a `herdr` shim first on PATH forwards each call to `fm-herdr-lab.sh run`, and
# refuses any call naming another session. Nothing touches the fleet session,
# the no-mistakes daemon, or the Treehouse pool. agy and no-mistakes are local
# stubs (tests/live/stub-no-mistakes), so the guard spends no model tokens.
# It prints one `ok - ` line per proven behavior and ends with ALL-PASS; any
# failed proof exits non-zero naming it.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"
fm_live_gate default-on FM_HERDR_DELIVER_TAB_LIVE herdr jq git

LAB=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
S=$("$LAB" name fm-dtab-verify) || fail "could not name a lab session"
TMP=$(mktemp -d /tmp/fmdtab.XXXXXX)
export HERDR_LAB_HELPER=$LAB HERDR_LAB_SESSION=$S ORIGINAL_PATH=$PATH
# The helper itself must reach the real Herdr, never the shim installed below.
lab() { env PATH="$ORIGINAL_PATH" "$LAB" "$@"; }
BG_PIDS=()
cleanup() {
  local status=$? pid
  for pid in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do kill "$pid" 2>/dev/null || true; done
  # Stop every background delivery worker before the lab goes away, so no
  # late Herdr call races the teardown.
  echo passed > "$TMP/nm.next" 2>/dev/null
  for pid in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
  done
  lab viewer stop "$S" >/dev/null 2>&1 || true
  # A just-stopped server can outlive the helper's first delete attempt.
  local tries=0
  until lab teardown "$S" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 5 ]; then lab teardown "$S" || status=1; break; fi
    sleep 2
  done
  if [ -n "${FM_DTAB_KEEP:-}" ]; then
    echo "kept $TMP" >&2
  else
    find "$TMP" -type d -exec chmod u+rwx {} + 2>/dev/null
    rm -rf "$TMP"
  fi
  exit "$status"
}
trap cleanup EXIT
lab provision "$S" >/dev/null || fail "lab provision failed"

H() { lab run "$S" "$@"; }
st() { H agent get "$1" 2>/dev/null | jq -r '.result.agent.agent_status // "none"'; }
pane_ws() { H pane get "$1" 2>/dev/null | jq -r '.result.pane.workspace_id // empty'; }
focused_ws() { H workspace list | jq -r '.result.workspaces[] | select(.focused) | .workspace_id'; }
wait_for() {  # <seconds> <command...>: polls until the command succeeds
  local limit=$1 i
  shift
  for ((i = 0; i < limit * 4; i++)); do
    "$@" && return 0
    sleep 0.25
  done
  return 1
}
st_is() { [ "$(st "$1")" = "$2" ]; }
gone() { ! H pane get "$1" >/dev/null 2>&1; }

mkdir -p "$TMP/bin" "$TMP/project"
# The shim: every Herdr call lands in the lab session through its helper.
cat > "$TMP/bin/herdr" <<'EOF'
#!/usr/bin/env bash
args=("$@")
n=${#args[@]}
if [ "${1:-}" = --version ]; then
  env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" status --json | jq -r '"herdr " + .client.version'
  exit
fi
for ((i = 0; i < n; i++)); do
  if [ "${args[i]}" = --session ]; then
    [ "${args[i+1]:-}" = "$HERDR_LAB_SESSION" ] || { echo "herdr shim: refusing session ${args[i+1]:-}" >&2; exit 1; }
    unset 'args[i]' 'args[i+1]'
    break
  fi
done
exec env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
EOF
# shellcheck disable=SC2016  # the fake agy expands its own argument
printf '#!/bin/bash\nsleep "${1:-5}"\n' > "$TMP/bin/agy"
cp "$ROOT/tests/live/stub-no-mistakes" "$TMP/bin/no-mistakes"
cat > "$TMP/bin/treehouse" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  get) printf '%s\n' "$TEST_SLOT" ;;
  return) exit 0 ;;
  *) echo 'live guard refuses pool administration' >&2; exit 1 ;;
esac
EOF
fm_fake_exit0 "$TMP/bin" gh gh-axi >/dev/null
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH" NM_SCRIPT="$TMP/nm.next" FM_DELIVER_REATTACH_PAUSE=1 FM_DELIVER_REATTACH_MAX=600
git init -q -b main "$TMP/project"
git -C "$TMP/project" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
VERSION=$(H status --json | jq -r '.client.version')
# The firstmate workspace holds focus, as on a real fleet; task workspaces are
# created unfocused, so a builder tab is in view only when a case focuses it.
PARENT=$(H workspace create --cwd "$TMP/project" --label firstmate --focus) || fail "firstmate workspace"

# fixture <id>: an isolated home and committed worktree, a lab workspace whose
# builder pane ran fake agy (named agy, so Herdr detects it) that then exited,
# a pool builder record on the lab session, and the done-committed status line.
fixture() {  # sets ID FMH WTREE WS B BT SHA
  local j
  ID=$1
  FMH=$TMP/home-$ID
  mkdir -p "$FMH/state" "$FMH/data/$ID" "$FMH/config"
  WTREE=$TMP/wt-$ID
  git init -q -b "fm/$ID" "$WTREE"
  git -C "$WTREE" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m x
  SHA=$(git -C "$WTREE" rev-parse HEAD)
  printf '%s\n' "# Task" "## Captain's intent" "Verify the delivery tab for $ID." "" "## Firstmate spec" "Live guard fixture." \
    > "$FMH/data/$ID/brief.md"
  j=$(H workspace create --cwd "$WTREE" --label "verify $ID" --no-focus)
  WS=$(jq -er .result.workspace.workspace_id <<<"$j") || fail "workspace create"
  B=$(jq -er .result.root_pane.pane_id <<<"$j") || fail "workspace root pane"
  BT=$(H pane get "$B" | jq -er .result.pane.tab_id) || fail "builder tab"
  # Herdr's process scan detects agy a few seconds after it starts, so prove
  # the detection first, then wait for the exit to clear it.
  H pane run "$B" "$TMP/bin/agy 6" >/dev/null
  wait_for 10 agent_is_agy "$B" || fail "fixture $ID: Herdr never detected fake agy"
  wait_for 20 agent_cleared "$B" || fail "fixture $ID: fake agy never exited"
  printf '%s\n' "backend=herdr" "herdr_session=$S" "herdr_workspace_id=$WS" "herdr_tab_id=$BT" "herdr_pane_id=$B" \
    "window=$S:$B" "builder=pool" "harness=agy" "kind=ship" "mode=no-mistakes" "worktree=$WTREE" "project=$TMP/project" \
    "branch=fm/$ID" "endpoint_task_id=$ID" > "$FMH/state/$ID.meta"
  echo "done [at=$(date +%s)]: committed $SHA" > "$FMH/state/$ID.status"
}
agent_is_agy() { [ "$(H agent get "$1" 2>/dev/null | jq -r '.result.agent.agent // empty')" = agy ]; }
agent_cleared() { [ "$(H agent get "$1" 2>&1 | jq -r '.error.code // empty')" = agent_not_found ]; }
deliver() {
  env HERDR_SESSION=wrong HERDR_SOCKET_PATH=/nonexistent/herdr.sock HERDR_PANE_ID=wAmbient:p1 \
    FM_HOME="$FMH" FM_MAIN_USER="$(id -un)" "$ROOT/bin/fm-deliver.sh" "$ID" "$@"
}
deliver_bg() {  # starts a background delivery and records its worker for cleanup
  local out pid
  out=$(deliver run 2>&1) || fail "$ID: deliver run exited non-zero: $out"
  pid=$(sed -n 's/.*in background (PID \([0-9]*\)).*/\1/p' <<<"$out")
  [ -z "$pid" ] || BG_PIDS+=("$pid")
}
drive_log() { tail -n 15 "$FMH/data/$ID/drive.log" 2>/dev/null; }
finish_bg() {  # ends the stub run so the background worker exits PR-ready
  echo passed > "$NM_SCRIPT"
  wait_for 30 grep -q "Outcome '" "$FMH/data/$ID/drive.log" || true
}

# P: a positive run under a poisoned environment.
fixture pos
echo running > "$NM_SCRIPT"
deliver_bg
D=$(cat "$FMH/data/pos/deliver-tab" 2>/dev/null) || fail "P: no delivery tab recorded"
[ "$(pane_ws "$D")" = "$WS" ] || fail "P: the delivery tab is not in the task workspace"
wait_for 10 st_is "$D" working || fail "P: the delivery tab is $(st "$D"), not working"
pass "P: the delivery tab reports working on run"
[ "$(H agent get "$D" | jq -r '.result.agent.display_agent')" = "deliver: pos" ] || fail "P: the delivery tab is not named for the Agents panel"
[ "$(H agent get "$D" | jq -r '.result.agent.state_labels.idle')" = "PR ready" ] || fail "P: the PR-ready label is missing"
pass "P: the delivery tab is named and labeled for the Agents panel"
wait_for 10 gone "$B" || fail "P: the exited builder pane was not closed: $(drive_log)"
grep -q 'builder pane closed' "$FMH/data/pos/drive.log" || fail "P: the close was not logged"
pass "P: the exited builder pane is closed once the delivery tab owns the workspace"
H workspace get "$WS" >/dev/null 2>&1 || fail "P: the task workspace was lost"
pass "P: the task workspace survives the builder close"
sleep 3
st_is "$D" working || fail "P: working did not persist while the run continued"
pass "P: working persists while the run continues"
finish_bg
wait_for 30 st_is "$D" idle || st_is "$D" "done" || fail "P: a passed run left the tab $(st "$D")"
pass "P: a passed run leaves the delivery tab PR-ready ($(st "$D"))"
POS_FMH=$FMH POS_WS=$WS

# N: each refusal must leave the builder pane present.
neg() {  # <why> <expected-logged-reason> <setup...>
  local why=$1 reason=$2
  shift 2
  fixture "n-$why"
  "$@"
  echo running > "$NM_SCRIPT"
  deliver_bg
  sleep 2
  gone "$B" && fail "N: the builder pane was closed despite $why"
  grep -qF "$reason" "$FMH/data/$ID/drive.log" || fail "N: $why was not refused for its own reason ($reason): $(drive_log)"
  finish_bg
  pass "N: refused to close the builder pane: $why ($reason)"
}
# Each setup runs after its fixture, so it reads that fixture's builder pane.
run_sleep_in_builder() { H pane run "$B" "sleep 60" >/dev/null; sleep 1; }
neg live-sleep "builder pane kept: builder pane is not a provably idle shell" run_sleep_in_builder
seed_released_and_run_agy() {
  echo "$SHA" > "$FMH/data/$ID/pool-slot-released"
  H pane run "$B" "$TMP/bin/agy 60" >/dev/null
  wait_for 10 agent_is_agy "$B" || fail "N: fake agy was not detected"
}
neg live-agy "builder pane kept: builder pane still reports an agent" seed_released_and_run_agy
add_open_key() { echo "needs-decision [at=1] [key=k1]: q" >> "$FMH/state/$ID.status"; }
neg open-key "builder pane kept: open decision or blocker (k1" add_open_key
neg tab-off "builder pane skipped: FM_DELIVER_TAB=off" export FM_DELIVER_TAB=off
unset FM_DELIVER_TAB
# A dirty tree or a moved HEAD stops fm-deliver run before any Herdr action.
fixture n-dirty
touch "$WTREE/dirty"
deliver run >/dev/null 2>&1 && fail "N: run accepted a dirty tree"
H pane get "$B" >/dev/null 2>&1 || fail "N: a dirty tree closed the builder pane"
pass "N: refused to close the builder pane: dirty tree"
fixture n-head
git -C "$WTREE" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m y
deliver run >/dev/null 2>&1 && fail "N: run accepted a moved HEAD"
H pane get "$B" >/dev/null 2>&1 || fail "N: a moved HEAD closed the builder pane"
pass "N: refused to close the builder pane: moved HEAD"

# Heal: a recorded delivery tab in another workspace is replaced inside the
# task workspace, and the builder close then proceeds.
fixture heal
OTHER=$(H workspace create --cwd /tmp --label other --no-focus | jq -er .result.root_pane.pane_id) || fail "heal: other workspace"
echo "$OTHER" > "$FMH/data/heal/deliver-tab"
echo running > "$NM_SCRIPT"
deliver_bg
D=$(cat "$FMH/data/heal/deliver-tab")
[ "$D" != "$OTHER" ] && [ "$(pane_ws "$D")" = "$WS" ] || fail "heal: the delivery tab was not re-created in the task workspace"
wait_for 10 gone "$B" || fail "heal: the builder close did not proceed after the heal"
H pane get "$OTHER" >/dev/null 2>&1 || fail "heal: the foreign pane was touched"
finish_bg
pass "heal: a delivery tab recorded in another workspace is re-created in the task workspace"

# L: lifecycle transitions on one fixture.
fixture life
echo gate > "$NM_SCRIPT"
FM_DELIVER_FOREGROUND=1 deliver run >/dev/null 2>&1
D=$(cat "$FMH/data/life/deliver-tab")
st_is "$D" blocked || fail "L: a gate left the tab $(st "$D")"
pass "L: a gate shows the delivery tab blocked"
echo slow-respond > "$NM_SCRIPT"
deliver respond --action approve >/dev/null 2>&1 &
BG_PIDS+=($!)
wait_for 8 st_is "$D" working || fail "L: respond did not show working while it ran"
pass "L: respond shows working while the answer is applied"
wait "${BG_PIDS[-1]}" 2>/dev/null || true
echo respond-fail > "$NM_SCRIPT"
deliver respond --action approve >/dev/null 2>&1
st_is "$D" blocked || fail "L: a failed respond left the tab $(st "$D")"
pass "L: a failed respond returns the tab to blocked"
cat > "$FMH/config/crew-dispatch.json" <<'JSON'
{"roles":{"review":[{"harness":"agy","model":"gemini-4-neon-high"},{"harness":"agy","model":"gemini-3.8-flash-high"}],
"fix":[{"harness":"agy","model":"gemini-4-hydrogen-high"},{"harness":"agy","model":"gemini-3.8-flash-high"}]}}
JSON
mkdir -p "$TMP/agy-state"
printf 'acct1\n' > "$TMP/pool.conf"
printf '*neon* acct1\n' > "$TMP/models.conf"
echo quota > "$NM_SCRIPT"
FM_DELIVER_RETRY=1 FM_DELIVER_FOREGROUND=1 FM_AGY_STATE_DIR="$TMP/agy-state" POOL_CONF="$TMP/pool.conf" \
  MODELS_CONF="$TMP/models.conf" NM_STATE_DIR="$TMP/agy-state" deliver run >/dev/null 2>&1
grep -q 'failing over to gemini-3.8-flash-high' "$FMH/state/life.status" || fail "L: the quota failover did not run: $(tail -n 3 "$FMH/data/life/drive.log")"
pass "L: a quota failure fails over to the next review model"
echo checks-passed > "$NM_SCRIPT"
FM_DELIVER_RETRY=1 FM_DELIVER_FOREGROUND=1 deliver run >/dev/null 2>&1
case "$(st "$D")" in idle|done) ;; *) fail "L: checks green left the tab $(st "$D")" ;; esac
pass "L: checks green shows the delivery tab finished ($(st "$D"))"
echo running > "$NM_SCRIPT"
FM_DELIVER_RETRY=1 deliver run >/dev/null 2>&1
[ "$(cat "$FMH/data/life/deliver-tab")" = "$D" ] || fail "L: a rerun did not reuse the delivery tab"
wait_for 10 st_is "$D" working || fail "L: a rerun on the reused tab is $(st "$D")"
pass "L: a rerun reuses the delivery tab and reports working"
finish_bg

# F: focus with a real attached viewer.
lab viewer start "$S" >/dev/null || fail "F: viewer start"
fixture foc
H workspace focus "$WS" >/dev/null
H tab focus "$(H pane get "$B" | jq -r .result.pane.tab_id)" >/dev/null
echo running > "$NM_SCRIPT"
deliver_bg
sleep 3
H pane get "$B" >/dev/null 2>&1 || fail "F: the builder tab was closed while in view"
grep -q 'builder pane deferred: tab is in view' "$FMH/data/foc/drive.log" || fail "F: the in-view deferral was not logged"
pass "F: the builder close is deferred while its tab is in view"
finish_bg
AWAY=$(H workspace create --cwd /tmp --label away --focus | jq -er .result.workspace.workspace_id) || fail "F: away workspace"
fixture foc2
echo running > "$NM_SCRIPT"
deliver_bg
wait_for 10 gone "$B" || fail "F: the out-of-view builder was not closed"
[ "$(focused_ws)" = "$AWAY" ] || fail "F: the delivery tab or close stole focus to $(focused_ws)"
pass "F: opening the delivery tab and closing the builder never steal focus"
finish_bg
lab viewer stop "$S" >/dev/null || fail "F: viewer stop"

# S, R, T: a dedicated task created by the real fm-spawn on the lab session.
SPAWN_HOME=$TMP/spawn-home
export TEST_SLOT=$TMP/slot
git clone -q "$TMP/project" "$TEST_SLOT"
fm_test_spawn_home "$SPAWN_HOME" codex
fm_test_spawn_brief "$SPAWN_HOME" dtab 'Verify the delivery tab end to end.'
H workspace focus "$(jq -er '.result.workspace.workspace_id' <<<"$PARENT")" >/dev/null || fail "S: refocus firstmate"
SPAWN_LAUNCH="sh -c 'while :; do sleep 60; done'"
HERDR_SOCKET_PATH=$(H session list --json | jq -er --arg s "$S" '.sessions[] | select(.name == $s) | .socket_path') || fail "S: lab socket"
HERDR_PANE_ID=$(jq -er '.result.root_pane.pane_id' <<<"$PARENT") || fail "S: parent pane"
export HERDR_SOCKET_PATH HERDR_PANE_ID
env FM_HOME="$SPAWN_HOME" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 HERDR_SESSION="$S" \
  bash "$ROOT/bin/fm-spawn.sh" dtab "$TMP/project" "$SPAWN_LAUNCH" --backend herdr --mode no-mistakes --yolo off \
  > "$TMP/spawn.log" 2>&1 || { cat "$TMP/spawn.log" >&2; fail "S: fm-spawn failed"; }
unset HERDR_SOCKET_PATH HERDR_PANE_ID
[ -s "$SPAWN_HOME/state/dtab.herdr-presentation" ] || fail "S: the spawn fell back to a flat workspace"
SMETA=$SPAWN_HOME/state/dtab.meta
SPAWN_WS=$(sed -n 's/^herdr_workspace_id=//p' "$SMETA")
SB=$(sed -n 's/^herdr_pane_id=//p' "$SMETA")
[ -n "$SPAWN_WS" ] && [ -n "$SB" ] || fail "S: the spawn recorded no workspace or pane"
pass "S: fm-spawn created a projected task in its own workspace $SPAWN_WS"
# The spawned task becomes a finished pool builder whose delivery tab took over.
printf '%s\n' "builder=pool" "harness=agy" >> "$SMETA"
SPAWN_SHA=$(git -C "$(sed -n 's/^worktree=//p' "$SMETA")" rev-parse HEAD)
echo "$SPAWN_SHA" > "$SPAWN_HOME/data/dtab/pool-slot-released"
SD=$(H tab create --workspace "$SPAWN_WS" --label "deliver: dtab" --no-focus | jq -er .result.root_pane.pane_id) || fail "S: delivery tab"
echo "$SD" > "$SPAWN_HOME/data/dtab/deliver-tab"
H pane close "$SB" >/dev/null || fail "S: could not close the spawned builder pane"
SESSION_ROOT=$TMP/ss-root
git init -q -b main "$SESSION_ROOT"
git -C "$SESSION_ROOT" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
env -u CLAUDECODE FM_HOME="$SPAWN_HOME" FM_ROOT_OVERRIDE="$SESSION_ROOT" "$ROOT/bin/fm-session-start.sh" > "$TMP/ss.out" 2>&1
grep -q '^endpoint: builder-closed (backend=herdr' "$TMP/ss.out" || fail "S: session start did not report builder-closed: $(grep '^endpoint:' "$TMP/ss.out")"
grep -q '^endpoint: dead' "$TMP/ss.out" && fail "S: session start reported the closed builder dead"
pass "S: session start reports the closed builder as builder-closed, not dead"

# R: a relaunch lands in the same projected workspace and the journal follows.
sed -i 's/^harness=agy$/harness=codex/' "$SMETA"
env FM_HOME="$SPAWN_HOME" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 \
  bash "$ROOT/bin/fm-spawn.sh" dtab --relaunch > "$TMP/relaunch.log" 2>&1 \
  || { cat "$TMP/relaunch.log" >&2; fail "R: relaunch failed"; }
[ "$(sed -n 's/^herdr_workspace_id=//p' "$SMETA")" = "$SPAWN_WS" ] || fail "R: the relaunch left the projected workspace"
NEWP=$(sed -n 's/^herdr_pane_id=//p' "$SMETA")
[ "$NEWP" != "$SB" ] && [ "$(pane_ws "$NEWP")" = "$SPAWN_WS" ] || fail "R: the relaunched pane is not live in the projected workspace"
grep -qx "workspace_id=$SPAWN_WS" "$SPAWN_HOME/state/dtab.herdr-presentation" || fail "R: the journal lost its workspace"
grep -qx "pane_id=$NEWP" "$SPAWN_HOME/state/dtab.herdr-presentation" || fail "R: the journal did not follow the relaunched pane"
pass "R: the relaunch re-created the endpoint inside the projected workspace and the journal followed"

# T: teardown is quiet and leaves nothing behind.
env FM_HOME="$SPAWN_HOME" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-teardown.sh" dtab --force > "$TMP/td.out" 2> "$TMP/td.err" \
  || { cat "$TMP/td.err" >&2; fail "T: teardown failed"; }
# The disposable spawn home never starts a watcher, so fm-guard legitimately
# announces supervision being off on teardown's stderr (the WATCHER DOWN
# banner). That supervision notice belongs to the fixture, not to teardown's
# own cleanup, so drop its banner lines and keep failing on every other
# warning.
T_WARN=$(grep -viE '^(●|WARNING: watcher still down)' "$TMP/td.err" | grep -i 'warning' || true)
[ -z "$T_WARN" ] || fail "T: teardown warned: $T_WARN"
H workspace get "$SPAWN_WS" >/dev/null 2>&1 && fail "T: the projected workspace survived teardown"
[ ! -e "$SPAWN_HOME/state/dtab.herdr-presentation" ] || fail "T: the presentation journal was not retired"
pass "T: teardown is quiet, removes the workspace, and retires the journal"

: "${POS_FMH:?}" "${POS_WS:?}"
echo "Herdr $VERSION lab $S: ALL-PASS"
