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

fm_test_run test_helper_resolution_returns_absolute_paths test_agy_bin_validation test_sudoers_rule_is_accepted_by_visudo test_help_prints_usage_and_exits_zero test_unknown_argument_is_rejected test_refuses_when_not_root test_conf_parsing_skips_comments_and_blank_lines test_example_conf_parses_to_placeholders test_operator_git_identity_copied test_override_file_wins_over_operator_identity test_missing_git_identity_refuses
