#!/bin/bash
# Live drive of bin/fm-agy-pool.sh --release and bin/agy-pool/nm-agy.
# Real sudo, real pool account (naudhiya), real processes named agy.
set -u
WT={run-worktree}
POOL=$WT/bin/fm-agy-pool.sh
LAB=$(mktemp -d /tmp/fm-rel-live.XXXXXX)
chmod 755 "$LAB"
mkdir -p "$LAB/bin" "$LAB/state" "$LAB/home/state" "$LAB/home/logs" "$LAB/poolbin" "$LAB/rootbin"
POOLCONF=$LAB/pool.conf
printf 'naudhiya\n' > "$POOLCONF"   # disposable pool conf: one real pool account
cp /bin/sleep "$LAB/bin/agy"; chmod 755 "$LAB/bin/agy"   # comm=agy victim binary

# Root launcher stand-in: operator process named agy (or fm-agy-pool.sh).
# mode=pool|self|both; records the *pool-owned agy pid* (not sudo's).
cat > "$LAB/rootbin/agy" <<'EOF'
#!/bin/bash
mode=$1 pidfile=$2
pids=()
if [ "$mode" = pool ] || [ "$mode" = both ]; then
  sudo -n -u naudhiya "$LABBIN/agy" 300 </dev/null >/dev/null 2>&1 &
  spid=$!
  c=""
  for i in $(seq 1 60); do c=$(pgrep -P "$spid" -x agy || true); [ -n "$c" ] && break; sleep 0.05; done
  pids+=("${c:-$spid}")
fi
if [ "$mode" = self ] || [ "$mode" = both ]; then
  "$LABBIN/agy" 300 </dev/null >/dev/null 2>&1 &
  pids+=($!)
fi
printf '%s\n' "${pids[*]}" > "$pidfile"
wait
EOF
chmod 755 "$LAB/rootbin/agy"
cp "$LAB/rootbin/agy" "$LAB/rootbin/fm-agy-pool.sh"; chmod 755 "$LAB/rootbin/fm-agy-pool.sh"

start_root() { # label rootname kind task mode pidfile
  local label=$1 rootname=$2 kind=$3 task=$4 mode=$5 pidfile=$6
  case "$kind" in
    taskid)  env FM_TASK_ID="$task" LABBIN="$LAB/bin" setsid "$LAB/rootbin/$rootname" "$mode" "$pidfile" </dev/null >/dev/null 2>&1 & ;;
    agytask) env FM_AGY_TASK="$task" LABBIN="$LAB/bin" setsid "$LAB/rootbin/$rootname" "$mode" "$pidfile" </dev/null >/dev/null 2>&1 & ;;
    *)       env LABBIN="$LAB/bin" setsid "$LAB/rootbin/$rootname" "$mode" "$pidfile" </dev/null >/dev/null 2>&1 & ;;
  esac
  eval "ROOT_$label=$!"
}

echo "### LAB=$LAB"
echo "### disposable pool conf: $(cat "$POOLCONF")"
echo

echo "== S1: --release task-a ends only task-a's pool agy descendants =="
start_root A agy taskid task-a both "$LAB/a.pids"
start_root B agy agytask task-b pool "$LAB/b.pids"
start_root C agy none - pool "$LAB/c.pids"
start_root D fm-agy-pool.sh taskid task-a pool "$LAB/d.pids"
i=0; while [ ! -s "$LAB/a.pids" ] || [ ! -s "$LAB/b.pids" ] || [ ! -s "$LAB/c.pids" ] || [ ! -s "$LAB/d.pids" ]; do
  i=$((i+1)); [ $i -lt 100 ] || { echo "SETUP FAILED"; exit 1; }; sleep 0.1
done
sleep 0.5
read -r -a apids < "$LAB/a.pids"; read -r -a bpids < "$LAB/b.pids"; read -r -a cpids < "$LAB/c.pids"; read -r -a dpids < "$LAB/d.pids"
echo "roots: A(task-a, FM_TASK_ID, comm agy)=$ROOT_A  B(task-b, FM_AGY_TASK)=$ROOT_B  C(no task env)=$ROOT_C  D(task-a, comm fm-agy-pool.sh)=$ROOT_D"
echo "A descendants (pool-owned agy, operator-owned agy): ${apids[*]}"
echo "B pool-owned agy: ${bpids[*]}    C pool-owned agy: ${cpids[*]}    D pool-owned agy: ${dpids[*]}"
echo "--- process table before release (roots + victims) ---"
ps -eo pid=,ppid=,user=,comm= | awk -v p="$ROOT_A $ROOT_B $ROOT_C $ROOT_D ${apids[*]} ${bpids[*]} ${cpids[*]} ${dpids[*]}" 'BEGIN{n=split(p,a," ");for(i=1;i<=n;i++)want[a[i]]=1} want[$1]'
out=$(POOL_CONF="$POOLCONF" FM_AGY_STATE_DIR="$LAB/state" "$POOL" --release task-a 2>&1); rc=$?
echo "--- release task-a: rc=$rc ---"; echo "$out" | grep -v 'environ: No such file'
sleep 0.6
echo "--- after release ---"
for pid in "${apids[@]}"; do if [ -e "/proc/$pid" ]; then echo "A pid $pid ALIVE ($(ps -o user=,comm= -p $pid))"; else echo "A pid $pid GONE"; fi; done
for pid in "${dpids[@]}"; do if [ -e "/proc/$pid" ]; then echo "D pid $pid ALIVE ($(ps -o user=,comm= -p $pid))"; else echo "D pid $pid GONE"; fi; done
for pid in "${bpids[@]}"; do if [ -e "/proc/$pid" ]; then echo "B pid $pid ALIVE ($(ps -o user=,comm= -p $pid))"; else echo "B pid $pid GONE"; fi; done
for pid in "${cpids[@]}"; do if [ -e "/proc/$pid" ]; then echo "C pid $pid ALIVE ($(ps -o user=,comm= -p $pid))"; else echo "C pid $pid GONE"; fi; done
echo

