#!/usr/bin/env bash
# Unit tests for bin/fm-pool-builder-close.sh: every refusal that must keep a
# pool builder's pane, the in-view deferral, and one confirmed close.
# A stateful Herdr stub answers from files; the idle shell is a real bash
# process so the backend's idle-shell proof runs against real ps output.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLOSE="$ROOT/bin/fm-pool-builder-close.sh"
TMP_ROOT=$(fm_test_tmproot fm-pool-builder-close)
PIDS="$TMP_ROOT/shell.pids"

cleanup_shells() {
  local pid
  [ -f "$PIDS" ] || return 0
  while read -r pid; do
    kill "$pid" 2>/dev/null || true
  done < "$PIDS"
}
trap cleanup_shells EXIT

# Starts a real, childless, sleeping bash (blocked opening a FIFO that never
# gets a writer) and prints its pid.
start_idle_shell() {  # <tdir>
  local fifo="$1/shell.fifo" pid
  mkfifo "$fifo"
  bash --norc --noprofile -c "read -r _ < '$fifo'" </dev/null >/dev/null 2>&1 &
  pid=$!
  echo "$pid" >> "$PIDS"
  sleep 0.2
  printf '%s' "$pid"
}

# Herdr stub. Files under <tdir>/h:
#   panes      lines "<pane> <workspace> <tab>"; a missing pane is pane_not_found
#   agent      empty for agent_not_found, else an agent_status word
#   proc       "idle" (one foreground shell) or "busy" (a foreground sleep)
#   shell_pid  the idle shell's pid
#   focus      "<workspace> <tab>" of the focused workspace, or "none"
#   tabs       lines "<workspace> <tab>"
make_stub() {  # <tdir>
  local tdir=$1 h="$1/h"
  mkdir -p "$h" "$tdir/bin"
  : > "$h/agent"
  echo idle > "$h/proc"
  cat > "$tdir/bin/herdr" <<EOF
#!/usr/bin/env bash
h="$h"
echo "\$*" >> "\$h/calls"
pane_json() {
  awk -v p="\$1" '\$1 == p { printf "{\"result\":{\"pane\":{\"pane_id\":\"%s\",\"workspace_id\":\"%s\",\"tab_id\":\"%s\"}}}\n", \$1, \$2, \$3; f=1 } END { exit !f }' "\$h/panes"
}
case "\${1:-} \${2:-}" in
  "session list")
    printf '{"sessions":[{"name":"sS","running":true,"socket_path":"%s/sock"}]}\n' "\$h" ;;
  "pane get")
    pane_json "\$3" || { echo '{"error":{"code":"pane_not_found"}}'; exit 1; } ;;
  "agent get")
    s=\$(cat "\$h/agent")
    if [ -z "\$s" ]; then echo '{"error":{"code":"agent_not_found"}}'; exit 1; fi
    printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "\$s" ;;
  "pane process-info")
    sp=\$(cat "\$h/shell_pid")
    if [ "\$(cat "\$h/proc")" = idle ]; then
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":%s,"foreground_processes":[{"pid":%s,"name":"bash","argv0":"bash"}]}}}\n' "\$4" "\$sp" "\$sp" "\$sp"
    else
      printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":999999,"foreground_processes":[{"pid":999999,"name":"sleep","argv0":"sleep"}]}}}\n' "\$4" "\$sp"
    fi ;;
  "workspace list")
    read -r fw ft < "\$h/focus"
    [ "\$fw" != none ] || exit 1
    printf '{"result":{"workspaces":[{"workspace_id":"%s","focused":true,"active_tab_id":"%s"},{"workspace_id":"wS","focused":false,"active_tab_id":"wS:t9"}]}}\n' "\$fw" "\$ft" ;;
  "tab list")
    read -r fw ft < "\$h/focus"
    awk -v w="\$4" -v ft="\$ft" '\$1 == w { printf "%s{\"tab_id\":\"%s\",\"focused\":%s}", (n++ ? "," : ""), \$2, (\$2 == ft ? "true" : "false") } BEGIN { printf "{\"result\":{\"tabs\":[" } END { print "]}}" }' "\$h/tabs" ;;
  "pane list")
    awk -v w="\$4" '\$2 == w { printf "%s{\"pane_id\":\"%s\"}", (n++ ? "," : ""), \$1 } BEGIN { printf "{\"result\":{\"panes\":[" } END { print "]}}" }' "\$h/panes" ;;
  "pane close")
    awk -v p="\$3" '\$1 != p' "\$h/panes" > "\$h/panes.new" && mv "\$h/panes.new" "\$h/panes" ;;
  *) echo '{"result":{}}' ;;
