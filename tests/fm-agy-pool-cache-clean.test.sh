#!/usr/bin/env bash
# bin/fm-agy-pool-cache-clean.sh: idle-only cache cleanup, dry-run, config
# disable, and strict boundary around credentials, .gemini state, and worktrees.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLEAN="$ROOT/bin/fm-agy-pool-cache-clean.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-pool-cache-clean)

mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/state" "$TMP_ROOT/config" "$TMP_ROOT/cache" \
  "$TMP_ROOT/homes/poolidle/.gemini/antigravity-cli/conversations" \
  "$TMP_ROOT/homes/poolidle/worktrees/wt1" \
  "$TMP_ROOT/homes/poolbusy/.gemini/antigravity-cli" \
  "$TMP_ROOT/homes/pooltask/.gemini/antigravity-cli"

cat > "$TMP_ROOT/pool.conf" <<'EOF'
poolidle
poolbusy
pooltask
EOF

cat > "$TMP_ROOT/bin/id" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  poolidle|poolbusy|pooltask) exit 0 ;;
  *) /usr/bin/id "$@" ;;
esac
EOF
cat > "$TMP_ROOT/bin/getent" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "passwd" ]]; then
  case "\${2:-}" in
    poolidle|poolbusy|pooltask)
      echo "\${2}:x:1099:1099::${TMP_ROOT}/homes/\${2}:/bin/bash"
      exit 0
      ;;
  esac
fi
/usr/bin/getent "\$@"
EOF
cat > "$TMP_ROOT/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" && "${2:-}" == "poolbusy" ]]; then
  exit 0