echo "== S2: --release for a task with no matching processes is a safe no-op =="
out2=$(POOL_CONF="$POOLCONF" FM_AGY_STATE_DIR="$LAB/state" "$POOL" --release no-such-task 2>&1); rc2=$?
echo "rc=$rc2 output=$(echo "$out2" | grep -v 'environ: No such file')"
echo

echo "== S3: --release refuses an invalid task id =="
out3=$(POOL_CONF="$POOLCONF" FM_AGY_STATE_DIR="$LAB/state" "$POOL" --release 'bad id;rm -rf /' 2>&1); rc3=$?
echo "rc=$rc3 output=$out3"
echo

echo "== S4a: nm-agy launched from a task branch attributes the pool launcher with FM_AGY_TASK only =="
REPO=$LAB/repo; mkdir -p "$LAB/home2/state" "$LAB/home2/logs"
git init -q -b main "$REPO"
git -C "$REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git -C "$REPO" checkout -q -b fm/task-nm2
printf 'window=firstmate:fm-task-nm2\nendpoint_task_id=task-nm2\nworktree=%s\nproject=%s\nkind=ship\nmode=no-mistakes\nbranch=fm/task-nm2\n' "$REPO" "$REPO" > "$LAB/home2/state/task-nm2.meta"
cat > "$LAB/poolbin/agy" <<'EOF'
#!/bin/bash
tr '\0' '\n' < /proc/$$/environ > "$NMD_ENV_OUT"
echo "NMD-ARGS $*" >> "$NMD_ENV_OUT"
sudo -n -u naudhiya "$LABBIN/agy" 300 </dev/null >/dev/null 2>&1 &
spid=$!
c=""
for i in $(seq 1 60); do c=$(pgrep -P "$spid" -x agy || true); [ -n "$c" ] && break; sleep 0.05; done
echo "${c:-$spid}" > "$NMD_PID"
wait
EOF
chmod 755 "$LAB/poolbin/agy"
( cd "$REPO" && exec env -u FM_TASK_ID NMD_ENV_OUT="$LAB/nm.env" NMD_PID="$LAB/nm.pid" LABBIN="$LAB/bin" \
    FM_HOME="$LAB/home2" FM_STATE_OVERRIDE="$LAB/home2/state" FM_NM_HERDR_TAB=off \
    FM_AGY_POOL_BIN="$LAB/poolbin/agy" setsid "$WT/bin/agy-pool/nm-agy" \
    --model gemini-4-neon-medium -p "Focus findings on risks introduced by changed code" ) </dev/null >/dev/null 2> "$LAB/nm.err" &
NMROOT=$!
i=0; while [ ! -s "$LAB/nm.pid" ]; do i=$((i+1)); [ $i -lt 100 ] || { echo "SETUP FAILED (nm)"; break; }; sleep 0.1; done
sleep 0.4
NMPID=$(cat "$LAB/nm.pid" 2>/dev/null || true)
echo "nm-agy pid=$NMROOT -> pool launcher process comm? $(ps -o comm= -p $NMROOT 2>/dev/null); pool victim pid=$NMPID ($(ps -o user=,comm= -p "${NMPID:-0}" 2>/dev/null))"
echo "--- task env visible in the launched pool launcher's /proc/<pid>/environ ---"
grep -E '^(FM_AGY_TASK|FM_TASK_ID)=' "$LAB/nm.env" || echo "(none)"
grep '^NMD-ARGS' "$LAB/nm.env"
echo "--- nm-agy stderr ---"; cat "$LAB/nm.err"
out4=$(POOL_CONF="$POOLCONF" FM_AGY_STATE_DIR="$LAB/state" "$POOL" --release task-nm2 2>&1); rc4=$?
sleep 0.6
echo "release task-nm2: rc=$rc4 output=$(echo "$out4" | grep -v 'environ: No such file')"
if [ -n "$NMPID" ] && [ ! -e "/proc/$NMPID" ]; then echo "nm pool victim $NMPID GONE (released)"; else echo "nm pool victim $NMPID STILL ALIVE"; fi
echo

echo "=== cleanup ==="
for f in "$LAB"/*.pids; do for p in $(cat "$f"); do kill -KILL "$p" 2>/dev/null; done; done
[ -s "$LAB/nm.pid" ] && sudo -n -u naudhiya kill -KILL "$(cat "$LAB/nm.pid")" 2>/dev/null
for p in "$ROOT_A" "$ROOT_B" "$ROOT_C" "$ROOT_D" "$NMROOT"; do kill -KILL "$p" 2>/dev/null; done
sudo -n -u naudhiya pkill -KILL -f "$LAB/bin/agy 300" 2>/dev/null
rm -rf "$LAB"
echo "cleanup done; lab removed"
