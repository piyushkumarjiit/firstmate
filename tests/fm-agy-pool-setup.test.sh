#!/usr/bin/env bash
# bin/fm-agy-pool-setup.sh: read-only check mode, idempotent apply mode, and
# root-needing steps printing commands. Uses throwaway configs, the current
# user as the sole "pool account", and a stub sudo, so nothing real is touched.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SETUP="$ROOT/bin/fm-agy-pool-setup.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-pool-setup)
ME=$(id -un)

mkdir -p "$TMP_ROOT/nm/worktrees" "$TMP_ROOT/gh" "$TMP_ROOT/bin" "$TMP_ROOT/poolhome"
printf '# pool\n%s\n' "$ME" > "$TMP_ROOT/pool.conf"
printf '*neon* %s\n*hydrogen* %s\n' "$ME" "$ME" > "$TMP_ROOT/models.conf"
cat > "$TMP_ROOT/nm/config.yaml" <<'EOF'
agent_path_override:
  antigravity: /x/bin/agy-pool/nm-agy
review_agents:
  reviewer:
    agent: antigravity
EOF
# Stub sudo: "stub -u <user> cmd..." runs cmd with a private HOME.
cat > "$TMP_ROOT/bin/stubsudo" <<EOF
#!/usr/bin/env bash
shift 2
unset GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT
HOME="$TMP_ROOT/poolhome" exec "\$@"
EOF
chmod +x "$TMP_ROOT/bin/stubsudo"
# Stub crontab: stores lines in $TMP_ROOT/crontab.txt
cat > "$TMP_ROOT/bin/stubcrontab" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  -l) [ -f "$TMP_ROOT/crontab.txt" ] && cat "$TMP_ROOT/crontab.txt" || exit 1 ;;
  -) cat > "$TMP_ROOT/crontab.txt" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$TMP_ROOT/bin/stubcrontab"
# Stub gh: "auth status" succeeds only while the marker file exists.
cat > "$TMP_ROOT/bin/gh" <<EOF
#!/usr/bin/env bash
[ "\$1 \$2 \$3 \$4" = "auth status --hostname github.com" ] && [ -e "$TMP_ROOT/gh-logged-in" ]
EOF
chmod +x "$TMP_ROOT/bin/gh"
touch "$TMP_ROOT/gh-logged-in"
# The operator's own HOME is isolated so its git config is the test's to set.
mkdir -p "$TMP_ROOT/ophome"
printf '[credential]\n\thelper = store\n' > "$TMP_ROOT/ophome/.gitconfig"
printf 'https://user:token@github.com\n' > "$TMP_ROOT/ophome/.git-credentials"

run_setup() {
  env -u GIT_CONFIG_GLOBAL POOL_CONF="$TMP_ROOT/pool.conf" MODELS_CONF="${MODELS:-$TMP_ROOT/models.conf}" \
    FM_NM_WORKTREES="$TMP_ROOT/nm/worktrees" FM_NM_CONFIG="$TMP_ROOT/nm/config.yaml" \
    FM_AGY_USAGE_LOG="$TMP_ROOT/usage.jsonl" FM_AGY_STATE_DIR="$TMP_ROOT/state" \
    FM_GH_CONFIG_DIR="$TMP_ROOT/gh" FM_GH_BIN="$TMP_ROOT/bin/gh" HOME="$TMP_ROOT/ophome" \
    FM_CRONTAB_BIN="$TMP_ROOT/bin/stubcrontab" \
    FM_AGY_POOL_CACHE_ROOT="${CACHE_ROOT:-$TMP_ROOT/absent-disk/fm-pool-cache}" \
    FM_SETUP_SUDO="${SUDOCMD:-$TMP_ROOT/bin/stubsudo}" bash "$SETUP" "$@" 2>&1
}

if ! command -v setfacl >/dev/null 2>&1 || ! setfacl -m "u:$ME:rwx" "$TMP_ROOT/nm/worktrees" 2>/dev/null; then
  pass "skipped: ACLs unsupported here"
  echo 1..1
  echo FM_TEST_COMPLETE
  exit 0
fi
setfacl -b "$TMP_ROOT/nm/worktrees"

