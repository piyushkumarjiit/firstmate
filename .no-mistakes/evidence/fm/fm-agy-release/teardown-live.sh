#!/bin/bash
# Live drive of bin/fm-teardown.sh releasing a finished task's pool agy processes.
set -u
WT={run-worktree}
TEARDOWN=$WT/bin/fm-teardown.sh
ROOT=$WT
LAB=$(mktemp -d /tmp/fm-td-live.XXXXXX)
chmod 755 "$LAB"
mkdir -p "$LAB/bin"
cp /bin/sleep "$LAB/bin/agy"; chmod 755 "$LAB/bin/agy"
printf 'naudhiya\n' > "$LAB/pool.conf"

make_case() {  # <name> -> prints case dir
  local name=$1 case_dir fakebin
  case_dir="$LAB/$name"; fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$fakebin"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  axi) shift; case "${1:-}" in ''|status) exit 0 ;; abort) exit 0 ;; esac ;;
  runs) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin"/*
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t commit -q --allow-empty -m baseline
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main
  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

write_meta() {  # case_dir mode kind harness branch
  local case_dir=$1 mode=$2 kind=$3 harness=$4 branch=${5:-fm/task-x1}
  {
    printf 'window=firstmate:fm-task-x1\n'
    printf 'endpoint_task_id=task-x1\n'
    printf 'worktree=%s/wt\n' "$case_dir"
    printf 'project=%s/project\n' "$case_dir"
    printf 'kind=%s\n' "$kind"
    printf 'mode=%s\n' "$mode"
    printf 'spawn_gen=td-live-task-x1\n'
    [ -z "$harness" ] || printf 'harness=%s\n' "$harness"
    [ -z "$branch" ] || printf 'branch=%s\n' "$branch"
  } > "$case_dir/state/task-x1.meta"
}

land_shippable() {
  local case_dir=$1
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
}

run_teardown() {  # case_dir [args]
  local case_dir=$1; shift
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE \
      -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    POOL_CONF="$case_dir/pool.conf" FM_AGY_STATE_DIR="$case_dir/agy-state" \
    PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-x1 "$@"
}

# Operator launcher named agy carrying FM_TASK_ID=task-x1, outside the worktree,
# with a pool-owned agy descendant (real sudo, real pool account).
start_launcher() {  # case_dir pidfile
  local case_dir=$1 pidfile=$2
  mkdir -p "$case_dir/outside"
  cat > "$case_dir/launch-agy" <<'EOF'
#!/bin/bash
sudo -n -u naudhiya "$LABBIN/agy" 300 </dev/null >/dev/null 2>&1 &
spid=$!
c=""
for i in $(seq 1 60); do c=$(pgrep -P "$spid" -x agy || true); [ -n "$c" ] && break; sleep 0.05; done
printf '%s\n' "${c:-$spid}" > "$PIDFILE"
wait
EOF
  chmod 755 "$case_dir/launch-agy"
  mkdir -p "$case_dir/rootbin"
  cp "$case_dir/launch-agy" "$case_dir/rootbin/agy"; chmod 755 "$case_dir/rootbin/agy"
  ( cd "$case_dir/outside" && exec env FM_TASK_ID=task-x1 LABBIN="$LAB/bin" PIDFILE="$pidfile" \
      setsid "$case_dir/rootbin/agy" ) </dev/null >/dev/null 2>&1 &
  echo $!
}

wait_for() { local f=$1 i=0; while [ ! -s "$f" ]; do i=$((i+1)); [ $i -lt 80 ] || return 1; sleep 0.1; done; }

echo "### LAB=$LAB"
echo
echo "== S5: teardown of a claude-harness task with no .nm-roles releases its pool agy =="
case5=$(make_case claude-no-roles)
write_meta "$case5" no-mistakes ship claude fm/task-x1
land_shippable "$case5"
printf 'naudhiya\n' > "$case5/pool.conf"
root5=$(start_launcher "$case5" "$case5/child.pid")
wait_for "$case5/child.pid" || echo "SETUP FAILED (child pid)"
sleep 0.4
child5=$(cat "$case5/child.pid" 2>/dev/null || true)
echo "task meta:"; cat "$case5/state/task-x1.meta"
echo "nm-roles present? $([ -e "$case5/state/task-x1.nm-roles" ] && echo yes || echo no)"
echo "launcher root=$root5 pool victim=$child5 ($(ps -o user=,comm= -p "${child5:-0}" 2>/dev/null))"
rc5=0; run_teardown "$case5" > "$case5/stdout" 2> "$case5/stderr" || rc5=$?
sleep 0.4
echo "teardown rc=$rc5"
echo "--- teardown stderr (release lines) ---"; grep -E "release|warning|agy" "$case5/stderr" || echo "(none)"
if [ -n "$child5" ] && [ ! -e "/proc/$child5" ]; then echo "pool victim $child5 GONE"; else echo "pool victim $child5 STILL ALIVE"; fi
kill -KILL "$root5" 2>/dev/null
echo

echo "== S6: secondmate teardown does not run release (boundary) =="
case6=$(make_case secondmate)
write_meta "$case6" local-only secondmate "" ""
home="$case6/home"
mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
printf 'task-x1\n' > "$home/.fm-secondmate-home"
printf 'home=%s\n' "$home" >> "$case6/state/task-x1.meta"
printf 'naudhiya\n' > "$case6/pool.conf"
root6=$(start_launcher "$case6" "$case6/child.pid")
wait_for "$case6/child.pid" || echo "SETUP FAILED (child pid 6)"
sleep 0.4
child6=$(cat "$case6/child.pid" 2>/dev/null || true)
echo "launcher root=$root6 pool victim=$child6"
rc6=0; run_teardown "$case6" --force > "$case6/stdout" 2> "$case6/stderr" || rc6=$?
sleep 0.4
echo "teardown rc=$rc6"
echo "--- teardown stderr tail ---"; tail -5 "$case6/stderr"
if grep -q "released task-x1" "$case6/stderr"; then echo "RELEASE RAN in secondmate teardown (unexpected)"; else echo "release did not run in secondmate teardown"; fi
if [ -n "$child6" ] && [ ! -e "/proc/$child6" ]; then echo "pool victim $child6 GONE"; else echo "pool victim $child6 STILL ALIVE (expected)"; fi
kill -KILL "$root6" 2>/dev/null
echo
echo "== S7: ordinary teardown with no pool agy processes still succeeds (release no-op) =="
case7=$(make_case no-agy)
write_meta "$case7" no-mistakes ship claude fm/task-x1
land_shippable "$case7"
printf 'naudhiya\n' > "$case7/pool.conf"
rc7=0; run_teardown "$case7" > "$case7/stdout" 2> "$case7/stderr" || rc7=$?
echo "teardown rc=$rc7"
grep -E "released task-x1|warning: could not" "$case7/stderr" || echo "(no release line)"
echo

echo "=== cleanup ==="
for c in "$case5" "$case6"; do [ -z "${c:-}" ] || [ ! -s "$c/child.pid" ] || sudo -n -u naudhiya kill -KILL "$(cat "$c/child.pid")" 2>/dev/null; done
for p in "$root5" "$root6"; do kill -KILL "$p" 2>/dev/null; done
sudo -n -u naudhiya pkill -KILL -f "$LAB/bin/agy 300" 2>/dev/null
rm -rf "$LAB"
echo "cleanup done; lab removed"
