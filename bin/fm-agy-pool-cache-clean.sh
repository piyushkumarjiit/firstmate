#!/usr/bin/env bash
# Clear rebuildable tool caches for idle agy pool accounts.
#
# Usage: bin/fm-agy-pool-cache-clean.sh [--dry-run|-n] [--help]
#   Clears only the configured rebuildable caches (go/pkg/mod, .cache/go-build,
#   .m2/repository, .cache/ms-playwright, .npm) for pool accounts that have no
#   live processes and no in-flight pool task in state/*.meta.
#   Each account is cleaned under an exclusive per-account lock in the pool
#   state directory; fm-agy-pool.sh holds that lock shared for every run, so a
#   launch waits for a running cleanup and a cleanup skips an account in use.
#   Never touches worktrees, credentials, .gemini state, or anything else.
#
# Options:
#   -n, --dry-run   Report what would be freed without deleting anything.
#   -h, --help      Show this help and exit.
#
# Environment overrides:
#   POOL_CONF                    Pool account list (default /etc/firstmate/gpro-pool.conf)
#   FM_HOME                      Firstmate home (default script parent)
#   FM_CONFIG_OVERRIDE           Config directory override
#   FM_STATE_OVERRIDE            State directory override
#   FM_AGY_STATE_DIR             Pool state directory holding per-account cache-clean locks
#   FM_AGY_POOL_CACHE_CONF       Cache config file override
#   FM_AGY_POOL_CACHE_ENABLED    Override enabled (on|off)
#   FM_AGY_POOL_CACHE_ROOT       Override cache root directory
#   FM_SETUP_SUDO                Privilege prefix for per-account commands (default "sudo -n")
#   FM_PGREP_BIN                 Process check binary (default pgrep)
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-agy-pool-cache-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-cache-lib.sh"
# shellcheck source=bin/fm-agy-pool-state-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-state-lib.sh"

DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1; shift ;;
    -h|--help|help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "usage: fm-agy-pool-cache-clean.sh [--dry-run|-n]" >&2; exit 2 ;;
  esac
done

FM_HOME_DIR="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME_DIR/config}"
FM_STATE_DIR="${FM_STATE_OVERRIDE:-$FM_HOME_DIR/state}"
POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
SUDO_PREFIX="${FM_SETUP_SUDO:-sudo -n}"
PGREP_BIN="${FM_PGREP_BIN:-$(command -v pgrep 2>/dev/null || true)}"

if ! fm_agy_pool_cache_load_config "$FM_CONFIG_DIR"; then
  exit 1
fi

ts_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log_line() { printf '[%s] %s\n' "$(ts_now)" "$*"; }

if [[ "$FM_CACHE_ENABLED" == off ]]; then
  log_line "skipped: pool cache cleanup disabled"
  exit 0
fi

mapfile -t POOL_USERS < <(grep -Ev '^\s*(#|$)' "$POOL_CONF" 2>/dev/null | awk '{print $1}')
if (( ${#POOL_USERS[@]} == 0 )); then
  log_line "skipped: no pool accounts in $POOL_CONF"
  exit 0
fi

user_has_live_procs() {
  local u=$1
  if [[ -n "$PGREP_BIN" ]]; then
    "$PGREP_BIN" -u "$u" >/dev/null 2>&1
    return $?
  fi
  [[ -n "$(ps -u "$u" -o pid= 2>/dev/null | tr -d '[:space:]')" ]]
}

user_inflight_task() {
  local u=$1 meta
  [[ -d "$FM_STATE_DIR" ]] || return 1
  for meta in "$FM_STATE_DIR"/*.meta; do
    [[ -f "$meta" ]] || continue
    if grep -Eq "^account=${u}\$" "$meta" 2>/dev/null; then
      basename "$meta" .meta
      return 0
    fi
  done
  return 1
}

as_owner() {
  local user=$1; shift
  if [[ "$SUDO_PREFIX" != none ]] && [[ "$(id -un)" != "$user" ]]; then
    # shellcheck disable=SC2086
    $SUDO_PREFIX -u "$user" /usr/bin/env "$@"
  else
    "$@"
  fi
}

clean_target() {
  local u=$1 target=$2 kb has
  has=$(as_owner "$u" find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)
  [[ -n "$has" ]] || return 0
  kb=$(as_owner "$u" du -sk "$target" 2>/dev/null | awk '{print $1}')
  [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
  if (( DRY_RUN )); then
    log_line "dry-run $u: would clear $target (${kb} KB)"
    user_kb=$((user_kb + kb))
  elif { as_owner "$u" chmod -R u+rwX "$target" 2>/dev/null || true; } &&
       as_owner "$u" find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null; then
    log_line "freed   $u: $target (${kb} KB)"
    user_kb=$((user_kb + kb))
  else
    log_line "error   $u: failed to clear $target"
    errors=$((errors + 1))
  fi
}

clean_user() {
  local u=$1 user_cache user_home rel target sub task_id
  if user_has_live_procs "$u"; then
    log_line "skip    $u: live process(es) active"
    return 0
  fi
  if task_id=$(user_inflight_task "$u"); then
    log_line "skip    $u: in-flight pool task ($task_id)"
    return 0
  fi

  user_cache="$FM_CACHE_ROOT/$u"
  if [[ -d "$user_cache" && ! -L "$user_cache" ]]; then
    while IFS= read -r sub; do
      target="$user_cache/$sub"
      [[ -d "$target" && ! -L "$target" ]] || continue
      clean_target "$u" "$target"
    done < <(fm_agy_pool_cache_subdirs)
  fi

  user_home=$(getent passwd "$u" 2>/dev/null | cut -d: -f6 || true)
  [[ -n "$user_home" ]] || user_home="/home/$u"
  if [[ -d "$user_home" && ! -L "$user_home" ]]; then
    for rel in go/pkg/mod .cache/go-build .m2/repository .cache/ms-playwright .npm; do
      target="$user_home/$rel"
      # Never follow symlinks (e.g. .cache/ms-playwright -> $user_cache/ms-playwright).
      if [[ -L "$target" || ! -d "$target" ]]; then
        continue
      fi
      clean_target "$u" "$target"
    done
  fi
}

POOL_STATE_DIR=$(fm_agy_pool_state_dir) || exit 1
if [[ ! -d "$POOL_STATE_DIR" ]]; then
  mkdir -p "$POOL_STATE_DIR" && chmod 0755 "$POOL_STATE_DIR" 2>/dev/null || true
fi

total_kb=0
errors=0

for u in "${POOL_USERS[@]}"; do
  id "$u" >/dev/null 2>&1 || continue

  lock=$(fm_agy_pool_cache_lock_path "$POOL_STATE_DIR" "$u")
  if ! exec 9>>"$lock"; then
    log_line "error   $u: cannot open cache-clean lock $lock"
    errors=$((errors + 1))
    continue
  fi
  chmod 0644 "$lock" 2>/dev/null || true
  if ! flock -x -n 9; then
    log_line "skip    $u: pool launch holds the account"
    exec 9>&-
    continue
  fi
  user_kb=0
  clean_user "$u"
  exec 9>&-
  total_kb=$((total_kb + user_kb))
done

if (( DRY_RUN )); then
  log_line "summary: dry-run total would free ${total_kb} KB"
else
  log_line "summary: total freed ${total_kb} KB"
fi
(( errors == 0 ))