test_check_is_read_only_and_reports_missing() {
  local out rc
  out=$(run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check should exit 1 when items are missing (rc=$rc): $out"; }
  grep -q 'MISSING ACL (access + default)' <<<"$out" || { fail "missing ACL not reported: $out"; }
  grep -q 'MISSING git HTTPS credential helper' <<<"$out" && { fail "check asks for the operator-backed helper: $out"; }
  [[ ! -e "$TMP_ROOT/poolhome/.gitconfig" ]] || { fail "check wrote a gitconfig"; }
  getfacl -p "$TMP_ROOT/nm/worktrees" | grep -q "^user:$ME:" && { fail "check changed ACLs"; }
  pass "check mode is read-only and reports missing items"
}

test_apply_is_idempotent_and_check_then_passes() {
  local out rc
  out=$(run_setup apply); rc=$?
  [[ $rc -eq 0 ]] || { fail "apply rc=$rc: $out"; }
  grep -q 'fixed   ACL (access + default)' <<<"$out" || { fail "apply did not set ACL: $out"; }
  grep -qs 'auth git-credential' "$TMP_ROOT/poolhome/.gitconfig" && { fail "operator-backed helper written"; }
  out=$(run_setup apply)
  grep -q '^fixed' <<<"$out" && { fail "second apply changed things: $out"; }
  out=$(run_setup check); rc=$?
  [[ $rc -eq 0 ]] || { fail "check after apply rc=$rc: $out"; }
  [[ $(grep -cs 'auth git-credential' "$TMP_ROOT/poolhome/.gitconfig") -eq 0 ]] || { fail "operator-backed helper present after re-apply"; }
  pass "apply is idempotent and check passes afterwards"
}

test_root_steps_print_commands() {
  local out rc
  out=$(MODELS="$TMP_ROOT/absent-models.conf" run_setup check); rc=$?
  [[ $rc -eq 0 ]] || { fail "missing legacy models conf must not fail check (rc=$rc): $out"; }
  grep -q "ok      model discovery uses per-account cached 'agy models' catalogs" <<<"$out" || { fail "model discovery ok line missing: $out"; }
  out=$(run_setup check); rc=$?
  [[ $rc -eq 0 ]] || { fail "present legacy models conf must not fail check (rc=$rc): $out"; }
  grep -q 'info    legacy .* is present and ignored' <<<"$out" || { fail "legacy models conf ignored notice missing: $out"; }
  out=$(SUDOCMD=none run_setup apply)
  grep -q "sudo -u $ME git config --global" <<<"$out" || { fail "per-account command not printed when sudo disabled: $out"; }
  pass "legacy models conf is ignored and root-needing steps print exact commands"
}

test_nm_config_never_edited() {
  local before after
  before=$(cksum < "$TMP_ROOT/nm/config.yaml")
  run_setup apply >/dev/null
  after=$(cksum < "$TMP_ROOT/nm/config.yaml")
  [[ "$before" == "$after" ]] || { fail "no-mistakes config was modified"; }
  run_setup check | grep -q 'review_agents use antigravity' || { fail "reviewer config not reported"; }
  pass "no-mistakes config is reported, never edited"
}

test_unreachable_ancestor_is_not_reported_ok() {
  local out rc
  cat > "$TMP_ROOT/bin/blocksudo" <<EOF
#!/usr/bin/env bash
shift 2
if [[ "\$1" == test && "\$2" == -x ]]; then exit 1; fi
HOME="$TMP_ROOT/poolhome" exec "\$@"
EOF
  chmod +x "$TMP_ROOT/bin/blocksudo"
  out=$(SUDOCMD="$TMP_ROOT/bin/blocksudo" run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check must fail when the pool account cannot traverse to the worktrees (rc=$rc): $out"; }
  grep -q "ROOT    $ME cannot traverse to worktrees directory" <<<"$out" || { fail "unreachable worktrees not reported: $out"; }
  grep -q "sudo setfacl -m u:${ME}:--x" <<<"$out" || { fail "no ancestor traverse command printed: $out"; }
  pass "check reports a pool account that cannot traverse to the worktrees"
}

test_operator_push_credentials_are_checked() {
  local out rc
  out=$(run_setup check); rc=$?
  grep -q 'ok      operator push credentials: gh login' <<<"$out" || { fail "operator gh login not confirmed: $out"; }
  grep -q 'ok      operator push credentials: git credential helper' <<<"$out" || { fail "operator helper not confirmed: $out"; }
  rm -f "$TMP_ROOT/gh-logged-in"
  out=$(run_setup check); rc=$?
  touch "$TMP_ROOT/gh-logged-in"
  [[ $rc -eq 1 ]] || { fail "check must fail without an operator gh login (rc=$rc): $out"; }
  grep -q 'MISSING operator push credentials: no working gh login' <<<"$out" || { fail "missing operator login not reported: $out"; }
  mv "$TMP_ROOT/ophome/.gitconfig" "$TMP_ROOT/ophome/.gitconfig.off"
  out=$(run_setup check); rc=$?
  mv "$TMP_ROOT/ophome/.gitconfig.off" "$TMP_ROOT/ophome/.gitconfig"
  [[ $rc -eq 1 ]] || { fail "check must fail without an operator credential helper (rc=$rc): $out"; }
  grep -q 'MISSING operator push credentials: no git credential for github.com' <<<"$out" || { fail "missing operator helper not reported: $out"; }
  pass "check verifies the operator's own push credentials"
}

test_operator_store_helper_with_github_entry_is_accepted() {
  local out rc
  mv "$TMP_ROOT/ophome/.gitconfig" "$TMP_ROOT/ophome/.gitconfig.off"
  printf '[credential]\n\thelper = store\n' > "$TMP_ROOT/ophome/.gitconfig"
  mv "$TMP_ROOT/ophome/.git-credentials" "$TMP_ROOT/ophome/.git-credentials.off"
  printf 'https://user:token@github.com\n' > "$TMP_ROOT/ophome/.git-credentials"
  out=$(run_setup check); rc=$?
  mv "$TMP_ROOT/ophome/.git-credentials.off" "$TMP_ROOT/ophome/.git-credentials"
  mv "$TMP_ROOT/ophome/.gitconfig.off" "$TMP_ROOT/ophome/.gitconfig"
  ! grep -q 'MISSING operator push credentials' <<<"$out" || { fail "store helper with a github.com entry rejected (rc=$rc): $out"; }
  grep -q 'ok      operator push credentials: git credential' <<<"$out" || { fail "store helper not confirmed: $out"; }
  pass "a store helper holding a github.com entry is accepted"
}

test_operator_cache_only_helper_is_rejected() {
  local out rc
  printf '[credential]\n\thelper = cache\n' > "$TMP_ROOT/ophome/.gitconfig.cache"
  mv "$TMP_ROOT/ophome/.gitconfig" "$TMP_ROOT/ophome/.gitconfig.off"
  mv "$TMP_ROOT/ophome/.gitconfig.cache" "$TMP_ROOT/ophome/.gitconfig"
  out=$(run_setup check); rc=$?
  mv "$TMP_ROOT/ophome/.gitconfig.off" "$TMP_ROOT/ophome/.gitconfig"
  [[ $rc -eq 1 ]] || { fail "cache-only helper must fail the check (rc=$rc): $out"; }
  grep -q 'MISSING operator push credentials: no git credential for github.com' <<<"$out" || { fail "cache-only helper not reported: $out"; }
  pass "a helper that cannot serve github.com is rejected"
}

test_projects_step_checks_and_applies_clone_access() {
  local home="$TMP_ROOT/projhome" out rc
  mkdir -p "$home/projects/p1" "$home/data"
  git -C "$home/projects/p1" init -q
  out=$(FM_HOME="$home" run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check must fail while a project clone grants the pool account nothing (rc=$rc): $out"; }
  grep -q "MISSING project clone $home/projects/p1 not writable by $ME" <<<"$out" || { fail "unwritable clone not reported: $out"; }
  out=$(FM_HOME="$home" run_setup apply); rc=$?
  grep -q "fixed   ACL (access + default) for $ME on $home/projects/p1" <<<"$out" || { fail "apply did not grant the clone: $out"; }
  out=$(FM_HOME="$home" run_setup check)
  grep -q "ok      project clone $home/projects/p1 writable by $ME" <<<"$out" || { fail "granted clone not confirmed: $out"; }
  pass "the projects step reports an ungranted clone, applies the ACL, "
}

test_projects_step_prepares_worktrees_and_strips_top_level_entries() {
  local home="$TMP_ROOT/projhome3" out
  mkdir -p "$home/projects/p1" "$home/data"
  git -C "$home/projects/p1" init -q
  rm -rf "$home/projects/p1/.git/worktrees"
  setfacl -m "u:$ME:rw" "$home/projects/p1/.git/HEAD" || { fail "fixture ACL"; return; }
  out=$(FM_HOME="$home" run_setup check)
  grep -q "MISSING project clone $home/projects/p1" <<<"$out" || { fail "clone without worktrees/ or with a HEAD entry not reported: $out"; return; }
  out=$(FM_HOME="$home" run_setup apply)
  [[ -d "$home/projects/p1/.git/worktrees" ]] || { fail "apply did not create .git/worktrees: $out"; return; }
  getfacl -p "$home/projects/p1/.git/worktrees" | grep -q "^default:user:$ME:rwx" || { fail "worktrees/ lacks the default ACL: $out"; return; }
  getfacl -p "$home/projects/p1/.git/HEAD" | grep -q "^user:$ME:" && { fail "HEAD entry left: $out"; return; }
  out=$(FM_HOME="$home" run_setup check)
  grep -q "ok      project clone $home/projects/p1 writable by $ME" <<<"$out" || { fail "clone not confirmed after apply: $out"; return; }
  pass "the projects step creates .git/worktrees with the ACL and strips pool entries from top-level .git files"
}

test_apply_removes_operator_github_credential_from_pool_accounts() {
  local out rc helper
  helper="!GH_CONFIG_DIR=$TMP_ROOT/gh $TMP_ROOT/bin/gh auth git-credential"
  # What an older setup left: a gh config ACL and a helper using the operator's login.
  setfacl -R -m "u:$ME:rX" "$TMP_ROOT/gh" || { fail "fixture ACL"; return; }
  "$TMP_ROOT/bin/stubsudo" -u "$ME" git config --global --replace-all credential.https://github.com.helper "$helper"
  "$TMP_ROOT/bin/stubsudo" -u "$ME" git config --global --add credential.https://github.com.helper "store --file /pool/own"
  out=$(run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check passed with an operator credential grant (rc=$rc): $out"; return; }
  grep -q "MISSING operator gh config $TMP_ROOT/gh has an ACL for pool account $ME" <<<"$out" || { fail "gh ACL not reported: $out"; return; }
  grep -q "MISSING pool account $ME has a git credential helper using the operator's gh login" <<<"$out" || { fail "helper not reported: $out"; return; }
  out=$(run_setup apply)
  grep -q "fixed   removed $ME ACL from operator gh config" <<<"$out" || { fail "gh ACL not removed: $out"; return; }
  grep -q "fixed   removed operator GitHub credential helper for $ME" <<<"$out" || { fail "helper not removed: $out"; return; }
  getfacl -R -p "$TMP_ROOT/gh" | grep -q "^user:$ME:" && { fail "gh ACL still present"; return; }
  grep -q 'auth git-credential' "$TMP_ROOT/poolhome/.gitconfig" && { fail "operator helper still configured"; return; }
  grep -q 'store --file /pool/own' "$TMP_ROOT/poolhome/.gitconfig" || { fail "unrelated helper was removed"; return; }
  out=$(run_setup apply)
  grep -Eq '^fixed.*(gh config|credential helper)' <<<"$out" && { fail "second apply changed credentials again: $out"; return; }
  out=$(run_setup check)
  grep -q "ok      no operator GitHub credential helper for $ME" <<<"$out" || { fail "clean state not confirmed: $out"; return; }
  grep -q "ok      operator gh config has no ACL for $ME" <<<"$out" || { fail "clean gh config not confirmed: $out"; return; }
  pass "apply removes the operator gh ACL and credential helper from pool accounts, once"
}

test_projects_step_keeps_hooks_config_and_working_tree_operator_only() {
  local home="$TMP_ROOT/projhome2" c out
  c="$home/projects/p2"
  mkdir -p "$c" "$home/data"
  git -C "$c" init -q
  printf 'x\n' > "$c/Makefile"
  # An older setup granted the whole clone recursively.
  setfacl -R -m "u:$ME:rwX" -m "d:u:$ME:rwX" "$c" || { fail "fixture ACL"; return; }
  out=$(FM_HOME="$home" run_setup check)
  grep -q "MISSING project clone $c grants $ME more than its .git subdirectories" <<<"$out" || { fail "over-broad grant not reported: $out"; return; }
  out=$(FM_HOME="$home" run_setup apply)
  grep -q "fixed   removed $ME entries from $c" <<<"$out" || { fail "over-broad grant not removed: $out"; return; }
  local p
  for p in "$c" "$c/Makefile" "$c/.git" "$c/.git/config" "$c/.git/hooks"; do
    getfacl -p "$p" | grep -Eq "^(default:)?user:$ME:" && { fail "pool entry left on $p"; return; }
  done
  getfacl -p "$c/.git/objects" | grep -q "^user:$ME:rwx" || { fail "object store grant lost"; return; }
  getfacl -p "$c/.git/refs" | grep -q "^default:user:$ME:rwx" || { fail "refs default grant lost"; return; }
  out=$(FM_HOME="$home" run_setup apply)
  grep -q "^fixed .*$c" <<<"$out" && { fail "second apply changed the clone again: $out"; return; }
  out=$(FM_HOME="$home" run_setup check)
  grep -q "ok      project clone $c writable by $ME" <<<"$out" || { fail "narrowed clone not confirmed: $out"; return; }
  pass "the projects step grants only .git subdirectories and takes back hooks, config, and the working tree"
}

test_setup_check_reports_missing_fqd_reporter_hook_using_test_only() {
  local fdir="$TMP_ROOT/fqd_setup" out rc=0
  mkdir -p "$fdir/bin" "$fdir/poolhome/.gemini/config" "$fdir/state" "$fdir/data"
  printf 'poolfqdtest\n' > "$fdir/pool.conf"
  printf '// reporter\n' > "$fdir/fqd-reporter.mjs"

  cat > "$fdir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "poolfqdtest" ]]; then exit 0; fi
/usr/bin/id "$@"
EOF
  cat > "$fdir/bin/getent" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "passwd" && "\${2:-}" == "poolfqdtest" ]]; then
  echo "poolfqdtest:x:1001:1001::${fdir}/poolhome:/bin/bash"
  exit 0
fi
/usr/bin/getent "\$@"
EOF
  # Stub sudo: refuse anything except /usr/bin/test (or test)
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in -n|-H) shift ;; -u) shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" != "/usr/bin/test" && "${1:-}" != "test" ]]; then
  echo "REFUSED_NON_TEST: $*" >&2
  exit 99
fi
"$@"
EOF
  chmod +x "$fdir/bin"/*

  # 1. Missing hooks.json -> check reports MISSING with sudo bin/fm-agy-pool-provision.sh fix
  out=$(PATH="$fdir/bin:$PATH" POOL_CONF="$fdir/pool.conf" FM_HOME="$fdir" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_FQD_REPORTER_BIN="$fdir/fqd-reporter.mjs" FM_SETUP_SUDO="sudo -n" \
    bash "$SETUP" check 2>&1) || rc=$?
  grep -q "REFUSED_NON_TEST" <<<"$out" && fail "setup check must use /usr/bin/test only: $out"
  grep -q "MISSING FQD reporter hook missing for poolfqdtest.*sudo bin/fm-agy-pool-provision.sh" <<<"$out" || fail "expected MISSING FQD reporter hook: $out"

  # 2. Present hooks.json -> ok
  printf '{"hooks":{}}\n' > "$fdir/poolhome/.gemini/config/hooks.json"
  out=$(PATH="$fdir/bin:$PATH" POOL_CONF="$fdir/pool.conf" FM_HOME="$fdir" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_FQD_REPORTER_BIN="$fdir/fqd-reporter.mjs" FM_SETUP_SUDO="sudo -n" \
    bash "$SETUP" check 2>&1) || true
  grep -q "ok      FQD reporter hook present for poolfqdtest" <<<"$out" || fail "expected ok when hooks.json present: $out"

  # 3. Absent reporter binary -> ok skipped
  out=$(PATH="$fdir/bin:$PATH" POOL_CONF="$fdir/pool.conf" FM_HOME="$fdir" \
    FM_AGY_STATE_DIR="$fdir/state" FM_AGY_USAGE_LOG="$fdir/usage.jsonl" \
    FM_AGY_FQD_REPORTER_BIN="$fdir/nonexistent.mjs" FM_SETUP_SUDO="sudo -n" \
    bash "$SETUP" check 2>&1) || true
  grep -q "ok      FQD quota reporter not installed" <<<"$out" || fail "expected skip ok when reporter absent: $out"
  pass "setup check reports missing FQD reporter hook using /usr/bin/test only"
}

test_pool_cache_skips_when_root_parent_missing() {
  local out rc
  out=$(run_setup check); rc=$?
  grep -q "ok      pool cache root parent .* not present; cache relocation skipped" <<<"$out" || { fail "missing root parent did not skip cleanly: $out"; return; }
  pass "pool cache step skips cleanly when root disk parent is absent"
}

test_pool_cache_check_apply_migrate_and_idempotency() {
  local disk="$TMP_ROOT/disk1" out rc
  mkdir -p "$disk" "$TMP_ROOT/poolhome/go/pkg/mod/pkg1" "$TMP_ROOT/poolhome/.cache/go-build" \
    "$TMP_ROOT/poolhome/.m2/repository" "$TMP_ROOT/poolhome/.cache/ms-playwright/chromium" "$TMP_ROOT/poolhome/.npm/_cacache"
  printf 'mod\n' > "$TMP_ROOT/poolhome/go/pkg/mod/pkg1/a.txt"
  chmod 0444 "$TMP_ROOT/poolhome/go/pkg/mod/pkg1/a.txt"
  printf 'pw\n' > "$TMP_ROOT/poolhome/.cache/ms-playwright/chromium/bin"
  printf 'npm\n' > "$TMP_ROOT/poolhome/.npm/_cacache/x"

  out=$(CACHE_ROOT="$disk/fm-pool-cache" run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check should fail when cache root/config missing (rc=$rc): $out"; return; }
  grep -q "MISSING pool cache root $disk/fm-pool-cache does not exist" <<<"$out" || { fail "missing cache root not reported: $out"; return; }

  out=$(CACHE_ROOT="$disk/fm-pool-cache" run_setup apply); rc=$?
  [[ $rc -eq 0 ]] || { fail "apply failed (rc=$rc): $out"; return; }
  grep -q "fixed   created pool cache root $disk/fm-pool-cache" <<<"$out" || { fail "cache root creation not reported: $out"; return; }
  grep -q "fixed   configured pool caches for $ME -> $disk/fm-pool-cache/$ME" <<<"$out" || { fail "cache config not reported: $out"; return; }
  grep -q "fixed   installed pool cache cleanup cron job (6h)" <<<"$out" || { fail "cron install not reported: $out"; return; }

  [[ -f "$disk/fm-pool-cache/$ME/go-pkg-mod/pkg1/a.txt" ]] || { fail "go mod cache not migrated"; return; }
  [[ ! -e "$TMP_ROOT/poolhome/go/pkg/mod" ]] || { fail "old go/pkg/mod still present"; return; }
  [[ -L "$TMP_ROOT/poolhome/.cache/ms-playwright" ]] || { fail "ms-playwright is not a symlink"; return; }
  [[ "$(readlink "$TMP_ROOT/poolhome/.cache/ms-playwright")" == "$disk/fm-pool-cache/$ME/ms-playwright" ]] || { fail "ms-playwright symlink target wrong"; return; }
  [[ -f "$disk/fm-pool-cache/$ME/ms-playwright/chromium/bin" ]] || { fail "ms-playwright cache not migrated"; return; }
  grep -Fxq "GOMODCACHE=$disk/fm-pool-cache/$ME/go-pkg-mod" "$TMP_ROOT/poolhome/.config/go/env" || { fail "GOMODCACHE missing in go env"; return; }
  grep -Fxq "GOCACHE=$disk/fm-pool-cache/$ME/go-build" "$TMP_ROOT/poolhome/.config/go/env" || { fail "GOCACHE missing in go env"; return; }
  grep -Fxq "cache=$disk/fm-pool-cache/$ME/npm" "$TMP_ROOT/poolhome/.npmrc" || { fail "cache missing in .npmrc"; return; }
  grep -Fq "<localRepository>$disk/fm-pool-cache/$ME/m2-repository</localRepository>" "$TMP_ROOT/poolhome/.m2/settings.xml" || { fail "localRepository missing in settings.xml"; return; }
  grep -q "^0 \*/6 \* \* \* " "$TMP_ROOT/crontab.txt" || { fail "6h cron entry missing"; return; }

  out=$(CACHE_ROOT="$disk/fm-pool-cache" run_setup apply)
  grep -q '^fixed' <<<"$out" && { fail "second apply changed things: $out"; return; }
  out=$(CACHE_ROOT="$disk/fm-pool-cache" run_setup check); rc=$?
  [[ $rc -eq 0 ]] || { fail "check after apply failed (rc=$rc): $out"; return; }
  pass "pool cache check/apply migrates caches, sets configs/symlinks, and is idempotent"
}

