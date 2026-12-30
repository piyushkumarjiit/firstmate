#!/usr/bin/env bash
# Live driver: real bin/fm-agy-pool.sh + real /usr/local/bin/fqd-quota-reporter.mjs
# (its real classifier and HTTP client) posting to a disposable local FQD ingest stub.
# OS-account shims (sudo/id/pgrep), the FQD snapshot curl and the agy binary are
# fixtures; the launcher and reporter are the products under test.
set -u
WT="$1"; EV="$2"; SCEN="$3"
POOL="$WT/bin/fm-agy-pool.sh"
DRV="$(cd "$(dirname "$0")" && pwd)"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-nm-live.XXXXXX")
trap '[ "${SRV_PID:-0}" -gt 0 ] && kill "$SRV_PID" 2>/dev/null; [ -n "${KEEP:-}" ] && echo "kept $TMP_ROOT" || rm -rf "$TMP_ROOT"' EXIT

# Reuse the repo's own fixture shims (sudo/id/pgrep/curl/agy) for OS accounts.
eval "$(sed -n '/^make_fqd_pool_fixture() {/,/^}/p' "$WT/tests/fm-agy-pool.test.sh")"

iso() { date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
FW=$(iso 604800); PC=$(iso -300)
acct() { printf '{"provider":"antigravity","source":"local_linux","linuxHost":"192.168.2.162","linuxUser":"%s","status":"ok","operational":true,"hold":null,"advisoryCooldown":null,"ageSeconds":10,"fetchedAt":"%s","windows":[{"id":"gemini_weekly","remainingPct":%s,"resetsAt":"%s","exhausted":false}],"availableModels":[{"id":"gemini-4-hydrogen-high"}]}' "$1" "$PC" "$2" "$FW"; }

start_ingest() {
  INGEST_LOG="$FDIR/ingest.jsonl"; : > "$INGEST_LOG"
  coproc SRV { exec python3 -I "$DRV/fake_fqd_ingest.py" "$INGEST_LOG"; }
  SRV_PID=$SRV_PID
  read -r PORT <&"${SRV[0]}"
}
stop_ingest() { [ "${SRV_PID:-0}" -gt 0 ] && { kill "$SRV_PID" 2>/dev/null; wait "$SRV_PID" 2>/dev/null; }; SRV_PID=0; }

run_launcher() {  # args... ; env prefix via EXTRA array
  mkdir -p "$FDIR/home"
  local t0=$(date +%s.%N)
  env -u FM_AGY_FQD_REPORTER -u FM_AGY_SHORT_FAIL_DIR \
    HOME="$FDIR/home" TMPDIR="$FDIR/tmp" PATH="$FDIR/bin:$PATH" \
    POOL_CONF="$FDIR/pool.conf" MODELS_CONF="$FDIR/models.conf" \
    AGY_BIN="$FDIR/bin/agy" FM_AGY_STATE_DIR="$FDIR/state" \
    FM_AGY_USAGE_LOG="$FDIR/usage.jsonl" FM_AGY_PACING_SEC=0 \
    FM_AGY_QUOTA_SOURCE="${QSRC:-auto}" FM_AGY_FQD_URL="http://127.0.0.1:${PORT:-1}" \
    FM_AGY_FQD_HOST="192.168.2.162" FM_AGY_FQD_CONF=/nonexistent FM_AGY_FQD_CACERT=/nonexistent \
    FM_TEST_FQD_JSON="$FDIR/fqd.json" FM_TEST_MODELS_LOG="$FDIR/models_calls.log" \
    FQD_URL="http://127.0.0.1:${PORT:-1}" LOCAL_INGEST_TOKEN=nm-synthetic-token \
    FQD_HOST_LABEL=nm-lab-host FQD_AGY_USERS_FILE="$FDIR/pool.conf" \
    "${EXTRA[@]}" \
    bash "$POOL" "$@" >"$FDIR/out" 2>"$FDIR/err" </dev/null
  RC=$?
  ELAPSED=$(echo "$(date +%s.%N) - $t0" | bc)
}

show() {
  echo "--- launcher exit=$RC elapsed=${ELAPSED}s"
  echo "--- launcher stderr (tail):"; tail -n 6 "$FDIR/err" | sed 's/^/    /'
  echo "--- FQD ingest POSTs received: $(wc -l < "$INGEST_LOG")"
  [ -s "$INGEST_LOG" ] && jq -c '{path, user: .body.linuxUser, host: .body.linuxHost, status: .body.status, actionUrl: .body.actionUrl, errorMessage: .body.errorMessage}' "$INGEST_LOG" | sed 's/^/    /'
  return 0
}

NAVEEN_AGY='#!/usr/bin/env bash
user="${FM_TEST_SUDO_USER:-unknown}"
case "${1:-}" in models) printf "gemini-4-hydrogen-high\n"; exit 0;; esac
printf "Error: Eligibility check failed\n"
printf "Alternatively, try signing in with another account.\n"
printf "Please verify your account to continue.\n"
printf "https://accounts.google.com/v3/signin/continue?plt=AKsyntheticTOKEN\n"
exit 1'