fi
exit 1
EOF
chmod +x "$TMP_ROOT/bin"/*

cat > "$TMP_ROOT/state/task-in-flight.meta" <<'EOF'
harness=agy
account=pooltask
EOF

run_clean() {
  PATH="$TMP_ROOT/bin:$PATH" POOL_CONF="$TMP_ROOT/pool.conf" \
    FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state" FM_CONFIG_OVERRIDE="$TMP_ROOT/config" \
    FM_AGY_POOL_CACHE_ROOT="$TMP_ROOT/cache" FM_PGREP_BIN="$TMP_ROOT/bin/pgrep" FM_AGY_STATE_DIR="$TMP_ROOT/poolstate" \
    FM_SETUP_SUDO=none bash "$CLEAN" "$@" 2>&1
}

seed_caches() {
  local u
  for u in poolidle poolbusy pooltask; do
    mkdir -p "$TMP_ROOT/cache/$u/go-pkg-mod/pkg" "$TMP_ROOT/cache/$u/go-build" \
      "$TMP_ROOT/cache/$u/m2-repository" "$TMP_ROOT/cache/$u/ms-playwright" "$TMP_ROOT/cache/$u/npm"
    dd if=/dev/zero of="$TMP_ROOT/cache/$u/go-pkg-mod/pkg/mod.zip" bs=1024 count=8 2>/dev/null
    chmod 0444 "$TMP_ROOT/cache/$u/go-pkg-mod/pkg/mod.zip"
    chmod 0555 "$TMP_ROOT/cache/$u/go-pkg-mod/pkg"
    dd if=/dev/zero of="$TMP_ROOT/cache/$u/npm/tarball.tgz" bs=1024 count=4 2>/dev/null
  done
  printf 'oauth-secret\n' > "$TMP_ROOT/homes/poolidle/.gemini/antigravity-cli/antigravity-oauth-token"
  printf 'conv\n' > "$TMP_ROOT/homes/poolidle/.gemini/antigravity-cli/conversations/c1"
  printf 'wt\n' > "$TMP_ROOT/homes/poolidle/worktrees/wt1/file"
  mkdir -p "$TMP_ROOT/homes/poolidle/.cache"
  ln -sfn "$TMP_ROOT/cache/poolidle/ms-playwright" "$TMP_ROOT/homes/poolidle/.cache/ms-playwright"
}

test_dry_run_and_idle_only_cleanup() {
  seed_caches
  local out rc
  out=$(run_clean --dry-run); rc=$?
  [[ $rc -eq 0 ]] || { fail "dry-run failed (rc=$rc): $out"; return; }
  grep -q "skip    poolbusy: live process(es) active" <<<"$out" || { fail "live-proc user not skipped: $out"; return; }
  grep -q "skip    pooltask: in-flight pool task (task-in-flight)" <<<"$out" || { fail "in-flight task user not skipped: $out"; return; }
  grep -q "dry-run poolidle: would clear $TMP_ROOT/cache/poolidle/go-pkg-mod" <<<"$out" || { fail "dry-run did not report idle cache: $out"; return; }
  [[ -f "$TMP_ROOT/cache/poolidle/go-pkg-mod/pkg/mod.zip" ]] || { fail "dry-run deleted files"; return; }

  out=$(run_clean); rc=$?
  [[ $rc -eq 0 ]] || { fail "cleanup failed (rc=$rc): $out"; return; }
  grep -q "freed   poolidle: $TMP_ROOT/cache/poolidle/go-pkg-mod" <<<"$out" || { fail "freed line missing: $out"; return; }
  grep -q "summary: total freed " <<<"$out" || { fail "summary line missing: $out"; return; }

  [[ ! -e "$TMP_ROOT/cache/poolidle/go-pkg-mod/pkg" ]] || { fail "idle go-pkg-mod not cleared"; return; }
  [[ ! -e "$TMP_ROOT/cache/poolidle/npm/tarball.tgz" ]] || { fail "idle npm not cleared"; return; }
  [[ -d "$TMP_ROOT/cache/poolidle/go-pkg-mod" ]] || { fail "cache subdir itself was removed"; return; }
  [[ -f "$TMP_ROOT/cache/poolbusy/go-pkg-mod/pkg/mod.zip" ]] || { fail "busy user cache was cleared"; return; }
  [[ -f "$TMP_ROOT/cache/pooltask/go-pkg-mod/pkg/mod.zip" ]] || { fail "in-flight task user cache was cleared"; return; }
  [[ -f "$TMP_ROOT/homes/poolidle/.gemini/antigravity-cli/antigravity-oauth-token" ]] || { fail "oauth token touched"; return; }
  [[ -f "$TMP_ROOT/homes/poolidle/.gemini/antigravity-cli/conversations/c1" ]] || { fail "conversations touched"; return; }
  [[ -f "$TMP_ROOT/homes/poolidle/worktrees/wt1/file" ]] || { fail "worktree touched"; return; }
  [[ -L "$TMP_ROOT/homes/poolidle/.cache/ms-playwright" ]] || { fail "ms-playwright symlink removed"; return; }
  pass "cleanup clears only rebuildable caches on idle pool accounts and respects dry-run"
}

test_disabled_config_skips_cleanup() {
  printf 'enabled=off\n' > "$TMP_ROOT/config/agy-pool-cache"
  local out rc
  out=$(run_clean); rc=$?
  rm -f "$TMP_ROOT/config/agy-pool-cache"
  [[ $rc -eq 0 ]] || { fail "disabled cleanup failed (rc=$rc): $out"; return; }
  grep -q "skipped: pool cache cleanup disabled" <<<"$out" || { fail "disabled message missing: $out"; return; }
  pass "cleanup exits cleanly without touching caches when disabled"
}

test_cache_root_cleared_as_pool_user() {
  seed_caches
  local log="$TMP_ROOT/sudo.log" out rc
  : > "$log"
  cat > "$TMP_ROOT/bin/fake-sudo" <<EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$log"
[[ "\$1" == "-u" ]] || exit 99
shift 2
exec "\$@"
EOF
  chmod +x "$TMP_ROOT/bin/fake-sudo"
  out=$(PATH="$TMP_ROOT/bin:$PATH" POOL_CONF="$TMP_ROOT/pool.conf" \
    FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state" FM_CONFIG_OVERRIDE="$TMP_ROOT/config" \
    FM_AGY_POOL_CACHE_ROOT="$TMP_ROOT/cache" FM_PGREP_BIN="$TMP_ROOT/bin/pgrep" FM_AGY_STATE_DIR="$TMP_ROOT/poolstate" \
    FM_SETUP_SUDO="$TMP_ROOT/bin/fake-sudo" bash "$CLEAN" 2>&1); rc=$?
  [[ $rc -eq 0 ]] || { fail "sudo-mode cleanup failed (rc=$rc): $out"; return; }
  [[ ! -e "$TMP_ROOT/cache/poolidle/go-pkg-mod/pkg" ]] || { fail "idle go-pkg-mod not cleared: $out"; return; }
  grep -q "^-u poolidle /usr/bin/env find $TMP_ROOT/cache/poolidle/go-pkg-mod .*-exec rm -rf" "$log" ||
    { fail "cache-root deletion did not run as the pool user: $(cat "$log")"; return; }
  grep -q "^-u poolidle /usr/bin/env chmod -R u+rwX $TMP_ROOT/cache/poolidle/go-pkg-mod\$" "$log" ||
    { fail "cache-root chmod did not run as the pool user: $(cat "$log")"; return; }
  if grep -Eq "^-u (poolbusy|pooltask) " "$log"; then
    fail "busy or in-flight user was touched through sudo: $(cat "$log")"; return
  fi
  [[ -f "$TMP_ROOT/cache/poolbusy/go-pkg-mod/pkg/mod.zip" ]] || { fail "busy user cache was cleared"; return; }
  pass "cache-root subdirs are sized and cleared as the owning pool user via the sudo prefix"
}

test_account_held_by_launch_is_skipped() {
  seed_caches
  mkdir -p "$TMP_ROOT/poolstate"
  local lock="$TMP_ROOT/poolstate/cache-clean.poolidle.lock" out rc holder i=0
  : > "$lock"
  flock -s "$lock" bash -c ": > '$TMP_ROOT/held'; for _ in \$(seq 100); do [[ -e '$TMP_ROOT/release' ]] && exit 0; sleep 0.1; done" &
  holder=$!
  while [[ ! -e "$TMP_ROOT/held" ]] && (( i < 50 )); do sleep 0.1; i=$((i + 1)); done
  out=$(run_clean); rc=$?
  : > "$TMP_ROOT/release"; wait "$holder" 2>/dev/null; rm -f "$TMP_ROOT/held" "$TMP_ROOT/release"
  [[ $rc -eq 0 ]] || { fail "cleanup with a held account failed (rc=$rc): $out"; return; }
  grep -q "skip    poolidle: pool launch holds the account" <<<"$out" || { fail "held account not skipped: $out"; return; }
  [[ -f "$TMP_ROOT/cache/poolidle/go-pkg-mod/pkg/mod.zip" ]] || { fail "cache of an account held by a launch was cleared"; return; }
  out=$(run_clean); rc=$?
  [[ $rc -eq 0 && ! -e "$TMP_ROOT/cache/poolidle/go-pkg-mod/pkg" ]] || { fail "released account not cleaned (rc=$rc): $out"; return; }
  pass "cleanup skips an account whose cache-clean lock is held by a pool launch"
}

fm_test_run test_dry_run_and_idle_only_cleanup test_disabled_config_skips_cleanup test_cache_root_cleared_as_pool_user test_account_held_by_launch_is_skipped
