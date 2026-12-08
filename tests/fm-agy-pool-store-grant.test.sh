#!/usr/bin/env bash
# fm-agy-pool.sh scoped no-mistakes pipeline-store grant.
#
# A launch whose cwd is a pipeline worktree (its git store sits directly under
# FM_AGY_NM_REPOS) grants only the selected pool account write on that one
# store's objects/, refs/, logs/, and this run's worktrees/<id>/ plus the root
# dir for lock files, and revokes it on exit. These tests use real setfacl and
# getfacl with the system `nobody` account standing in for the pool account; a
# stub sudo runs the stub agy as the test user, so no real pool account, sudo,
# or agy is touched:
#   1. Grant scope: only the listed paths carry the account's ACL during the
#      run; hooks/, config, no-mistakes-gate-config, another run's worktree,
#      and another project's store never do; the root dir is sticky.
#   2. Normal exit removes every entry, clears residue on files created during
#      the run, and restores the root dir mode.
#   3. A failing agy run and a TERM signal revoke the same way.
#   4. A launcher killed with SIGKILL leaves its grant, and the next launch
#      sweeps it.
#   5. A launch outside a pipeline worktree changes no ACL or mode.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_AGY_USER FM_TASK_ID TMPDIR GOTMPDIR

POOL="$ROOT/bin/fm-agy-pool.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-pool-store-grant)
PU=nobody

if ! command -v setfacl >/dev/null 2>&1 || ! command -v getfacl >/dev/null 2>&1; then echo "skip: setfacl/getfacl not found"; exit 0; fi
getent passwd "$PU" >/dev/null 2>&1 || { echo "skip: no '$PU' account to stand in for a pool account"; exit 0; }
: > "$TMP_ROOT/acl-probe"
setfacl -m "u:$PU:r" "$TMP_ROOT/acl-probe" 2>/dev/null || { echo "skip: $TMP_ROOT does not support ACLs"; exit 0; }

# make_fixture <fx>: pool config naming $PU, stub sudo/pgrep/agy, a pipeline
# root holding stores p.git (worktrees w1, w2) and q.git, and a store outside it.
make_fixture() {
  local fx=$1 now_ts store
  rm -rf "$fx"
  mkdir -p "$fx/bin" "$fx/state" "$fx/nm/repos" "$fx/nm/worktrees" "$fx/plain" "$fx/elsewhere"
  printf '%s\n' "$PU" > "$fx/pool.conf"
  printf '*neon* %s\n' "$PU" > "$fx/models.conf"
  now_ts=$(date +%s)
  printf '{"user":"%s","fetched_at":%s,"models":["gemini-4-neon-medium"]}\n' "$PU" "$now_ts" > "$fx/state/$PU.models.json"
  cat > "$fx/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) shift 2 ;; *) break ;; esac
done
[[ "${1:-}" == test ]] && exit 0
exec "$@"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fx/bin/fake-pgrep"
  cat > "$fx/bin/agy" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-p" && "${2:-}" == "/usage" ]] && exit 0
s=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
if [[ -n "$s" && -d "$s/objects" ]]; then
  mkdir -p "$s/objects/zz" && : > "$s/objects/zz/new-during-run"
  stat -c %a "$s" > "$FM_TEST_OUT/during.mode"
fi
getfacl -R -P -p "$FM_TEST_REPOS" > "$FM_TEST_OUT/during.acl" 2>/dev/null
case "${FM_TEST_AGY:-ok}" in
  fail) exit 3 ;;
  hang) : > "$FM_TEST_OUT/ready"; sleep 30 ;;
