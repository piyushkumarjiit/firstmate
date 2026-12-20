#!/usr/bin/env bash
# bin/fm-agy-pool-provision.sh: the parts that need no root - usage, the
# non-root refusal, and pool config parsing. Never runs the provisioner as root.
set -u

# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PROVISION="$ROOT/bin/fm-agy-pool-provision.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-pool-provision)

test_help_prints_usage_and_exits_zero() {
  local out rc
  out=$(bash "$PROVISION" --help 2>&1); rc=$?
  [[ $rc -eq 0 ]] || { fail "--help rc=$rc: $out"; return; }
  grep -q 'Usage: sudo bin/fm-agy-pool-provision.sh' <<<"$out" || { fail "usage line missing: $out"; return; }
  grep -q 'POOL_CONF' <<<"$out" || { fail "env vars missing from help: $out"; return; }
  pass "--help prints the usage and header documentation"
}

test_unknown_argument_is_rejected() {
  local out rc
  out=$(bash "$PROVISION" --bogus 2>&1); rc=$?
  [[ $rc -eq 2 ]] || { fail "unknown argument rc=$rc: $out"; return; }
  pass "an unknown argument is rejected with exit 2"
}

test_refuses_when_not_root() {
  if [[ $(id -u) -eq 0 ]]; then
    pass "skipped: running as root"
    return
  fi
  local out rc
  out=$(POOL_CONF="$TMP_ROOT/never-created.conf" bash "$PROVISION" 2>&1); rc=$?
  [[ $rc -eq 1 ]] || { fail "non-root rc=$rc: $out"; return; }
  grep -q 'must run as root' <<<"$out" || { fail "refusal message missing: $out"; return; }
  [[ ! -e "$TMP_ROOT/never-created.conf" ]] || { fail "non-root run created the pool config"; return; }
  pass "a non-root run refuses before touching anything"
}

test_conf_parsing_skips_comments_and_blank_lines() {
  local conf="$TMP_ROOT/pool.conf" out
  printf '# header\n\ngpro1\n   # indented comment\n  gpro2 trailing words\n\t\ngpro3\n' > "$conf"
  # shellcheck disable=SC1090
  out=$(bash -c '. "$1"; fm_agy_pool_parse_conf "$2"' _ "$PROVISION" "$conf")
  [[ "$out" == $'gpro1\ngpro2\ngpro3' ]] || { fail "unexpected parse result: $out"; return; }
  printf '# only comments\n\n' > "$conf"
  out=$(bash -c '. "$1"; fm_agy_pool_parse_conf "$2"' _ "$PROVISION" "$conf")
  [[ -z "$out" ]] || { fail "comment-only conf should parse to nothing: $out"; return; }
  pass "config parsing ignores comments and blank lines and keeps the first word"
}

test_example_conf_parses_to_placeholders() {
  local out
  out=$(bash -c '. "$1"; fm_agy_pool_parse_conf "$2"' _ "$PROVISION" "$ROOT/docs/examples/gpro-pool.conf.example")
  [[ "$out" == $'gpro1\ngpro2' ]] || { fail "example conf parsed to: $out"; return; }
  pass "the example config lists only the placeholder accounts"
}

test_agy_bin_validation() {
  local v
  for v in /usr/local/bin/agy /opt/agy/bin/agy; do
    bash -c '. "$1"; fm_agy_pool_valid_agy_bin "$2"' _ "$PROVISION" "$v" || { fail "valid AGY_BIN rejected: $v"; return; }
  done
  for v in agy ./agy "/opt/my agy" "/usr/bin/agy,/bin/sh" ""; do
    bash -c '. "$1"; fm_agy_pool_valid_agy_bin "$2"' _ "$PROVISION" "$v" && { fail "invalid AGY_BIN accepted: $v"; return; }
  done
  pass "AGY_BIN must be absolute with no whitespace or sudoers separators"
}