EXTRA=()
case "$SCEN" in
naveen)
  FDIR=$(make_fqd_pool_fixture s1 naveen); start_ingest
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  printf '%s\n' "$NAVEEN_AGY" > "$FDIR/bin/agy"
  run_launcher --model gemini-4-hydrogen-high -p hello; show ;;
prelaunch)
  FDIR=$(make_fqd_pool_fixture s2 naveen); start_ingest
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  printf '%s\n' "$NAVEEN_AGY" > "$FDIR/bin/agy"
  : > "$FDIR/state/cache-clean.naveen.lock"
  flock -x "$FDIR/state/cache-clean.naveen.lock" sleep 5 & H=$!; sleep 0.3
  EXTRA=(FM_AGY_SHORT_FAIL_SEC=3)
  run_launcher --model gemini-4-hydrogen-high -p hello; wait $H; show
  grep -o 'Waiting for cache cleanup[^.]*' "$FDIR/err" | head -1 | sed 's/^/    pre-launch: /' ;;
livequery)
  FDIR=$(make_fqd_pool_fixture s3 "naveen,gpro2"); start_ingest
  echo '{"accounts":[]}' > "$FDIR/fqd.json"
  cat > "$FDIR/bin/agy" <<'EOF'
#!/usr/bin/env bash
user="${FM_TEST_SUDO_USER:-unknown}"
if [[ "${1:-}" == models ]]; then
  if [[ "$user" == naveen ]]; then
    printf 'Error: Eligibility check failed\nPlease verify your account to continue.\nhttps://accounts.google.com/v3/signin/continue?plt=AKliveTOKEN\n' >&2; exit 1
  fi
  printf 'gemini-4-hydrogen-high\n'; exit 0
fi
if [[ "${1:-}" == -p && "${2:-}" == /usage ]]; then
  printf 'Gemini Models\tWeekly\t80%%\t2030-01-01T00:00:00Z\nGemini Models\tFive-Hour\t85%%\t2030-01-01T05:00:00Z\n'; exit 0
fi
echo "worker ran as $user"; exit 0
EOF
  QSRC=live run_launcher --model gemini-4-hydrogen-high -p hello; show
  echo "--- worker stdout: $(cat "$FDIR/out")"
  echo "--- leftover live-err temp buffers: $(find "$FDIR/tmp" -name 'fm-agy-live-err.*' | wc -l)" ;;