esac
exit 0
EOF
  chmod +x "$tdir/bin/herdr"
}

# A finished pool builder whose delivery tab owns workspace wS, out of view.
setup_task() {  # <id>; prints the committed sha
  local id=$1 tdir="$TMP_ROOT/$1" sha
  mkdir -p "$tdir/state" "$tdir/data/$id" "$tdir/wt"
  git -C "$tdir/wt" init -q -b "fm/$id"
  git -C "$tdir/wt" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
  sha=$(git -C "$tdir/wt" rev-parse HEAD)
  cat > "$tdir/state/$id.meta" <<EOF
worktree=$tdir/wt
backend=herdr
builder=pool
harness=agy
herdr_session=sS
herdr_workspace_id=wS
herdr_pane_id=wS:p1
EOF
  echo "done [at=1]: committed $sha" > "$tdir/state/$id.status"
  echo "wS:p9" > "$tdir/data/$id/deliver-tab"
  echo "$sha" > "$tdir/data/$id/pool-slot-released"
  make_stub "$tdir"
  printf 'wS:p1 wS wS:t1\nwS:p9 wS wS:t9\n' > "$tdir/h/panes"
  printf 'wS wS:t1\nwS wS:t9\nwF wF:t1\n' > "$tdir/h/tabs"
  echo "wF wF:t1" > "$tdir/h/focus"
  start_idle_shell "$tdir" > "$tdir/h/shell_pid"
  printf '%s' "$sha"
}

run_close() {  # <id> <sha> [env...]
  local id=$1 sha=$2 tdir="$TMP_ROOT/$1"
  shift 2
  env PATH="$tdir/bin:$PATH" FM_HOME="$tdir" FM_STATE_OVERRIDE="$tdir/state" FM_DATA_OVERRIDE="$tdir/data" \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=2 HERDR_SESSION=wrong HERDR_SOCKET_PATH=/nonexistent "$@" \
    bash "$CLOSE" "$id" "$sha" 2>&1
}

assert_kept() {  # <id> <output> <expected-reason> <message>
  assert_contains "$2" "$3" "$4"
  assert_not_contains "$2" "builder pane closed" "$4"
  grep -q '^wS:p1 ' "$TMP_ROOT/$1/h/panes" || fail "$4: the builder pane was closed"
  if grep -q '^pane close' "$TMP_ROOT/$1/h/calls" 2>/dev/null; then
    fail "$4: a pane close was issued"
  fi
}

test_closes_an_idle_builder_out_of_view() {
  local sha out
  sha=$(setup_task t_ok)
  out=$(run_close t_ok "$sha")
  assert_contains "$out" "builder pane closed: wS:p1" "an idle out-of-view builder must close"
  grep -q '^wS:p1 ' "$TMP_ROOT/t_ok/h/panes" && fail "the builder pane must be gone"
  grep -q '^wS:p9 ' "$TMP_ROOT/t_ok/h/panes" || fail "the delivery tab must stay"
  if grep -v -- '--session sS$' "$TMP_ROOT/t_ok/h/calls" | grep -q .; then
    fail "every Herdr call must name the recorded session: $(grep -v -- '--session sS$' "$TMP_ROOT/t_ok/h/calls")"
  fi
  pass "an idle builder shell out of view is closed and the delivery tab kept"
}

test_refuses_a_builder_in_another_workspace() {
  local sha out
  sha=$(setup_task t_ows)
  printf 'wS:p1 wOther wOther:t1\nwS:p9 wS wS:t9\n' > "$TMP_ROOT/t_ows/h/panes"
  out=$(run_close t_ows "$sha")
  assert_contains "$out" "builder pane kept: builder pane is not in the task workspace" "a builder pane in another workspace must be kept"
  grep -q '^pane close' "$TMP_ROOT/t_ows/h/calls" && fail "no close may be issued across workspaces"
  pass "a builder pane in another workspace is never closed"
}

test_refuses_a_delivery_tab_in_another_workspace() {
  local sha out
  sha=$(setup_task t_dws)
  printf 'wS:p1 wS wS:t1\nwS:p9 wOther wOther:t9\n' > "$TMP_ROOT/t_dws/h/panes"
  out=$(run_close t_dws "$sha")
  assert_kept t_dws "$out" "delivery tab is not in the task workspace" "a delivery tab elsewhere must keep the builder"
  pass "the builder is kept when the delivery tab is not in the task workspace"
}