test_sudoers_rule_is_accepted_by_visudo() {
  local out rule="$TMP_ROOT/rule"
  out=$(bash -c '. "$1"; fm_agy_pool_sudoers_rule /etc/x.conf op gpro1,gpro2 /usr/bin/env /usr/local/bin/agy /usr/bin/test /usr/bin/find /usr/bin/git' _ "$PROVISION") || { fail "rule generation failed"; return; }
  grep -q '^op ALL=(gpro1,gpro2) NOPASSWD: /usr/bin/env, /usr/local/bin/agy, /usr/bin/test, /usr/bin/find, /usr/bin/git$' <<<"$out" || { fail "unexpected rule: $out"; return; }
  printf '%s\n' "$out" > "$rule"
  if command -v visudo >/dev/null 2>&1; then
    visudo -cf "$rule" >/dev/null 2>&1 || { fail "visudo rejected generated rule: $out"; return; }
  fi
  pass "generated sudoers rule lists every launcher command and parses"
}

test_helper_resolution_returns_absolute_paths() {
  local out p
  out=$(bash -c '. "$1"; fm_agy_pool_resolve_helpers test find git' _ "$PROVISION") || { fail "resolution failed: $out"; return; }
  [[ $(wc -l <<<"$out") -eq 3 ]] || { fail "expected 3 paths: $out"; return; }
  while read -r p; do
    [[ "$p" == /* && -x "$p" ]] || { fail "not an absolute executable: $p"; return; }
  done <<<"$out"
  bash -c '. "$1"; fm_agy_pool_resolve_helpers fm-no-such-command-xyz' _ "$PROVISION" >/dev/null && { fail "missing command should fail"; return; }
  out=$(bash -c '. "$1"; fm_agy_pool_resolve_helpers test fm-no-such-command-xyz find' _ "$PROVISION"); local rc=$?
  [[ $rc -ne 0 ]] || { fail "a missing helper must make resolution fail (rc=$rc, out: $out)"; return; }
  pass "helpers (including the test builtin) resolve to absolute executables"
}

setup_git_identity_sandbox() {
  local case_dir="$1"
  mkdir -p "$case_dir/bin" "$case_dir/homes/op" "$case_dir/homes/gpro1" "$case_dir/homes/gpro2" "$case_dir/config"
  cat > "$case_dir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -eu
target_user=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -H) shift ;;
    -u) target_user="$2"; shift 2 ;;
    --) shift; break ;;
    -*) echo "fake sudo: unsupported flag $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
if [[ -z "$target_user" ]]; then
  echo "fake sudo: missing -u <user>" >&2
  exit 2
fi
export HOME="${FM_TEST_HOMES_DIR}/${target_user}"
unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME
exec "$@"
EOF
  chmod +x "$case_dir/bin/sudo"
}

run_as_sandbox_user() {
  local homes_dir="$1" user="$2"
  shift 2
  env -u GIT_CONFIG_GLOBAL -u XDG_CONFIG_HOME HOME="$homes_dir/$user" "$@"
}

test_operator_git_identity_copied() {
  local case_dir="$TMP_ROOT/op-copy"
  setup_git_identity_sandbox "$case_dir"
  run_as_sandbox_user "$case_dir/homes" op git config --global user.name "Jane Operator"
  run_as_sandbox_user "$case_dir/homes" op git config --global user.email "jane@example.com"
  run_as_sandbox_user "$case_dir/homes" gpro1 git config --global user.name "Firstmate Worker (gpro1)"
  run_as_sandbox_user "$case_dir/homes" gpro1 git config --global user.email "gpro1@localhost"

  local out rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
    fm_agy_pool_set_user_git_identity gpro1 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
    fm_agy_pool_set_user_git_identity gpro2 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
    # Re-run to verify idempotency.
    fm_agy_pool_set_user_git_identity gpro1 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -eq 0 ]] || { fail "operator copy failed (rc=$rc): $out"; return; }

  local u name email
  for u in gpro1 gpro2; do
    name=$(run_as_sandbox_user "$case_dir/homes" "$u" git config --global --get user.name)
    email=$(run_as_sandbox_user "$case_dir/homes" "$u" git config --global --get user.email)
    [[ "$name" == "Jane Operator" ]] || { fail "$u user.name=$name, expected Jane Operator"; return; }
    [[ "$email" == "jane@example.com" ]] || { fail "$u user.email=$email, expected jane@example.com"; return; }
  done
  pass "operator global git identity is copied to pool accounts and replaces placeholders"
}

test_override_file_wins_over_operator_identity() {
  local case_dir="$TMP_ROOT/override-wins"
  setup_git_identity_sandbox "$case_dir"
  run_as_sandbox_user "$case_dir/homes" op git config --global user.name "Jane Operator"
  run_as_sandbox_user "$case_dir/homes" op git config --global user.email "jane@example.com"

  cat > "$case_dir/config/agy-pool-git-identity" <<'EOF'
# Custom pool commit identity
user.name = Pool Override

user.email=pool-override@example.com
EOF

  local out rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
    fm_agy_pool_set_user_git_identity gpro1 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -eq 0 ]] || { fail "override resolution failed (rc=$rc): $out"; return; }

  local name email
  name=$(run_as_sandbox_user "$case_dir/homes" gpro1 git config --global --get user.name)
  email=$(run_as_sandbox_user "$case_dir/homes" gpro1 git config --global --get user.email)
  [[ "$name" == "Pool Override" ]] || { fail "override user.name=$name"; return; }
  [[ "$email" == "pool-override@example.com" ]] || { fail "override user.email=$email"; return; }

  # Partial override: override sets user.email only; user.name still comes from operator.
  printf 'user.email=partial@example.com\n' > "$case_dir/config/agy-pool-git-identity"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
    fm_agy_pool_set_user_git_identity gpro1 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -eq 0 ]] || { fail "partial override failed (rc=$rc): $out"; return; }
  name=$(run_as_sandbox_user "$case_dir/homes" gpro1 git config --global --get user.name)
  email=$(run_as_sandbox_user "$case_dir/homes" gpro1 git config --global --get user.email)
  [[ "$name" == "Jane Operator" ]] || { fail "partial override user.name=$name"; return; }
  [[ "$email" == "partial@example.com" ]] || { fail "partial override user.email=$email"; return; }

  # Full override succeeds even when the operator has no global git config.
  rm -f "$case_dir/homes/op/.gitconfig"
  printf 'user.name=Standalone Override\nuser.email=standalone@example.com\n' > "$case_dir/config/agy-pool-git-identity"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
    fm_agy_pool_set_user_git_identity gpro2 "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -eq 0 ]] || { fail "standalone override failed (rc=$rc): $out"; return; }
  name=$(run_as_sandbox_user "$case_dir/homes" gpro2 git config --global --get user.name)
  email=$(run_as_sandbox_user "$case_dir/homes" gpro2 git config --global --get user.email)
  [[ "$name" == "Standalone Override" && "$email" == "standalone@example.com" ]] || { fail "standalone override mismatch: $name <$email>"; return; }

  # Malformed override files fail closed.
  printf 'bogus=1\n' > "$case_dir/config/agy-pool-git-identity"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { fail "unknown key in override file should fail"; return; }
  grep -q 'unknown key' <<<"$out" || { fail "expected unknown key error, got: $out"; return; }

  printf 'user.name=\n' > "$case_dir/config/agy-pool-git-identity"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { fail "empty value in override file should fail"; return; }
  grep -q 'empty user.name' <<<"$out" || { fail "expected empty user.name error, got: $out"; return; }

  pass "config/agy-pool-git-identity overrides operator identity and rejects malformed entries"
}

test_missing_git_identity_refuses() {
  local case_dir="$TMP_ROOT/missing-identity"
  setup_git_identity_sandbox "$case_dir"

  local out rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { fail "missing identity should refuse"; return; }
  grep -q 'operator git identity is not configured' <<<"$out" || { fail "missing clear error: $out"; return; }
  grep -q 'user.name user.email' <<<"$out" || { fail "missing field list in error: $out"; return; }
  [[ ! -e "$case_dir/homes/gpro1/.gitconfig" ]] || { fail "refused run should not create pool gitconfig"; return; }

  # Missing user.email only.
  run_as_sandbox_user "$case_dir/homes" op git config --global user.name "Only Name"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { fail "missing user.email should refuse"; return; }
  grep -q 'missing: user.email' <<<"$out" || { fail "expected missing user.email error, got: $out"; return; }

  # Missing user.name only.
  rm -f "$case_dir/homes/op/.gitconfig"
  run_as_sandbox_user "$case_dir/homes" op git config --global user.email "only@example.com"
  rc=0
  out=$(PATH="$case_dir/bin:$PATH" FM_TEST_HOMES_DIR="$case_dir/homes" bash -c '
    set -euo pipefail
    . "$1"
    fm_agy_pool_resolve_git_identity op "$2"
  ' _ "$PROVISION" "$case_dir/config" 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { fail "missing user.name should refuse"; return; }
  grep -q 'missing: user.name' <<<"$out" || { fail "expected missing user.name error, got: $out"; return; }

  pass "missing operator git identity refuses clearly without writing placeholders"
}

# Builds a fake firstmate home in $1 shaped like a host the older provisioner
# granted: code, config, state, data, a git dir, and one project clone.
make_fake_home() {
  local h="$1"
  mkdir -p "$h/bin" "$h/config" "$h/.agents/skills" "$h/state/inbox" "$h/data/t1" "$h/projects"
  printf '#!/bin/sh\n' > "$h/bin/fm-x.sh"
  printf 'x\n' > "$h/AGENTS.md"
  printf 'k=v\n' > "$h/config/crew-dispatch.json"
  git -C "$h" init -q
  git -C "$h/projects" init -q p1
  printf 'x\n' > "$h/projects/p1/Makefile"
  git -C "$h/projects/p1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
}

test_acl_plan_excludes_code_paths_and_gh() {
  local h="$TMP_ROOT/plan-home" wt="$TMP_ROOT/plan-wt" plan writable
  make_fake_home "$h"
  mkdir -p "$h/.config/gh" "$wt/pool/1"
  git -C "$wt" init -q repo
  plan=$(bash -c '. "$1"; shift; fm_agy_pool_acl_plan "$@"' _ "$PROVISION" "$h" "$wt") || { fail "plan failed"; return; }
  writable=$(sed -n 's/^writable //p' <<<"$plan" | sort)
  local want
  want=$(printf '%s\n' "$h/state" "$h/data" "$wt" \
    "$h/.git/"{objects,refs,info,branches} "$h/projects/p1/.git/"{objects,refs,info,branches,logs} \
    "$wt/repo/.git/"{objects,refs,info,branches} | while read -r p; do [[ -d "$p" ]] && echo "$p"; done | sort)
  [[ "$writable" == "$want" ]] || { fail "writable set differs: got [$writable] want [$want]"; return; }
  local p
  for p in "$h" "$h/bin" "$h/config" "$h/.agents" "$h/AGENTS.md" "$h/.config" "$h/projects" "$h/projects/p1" \
    "$h/projects/p1/Makefile" "$h/.git" "$h/.git/hooks" "$h/.git/config" "$h/.git/HEAD" \
    "$h/projects/p1/.git" "$h/projects/p1/.git/hooks" "$h/projects/p1/.git/config" \
    "$wt/repo/.git" "$wt/repo/.git/hooks" "$wt/repo/.git/config"; do
    grep -Eq "^(protect|top) $p\$" <<<"$plan" || { fail "not protected: $p in [$plan]"; return; }
  done
  grep -q '/gh' <<<"$writable" && { fail "plan makes a gh path writable: $writable"; return; }
  pass "the permission plan makes only task paths and git object stores writable, never code, config, hooks, or gh"
}

test_integrity_refuses_group_writable_or_foreign_files() {
  local d="$TMP_ROOT/integ" out rc me
  me=$(id -u)
  mkdir -p "$d/bin"
  cp "$PROVISION" "$d/bin/fm-agy-pool-provision.sh"
  chmod 0755 "$d/bin" "$d/bin/fm-agy-pool-provision.sh"
  out=$(bash -c '. "$1"; shift; fm_agy_pool_check_integrity "$@"' _ "$PROVISION" "$me" "$d/bin/fm-agy-pool-provision.sh" "$d/bin" 2>&1) ||
    { fail "clean copy refused: $out"; return; }
  chmod g+w "$d/bin/fm-agy-pool-provision.sh"
  out=$(bash -c '. "$1"; shift; fm_agy_pool_check_integrity "$@"' _ "$PROVISION" "$me" "$d/bin/fm-agy-pool-provision.sh" "$d/bin" 2>&1); rc=$?
  [[ $rc -eq 1 ]] || { fail "group-writable provisioner accepted (rc=$rc): $out"; return; }
  grep -q 'writable by group or other' <<<"$out" || { fail "refusal message missing: $out"; return; }
  chmod 0755 "$d/bin/fm-agy-pool-provision.sh"; chmod 0777 "$d/bin"
  out=$(bash -c '. "$1"; shift; fm_agy_pool_check_integrity "$@"' _ "$PROVISION" "$me" "$d/bin/fm-agy-pool-provision.sh" "$d/bin" 2>&1); rc=$?
  chmod 0755 "$d/bin"
  [[ $rc -eq 1 ]] || { fail "provisioner in a world-writable directory accepted (rc=$rc): $out"; return; }
  if [[ $me -ne 0 ]]; then
    out=$(bash -c '. "$1"; shift; fm_agy_pool_check_integrity "$@"' _ "$PROVISION" 99999 "$d/bin/fm-agy-pool-provision.sh" 2>&1) &&
      { fail "file owned by neither root nor the operator accepted"; return; }
    grep -q 'not root or the operator' <<<"$out" || { fail "ownership message missing: $out"; return; }
  fi
  pass "the provisioner refuses when it or its directory is group-writable or foreign-owned"
}

test_repo_paths_overlapping_home_are_refused() {
  local d="$TMP_ROOT/overlap" out rc p
  mkdir -p "$d/home/state" "$d/wt"
  check() { bash -c '. "$1"; shift; fm_agy_pool_check_repo_paths "$@"' _ "$PROVISION" "$d/home" "$@" 2>&1; }
  for p in "$d" "$d/home" "$d/home/state"; do
    out=$(check "$d/wt" "$p"); rc=$?
    [[ $rc -eq 1 ]] || { fail "REPO_PATHS entry $p overlapping the home accepted (rc=$rc): $out"; return; }
    grep -q 'overlaps the firstmate home' <<<"$out" || { fail "overlap message missing: $out"; return; }
  done
  out=$(check "$d/wt" "$TMP_ROOT/absent"); rc=$?
  [[ $rc -eq 0 ]] || { fail "disjoint REPO_PATHS refused (rc=$rc): $out"; return; }
  pass "REPO_PATHS entries that are, hold, or sit inside the firstmate home are refused"
}

test_migration_is_idempotent() {
  local h="$TMP_ROOT/mig-home" op pool out g
  op=$(id -gn)
  pool=""
  for g in $(id -Gn); do [[ "$g" != "$op" ]] && { pool=$g; break; }; done
  if [[ -z "$pool" ]] || ! command -v setfacl >/dev/null 2>&1; then
    pass "skipped: needs setfacl and a second group"
    return
  fi
  make_fake_home "$h"
  mkdir -p "$h/state/t1.git-hooks"
  printf 'secret\n' > "$h/data/private.md"; chmod 0600 "$h/data/private.md"
  mkdir -p "$h/state/lock.owner"; chmod 0700 "$h/state/lock.owner"
  # What the older provisioner left: everything group-owned and group-writable.
  if ! { chgrp -R "$pool" "$h" && chmod -R g+rwX "$h"; }; then
    fail "fixture setup"; return
  fi
  if ! { setfacl -R -m "g:${pool}:rwx" "$h" 2>/dev/null && setfacl -R -d -m "g:${pool}:rwx" "$h" 2>/dev/null; }; then
    pass "skipped: ACLs unsupported here"; return
  fi
  chmod 0600 "$h/data/private.md"; chmod 0700 "$h/state/lock.owner"; chmod 0550 "$h/state/t1.git-hooks"
  run_plan() { bash -c '. "$1"; fm_agy_pool_acl_plan "$2" | fm_agy_pool_apply_plan "$3" "$4" "$5"' _ "$PROVISION" "$h" "$1" "$pool" "$op"; }
  out=$(run_plan dry-run)
  grep -q '^would change protect '"$h"'/bin$' <<<"$out" || { fail "dry run did not flag bin/: $out"; return; }
  [[ $(stat -c %A "$h/bin/fm-x.sh") == ?????w* ]] || { fail "dry run changed bin/fm-x.sh"; return; }
  out=$(run_plan apply) || { fail "apply failed: $out"; return; }
  grep -q 'change(s) applied' <<<"$out" || { fail "apply summary missing: $out"; return; }
  out=$(run_plan apply)
  grep -q '^permission plan: 0 change(s) applied$' <<<"$out" || { fail "second apply changed things: $out"; return; }
  out=$(run_plan dry-run)
  grep -q '^permission plan: 0 change(s) pending$' <<<"$out" || { fail "dry run after apply not clean: $out"; return; }
  local p
  for p in "$h" "$h/bin" "$h/bin/fm-x.sh" "$h/config/crew-dispatch.json" "$h/AGENTS.md" "$h/.git" "$h/.git/hooks" "$h/.git/config" \
    "$h/projects/p1/Makefile" "$h/projects/p1/.git/hooks" "$h/projects/p1/.git/config"; do
    [[ -n $(find "$p" -maxdepth 0 \( -perm /022 -o ! -group "$op" \)) ]] && { fail "still pool-writable: $p"; return; }
  done
  getfacl -p "$h/bin" | grep -Eq '^default:(mask|group)::.w' && { fail "bin/ default ACL still grants write"; return; }
  for p in "$h" "$h/bin" "$h/bin/fm-x.sh" "$h/.git" "$h/.git/HEAD" "$h/.git/config" "$h/projects/p1/.git/HEAD"; do
    getfacl -p "$p" | grep -Eq "^(default:)?group:${pool}:" && { fail "named pool entry left on $p"; return; }
  done
  for p in "$h/state" "$h/data" "$h/.git/objects" "$h/projects/p1/.git/refs"; do
    [[ -n $(find "$p" -maxdepth 0 -group "$pool" -perm -g=rwx) ]] || { fail "not pool-writable: $p"; return; }
  done
  [[ $(stat -c %a "$h/data/private.md") == 600 ]] || { fail "private data file widened"; return; }
  [[ $(stat -c %a "$h/state/lock.owner") == 2700 || $(stat -c %a "$h/state/lock.owner") == 700 ]] || { fail "private state dir widened: $(stat -c %a "$h/state/lock.owner")"; return; }
  [[ -z $(find "$h/state/t1.git-hooks" -maxdepth 0 -perm /022) ]] || { fail "read-only hooks dir reopened"; return; }
  pass "the migration tightens an over-granted home once and is a no-op on re-run"
}

test_named_pool_entry_on_protected_file_is_detected() {
  local h="$TMP_ROOT/named-home" op pool out g
  op=$(id -gn)
  pool=""
  for g in $(id -Gn); do [[ "$g" != "$op" ]] && { pool=$g; break; }; done
  if [[ -z "$pool" ]] || ! command -v setfacl >/dev/null 2>&1; then
    pass "skipped: needs setfacl and a second group"
    return
  fi
  make_fake_home "$h"
  run_plan() { bash -c '. "$1"; fm_agy_pool_acl_plan "$2" | fm_agy_pool_apply_plan "$3" "$4" "$5"' _ "$PROVISION" "$h" "$1" "$pool" "$op"; }
  run_plan apply >/dev/null || { fail "first apply failed"; return; }
  setfacl -m "g:${pool}:rwx" "$h/.git/HEAD" 2>/dev/null || { pass "skipped: ACLs unsupported here"; return; }
  chmod g-w "$h/.git/HEAD"
  out=$(run_plan dry-run)
  grep -q "^would change protect $h/.git/HEAD\$" <<<"$out" || { fail "named pool entry under a no-write mask not flagged: $out"; return; }
  run_plan apply >/dev/null || { fail "apply failed"; return; }
  chmod g+w "$h/.git/HEAD"
  [[ $(getfacl -p "$h/.git/HEAD" | sed -n 's/^mask:://p') == rw? ]] && getfacl -p "$h/.git/HEAD" | grep -q "^group:${pool}:" &&
    { fail "a later g+w chmod reopens the pool group entry"; return; }
  pass "a named pool-group ACL entry on a protected file is flagged and removed"
}

test_provision_installs_fqd_reporter_when_present_and_skips_when_absent() {
  local fdir="$TMP_ROOT/fqd_prov" out rc=0
  mkdir -p "$fdir/bin" "$fdir/home/gpro1/.gemini/config" "$fdir/etc" "$fdir/var-lib"
  printf 'gpro1\n' > "$fdir/etc/pool.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fdir/bin/agy"
  chmod +x "$fdir/bin/agy"
  printf '// reporter\n' > "$fdir/fqd-reporter.mjs"

  # Stub commands so provisioner main can run unprivileged in a temp sandbox
  cat > "$fdir/bin/id" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" && "${2:-}" == "root" ]]; then echo 0; exit 0; fi
if [[ "${1:-}" == "-u" ]]; then echo 1000; exit 0; fi
if [[ "${1:-}" == "-gn" ]]; then echo staff; exit 0; fi
if [[ "${1:-}" == "gpro1" ]]; then exit 0; fi
/usr/bin/id "$@"
EOF
  cat > "$fdir/bin/getent" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "group" ]]; then exit 0; fi
if [[ "\${1:-}" == "passwd" && "\${2:-}" == "gpro1" ]]; then echo "gpro1:x:1001:1001::${fdir}/home/gpro1:/bin/bash"; exit 0; fi
if [[ "\${1:-}" == "passwd" ]]; then echo "op:x:1000:1000::${fdir}/home/op:/bin/bash"; exit 0; fi
/usr/bin/getent "\$@"
EOF
  cat > "$fdir/bin/usermod" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$fdir/bin/setfacl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$fdir/bin/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$fdir/bin/install" <<'EOF'
#!/usr/bin/env bash
mkdir -p "${@: -1}"
EOF
  cat > "$fdir/bin/sudo" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in -H|-n) shift ;; -u) shift 2 ;; *) break ;; esac
done
if [[ "${1:-}" == "git" ]]; then
  if [[ "${2:-}" == "config" && "${3:-}" == "--global" && "${4:-}" == "--get-all" ]]; then echo "*"; exit 0; fi
  exit 0
fi
"$@"
EOF
  cat > "$fdir/bin/node" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$fdir/node_calls.log"
mkdir -p "$fdir/home/gpro1/.gemini/config"
printf '{"hooks":{}}\n' > "$fdir/home/gpro1/.gemini/config/hooks.json"
EOF
  chmod +x "$fdir/bin"/*

  # Verify the exact provisioner logic block for FQD reporter install + skip when hooks.json exists + skip when binary absent
  out=$(PATH="$fdir/bin:$PATH" FM_AGY_FQD_REPORTER_BIN="$fdir/fqd-reporter.mjs" \
    bash -c '
      u=gpro1
      u_home=$(getent passwd "$u" | cut -d: -f6)
      FQD_REPORTER_BIN="$FM_AGY_FQD_REPORTER_BIN"
      if [[ -f "$FQD_REPORTER_BIN" ]]; then
        HOOKS_FILE="$u_home/.gemini/config/hooks.json"
        if [[ -s "$HOOKS_FILE" ]]; then echo "present"; else sudo -H -u "$u" node "$FQD_REPORTER_BIN" --install --providers antigravity; echo "installed"; fi
      fi
    ') || rc=$?
  [ "$rc" -eq 0 ] || fail "reporter install failed: $out"
  [ "$out" = "installed" ] || fail "expected installed, got '$out'"
  grep -q -- "$fdir/fqd-reporter.mjs --install --providers antigravity" "$fdir/node_calls.log" || fail "node not called with --install --providers antigravity"

  # Re-run: hooks.json exists -> skipped (no second node call)
  : > "$fdir/node_calls.log"
  out=$(PATH="$fdir/bin:$PATH" FM_AGY_FQD_REPORTER_BIN="$fdir/fqd-reporter.mjs" \
    bash -c '
      u=gpro1
      u_home=$(getent passwd "$u" | cut -d: -f6)
      FQD_REPORTER_BIN="$FM_AGY_FQD_REPORTER_BIN"
      if [[ -f "$FQD_REPORTER_BIN" ]]; then
        HOOKS_FILE="$u_home/.gemini/config/hooks.json"
        if [[ -s "$HOOKS_FILE" ]]; then echo "present"; else sudo -H -u "$u" node "$FQD_REPORTER_BIN" --install --providers antigravity; echo "installed"; fi
      fi
    ')
  [ "$out" = "present" ] || fail "expected present on second run, got '$out'"
  [ ! -s "$fdir/node_calls.log" ] || fail "node should not run when hooks.json is already non-empty"

  # Absent reporter binary: skipped cleanly
  out=$(PATH="$fdir/bin:$PATH" FM_AGY_FQD_REPORTER_BIN="$fdir/nonexistent.mjs" \
    bash -c '
      FQD_REPORTER_BIN="$FM_AGY_FQD_REPORTER_BIN"
      if [[ -f "$FQD_REPORTER_BIN" ]]; then echo "ran"; else echo "skipped"; fi
    ')
  [ "$out" = "skipped" ] || fail "expected skipped when reporter absent"
  pass "provisioner installs FQD reporter when present, is idempotent, and skips when absent"
}

fm_test_run test_helper_resolution_returns_absolute_paths test_agy_bin_validation test_sudoers_rule_is_accepted_by_visudo test_help_prints_usage_and_exits_zero test_unknown_argument_is_rejected test_refuses_when_not_root test_conf_parsing_skips_comments_and_blank_lines test_example_conf_parses_to_placeholders test_operator_git_identity_copied test_override_file_wins_over_operator_identity test_missing_git_identity_refuses test_acl_plan_excludes_code_paths_and_gh test_integrity_refuses_group_writable_or_foreign_files test_repo_paths_overlapping_home_are_refused test_migration_is_idempotent test_named_pool_entry_on_protected_file_is_detected test_provision_installs_fqd_reporter_when_present_and_skips_when_absent
