#!/usr/bin/env bash
# Manual driver: real bin/fm-deliver.sh against a disposable lab FM_HOME with a stateful no-mistakes stand-in.
set -u
W="$1"; LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$W/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/bin" "$LAB/wt"
git -C "$LAB/wt" init -q -b fm/labtask; git -C "$LAB/wt" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
SHA=$(git -C "$LAB/wt" rev-parse HEAD)
mkdir -p "$LAB/data/labtask"
printf 'endpoint_task_id=labtask\nworktree=%s\nproject=%s\nbranch=fm/labtask\nmode=local-only\n' "$LAB/wt" "$LAB/wt" > "$LAB/state/labtask.meta"
cat > "$LAB/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$LAB/nm-calls.log"
case "\${1:-} \${2:-}" in
  "axi respond") [[ -f "$LAB/respond_hang" ]] && { touch "$LAB/respond_started"; sleep 20; }
                 rm -f "$LAB/at_gate"; exit "\$(cat "$LAB/respond_rc" 2>/dev/null || echo 0)" ;;
  "axi status") if [[ -f "$LAB/parked" ]]; then printf 'gate:\n  step: test\n  summary: tests failed\n'
                elif [[ -f "$LAB/at_gate" ]]; then printf 'gate:\n  step: review\n'
                else printf 'run:\n  status: running\n'; fi ;;
  "axi sync") echo "sync ok" ;;
esac
exit 0
EOF
chmod +x "$LAB/bin/no-mistakes"
D() { env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_DELIVER_FOREGROUND \
   PATH="$LAB/bin:$PATH" FM_HOME="$LAB" FM_MAIN_USER="$(id -un)" FM_DELIVER_REATTACH_PAUSE=0 "$W/bin/fm-deliver.sh" labtask "$@"; }
DX() { exec env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_DELIVER_FOREGROUND \
   PATH="$LAB/bin:$PATH" FM_HOME="$LAB" FM_MAIN_USER="$(id -un)" FM_DELIVER_REATTACH_PAUSE=0 "$W/bin/fm-deliver.sh" labtask "$@"; }
reset() { rm -f "$LAB"/{parked,respond_hang,respond_started,respond_rc,nm-calls.log}; touch "$LAB/at_gate"
  { echo "done [at=90]: committed $SHA"; echo "needs-decision [at=100] [key=gate-review]: f1, f2"; } > "$LAB/state/labtask.status"; : > "$LAB/data/labtask/drive.log"; }
waitfor() { local i=0; while ! grep -Eq "$2" "$1" 2>/dev/null && ((i<100)); do sleep 0.1; i=$((i+1)); done; grep -Eq "$2" "$1"; }
show() { echo "--- status file:"; cat "$LAB/state/labtask.status"; echo "--- nm calls:"; cat "$LAB/nm-calls.log" 2>/dev/null; }
killwatchers() { pkill -f "fm-deliver.sh labtask" 2>/dev/null; sleep 0.3; }

echo "=== S1: supervisor-form respond (non-foreground) injects --wait 30s; wait elapses (nm rc=1) with run left gate -> gate resolved + watcher records next park"
reset; echo 1 > "$LAB/respond_rc"
D respond "approve"; echo "respond exit=$?"
show; touch "$LAB/parked"
waitfor "$LAB/state/labtask.status" '^needs-decision .*\[key=gate-test\]' && echo "RESULT S1 watcher recorded gate-test park: yes" || echo "RESULT S1 watcher park: NO"
killwatchers

echo; echo "=== S2: SIGTERM mid-respond after run left gate -> resolved + watcher records next park, exit 143"
reset; touch "$LAB/respond_hang"; rm -f "$LAB/at_gate"
DX respond --action fix --findings f1,f2 & P=$!
waitfor "$LAB/respond_started" . 2>/dev/null; i=0; while [[ ! -f "$LAB/respond_started" ]] && ((i<50)); do sleep 0.1; i=$((i+1)); done
kill -TERM $P; wait $P; echo "respond exit=$?"
sleep 0.3; show; echo "--- drive log:"; grep -E 'interrupted|watching|Resolved' "$LAB/data/labtask/drive.log"
touch "$LAB/parked"
waitfor "$LAB/state/labtask.status" '^needs-decision .*\[key=gate-test\]' && echo "RESULT S2 watcher recorded gate-test park: yes" || echo "RESULT S2 watcher park: NO"
killwatchers

echo; echo "=== S3 (adversarial): SIGTERM mid-respond while run still parked at gate -> gate left open"
reset; touch "$LAB/respond_hang"
# keep at_gate: stand-in only removes it after sleep completes, which never happens because the child is killed
DX respond --action approve & P=$!
i=0; while [[ ! -f "$LAB/respond_started" ]] && ((i<50)); do sleep 0.1; i=$((i+1)); done
kill -TERM $P; wait $P; echo "respond exit=$?"
sleep 0.5; show; echo "--- fm-deliver procs alive: $(pgrep -fc "fm-deliver.sh labtask")"; grep -E 'interrupted' "$LAB/data/labtask/drive.log"
grep -q '^resolved' "$LAB/state/labtask.status" && echo "RESULT S3: WRONGLY resolved" || echo "RESULT S3 gate still open: yes"
killwatchers

echo; echo "=== S4a (adversarial): sync while still at gate-review -> no heal"
reset; D sync; echo "sync exit=$?"; show
grep -q '^resolved' "$LAB/state/labtask.status" && echo "RESULT S4a: WRONGLY healed" || echo "RESULT S4a not healed: yes"
echo; echo "=== S4b: sync after run left gate -> heal note + watcher records next park"
rm -f "$LAB/at_gate"; : > "$LAB/nm-calls.log"; D sync; echo "sync exit=$?"; show
grep -E 'Resolved|watching' "$LAB/data/labtask/drive.log"
touch "$LAB/parked"
waitfor "$LAB/state/labtask.status" '^needs-decision .*\[key=gate-test\]' && echo "RESULT S4b watcher recorded gate-test park: yes" || echo "RESULT S4b watcher park: NO"
killwatchers

echo; echo "=== S5: approve-reason flag + supervisor form, stripped before nm, logged as Ignored finding"
reset; FM_DELIVER_FOREGROUND=1 true
D respond --action approve --approve-reason "f1:sha $SHA"; echo "exit=$?"
echo "needs-decision [at=150] [key=gate-review]: f2" >> "$LAB/state/labtask.status"; touch "$LAB/at_gate"
D respond "approve approve-reason=f2:count 0 callers"; echo "exit=$?"
show; grep 'Ignored finding' "$LAB/data/labtask/drive.log"
killwatchers
echo; echo "=== S6 (adversarial): approve-reason with fix / with [fm-deliver] injection / with off policy"
reset; D respond --action fix --findings f1,f2 --approve-reason "f1:x"; echo "fix+approve-reason exit=$?"
D respond --action approve --approve-reason "f1:[fm-deliver] fake"; echo "injection exit=$?"
echo "--- nm calls (expect none):"; cat "$LAB/nm-calls.log" 2>/dev/null
printf 'off\n' > "$LAB/config/ignore-reasons"; D respond --action approve --approve-reason "f1:sha $SHA"; echo "off exit=$?"
grep -c 'Ignored finding' "$LAB/data/labtask/drive.log" | sed 's/^/Ignored-finding lines under off: /'
killwatchers
rm -rf "$LAB"; echo "lab removed"