test_refuses_a_pane_running_a_command() {
  local sha out
  sha=$(setup_task t_busy)
  echo busy > "$TMP_ROOT/t_busy/h/proc"
  out=$(run_close t_busy "$sha")
  assert_kept t_busy "$out" "builder pane is not a provably idle shell" "no agent alone must not be enough to close"
  pass "a pane with no agent but a running command is kept"
}

test_refuses_a_pane_with_an_agent() {
  local sha out
  sha=$(setup_task t_agent)
  echo working > "$TMP_ROOT/t_agent/h/agent"
  out=$(run_close t_agent "$sha")
  assert_kept t_agent "$out" "builder pane still reports an agent" "a pane with an agent must be kept"
  pass "a pane still reporting an agent is kept"
}

test_refuses_dirty_worktree_open_key_and_unreleased_slot() {
  local sha out
  sha=$(setup_task t_dirty)
  echo x > "$TMP_ROOT/t_dirty/wt/new.txt"
  out=$(run_close t_dirty "$sha")
  assert_kept t_dirty "$out" "worktree has uncommitted changes" "a dirty worktree must keep the builder"

  sha=$(setup_task t_key)
  echo "needs-decision [at=2] [key=k1]: pick one" >> "$TMP_ROOT/t_key/state/t_key.status"
  out=$(run_close t_key "$sha")
  assert_kept t_key "$out" "open decision or blocker (k1" "an open decision must keep the builder"
  echo "resolved [at=3] [key=k1]: picked" >> "$TMP_ROOT/t_key/state/t_key.status"
  out=$(run_close t_key "$sha")
  assert_contains "$out" "builder pane closed" "a resolved decision must no longer keep the builder"

  sha=$(setup_task t_rel)
  echo other > "$TMP_ROOT/t_rel/data/t_rel/pool-slot-released"
  out=$(run_close t_rel "$sha")
  assert_kept t_rel "$out" "builder slot not released for this sha" "an unreleased slot must keep the builder"
  pass "dirty work, an open decision, and an unreleased slot each keep the builder"
}

test_skips_when_the_delivery_tab_is_off_or_not_a_pool_builder() {
  local sha out
  sha=$(setup_task t_off)
  out=$(run_close t_off "$sha" FM_DELIVER_TAB=off)
  assert_contains "$out" "builder pane skipped: FM_DELIVER_TAB=off" "FM_DELIVER_TAB=off must skip"
  [ ! -e "$TMP_ROOT/t_off/h/calls" ] || fail "a skipped close must not call Herdr"

  sha=$(setup_task t_crew)
  sed -i 's/^builder=pool$/builder=crew/' "$TMP_ROOT/t_crew/state/t_crew.meta"
  out=$(run_close t_crew "$sha")
  assert_contains "$out" "builder pane skipped: not a pool agy builder" "a non-pool builder must be skipped"
  pass "the close is skipped with the delivery tab off or for a non-pool builder"
}

test_defers_while_in_view_or_focus_unreadable() {
  local sha out
  sha=$(setup_task t_view)
  echo "wS wS:t1" > "$TMP_ROOT/t_view/h/focus"
  out=$(run_close t_view "$sha")
  assert_kept t_view "$out" "builder pane deferred: tab is in view" "an in-view builder must be deferred"

  sha=$(setup_task t_nofocus)
  echo "none" > "$TMP_ROOT/t_nofocus/h/focus"
  out=$(run_close t_nofocus "$sha")
  assert_kept t_nofocus "$out" "builder pane deferred: focus unreadable" "unreadable focus must defer"
  pass "the close is deferred while the builder tab is in view or focus is unreadable"
}

# fm-deliver runs the close script as its own executable, so it must be one.
test_usage_error_exits_2() {
  local rc=0
  [ -x "$CLOSE" ] || fail "fm-deliver runs the close script directly, so it must be executable"
  "$CLOSE" only-one >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || fail "a missing argument must exit 2, got $rc"
  pass "the close script is executable and usage errors exit 2"
}

fm_test_run \
  test_closes_an_idle_builder_out_of_view \
  test_refuses_a_builder_in_another_workspace \
  test_refuses_a_delivery_tab_in_another_workspace \
  test_refuses_a_pane_running_a_command \
  test_refuses_a_pane_with_an_agent \
  test_refuses_dirty_worktree_open_key_and_unreleased_slot \
  test_skips_when_the_delivery_tab_is_off_or_not_a_pool_builder \
  test_defers_while_in_view_or_focus_unreadable \
  test_usage_error_exits_2
