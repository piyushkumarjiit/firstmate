#!/usr/bin/env bash
# Lint guard: tracked repository files must never contain real pool account
# usernames read at runtime from /etc/firstmate/*.conf pool lists or the
# agy-pool manifest when present, and skips the host scan cleanly when absent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agy-pool-names-lint)

# collect_pool_names <conf_dir> <manifest_path> <out_file>
# Extracts unique pool usernames from *.conf pool lists in <conf_dir> and from
# <manifest_path> (.accounts[].user) when present. Prints "present" if at least
# one source file was found, or "absent" when neither source exists.
collect_pool_names() {
  local conf_dir=$1 manifest_path=$2 out_file=$3
  local found_source=0 conf base line
  : > "$out_file"

  if [ -d "$conf_dir" ]; then
    for conf in "$conf_dir"/*.conf; do
      [ -f "$conf" ] || continue
      base=${conf##*/}
      case "$base" in
        *-limits.conf|limits.conf|*-models.conf|models.conf) continue ;;
      esac
      found_source=1
      while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        line=$(printf '%s' "$line" | tr -d '[:space:]')
        [ -n "$line" ] || continue
        case "$line" in
          *=*) continue ;;
        esac
        printf '%s\n' "$line" >> "$out_file"
      done < "$conf"
    done
  fi

  if [ -f "$manifest_path" ]; then
    found_source=1
    if command -v jq >/dev/null 2>&1; then
      jq -r '.accounts[]?.user // empty' "$manifest_path" >> "$out_file"
    elif command -v python3 >/dev/null 2>&1; then
      python3 - "$manifest_path" <<'PY' >> "$out_file"
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
for acct in data.get("accounts", []) or []:
    user = acct.get("user")
    if isinstance(user, str) and user:
        print(user)
PY
    fi
  fi

  if [ -s "$out_file" ]; then
    sort -u "$out_file" -o "$out_file"
  fi

  if [ "$found_source" -eq 1 ]; then
    printf 'present\n'
  else
    printf 'absent\n'
  fi
}

# check_repo_for_pool_names <repo_dir> <conf_dir> <manifest_path>
# Returns 0 on pass or clean skip (when sources are absent), 1 if any tracked
# file matches a listed username.
check_repo_for_pool_names() {
  local repo_dir=$1 conf_dir=$2 manifest_path=$3
  local names_file source_state matches
  names_file=$(mktemp "$TMP_ROOT/names.XXXXXX")
  source_state=$(collect_pool_names "$conf_dir" "$manifest_path" "$names_file")

  if [ "$source_state" = "absent" ]; then
    printf 'skipped: no pool conf or manifest present\n'
    return 0
  fi

  if [ ! -s "$names_file" ]; then
    printf 'ok: pool sources present with 0 usernames\n'
    return 0
  fi

  local rc=0
  matches=$(git -c "safe.directory=$repo_dir" -C "$repo_dir" grep -n -I -w -F -f "$names_file") || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$matches" ]; then
    printf 'found pool account username(s) in tracked files:\n%s\n' "$matches" >&2
    return 1
  elif [ "$rc" -gt 1 ]; then
    printf 'git grep failed (rc=%s) in %s\n' "$rc" "$repo_dir" >&2
    return 1
  fi
  return 0
}

test_fixture_clean_and_leaked_conf_and_manifest() {
  local repo="$TMP_ROOT/repo"
  local conf_dir="$TMP_ROOT/etc-firstmate"
  local manifest="$TMP_ROOT/agy-pool.json"
  local out rc

  mkdir -p "$repo/tests" "$conf_dir"
  git -C "$repo" init -q
  printf '%s\n' 'agy-acct-1' > "$repo/tests/sample.test.sh"
  git -C "$repo" add tests/sample.test.sh
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'clean fixture'

  # Absent sources skip cleanly.
  out=$(check_repo_for_pool_names "$repo" "$TMP_ROOT/missing-etc" "$TMP_ROOT/missing.json") || fail "absent sources must skip cleanly"
  assert_contains "$out" "skipped:" "absent sources must report skip"

  # Conf pool list with clean repo passes.
  cat > "$conf_dir/gpro-pool.conf" <<'CONF'
# synthetic pool list
pool-secret-one
pool-secret-two
CONF
  cat > "$conf_dir/gpro-limits.conf" <<'CONF'
hydrogen_accounts=2
CONF
  check_repo_for_pool_names "$repo" "$conf_dir" "$TMP_ROOT/missing.json" \
    || fail "clean repo must pass against synthetic conf"

  # Leaked conf username in tracked file fails.
  printf '%s\n' 'user=pool-secret-one' > "$repo/tests/sample.test.sh"
  git -C "$repo" add tests/sample.test.sh
  rc=0
  out=$(check_repo_for_pool_names "$repo" "$conf_dir" "$TMP_ROOT/missing.json" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "tracked file with conf username must fail"
  assert_contains "$out" "tests/sample.test.sh" "failure must name offending tracked file"

  # Reset to clean, then test manifest username leak.
  printf '%s\n' 'agy-acct-1' > "$repo/tests/sample.test.sh"
  git -C "$repo" add tests/sample.test.sh
  cat > "$manifest" <<'JSON'
{
  "version": 1,
  "accounts": [
    { "user": "manifest-secret-one" }
  ]
}
JSON
  check_repo_for_pool_names "$repo" "$TMP_ROOT/missing-etc" "$manifest" \
    || fail "clean repo must pass against synthetic manifest"

  printf '%s\n' '--account manifest-secret-one' > "$repo/tests/sample.test.sh"
  git -C "$repo" add tests/sample.test.sh
  rc=0
  out=$(check_repo_for_pool_names "$repo" "$TMP_ROOT/missing-etc" "$manifest" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "tracked file with manifest username must fail"
  assert_contains "$out" "tests/sample.test.sh" "manifest failure must name offending tracked file"

  pass "fixture checks verify conf, manifest, and absent-source skip behavior"
}

test_tracked_repo_has_no_host_pool_names() {
  local conf_dir="${FM_POOL_CONF_DIR:-/etc/firstmate}"
  local manifest="${FM_AGY_POOL_MANIFEST:-/etc/firstmate/agy-pool.json}"
  local out

  out=$(check_repo_for_pool_names "$ROOT" "$conf_dir" "$manifest") \
    || fail "tracked files in $ROOT must not contain host pool account usernames"
  if [[ "$out" == skipped:* ]]; then
    pass "host tracked-file pool-name scan skipped ($out)"
  else
    pass "no tracked file in $ROOT contains a host pool account username"
  fi
}

test_fixture_clean_and_leaked_conf_and_manifest
test_tracked_repo_has_no_host_pool_names