test_pool_cache_config_interval_and_disable() {
  local cfg="$TMP_ROOT/cfg2" disk="$TMP_ROOT/disk2" out rc
  mkdir -p "$cfg" "$disk"
  cat > "$cfg/agy-pool-cache" <<EOF
enabled=on
root=$disk/custom-cache
interval=12h
EOF
  out=$(FM_CONFIG_OVERRIDE="$cfg" CACHE_ROOT="" FM_AGY_POOL_CACHE_ROOT="" run_setup apply); rc=$?
  [[ $rc -eq 0 ]] || { fail "apply with custom config failed (rc=$rc): $out"; return; }
  grep -q "^0 \*/12 \* \* \* " "$TMP_ROOT/crontab.txt" || { fail "12h cron entry missing"; return; }

  cat > "$cfg/agy-pool-cache" <<EOF
enabled=off
root=$disk/custom-cache
interval=12h
EOF
  out=$(FM_CONFIG_OVERRIDE="$cfg" CACHE_ROOT="" FM_AGY_POOL_CACHE_ROOT="" run_setup check); rc=$?
  [[ $rc -eq 1 ]] || { fail "check should fail when cron still installed while disabled (rc=$rc): $out"; return; }
  grep -q "MISSING pool cache cleanup cron job still installed while disabled" <<<"$out" || { fail "disabled cron drift not reported: $out"; return; }
  out=$(FM_CONFIG_OVERRIDE="$cfg" CACHE_ROOT="" FM_AGY_POOL_CACHE_ROOT="" run_setup apply); rc=$?
  [[ $rc -eq 0 ]] || { fail "apply when disabled failed (rc=$rc): $out"; return; }
  grep -q "fixed   removed pool cache cleanup cron job (disabled)" <<<"$out" || { fail "cron removal not reported: $out"; return; }
  out=$(FM_CONFIG_OVERRIDE="$cfg" CACHE_ROOT="" FM_AGY_POOL_CACHE_ROOT="" run_setup check); rc=$?
  [[ $rc -eq 0 ]] || { fail "check after disable failed (rc=$rc): $out"; return; }
  pass "pool cache config supports custom root, interval, and on/off switch"
}

fm_test_run test_check_is_read_only_and_reports_missing test_apply_is_idempotent_and_check_then_passes test_root_steps_print_commands test_nm_config_never_edited test_unreachable_ancestor_is_not_reported_ok test_operator_push_credentials_are_checked test_operator_cache_only_helper_is_rejected test_operator_store_helper_with_github_entry_is_accepted test_projects_step_checks_and_applies_clone_access test_apply_removes_operator_github_credential_from_pool_accounts test_projects_step_keeps_hooks_config_and_working_tree_operator_only test_projects_step_prepares_worktrees_and_strips_top_level_entries test_setup_check_reports_missing_fqd_reporter_hook_using_test_only test_pool_cache_skips_when_root_parent_missing test_pool_cache_check_apply_migrate_and_idempotency test_pool_cache_config_interval_and_disable
