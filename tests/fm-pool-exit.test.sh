#!/usr/bin/env bash
# Behavior tests for bin/fm-pool-exit.sh (finished pool builders free their slot).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "not ok - $*"; exit 1; }
pass() { echo "ok - $*"; }

mkdir -p "$TMP/state"
cat > "$TMP/control" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
EOS
chmod +x "$TMP/control"
export FAKE_LOG="$TMP/log" FM_HOME="$TMP" FM_POOL_EXIT_CONTROL="$TMP/control"
touch "$TMP/state/t1.meta"

printf 'working [at=1]: x\n' > "$TMP/state/t1.status"
"$ROOT/bin/fm-pool-exit.sh" t1 --once && fail "exited a builder that was still working"
[ ! -s "$FAKE_LOG" ] || fail "control called while builder working"

printf 'done [at=2]: committed abc\nworking [at=3]: resumed\n' > "$TMP/state/t1.status"
"$ROOT/bin/fm-pool-exit.sh" t1 --once && fail "exited after a later working line"

printf 'working [at=1]: x\ndone [at=2]: committed abc\n' > "$TMP/state/t1.status"
"$ROOT/bin/fm-pool-exit.sh" t1 --once || fail "did not exit a finished builder"
[ "$(cat "$FAKE_LOG")" = "t1 exit" ] || fail "expected control 't1 exit', got: $(cat "$FAKE_LOG")"

: > "$FAKE_LOG"
FM_POOL_EXIT=off "$ROOT/bin/fm-pool-exit.sh" t1 --once
[ ! -s "$FAKE_LOG" ] || fail "FM_POOL_EXIT=off still exited"

rm "$TMP/state/t1.meta"
"$ROOT/bin/fm-pool-exit.sh" t1 --once
[ ! -s "$FAKE_LOG" ] || fail "exited a task with no record"
pass "fm-pool-exit.sh exits only a builder whose latest status is done"
touch "$TMP/state/t1.meta"
# wait for a done line appended after arming.
printf 'done [at=2]: committed abc\n' > "$TMP/state/t1.status"
: > "$FAKE_LOG"
FM_POOL_EXIT_INTERVAL=1 "$ROOT/bin/fm-pool-exit.sh" t1 >/dev/null 2>&1 &
poller=$!
sleep 2
[ ! -s "$FAKE_LOG" ] || { kill "$poller" 2>/dev/null; fail "poller exited a relaunched builder on a stale done line"; }
printf 'done [at=9]: committed def\n' >> "$TMP/state/t1.status"
wait "$poller" || fail "poller did not exit after a new done line"
[ "$(cat "$FAKE_LOG")" = "t1 exit" ] || fail "expected control 't1 exit' after fresh done, got: $(cat "$FAKE_LOG")"
pass "fm-pool-exit.sh ignores a done line that predates arming"
# A scout frees its slot only once its report exists.
: > "$FAKE_LOG"
printf 'kind=scout\n' > "$TMP/state/t1.meta"
printf 'working [at=1]: x\ndone [at=2]: report written\n' > "$TMP/state/t1.status"
mkdir -p "$TMP/data/t1"
"$ROOT/bin/fm-pool-exit.sh" t1 --once && fail "exited a scout whose report does not exist yet"
[ ! -s "$FAKE_LOG" ] || fail "control called for a scout without a report"
printf '# report\n' > "$TMP/data/t1/report.md"
"$ROOT/bin/fm-pool-exit.sh" t1 --once || fail "did not exit a finished scout with a report"
[ "$(cat "$FAKE_LOG")" = "t1 exit" ] || fail "expected control 't1 exit' for the scout, got: $(cat "$FAKE_LOG")"
pass "fm-pool-exit.sh exits a scout only after its report exists"

