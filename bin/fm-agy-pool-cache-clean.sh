#!/usr/bin/env bash
# Clear rebuildable tool caches for idle agy pool accounts.
#
# Usage: bin/fm-agy-pool-cache-clean.sh [--dry-run|-n] [--help]
#   Clears only the configured rebuildable caches (go/pkg/mod, .cache/go-build,
#   .m2/repository, .cache/ms-playwright, .npm) for pool accounts that have no
#   live processes and no in-flight pool task in state/*.meta.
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
#   FM_AGY_POOL_CACHE_CONF       Cache config file override
#   FM_AGY_POOL_CACHE_ENABLED    Override enabled (on|off)
#   FM_AGY_POOL_CACHE_ROOT       Override cache root directory
#   FM_SETUP_SUDO                Privilege prefix for per-account commands (default "sudo -n")
#   FM_PGREP_BIN                 Process check binary (default pgrep)
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-agy-pool-cache-lib.sh
. "$SCRIPT_DIR/fm-agy-pool-cache-lib.sh"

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

run_as_user() {
  local user=$1; shift
  [[ "$SUDO_PREFIX" != none ]] || return 127
  # shellcheck disable=SC2086
  $SUDO_PREFIX -u "$user" "$@"
}

dir_kb() {
  local d=$1 kb
  kb=$(du -sk "$d" 2>/dev/null | awk '{print $1}')
  [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
  printf '%s' "$kb"
}

dir_has_entries() {
  local d=$1
  [[ -n "$(find "$d" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]
}

clear_dir_contents() {
  local d=$1
  chmod -R u+rwX "$d" 2>/dev/null || true
  find "$d" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null
}

total_kb=0
errors=0

for u in "${POOL_USERS[@]}"; do
  id "$u" >/dev/null 2>&1 || continue

  if user_has_live_procs "$u"; then
    log_line "skip    $u: live process(es) active"
    continue
  fi
  if task_id=$(user_inflight_task "$u"); then
    log_line "skip    $u: in-flight pool task ($task_id)"
    continue
  fi

  user_kb=0
  user_cache="$FM_CACHE_ROOT/$u"
  if [[ -d "$user_cache" && ! -L "$user_cache" ]]; then
    while IFS= read -r sub; do
      target="$user_cache/$sub"
      [[ -d "$target" && ! -L "$target" ]] || continue
      dir_has_entries "$target" || continue
      kb=$(dir_kb "$target")
      if (( DRY_RUN )); then
        log_line "dry-run $u: would clear $target (${kb} KB)"
        user_kb=$((user_kb + kb))
      elif clear_dir_contents "$target"; then
        log_line "freed   $u: $target (${kb} KB)"
        user_kb=$((user_kb + kb))
      else
        log_line "error   $u: failed to clear $target"
        errors=$((errors + 1))
      fi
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
      if [[ "$SUDO_PREFIX" != none ]] && [[ "$(id -un)" != "$u" ]]; then
        has=$(run_as_user "$u" /usr/bin/env find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true)
        [[ -n "$has" ]] || continue
        kb=$(run_as_user "$u" /usr/bin/env du -sk "$target" 2>/dev/null | awk '{print $1}')
        [[ "$kb" =~ ^[0-9]+$ ]] || kb=0
        if (( DRY_RUN )); then
          log_line "dry-run $u: would clear $target (${kb} KB)"
          user_kb=$((user_kb + kb))
        elif { run_as_user "$u" /usr/bin/env chmod -R u+rwX "$target" 2>/dev/null || true; } &&
             run_as_user "$u" /usr/bin/env find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null; then
          log_line "freed   $u: $target (${kb} KB)"
          user_kb=$((user_kb + kb))
        else
          log_line "error   $u: failed to clear $target"
          errors=$((errors + 1))
        fi
      else
        dir_has_entries "$target" || continue
        kb=$(dir_kb "$target")
        if (( DRY_RUN )); then
          log_line "dry-run $u: would clear $target (${kb} KB)"
          user_kb=$((user_kb + kb))
        elif clear_dir_contents "$target"; then
          log_line "freed   $u: $target (${kb} KB)"
          user_kb=$((user_kb + kb))
        else
          log_line "error   $u: failed to clear $target"
          errors=$((errors + 1))
        fi
      fi
    done
  fi

  total_kb=$((total_kb + user_kb))
done

if (( DRY_RUN )); then
  log_line "summary: dry-run total would free ${total_kb} KB"
else
  log_line "summary: total freed ${total_kb} KB"
fi
(( errors == 0 ))
