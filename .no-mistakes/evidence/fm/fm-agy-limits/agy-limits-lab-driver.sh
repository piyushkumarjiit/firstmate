#!/usr/bin/env bash
# Live validation driver for the fm-agy-pool limits change (PR 1).
# Drives the REAL bin/agy-pool/agy launcher (bin/fm-agy-pool.sh) end to end in a
# throwaway lab: disposable pool config, state dir, usage log, a stand-in for the
# external `agy` CLI (real agy needs privileged pool accounts, Google sign-in and
# quota), and real operating-system processes counted by pgrep for account load.
set -u
REPO=$1
LABROOT=$2
SLEEPERS=("")
declare -a SLEEPER_PIDS=()
FAILED=0

say() { printf '\n=== %s ===\n' "$*"; }
ck() {  # <description> <actual> <expected>
  if [[ "$2" == "$3" ]]; then printf 'PASS  %s (got: %s)\n' "$1" "$2"
  else printf 'FAIL  %s (got: %s, want: %s)\n' "$1" "$2" "$3"; FAILED=1; fi
}
cknonempty() {  # <description> <actual>
  if [[ -n "$2" ]]; then printf 'PASS  %s (%s)\n' "$1" "$2"
  else printf 'FAIL  %s (empty)\n' "$1"; FAILED=1; fi
}
ckcontains() {  # <description> <text> <needle>
  if [[ "$2" == *"$3"* ]]; then printf 'PASS  %s\n      found: %s\n' "$1" "$3"
  else printf 'FAIL  %s\n      text: %s\n      missing: %s\n' "$1" "$2" "$3"; FAILED=1; fi
}

