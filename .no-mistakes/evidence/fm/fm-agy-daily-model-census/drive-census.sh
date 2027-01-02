#!/usr/bin/env bash
# Drives bin/fm-agy-model-census.sh and bin/fm-agy-pool.sh --check-model against a
# disposable state dir, pool conf, and stub agy/sudo (stand-ins for the external
# Google agy CLI and the per-account sudo hop). Usage: drive-census.sh <worktree>
set -u
WT="$1"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-census-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
mkdir -p "$LAB/bin" "$LAB/state"
cat > "$LAB/bin/agy" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == models ]] || { echo "unexpected: $*" >&2; exit 2; }
echo "$(date +%s) $FM_STUB_USER" >> "$FM_STUB_CALLS"
case "$FM_STUB_USER" in
  hydro1) printf 'gemini-3.8-flash-high\tFlash\ngemini-4-hydrogen-high\tHydrogen\n' ;;
  neon1)  printf 'gemini-3.8-flash-high\tFlash\ngemini-4-neon-high\tNeon (High)\n' ;;
  neon2)  printf 'Fetching models...\ngemini-4-neon-low\tNeon (Low)\n' ;;
  broken) echo "Error: auth failed for someone.secret@example.com token ya29.abcdef" >&2; exit 1 ;;
esac
EOF
cat > "$LAB/bin/sudo" <<'EOF'
#!/usr/bin/env bash
u=""; while [[ $# -gt 0 ]]; do case "$1" in -n|-H) shift;; -u) u="$2"; shift 2;; *) break;; esac; done
FM_STUB_USER="$u" exec "$@"
EOF
chmod +x "$LAB/bin/agy" "$LAB/bin/sudo"
printf '# pool\nhydro1\nneon1\nneon2\nbroken\n' > "$LAB/pool.conf"
export PATH="$LAB/bin:$PATH" AGY_BIN="$LAB/bin/agy" FM_AGY_STATE_DIR="$LAB/state" \
  FM_AGY_FQD_LOCK_CONF="$LAB/no-fqd.conf" POOL_CONF="$LAB/pool.conf" FM_STUB_CALLS="$LAB/calls" \
  FM_AGY_FQD_URL=off FM_AGY_LIMITS_CONF="$LAB/none.conf"
old=$(( $(date +%s) - 4*86400 ))
# 4-day-old caches (the incident): neon1 stale, broken stale
printf '{"user":"neon1","fetched_at":%d,"models":["gemini-3.8-flash-high"]}\n' "$old" > "$LAB/state/neon1.models.json"
printf '{"user":"broken","fetched_at":%d,"models":["old-model"]}\n' "$old" > "$LAB/state/broken.models.json"

echo "=== S1 before census: pool view of neon1 with 4-day-old cache ==="
bash "$WT/bin/fm-agy-pool.sh" --check-model gemini-4-neon-high neon1; echo "check-model rc=$?"

echo; echo "=== S2 census run (pacing 2s, default lock wait) while another pool query holds live-query.lock for 6s ==="
: > "$LAB/state/live-query.lock"
( exec 9>>"$LAB/state/live-query.lock"; flock -x 9; sleep 6 ) & holder=$!
sleep 0.3
start=$(date +%s)
FM_AGY_PACING_SEC=2 FM_AGY_LIVE_TIMEOUT=5 bash "$WT/bin/fm-agy-model-census.sh"; rc=$?
wait "$holder"
echo "census rc=$rc (expect 1: one account failed) elapsed=$(( $(date +%s) - start ))s"
echo "--- agy call timestamps (pacing between accounts):"; cat "$LAB/calls"
echo "--- model-census.txt:"; cat "$LAB/state/model-census.txt"
echo "--- model-census.log:"; cat "$LAB/state/model-census.log"
echo "--- caches:"; for f in "$LAB"/state/*.models.json; do echo "$(basename "$f"): $(cat "$f")"; done
echo "--- email/token leak check (summary+log+caches):"
if grep -rEl '@|ya29|example\.com' "$LAB/state" 2>/dev/null; then echo LEAK; else echo "none"; fi

echo; echo "=== S3 after census: pool consumes refreshed caches ==="
bash "$WT/bin/fm-agy-pool.sh" --check-model gemini-4-neon-high neon1; echo "neon1 neon-high rc=$? (expect 0)"
bash "$WT/bin/fm-agy-pool.sh" --check-model gemini-4-neon-high hydro1; echo "hydro1 neon-high rc=$? (expect 1)"
bash "$WT/bin/fm-agy-pool.sh" --check-model gemini-4-neon-high broken; echo "broken neon-high rc=$? (expect 0 unvalidated, stale kept)"

echo; echo "=== S4 second run appends log, overwrites summary ==="
printf 'hydro1\nneon1\n' > "$LAB/pool2.conf"
POOL_CONF="$LAB/pool2.conf" FM_AGY_PACING_SEC=0 bash "$WT/bin/fm-agy-model-census.sh"; echo "rc=$? (expect 0)"
echo "log lines: $(wc -l < "$LAB/state/model-census.log") (expect 6)"; cat "$LAB/state/model-census.txt"

echo; echo "=== S5 adversarial: bad args and empty pool ==="
bash "$WT/bin/fm-agy-model-census.sh" --bogus; echo "rc=$? (expect 2)"
: > "$LAB/empty.conf"; POOL_CONF="$LAB/empty.conf" bash "$WT/bin/fm-agy-model-census.sh"; echo "rc=$? (expect 0)"