negative)
  FDIR=$(make_fqd_pool_fixture s4 naveen); start_ingest
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  echo "== 4a generic worker failure (not a refusal)"
  printf '#!/usr/bin/env bash\necho "Error: failed to write file: permission denied"; exit 1\n' > "$FDIR/bin/agy"
  run_launcher --model gemini-4-hydrogen-high -p hello; show
  echo "== 4b long run whose output merely quotes the refusal then continues (FM_AGY_SHORT_FAIL_SEC=0)"
  printf '#!/usr/bin/env bash\nprintf "Here is the log you asked about:\\nError: Eligibility check failed\\nPlease verify your account to continue.\\nhttps://accounts.google.com/x?plt=q\\nDone summarising.\\n"; exit 1\n' > "$FDIR/bin/agy"
  EXTRA=(FM_AGY_SHORT_FAIL_SEC=0); run_launcher --model gemini-4-hydrogen-high -p hello; show; EXTRA=()
  echo "== 4c successful non-interactive run (exit 0)"
  printf '#!/usr/bin/env bash\necho ok; exit 0\n' > "$FDIR/bin/agy"
  run_launcher --model gemini-4-hydrogen-high -p hello; show ;;
failopen)
  FDIR=$(make_fqd_pool_fixture s5 naveen); INGEST_LOG="$FDIR/ingest.jsonl"; : > "$INGEST_LOG"
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  printf '%s\n' "$NAVEEN_AGY" > "$FDIR/bin/agy"
  # Port bound by nobody: FQD down.
  PORT=$(python3 -I -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
  echo "== 5a FQD ingest unreachable (connection refused on :$PORT)"
  run_launcher --model gemini-4-hydrogen-high -p hello; show
  echo "== 5b FQD ingest black-holes (accepts TCP, never answers)"
  coproc BH { exec python3 -I -c 'import socket,time,sys;s=socket.socket();s.bind(("127.0.0.1",0));s.listen(8);print(s.getsockname()[1],flush=True);c=[];
while True: c.append(s.accept())'; }
  read -r PORT <&"${BH[0]}"
  run_launcher --model gemini-4-hydrogen-high -p hello; show
  kill $BH_PID 2>/dev/null; wait $BH_PID 2>/dev/null ;;
blackhole)
  FDIR=$(make_fqd_pool_fixture s7 naveen); INGEST_LOG="$FDIR/ingest.jsonl"; : > "$INGEST_LOG"
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  printf '%s\n' "$NAVEEN_AGY" > "$FDIR/bin/agy"
  coproc BH { exec python3 -I -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));s.listen(8);print(s.getsockname()[1],flush=True);c=[]
while True: c.append(s.accept())'; }
  read -r PORT <&"${BH[0]}"
  echo "== FQD ingest black-holes on fresh fixture (accepts TCP, never answers)"
  FM_AGY_FQD_URL_SNAP=1 run_launcher --model gemini-4-hydrogen-high -p hello; show
  kill $BH_PID 2>/dev/null; wait $BH_PID 2>/dev/null ;;
term)
  FDIR=$(make_fqd_pool_fixture s6 naveen); start_ingest
  echo "{\"accounts\":[$(acct naveen 80)]}" > "$FDIR/fqd.json"
  cat > "$FDIR/bin/agy" <<EOF
#!/usr/bin/env bash
printf 'Error: VALIDATION_REQUIRED https://accounts.google.com/v3/signin/continue?plt=AKtermTOKEN\n'
touch "$FDIR/ready"; sleep 20
EOF
  ( run_launcher --model gemini-4-hydrogen-high -p hello; echo "$RC" > "$FDIR/rc" ) & RUNNER=$!
  for _ in $(seq 100); do [ -e "$FDIR/ready" ] && break; sleep 0.1; done
  sleep 0.3
  LP=$(pgrep -f "bash $POOL --model gemini-4-hydrogen-high" | head -1)
  echo "--- sending SIGTERM to launcher pid $LP (pane closed)"
  kill -TERM "$LP"; pkill -TERM -P "$LP" 2>/dev/null; wait "$RUNNER"
  RC=$(cat "$FDIR/rc"); ELAPSED=n/a; show ;;
esac
stop_ingest
