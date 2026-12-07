#!/usr/bin/env bash
# fm-mail-intake-sandbox.sh - ACL hardening, secret-custody verification, and
# broker IPC wrapper for Firstmate's untrusted mail-intake pipeline.
#
# Subcommands:
#   harden-home [FM_HOME]   Create $FM_HOME/{config,data,state}/mail-intake,
#                           strip POSIX ACLs with setfacl -b, apply 0700/0600
#                           modes, and verify zero group/other/default ACLs
#                           survive. Never modifies ACLs on $FM_HOME itself.
#   verify-home [FM_HOME]   Verify $FM_HOME/{config,data,state}/mail-intake
#                           permissions, absence of symlinks, and zero surviving
#                           group/other/default ACL entries.
#   broker-call [args...]   Send one bounded JSON request to the broker via
#                           bin/fm-mail-intake-sandbox.py call.
#   secret-paths            Print the external secret custody contract as JSON.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SANDBOX_PY="$SCRIPT_DIR/fm-mail-intake-sandbox.py"

usage() {
  cat <<'EOF'
Usage:
  fm-mail-intake-sandbox.sh harden-home [FM_HOME]
  fm-mail-intake-sandbox.sh verify-home [FM_HOME]
  fm-mail-intake-sandbox.sh broker-call --op <op> [--args-json <json>] [--socket <path>]
  fm-mail-intake-sandbox.sh secret-paths
EOF
}

die() {
  printf 'fm-mail-intake-sandbox.sh: %s\n' "$*" >&2
  exit 1
}

require_acl_tools() {
  command -v setfacl >/dev/null 2>&1 || die "required tool not found: setfacl"
  command -v getfacl >/dev/null 2>&1 || die "required tool not found: getfacl"
  command -v stat >/dev/null 2>&1 || die "required tool not found: stat"
}

resolve_fm_home() {
  local home=${1:-${FM_HOME:-}}
  [ -n "$home" ] || die "FM_HOME is required"
  [ -d "$home" ] || die "FM_HOME does not exist: $home"
  [ ! -L "$home" ] || die "FM_HOME must not be a symlink: $home"
  printf '%s\n' "$home"
}

verify_entry_acl() {
  local path=$1 expected_mode=$2
  [ ! -L "$path" ] || die "symlink not permitted in hardened mail-intake path: $path"

  local mode
  mode=$(stat -c '%a' "$path")
  [ "$mode" = "$expected_mode" ] || die "unexpected mode $mode on $path (expected $expected_mode)"

  local acl_out line saw_group=0 saw_other=0
  acl_out=$(getfacl -p "$path")
  while IFS= read -r line; do
    case "$line" in
      ""|\#*)
        continue
        ;;
      user::*)
        continue
        ;;
      group::---)
        saw_group=1
        ;;
      other::---)
        saw_other=1
        ;;
      group::*|other::*|default:*|mask:*|user:*|group:*)
        die "disallowed ACL entry on $path: $line"
        ;;
      *)
        die "unrecognized ACL line on $path: $line"
        ;;
    esac
  done <<<"$acl_out"

  [ "$saw_group" -eq 1 ] && [ "$saw_other" -eq 1 ] || die "incomplete ACL output for $path"
}

cmd_verify_home() {
  require_acl_tools
  local home
  home=$(resolve_fm_home "${1:-}")
  python3 "$SANDBOX_PY" check-home --fm-home "$home"

  local sub dir entry
  for sub in config data state; do
    dir="$home/$sub/mail-intake"
    [ -d "$dir" ] || die "missing hardened directory: $dir"
    verify_entry_acl "$dir" "700"
    while IFS= read -r -d '' entry; do
      if [ -L "$entry" ]; then
        die "symlink not permitted in hardened mail-intake path: $entry"
      elif [ -d "$entry" ]; then
        verify_entry_acl "$entry" "700"
      elif [ -f "$entry" ]; then
        verify_entry_acl "$entry" "600"
      else
        die "unsupported file type in hardened mail-intake path: $entry"
      fi
    done < <(find "$dir" -mindepth 1 -print0)
  done
}

cmd_harden_home() {
  require_acl_tools
  local home
  home=$(resolve_fm_home "${1:-}")
  python3 "$SANDBOX_PY" check-home --fm-home "$home"

  local sub parent dir entry
  for sub in config data state; do
    parent="$home/$sub"
    [ -d "$parent" ] || mkdir -p "$parent"
    [ ! -L "$parent" ] || die "parent directory must not be a symlink: $parent"
    dir="$parent/mail-intake"
    [ ! -L "$dir" ] || die "mail-intake path must not be a symlink: $dir"
    mkdir -p "$dir"
    setfacl -b "$dir"
    chmod u=rwx,go=,ug-s "$dir"

    while IFS= read -r -d '' entry; do
      if [ -L "$entry" ]; then
        die "symlink not permitted in hardened mail-intake path: $entry"
      elif [ -d "$entry" ]; then
        setfacl -b "$entry"
        chmod u=rwx,go=,ug-s "$entry"
      elif [ -f "$entry" ]; then
        setfacl -b "$entry"
        chmod 0600 "$entry"
      else
        die "unsupported file type in hardened mail-intake path: $entry"
      fi
    done < <(find "$dir" -mindepth 1 -print0)
  done

  cmd_verify_home "$home"
}

main() {
  local cmd=${1:-}
  case "$cmd" in
    -h|--help|help|"")
      usage
      [ -n "$cmd" ]
      ;;
    harden-home)
      shift
      cmd_harden_home "${1:-}"
      ;;
    verify-home)
      shift
      cmd_verify_home "${1:-}"
      ;;
    broker-call)
      shift
      python3 "$SANDBOX_PY" call "$@"
      ;;
    secret-paths)
      shift
      python3 "$SANDBOX_PY" secret-paths "$@"
      ;;
    *)
      die "unknown subcommand: $cmd"
      ;;
  esac
}

main "$@"
