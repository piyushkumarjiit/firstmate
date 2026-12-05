#!/usr/bin/env bash
# Drive the real bin/fm-agy-pool.sh (stub sudo + stub agy that runs 6s) with a
# task id so keep_group_access starts its background helpers, then probe the
# pool's select lock while agy is still running.
set -u
BIN=$1   # bin dir holding the fm-agy-pool.sh under test
FX=$(mktemp -d "${TMPDIR:-/tmp}/fm-lockleak.XXXXXX")
mkdir -p "$FX/bin" "$FX/state" "$FX/home/state" "$FX/home/data/t1"
echo gpro1 > "$FX/pool.conf"; : > "$FX/models.conf"
cat > "$FX/bin/sudo" <<'EOF'
#!/usr/bin/env bash
T=""; while [[ $# -gt 0 ]]; do case "$1" in -n|-H) shift;; -u) T="$2"; shift 2;; *) break;; esac; done
if [[ "${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="$T" exec "$@"
EOF
cat > "$FX/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t90%%\t2026-11-29T00:00:00Z\n"
  printf "Gemini Models\tFive Hour Limit Remaining\t90%%\t2026-11-22T20:00:00Z\n"; exit 0; fi
touch "$FM_FX/agy-running"; sleep 6; rm -f "$FM_FX/agy-running"; exit 0
EOF
cat > "$FX/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" || "${1:-}" == "-un" ]]; then exec /usr/bin/id "$@"; fi
exit 0
EOF
cat > "$FX/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
# real-pgrep stand-in: count 1 for the account while the stub agy is running
if [ -e "$FM_FX/agy-running" ]; then echo 1; exit 0; fi
echo 0; exit 1
EOF
chmod +x "$FX/bin/"*
env PATH="$FX/bin:$PATH" POOL_CONF="$FX/pool.conf" MODELS_CONF="$FX/models.conf" \
  AGY_BIN="$FX/bin/agy" FM_AGY_STATE_DIR="$FX/state" FM_AGY_USAGE_LOG="$FX/usage.jsonl" \
  FM_AGY_PGREP="$FX/bin/pgrep" FM_AGY_PACING_SEC=0 FM_TASK_ID=t1 FM_HOME="$FX/home" FM_FX="$FX" \
  "$BIN/fm-agy-pool.sh" --user gpro1 -p hello >"$FX/out" 2>&1 </dev/null &
POOLPID=$!
sleep 2.5
echo "pool pid $POOLPID alive: $([ -d /proc/$POOLPID ] && echo yes || echo no)"
t0=$(date +%s.%N)
if flock -w 1 "$FX/state/select.lock" true; then
  echo "RESULT: second caller acquired select.lock within 1s (lock released)"
else
  echo "RESULT: select.lock STILL HELD while agy runs (second caller blocked >1s)"
fi
echo "kernel flock entries on select.lock: $(grep -c ":$(stat -c %i "$FX/state/select.lock") " /proc/locks)"
echo "pool still running agy: $([ -e "$FX/agy-running" ] && echo yes || echo no)"
echo "processes holding select.lock while agy still runs:"
for p in /proc/[0-9]*; do
  for f in "$p"/fd/*; do
    [ "$(readlink "$f" 2>/dev/null)" = "$FX/state/select.lock" ] && echo "  pid ${p#/proc/} fd ${f##*/}: $(tr '\0' ' ' < "$p/cmdline" | cut -c1-90)"
  done
done 2>/dev/null
wait $POOLPID; echo "pool exit=$?"; sed 's/^/  pool: /' "$FX/out"
sleep 1.5; rm -rf "$FX"