esac
exit 0
EOF
  chmod +x "$fx"/bin/*
  fm_git_init_commit "$fx/src" >/dev/null
  for store in p q; do
    git clone -q --bare "$fx/src" "$fx/nm/repos/$store.git"
    mkdir -p "$fx/nm/repos/$store.git/logs"
    printf 'gate\n' > "$fx/nm/repos/$store.git/no-mistakes-gate-config"
  done
  git -C "$fx/nm/repos/p.git" worktree add -q -b w1 "$fx/nm/worktrees/w1" 2>/dev/null
  git -C "$fx/nm/repos/p.git" worktree add -q -b w2 "$fx/nm/worktrees/w2" 2>/dev/null
  git clone -q --bare "$fx/src" "$fx/elsewhere/p.git"
  git -C "$fx/elsewhere/p.git" worktree add -q -b e1 "$fx/elsewhere/e1" 2>/dev/null
  mkdir -p "$fx/out"
  stat -c %a "$fx/nm/repos/p.git" > "$fx/out/orig.mode"
}

pool_env() {  # <fx> -> env assignments for a launch
  local fx=$1
  printf '%s\n' "PATH=$fx/bin:$PATH" "POOL_CONF=$fx/pool.conf" "MODELS_CONF=$fx/models.conf" \
    "AGY_BIN=$fx/bin/agy" "FM_AGY_STATE_DIR=$fx/state" "FM_AGY_USAGE_LOG=$fx/usage.jsonl" \
    "FM_AGY_PGREP=$fx/bin/fake-pgrep" "FM_AGY_PACING_SEC=0" "FM_AGY_USER=$PU" \
    "FM_AGY_NM_REPOS=$fx/nm/repos" "FM_TEST_OUT=$fx/out" "FM_TEST_REPOS=$fx/nm/repos"
}

launch() {  # <fx> <cwd> [VAR=value...] -> RC, OUT
  local fx=$1 cwd=$2 envs
  shift 2
  mapfile -t envs < <(pool_env "$fx")
  RC=0
  OUT=$( (cd "$cwd" && env "${envs[@]}" "$@" "$POOL" --model gemini-4-neon-medium -p hi) 2>&1 </dev/null) || RC=$?
}

launch_bg() {  # <fx> <cwd> [VAR=value...] -> BG_PID (its own process group)
  local fx=$1 cwd=$2 envs
  shift 2
  mapfile -t envs < <(pool_env "$fx")
  rm -f "$fx/out/ready"
  (cd "$cwd" && exec setsid env "${envs[@]}" FM_TEST_AGY=hang "$@" "$POOL" --model gemini-4-neon-medium -p hi) \
    </dev/null >"$fx/out/bg.log" 2>&1 &
  BG_PID=$!
  for _ in $(seq 1 600); do
    [ -e "$fx/out/ready" ] && return 0
    sleep 0.1
  done
  kill -KILL -- "-$BG_PID" 2>/dev/null || true
  fail "background launch never reached agy: $(cat "$fx/out/bg.log")"
}

acl_paths() {  # <getfacl -R output file> -> paths carrying a $PU entry
  awk -v u="$PU" '
    /^# file: /{ f = substr($0, 9); next }
    $0 ~ "^(default:)?user:" u ":" { print f }' "$1" | sort -u
}

assert_restored() {  # <fx> <label>
  local fx=$1 store=$1/nm/repos/p.git
  getfacl -R -P -p "$fx/nm/repos" > "$fx/out/after.acl" 2>/dev/null
  [ -z "$(acl_paths "$fx/out/after.acl")" ] || fail "$2: $PU entries remain: $(acl_paths "$fx/out/after.acl" | head -5)"
  [ "$(stat -c %a "$store")" = "$(cat "$fx/out/orig.mode")" ] || fail "$2: store mode $(stat -c %a "$store") != $(cat "$fx/out/orig.mode")"
  [ -z "$(getfacl -R -s -P -p "$fx/nm/repos" 2>/dev/null)" ] || fail "$2: residual ACLs: $(getfacl -R -s -P -p "$fx/nm/repos" 2>/dev/null | grep '^# file' | head -5)"
}

test_grant_scope_and_revoke_on_normal_exit() {
  local fx="$TMP_ROOT/scope" s got
  make_fixture "$fx"
  s="$fx/nm/repos/p.git"
  launch "$fx" "$fx/nm/worktrees/w1"
  [ "$RC" -eq 0 ] || fail "pipeline launch failed rc=$RC: $OUT"
  got=$(acl_paths "$fx/out/during.acl")
  for p in "$s" "$s/objects" "$s/refs" "$s/refs/heads" "$s/logs" "$s/worktrees/w1" "$s/worktrees/w1/HEAD" "$s/objects/zz/new-during-run"; do
    grep -qxF "$p" <<<"$got" || fail "$p must carry the pool account's entry during the run; got: $got"
  done
  for p in "$s/hooks" "$s/config" "$s/no-mistakes-gate-config" "$s/HEAD" "$s/packed-refs" "$s/info" "$s/worktrees" "$s/worktrees/w2" "$fx/nm/repos" "$fx/nm/repos/q.git"; do
    grep -qxF "$p" <<<"$got" && fail "$p must never carry the pool account's entry"
  done
  assert_not_contains "$got" "$s/hooks/" "no hook file is granted"
  assert_not_contains "$got" "$s/worktrees/w2/" "another run's worktree is not granted"
  assert_not_contains "$got" "$fx/nm/repos/q.git/" "another project's store is not granted"
  assert_not_contains "$(cat "$fx/out/during.acl")" "group:agents" "the agents group is never granted"
  case "$(cat "$fx/out/during.mode")" in
    1???) ;;
    *) fail "store root must be sticky during the run, got mode $(cat "$fx/out/during.mode")" ;;
  esac
  assert_restored "$fx" "normal exit"
  pass "a pipeline launch grants only the selected account on objects/refs/logs/its worktree and the sticky root, and normal exit restores the store"
}

test_revoke_on_failure_and_signal() {
  local fx="$TMP_ROOT/failure"
  make_fixture "$fx"
  launch "$fx" "$fx/nm/worktrees/w1" FM_TEST_AGY=fail
  [ "$RC" -eq 3 ] || fail "failing agy exit code must propagate, rc=$RC: $OUT"
  [ -n "$(acl_paths "$fx/out/during.acl")" ] || fail "grant must be present during the failing run"
  assert_restored "$fx" "failed run"
  launch_bg "$fx" "$fx/nm/worktrees/w2"
  [ -n "$(acl_paths "$fx/out/during.acl")" ] || fail "grant must be present during the signalled run"
  kill -TERM -- "-$BG_PID" 2>/dev/null
  wait "$BG_PID" 2>/dev/null
  assert_restored "$fx" "TERM"
  pass "a failing agy run and a TERM signal both revoke the store grant"
}

test_stale_grant_is_swept_at_next_launch() {
  local fx="$TMP_ROOT/stale"
  make_fixture "$fx"
  launch_bg "$fx" "$fx/nm/worktrees/w1"
  kill -KILL -- "-$BG_PID" 2>/dev/null
  wait "$BG_PID" 2>/dev/null
  getfacl -R -P -p "$fx/nm/repos" > "$fx/out/crashed.acl" 2>/dev/null
  assert_contains "$(acl_paths "$fx/out/crashed.acl")" "$fx/nm/repos/p.git/objects" "SIGKILL leaves the grant behind"
  launch "$fx" "$fx/plain"
  [ "$RC" -eq 0 ] || fail "next launch failed rc=$RC: $OUT"
  assert_restored "$fx" "stale sweep"
  pass "a grant left by a killed launcher is revoked at the next launch"
}

test_non_pipeline_launch_is_a_no_op() {
  local fx="$TMP_ROOT/noop" before
  make_fixture "$fx"
  before=$(stat -c %a "$fx/elsewhere/p.git")
  launch "$fx" "$fx/plain"
  [ "$RC" -eq 0 ] || fail "plain launch failed rc=$RC: $OUT"
  [ -z "$(acl_paths "$fx/out/during.acl")" ] || fail "plain-dir launch granted: $(acl_paths "$fx/out/during.acl")"
  launch "$fx" "$fx/elsewhere/e1"
  [ "$RC" -eq 0 ] || fail "outside-root worktree launch failed rc=$RC: $OUT"
  [ -z "$(acl_paths "$fx/out/during.acl")" ] || fail "outside-root launch granted under the root"
  [ -z "$(getfacl -R -s -P -p "$fx/elsewhere" 2>/dev/null)" ] || fail "outside-root store gained an ACL"
  [ "$(stat -c %a "$fx/elsewhere/p.git")" = "$before" ] || fail "outside-root store mode changed"
  assert_restored "$fx" "non-pipeline"
  pass "launches outside a pipeline worktree change no ACL or mode"
}

fm_test_run \
  test_grant_scope_and_revoke_on_normal_exit \
  test_revoke_on_failure_and_signal \
  test_stale_grant_is_swept_at_next_launch \
  test_non_pipeline_launch_is_a_no_op