mklab() {  # <name> <account...>
  LAB=$LABROOT/$1
  shift
  rm -rf "$LAB"; mkdir -p "$LAB/bin" "$LAB/state"
  printf '%s\n' "$@" > "$LAB/pool.conf"
  : > "$LAB/unauth"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$LAB/bin/id"
  # sudo boundary stand-in: this single-user host has no privileged pool accounts
  # for the lab, so privilege escalation itself is the mocked boundary.
  cat > "$LAB/bin/sudo" <<EOF
#!/usr/bin/env bash
T=""
while [ \$# -gt 0 ]; do case "\$1" in -n|-H) shift ;; -u) T="\$2"; shift 2 ;; *) break ;; esac; done
if [ "\${1:-}" = test ]; then ! grep -qx "\$T" "$LAB/unauth"; exit \$?; fi
SUDO_TARGET_USER="\$T" exec "\$@"
EOF
  # Real process count: count the operating system's live `agy` processes that
  # carry this account's lab marker (one uid stands in for several accounts).
  cat > "$LAB/bin/pgrep-load" <<EOF
#!/usr/bin/env bash
u=""
while [ \$# -gt 0 ]; do case "\$1" in -u) u="\$2"; shift 2 ;; *) shift ;; esac; done
n=0
for p in \$(/usr/bin/pgrep -u "\$(/usr/bin/id -un)" -x agy 2>/dev/null); do
  tr '\\0' ' ' < "/proc/\$p/cmdline" 2>/dev/null | grep -Eq "lab-acct=\${u}( |\$)" && n=\$(( n + 1 ))
done
printf '%s\\n' "\$n"
(( n > 0 ))
EOF
  mkdir -p "$LAB/hold"
  printf '#!/bin/bash\n/usr/bin/sleep ${2:-900}\n' > "$LAB/hold/agy"
  chmod +x "$LAB/hold/agy"
  # External agy CLI stand-in: catalog + /usage output, and an agent run.
  cat > "$LAB/bin/agy" <<EOF
#!/usr/bin/env bash
u="\${SUDO_TARGET_USER:-unknown}"
printf '%s|%s\\n' "\$u" "\$*" >> "$LAB/live.log"
if [ "\${1:-}" = models ]; then
  cat "$LAB/models.\$u" 2>/dev/null || printf 'gemini-4-hydrogen-high\\tGemini 4 Hydrogen (High)\\n'
  exit 0
fi
if [ "\${1:-}" = -p ] && [ "\${2:-}" = /usage ]; then
  printf '%s\\n' "\$u" >> "$LAB/usage_calls.log"
  if [ -f "$LAB/usage.\$u" ]; then cat "$LAB/usage.\$u"; else
    printf 'Gemini Models\\tWeekly Limit Remaining\\t90%%\\t2026-11-29T00:00:00Z\\n'
    printf 'Gemini Models\\tFive Hour Limit Remaining\\t90%%\\t2026-11-22T20:00:00Z\\n'
  fi
  exit 0
fi
printf '%s\\n' "\$u" >> "$LAB/run_calls.log"
if [ -f "$LAB/hold_sec" ]; then
  "$LAB/hold/agy" "lab-acct=\$u" "\$(cat "$LAB/hold_sec")" </dev/null >/dev/null 2>&1 &
  hp=\$!
  /usr/bin/sleep "\$(cat "$LAB/hold_sec")"
  kill "\$hp" 2>/dev/null || true
fi
exit 0
EOF
  chmod +x "$LAB/bin/"*
  : > "$LAB/run_calls.log"; : > "$LAB/usage_calls.log"
}

catalog() {  # <account> <model...>
  local u=$1; shift
  jq -nc --argjson ts "$(date +%s)" --args '{fetched_at: $ts, models: $ARGS.positional}' "$@" > "$LAB/state/$u.models.json"
}

load_agents() {  # <account> <n>  -> start n real agy processes carrying the marker
  local u=$1 n=$2 i
  for (( i=0; i<n; i++ )); do
    "$LAB/hold/agy" "lab-acct=$u" </dev/null >/dev/null 2>&1 &
    SLEEPER_PIDS+=("$!")
  done
}
stop_agents() {
  local p
  for p in ${SLEEPER_PIDS[@]+"${SLEEPER_PIDS[@]}"}; do kill "$p" 2>/dev/null; done
  SLEEPER_PIDS=()
  sleep 0.2
}

pool() {  # <args...>  -> sets RC, OUT
  RC=0
  OUT=$(env -u FM_AGY_MAX_ACTIVE -u FM_AGY_AGENTS_PER_ACCOUNT -u FM_AGY_USER \
    PATH="$LAB/bin:$PATH" POOL_CONF="$LAB/pool.conf" AGY_BIN="$LAB/bin/agy" \
    FM_AGY_STATE_DIR="$LAB/state" FM_AGY_USAGE_LOG="$LAB/usage.jsonl" \
    FM_AGY_PGREP="$LAB/bin/pgrep-load" FM_AGY_PACING_SEC=0 \
    "$REPO/bin/agy-pool/agy" "$@" 2>&1) || RC=$?
}
poolex() {  # <VAR=VAL> -- <args...>
  local -a extra=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do extra+=("$1"); shift; done
  shift
  RC=0
  OUT=$(env -u FM_AGY_MAX_ACTIVE -u FM_AGY_AGENTS_PER_ACCOUNT -u FM_AGY_USER PATH="$LAB/bin:$PATH" \
    POOL_CONF="$LAB/pool.conf" AGY_BIN="$LAB/bin/agy" FM_AGY_STATE_DIR="$LAB/state" \
    FM_AGY_USAGE_LOG="$LAB/usage.jsonl" FM_AGY_PGREP="$LAB/bin/pgrep-load" FM_AGY_PACING_SEC=0 \
    ${extra[@]+"${extra[@]}"} "$REPO/bin/agy-pool/agy" "$@" 2>&1) || RC=$?
}
ps_snapshot() { ps -eo pid,user,comm,args | awk '$3=="agy"' | grep -c "lab-acct=" ; }

########################################################################
say "S1: a launch spreads to an idle Hydrogen account instead of packing the last-used busy one"
mklab s1 gpro1 gpro2 gpro3
catalog gpro1 gemini-4-hydrogen-high; catalog gpro2 gemini-4-hydrogen-high; catalog gpro3 gemini-4-hydrogen-high
load_agents gpro1 1; sleep 0.3
printf 'gpro1\n' > "$LAB/state/last-active"
printf 'real agy processes with an account marker: %s\n' "$(ps_snapshot)"
: > "$LAB/run_calls.log"; : > "$LAB/usage_calls.log"
pool --model gemini-4-hydrogen-high -p hi
ck "launch exit status" "$RC" 0
ck "account chosen while gpro1 (last-active) is busy" "$(cat "$LAB/run_calls.log")" "gpro2"
ck "live start reading taken on the chosen account" "$(sort -u "$LAB/usage_calls.log")" "gpro2"
say "S1b: at the Hydrogen account limit (2), the next launch reuses a running account, never idle gpro3"
load_agents gpro2 1; sleep 0.3
: > "$LAB/run_calls.log"
pool --model gemini-4-hydrogen-high -p hi
ck "launch exit status at the account limit" "$RC" 0
PICKED=$(cat "$LAB/run_calls.log")
if [[ "$PICKED" == "gpro1" || "$PICKED" == "gpro2" ]]; then
  printf 'PASS  third agent joined a running account (%s), not idle gpro3\n' "$PICKED"
else printf 'FAIL  third agent went to %s\n' "$PICKED"; FAILED=1; fi
stop_agents

########################################################################
say "S2: the per-account limit of 3 agents refuses a 4th agent (asserted on live kernel process counts)"
mklab s2 gpro1 gpro2
catalog gpro1 gemini-4-hydrogen-high; catalog gpro2 gemini-4-hydrogen-high
load_agents gpro1 3; load_agents gpro2 3; sleep 0.3
printf 'real agy processes per account marker:\n'; ps -eo pid,user,comm,args | awk '$3=="agy"' | grep "lab-acct=" | sed 's/^/  /'
pool --check-capacity gpro1
ck "check-capacity on a full named account" "$RC" 75
ckcontains "refusal names the account's live load" "$OUT" "gpro1=3/3"
pool --check-capacity
ck "check-capacity for an unnamed Hydrogen launch" "$RC" 75
: > "$LAB/run_calls.log"
pool --user gpro1 --model gemini-4-hydrogen-high -p hi
ck "--user on a full account" "$RC" 75
ck "nothing started on the full account" "$(wc -l < "$LAB/run_calls.log")" 0
stop_agents
load_agents gpro1 2; load_agents gpro2 3; sleep 0.3
pool --check-capacity gpro1
ck "check-capacity at 2/3 on the named account" "$RC" 0
stop_agents

########################################################################
say "S3: Hydrogen and Neon limits are independent and Hydrogen never spills onto Neon for capacity"
mklab s3 gpro1 gpro2 neon1 neon2
catalog gpro1 gemini-4-hydrogen-high; catalog gpro2 gemini-4-hydrogen-high
catalog neon1 gemini-4-neon-medium gemini-4-hydrogen-high
catalog neon2 gemini-4-neon-medium gemini-4-hydrogen-high
load_agents gpro1 3; load_agents gpro2 3; sleep 0.3
: > "$LAB/run_calls.log"
pool --model gemini-4-neon-medium -p hi
ck "Neon launch with Hydrogen full" "$RC" 0
ck "Neon launch landed on a Neon account" "$(cat "$LAB/run_calls.log")" "neon1"
: > "$LAB/run_calls.log"
pool --model gemini-4-hydrogen-high -p hi
ck "Hydrogen launch with Hydrogen full" "$RC" 75
ck "Hydrogen started nothing (no Neon spill for capacity)" "$(wc -l < "$LAB/run_calls.log")" 0
ckcontains "Hydrogen refusal names the capacity detail" "$OUT" "pool at capacity"
stop_agents
load_agents neon1 1; load_agents neon2 1; sleep 0.3
pool --check-capacity "" gemini-4-neon-medium
ck "Neon check with both Neon accounts at 1/3" "$RC" 0
stop_agents

########################################################################
say "S4: limits are a config file (no hardcoded cap); --status shows them and per-account agent counts"
mklab s4 gpro1 gpro2
catalog gpro1 gemini-4-hydrogen-high; catalog gpro2 gemini-4-hydrogen-high
printf '# lab limits\nhydrogen_accounts = 1\nagents_per_account=2\nneon_accounts=zero\n' > "$LAB/gpro-limits.conf"
load_agents gpro1 2; sleep 0.3
pool --status
ck "--status exit" "$RC" 0
STATUS_LINE=$(printf '%s\n' "$OUT" | head -n 1)
ckcontains "--status prints the configured limits" "$STATUS_LINE" "limits: 1 hydrogen and 2 neon accounts in use at once, 2 agents per account"
ckcontains "--status prints the invalid key's default (neon_accounts=zero ignored)" "$STATUS_LINE" "2 neon"
ckcontains "--status row shows the live agent count" "$OUT" "2/2"
pool --check-capacity
ck "file limit (1 hydrogen account, 2 agents) refuses" "$RC" 75
poolex FM_AGY_MAX_ACTIVE=2 -- --check-capacity
ck "FM_AGY_MAX_ACTIVE=2 overrides the file" "$RC" 0
poolex FM_AGY_AGENTS_PER_ACCOUNT=3 -- --check-capacity
ck "FM_AGY_AGENTS_PER_ACCOUNT=3 overrides the file" "$RC" 0
stop_agents
say "S4b: with no limits file the captain's defaults apply (2 / 2 / 3)"
mklab s4b gpro1 gpro2
catalog gpro1 gemini-4-hydrogen-high; catalog gpro2 gemini-4-hydrogen-high
pool --status
ckcontains "default limits printed with no limits file" "$(printf '%s\n' "$OUT" | head -n 1)" "limits: 2 hydrogen and 2 neon accounts in use at once, 3 agents per account"
printf 'agents_per_account=0\nhydrogen_accounts=junk\n' > "$LAB/gpro-limits.conf"
pool --status
ckcontains "invalid values keep the defaults" "$(printf '%s\n' "$OUT" | head -n 1)" "limits: 2 hydrogen and 2 neon accounts in use at once, 3 agents per account"

########################################################################
say "S5: two launches racing for one account slot: one runs, one exits 75 (select.lock)"
mklab s5 gpro1
catalog gpro1 gemini-4-hydrogen-high
echo 2 > "$LAB/hold_sec"
: > "$LAB/run_calls.log"
env -u FM_AGY_MAX_ACTIVE PATH="$LAB/bin:$PATH" POOL_CONF="$LAB/pool.conf" AGY_BIN="$LAB/bin/agy" \
  FM_AGY_STATE_DIR="$LAB/state" FM_AGY_USAGE_LOG="$LAB/usage.jsonl" \
  FM_AGY_PGREP="$LAB/bin/pgrep-load" FM_AGY_PACING_SEC=0 FM_AGY_AGENTS_PER_ACCOUNT=1 \
  "$REPO/bin/agy-pool/agy" --model gemini-4-hydrogen-high -p one >/dev/null 2>&1 &
P1=$!
env -u FM_AGY_MAX_ACTIVE PATH="$LAB/bin:$PATH" POOL_CONF="$LAB/pool.conf" AGY_BIN="$LAB/bin/agy" \
  FM_AGY_STATE_DIR="$LAB/state" FM_AGY_USAGE_LOG="$LAB/usage.jsonl" \
  FM_AGY_PGREP="$LAB/bin/pgrep-load" FM_AGY_PACING_SEC=0 FM_AGY_AGENTS_PER_ACCOUNT=1 \
  "$REPO/bin/agy-pool/agy" --model gemini-4-hydrogen-high -p two >/dev/null 2>&1 &
P2=$!
R1=0; R2=0
wait "$P1" || R1=$?
wait "$P2" || R2=$?
CK_SORTED=$(printf '%s\n%s\n' "$R1" "$R2" | sort -n | tr '\n' ' ')
ck "the two racing launches' exit statuses" "$CK_SORTED" "0 75 "
ck "number of agent runs started" "$(wc -l < "$LAB/run_calls.log")" 1
rm -f "$LAB/hold_sec"

say "driver finished"
if (( FAILED )); then printf 'RESULT: FAIL\n'; exit 1; fi
printf 'RESULT: PASS\n'