# config/builder-exit gates claude and pi no-mistakes ships in fm-spawn.sh
# without affecting scouts, direct-PR ships, or non-Claude/Pi harnesses.
BEX="$TMP/bex"
mkdir -p "$BEX/home/data" "$BEX/home/state" "$BEX/home/config" "$BEX/projects/proj" "$BEX/bin"
git -C "$BEX/projects/proj" init -q
git -c user.name=test -c user.email=test@example.com -C "$BEX/projects/proj" commit -q --allow-empty -m init
printf '| proj | no-mistakes |\n' > "$BEX/home/data/projects.md"
printf '#!/bin/sh\nexit 1\n' > "$BEX/bin/tmux"
printf '#!/bin/sh\nexit 0\n' > "$BEX/bin/claude"
printf '#!/bin/sh\nexit 0\n' > "$BEX/bin/pi"
printf '#!/bin/sh\nexit 0\n' > "$BEX/bin/codex"
chmod +x "$BEX/bin/tmux" "$BEX/bin/claude" "$BEX/bin/pi" "$BEX/bin/codex"
run_bex_spawn() {
  FM_ROOT_OVERRIDE='' FM_HOME="$BEX/home" \
    FM_STATE_OVERRIDE="$BEX/home/state" FM_DATA_OVERRIDE="$BEX/home/data" \
    FM_PROJECTS_OVERRIDE="$BEX/projects-unused" FM_CONFIG_OVERRIDE="$BEX/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$BEX/bin:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$@" 2>&1
}
fill_bex_brief() {
  local f="$1" c
  c=$(cat "$f")
  c=${c//'{TASK}'/'Do work'}
  c=${c//'{FIRSTMATE_SPEC}'/'Verify work'}
  printf '%s\n' "$c" > "$f"
}

FM_HOME="$BEX/home" "$ROOT/bin/fm-brief.sh" bex-plain proj --mode no-mistakes >/dev/null
fill_bex_brief "$BEX/home/data/bex-plain/brief.md"
FM_HOME="$BEX/home" "$ROOT/bin/fm-brief.sh" bex-pool proj --mode no-mistakes --pool-build >/dev/null
fill_bex_brief "$BEX/home/data/bex-pool/brief.md"

# Without config/builder-exit: plain claude passes brief check; --pool-build is refused.
rc=0
out=$(run_bex_spawn bex-plain --harness claude --mode no-mistakes --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-plain/brief.md") || rc=$?
[[ "$out" != *"brief/spawn delivery mismatch"* ]] || fail "without config/builder-exit, plain claude ship must pass brief agreement: $out"

rc=0
out=$(run_bex_spawn bex-pool --harness claude --mode no-mistakes --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-pool/brief.md") || rc=$?
[ "$rc" -ne 0 ] || fail "without config/builder-exit, claude must refuse --pool-build"
[[ "$out" == *"cannot use a pool-builder brief"* ]] || fail "expected pool-builder refusal, got: $out"

# With config/builder-exit: claude and pi no-mistakes ships require --pool-build.
: > "$BEX/home/config/builder-exit"
for h in claude pi; do
  rc=0
  out=$(run_bex_spawn bex-plain --harness "$h" --mode no-mistakes --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-plain/brief.md") || rc=$?
  [ "$rc" -ne 0 ] || fail "with config/builder-exit, $h no-mistakes ship must refuse non-pool brief"
  [[ "$out" == *"builder-exit ship spawn requires a pool-builder brief"* ]] || fail "expected builder-exit mismatch for $h, got: $out"

  rc=0
  out=$(run_bex_spawn bex-pool --harness "$h" --mode no-mistakes --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-pool/brief.md") || rc=$?
  [[ "$out" != *"brief/spawn delivery mismatch"* ]] || fail "with config/builder-exit, $h --pool-build must pass brief agreement: $out"
done

# direct-PR, scout, and codex are unaffected by config/builder-exit.
FM_HOME="$BEX/home" "$ROOT/bin/fm-brief.sh" bex-dpr proj --mode direct-PR >/dev/null
fill_bex_brief "$BEX/home/data/bex-dpr/brief.md"
out=$(run_bex_spawn bex-dpr --harness claude --mode direct-PR --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-dpr/brief.md") || true
[[ "$out" != *"brief/spawn delivery mismatch"* ]] || fail "config/builder-exit must not affect direct-PR ships: $out"

FM_HOME="$BEX/home" "$ROOT/bin/fm-brief.sh" bex-scout proj --scout >/dev/null
fill_bex_brief "$BEX/home/data/bex-scout/brief.md"
out=$(run_bex_spawn bex-scout --harness claude --scout "$BEX/projects/proj" "$BEX/home/data/bex-scout/brief.md") || true
[[ "$out" != *"brief/spawn delivery mismatch"* ]] || fail "config/builder-exit must not affect scouts: $out"

rc=0
out=$(run_bex_spawn bex-pool --harness codex --mode no-mistakes --yolo off "$BEX/projects/proj" "$BEX/home/data/bex-pool/brief.md") || rc=$?
[ "$rc" -ne 0 ] || fail "codex must still refuse --pool-build with config/builder-exit"
[[ "$out" == *"cannot use a pool-builder brief"* ]] || fail "expected codex refusal, got: $out"
pass "fm-spawn.sh: config/builder-exit gates claude and pi no-mistakes ships without affecting scouts or direct-PR"
echo FM_TEST_COMPLETE
