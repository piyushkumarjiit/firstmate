#!/usr/bin/env bash
# Live driver for fm/fqd-pool-4a: runs the real bin/agy-pool/agy (fm-agy-pool.sh)
# against disposable fixtures. Only the external boundaries are stubbed:
# `sudo` (just execs as the target-user label) and `agy` (prints a synthetic
# models / usage table). Real wall clock, real flock, real files.
set -u
WT="$1"
LINK="$WT/bin/agy-pool/agy"
BASE=$(mktemp -d "${TMPDIR:-/tmp}/fqd-lock-drive.XXXXXX")
trap 'rm -rf "$BASE"' EXIT
FW=$(( $(date +%s) + 604800 )); FW=$(date -u -d "@$FW" +%Y-%m-%dT%H:%M:%SZ)
F5=$(( $(date +%s) + 18000 )); F5=$(date -u -d "@$F5" +%Y-%m-%dT%H:%M:%SZ)

mkfx() {  # <fx> <users...>
  local fx=$1; shift
  mkdir -p "$fx/bin" "$fx/state"
  printf '%s\n' "$@" > "$fx/pool.conf"; : > "$fx/models.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fx/bin/id"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/sudo" <<EOF
#!/usr/bin/env bash
T=""
while [[ \$# -gt 0 ]]; do case "\$1" in -n|-H) shift ;; -u) T="\$2"; shift 2 ;; *) break ;; esac; done
if [[ "\${1:-}" == "test" ]]; then exit 0; fi
SUDO_TARGET_USER="\$T" exec "\$@"
EOF
  cat > "$fx/bin/agy" <<EOF
#!/usr/bin/env bash
u="\${SUDO_TARGET_USER:-unknown}"
printf '%s|%s|%s\n' "\$(date +%s)" "\$u" "\$*" >> "$fx/live.log"
if [[ "\${1:-}" == "models" ]]; then printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'; exit 0; fi
if [[ "\${1:-}" == "-p" && "\${2:-}" == "/usage" ]]; then
  printf "Gemini Models\tWeekly Limit Remaining\t42%%\t$FW\nGemini Models\tFive Hour Limit Remaining\t37%%\t$F5\n"
  [[ -f "$fx/usage_rc" ]] && exit "\$(cat "$fx/usage_rc")"
  exit 0
fi
echo "agy ran as \$u: \$*"
exit 0
EOF
  chmod +x "$fx/bin/"*
}
run() {  # <fx> [ENV=..] -- args
  local fx=$1; shift; local -a e=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do e+=("$1"); shift; done; shift
  local t0=$(date +%s.%N)
  OUT=$(env PATH="$fx/bin:$PATH" POOL_CONF="$fx/pool.conf" MODELS_CONF="$fx/models.conf" \
    AGY_BIN="$fx/bin/agy" FM_AGY_STATE_DIR="$fx/state" FM_AGY_USAGE_LOG="$fx/usage.jsonl" \
    FM_AGY_PGREP="$fx/bin/fake-pgrep" FM_AGY_QUOTA_SOURCE=live FM_AGY_FQD_URL=off \
    FM_AGY_PACING_SEC=0 "${e[@]}" "$LINK" "$@" 2>&1 </dev/null); RC=$?
  EL=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
  echo "  \$ agy $* -> rc=$RC elapsed=${EL}s"; sed 's/^/    | /' <<<"$OUT"
}
hdr() { echo; echo "=== $* ==="; }
mkfqd() { mkdir -p "$1/fqd"; : > "$1/fqd/live-query.lock"; : > "$1/fqd/last-live-query"
  chmod 0660 "$1/fqd/live-query.lock" "$1/fqd/last-live-query"
  printf '# FQD agy lock\nFQD_AGY_STATE_DIR=%s\n' "$1/fqd" > "$1/agy-lock.conf"; }
modes() { for f in "$@"; do [[ -e $f ]] && echo "  mode $(stat -c %a "$f") ${f#$BASE/}" || echo "  absent ${f#$BASE/}"; done; }

hdr "S1 FQD agy-lock.conf present: launch uses FQD lock, keeps 0660, updates FQD last-live-query"
fx=$BASE/s1; mkfx "$fx" gpro1; mkfqd "$fx"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" -- --model gemini-3.8-flash-high -p hi
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" -- --usage gpro1
modes "$fx/fqd/live-query.lock" "$fx/fqd/last-live-query" "$fx/state/live-query.lock" "$fx/state/last-live-query"
echo "  FQD last-live-query: $(cat "$fx/fqd/last-live-query")"
echo "  live agy calls: $(cut -d'|' -f2- "$fx/live.log" | tr '\n' ';')"

hdr "S2 No agy-lock.conf (host default path /etc/fqd/agy-lock.conf absent): pool's own lock, 0644 as before"
fx=$BASE/s2; mkfx "$fx" gpro1
run "$fx" -- --usage gpro1
modes "$fx/state/live-query.lock" "$fx/state/last-live-query"

hdr "S3 Malformed configs (export prefix, relative path, injection, missing dir): notice + fallback, never sourced"
fx=$BASE/s3; mkfx "$fx" gpro1; mkdir -p "$fx/fqd"
for c in "export FQD_AGY_STATE_DIR=$fx/fqd" "FQD_AGY_STATE_DIR=relative/dir" "FQD_AGY_STATE_DIR=\$(touch $fx/pwned)" "FQD_AGY_STATE_DIR=$fx/nonexistent"; do
  printf '%s\n' "$c" > "$fx/bad.conf"; rm -f "$fx/state/live-query.lock"
  echo "  conf: $c"
  run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/bad.conf" -- --usage gpro1
  modes "$fx/state/live-query.lock"
done
[[ -e $fx/pwned ]] && echo "  INJECTION EXECUTED" || echo "  injection not executed (pwned absent)"
echo "  quoted value accepted:"; printf 'FQD_AGY_STATE_DIR="%s"\n' "$fx/fqd" > "$fx/q.conf"; : > "$fx/fqd/live-query.lock"; : > "$fx/fqd/last-live-query"; chmod 0660 "$fx"/fqd/*
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/q.conf" -- --usage gpro1
echo "  FQD last-live-query: $(cat "$fx/fqd/last-live-query")"; modes "$fx"/fqd/*

hdr "S4 FQD dir has lock but no last-live-query: notice + fallback, pacing file kept in pool state"
fx=$BASE/s4; mkfx "$fx" gpro1; mkdir -p "$fx/fqd"; : > "$fx/fqd/live-query.lock"; chmod 0660 "$fx/fqd/live-query.lock"
printf 'FQD_AGY_STATE_DIR=%s\n' "$fx/fqd" > "$fx/agy-lock.conf"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" -- --usage gpro1
modes "$fx/fqd/live-query.lock" "$fx/fqd/last-live-query" "$fx/state/last-live-query"
echo "  FQD lock read-only (0440) variant:"; : > "$fx/fqd/last-live-query"; chmod 0440 "$fx/fqd/live-query.lock"; chmod 0660 "$fx/fqd/last-live-query"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" -- --usage gpro1

hdr "S5 Pacing honours a reporter's timestamp in FQD last-live-query (different account, PACING=4s)"
fx=$BASE/s5; mkfx "$fx" gpro1; mkfqd "$fx"
printf '%s\t%s\n' "$(date +%s)" "gpro9" > "$fx/fqd/last-live-query"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_PACING_SEC=4 -- --usage gpro1
echo "  FQD last-live-query now: $(cat "$fx/fqd/last-live-query")"

hdr "S6 Stuck reporter holds FQD live-query.lock: --usage times out after bounded wait (2s), agy not queried"
fx=$BASE/s6; mkfx "$fx" gpro1 gpro2 gpro3 gpro4; mkfqd "$fx"
( exec 9>>"$fx/fqd/live-query.lock"; flock -x 9; exec sleep 120 ) & H=$!; sleep 0.3
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=2 -- --usage gpro1

hdr "S7 Stuck lock during selection over 4 accounts with no catalog: one 2s wait total, not one per account"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=2 -- --model gemini-3.8-flash-high -p hi
echo "  'timed out after' count: $(grep -c 'timed out after' <<<"$OUT"); 'already timed out' count: $(grep -c 'already timed out' <<<"$OUT")"
echo "  live agy calls while stuck: $( [[ -s $fx/live.log ]] && cat "$fx/live.log" || echo none)"
echo "  leftover timeout markers: $(ls "$fx"/state/live-lock-timeout.* 2>/dev/null || echo none)"
kill "$H"; wait "$H" 2>/dev/null
echo "  after the reporter releases the lock, selection queries live again:"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/agy-lock.conf" FM_AGY_LIVE_LOCK_WAIT=2 -- --model gemini-3.8-flash-high -p hi

hdr "S8 agy prints usage then exits non-zero (124): --usage still reports the printed quota"
fx=$BASE/s8; mkfx "$fx" gpro1; echo 124 > "$fx/usage_rc"
run "$fx" FM_AGY_FQD_LOCK_CONF="$fx/none.conf" -- --usage gpro1
