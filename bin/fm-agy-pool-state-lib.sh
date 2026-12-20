#!/usr/bin/env bash
# Shared operator-only pool state directory resolver and one-time legacy migration.
# Sourced by bin/fm-agy-pool.sh, bin/fm-deliver.sh, and bin/fm-agy-pool-setup.sh.

# Resolve the shared agy pool state directory:
# 1. FM_AGY_STATE_DIR when set and non-empty.
# 2. FM_AGY_SYSTEM_STATE_DIR (default /var/lib/firstmate/agy-pool) when it exists,
#    failing closed if it is not a writable/traversable directory for the operator.
# 3. Fallback FM_AGY_FALLBACK_STATE_DIR (default /tmp/fm-agy-pool) when unprovisioned.
fm_agy_pool_state_dir() {
  if [[ -n "${FM_AGY_STATE_DIR:-}" ]]; then
    printf '%s\n' "$FM_AGY_STATE_DIR"
    return 0
  fi
  local sys_dir="${FM_AGY_SYSTEM_STATE_DIR:-/var/lib/firstmate/agy-pool}"
  if [[ -e "$sys_dir" ]]; then
    if [[ ! -d "$sys_dir" || ! -w "$sys_dir" || ! -x "$sys_dir" ]]; then
      echo "[fm-agy-pool] ERROR: Pool state directory '$sys_dir' exists but is not writable by $(id -un); run 'sudo bin/fm-agy-pool-provision.sh' to fix operator ownership and permissions." >&2
      return 1
    fi
    printf '%s\n' "$sys_dir"
    return 0
  fi
  printf '%s\n' "${FM_AGY_FALLBACK_STATE_DIR:-/tmp/fm-agy-pool}"
}

# One-time best-effort migration of legacy /tmp/fm-agy-pool state files into the
# provisioned system state directory with operator-only 0644 permissions.
fm_agy_pool_migrate_legacy_state() {
  local state_dir="$1"
  local sys_dir="${FM_AGY_SYSTEM_STATE_DIR:-/var/lib/firstmate/agy-pool}"
  local legacy_dir="${FM_AGY_LEGACY_STATE_DIR:-/tmp/fm-agy-pool}"
  [[ "$state_dir" == "$sys_dir" && -d "$legacy_dir" && "$state_dir" != "$legacy_dir" ]] || return 0
  [[ -e "$state_dir/.legacy-migrated" ]] && return 0

  local f base
  for f in "$legacy_dir"/*.state.json "$legacy_dir"/*.models.json "$legacy_dir"/conversations.tsv "$legacy_dir"/last-*; do
    [[ -f "$f" ]] || continue
    base=$(basename "$f")
    [[ -e "$state_dir/$base" ]] && continue
    if cp -p "$f" "$state_dir/$base" 2>/dev/null; then
      chmod 0644 "$state_dir/$base" 2>/dev/null || true
    fi
  done
  : > "$state_dir/.legacy-migrated" 2>/dev/null || true
}
