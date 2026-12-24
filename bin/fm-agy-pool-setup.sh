#!/usr/bin/env bash
# One idempotent setup for running Gemini (agy) work through the account pool.
#
# Usage: bin/fm-agy-pool-setup.sh [apply|check] [--help]
#   Run `sudo bin/fm-agy-pool-provision.sh` first: it creates the pool Linux users,
#   the shared group, and the sudoers rule that this script's steps rely on.
#   check  (default) read-only: report every missing or wrong item, exit 1 if any.
#   apply  perform every step that needs no root, and print the exact command
#          for each step that does. Re-running changes nothing already correct.
#
# Steps, in order:
#   1. acl       pool accounts get rwX plus default ACLs on the no-mistakes
#                worktrees directory, so a pool agent can read and write the
#                operator-side run worktrees.
#   1b. task-paths pool accounts can traverse this home's state/ and data/
#                directories, so any task shape can append status, read its
#                steering inbox, and write data/<task>/ (the launcher adds the
#                per-task data ACL when the worker starts).
#   1c. projects pool accounts can write each project clone's .git subdirectories
#                (objects, refs, logs, worktrees; access + default ACL), so a
#                pool worker can commit from its worktree. The clone's working
#                tree, the .git top level, hooks/, and config get no pool-account
#                entry: apply removes one left by an older setup.
#                Re-run `apply` after adding a project.
#   2. git-auth  pool accounts hold no GitHub credential: apply removes a pool
#                account's ACL on the operator's gh config dir and the git
#                credential helper an older setup pointed at the operator's gh
#                login; check reports either one, or a gh hosts.yml a pool
#                account can read. A pool worker's push or pull request
#                therefore fails at GitHub's login; delivery pushes through
#                bin/fm-deliver.sh, which runs as the operator.
#                The operator account itself must also hold a github.com gh login
#                and a git credential helper that serves github.com (check only).
#   3. models    model availability and Neon reservation come from per-account
#                cached `agy models` catalogs under FM_AGY_STATE_DIR; legacy
#                /etc/firstmate/gpro-models.conf is ignored.
#   4. run-log   the operator can read the pool usage log and per-run logs;
#                when the pool state dir is the provisioned
#                /var/lib/firstmate/agy-pool, it must be operator-owned, not
#                group/world-writable, with no group/world-writable state files.
#   5. nm-config reports the no-mistakes reviewer/fixer configuration for
#                Gemini runs. Check only: the operator config is never edited.
#   6. fqd-reporter when the FQD quota reporter is installed, each pool
#                account has a non-empty ~/.gemini/config/hooks.json
#                (check only; provision installs it).
#   7. pool-cache points each pool account's rebuildable caches (Go mod/build,
#                Maven, Playwright, npm) at per-account directories under the
#                configured second-disk root (default /mnt/hdd-storage/fm-pool-cache/<user>)
#                via tool config and symlinks, migrating or dropping old caches.
#                Skips cleanly when the cache root's parent disk is absent.
#   8. cache-cron installs the periodic user crontab entry (default 6h) for
#                bin/fm-agy-pool-cache-clean.sh, or removes it when disabled.
#
# Environment overrides (tests and non-default homes):
#   POOL_CONF                       pool account list
#   MODELS_CONF                     legacy model-map path, reported and ignored
#   FM_NM_WORKTREES                 default $NM_HOME or ~/.no-mistakes, + /worktrees
#   FM_NM_CONFIG                    default $NM_HOME or ~/.no-mistakes, + /config.yaml
#   FM_AGY_USAGE_LOG, FM_AGY_STATE_DIR   pool run-log locations
#   FM_AGY_SYSTEM_STATE_DIR         provisioned pool state dir
#                                   (default /var/lib/firstmate/agy-pool)
#   FM_AGY_FQD_REPORTER_BIN         FQD quota reporter
#                                   (default /usr/local/bin/fqd-quota-reporter.mjs)
#   FM_HOME, FM_STATE_OVERRIDE, FM_DATA_OVERRIDE, FM_PROJECTS_OVERRIDE,
#   FM_CONFIG_OVERRIDE              this home and its state/, data/, projects/,
#                                   and config/ directories
#   FM_AGY_POOL_CACHE_CONF, FM_AGY_POOL_CACHE_ENABLED,
#   FM_AGY_POOL_CACHE_ROOT, FM_AGY_POOL_CACHE_INTERVAL
#                                   pool cache relocation and cleanup overrides
#   FM_CRONTAB_BIN                  crontab binary override (for tests)
#   FM_GH_CONFIG_DIR, FM_GH_BIN     operator gh config dir and binary
#   FM_SETUP_SUDO                   privilege prefix for per-account commands
#                                   (default "sudo -n"); "none" disables them
#                                   and prints the command instead
set -uo pipefail

SETUP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
. "$SETUP_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-agy-pool-state-lib.sh
. "$SETUP_DIR/fm-agy-pool-state-lib.sh"
# shellcheck source=bin/fm-agy-pool-cache-lib.sh
. "$SETUP_DIR/fm-agy-pool-cache-lib.sh"

MODE=check
case "${1:-}" in
  ""|check) MODE=check ;;
  apply) MODE=apply ;;
  -h|--help|help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: fm-agy-pool-setup.sh [apply|check]" >&2; exit 2 ;;
esac

POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
MODELS_CONF="${MODELS_CONF:-/etc/firstmate/gpro-models.conf}"
NM_BASE="${NM_HOME:-$HOME/.no-mistakes}"
NM_WORKTREES="${FM_NM_WORKTREES:-$NM_BASE/worktrees}"
NM_CONFIG="${FM_NM_CONFIG:-$NM_BASE/config.yaml}"
USAGE_LOG="${FM_AGY_USAGE_LOG:-/var/log/firstmate/agy-usage.jsonl}"
STATE_DIR=$(fm_agy_pool_state_dir) || exit 1
FQD_REPORTER_BIN="${FM_AGY_FQD_REPORTER_BIN:-/usr/local/bin/fqd-quota-reporter.mjs}"
FM_HOME_DIR="${FM_HOME:-$(cd "$SETUP_DIR/.." && pwd)}"
FM_STATE_DIR="${FM_STATE_OVERRIDE:-$FM_HOME_DIR/state}"
FM_DATA_DIR="${FM_DATA_OVERRIDE:-$FM_HOME_DIR/data}"
FM_CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME_DIR/config}"
CRONTAB_BIN="${FM_CRONTAB_BIN:-$(command -v crontab 2>/dev/null || true)}"
GH_CONFIG_DIR="${FM_GH_CONFIG_DIR:-${GH_CONFIG_DIR:-$HOME/.config/gh}}"
GH_BIN="${FM_GH_BIN:-$(command -v gh 2>/dev/null || echo gh)}"
SUDO_PREFIX="${FM_SETUP_SUDO:-sudo -n}"
OPERATOR=$(id -un)

PROBLEMS=0
ok() { printf 'ok      %s\n' "$*"; }
miss() { PROBLEMS=$((PROBLEMS + 1)); printf 'MISSING %s\n' "$*"; }
fixed() { printf 'fixed   %s\n' "$*"; }
need_root() { PROBLEMS=$((PROBLEMS + 1)); printf 'ROOT    %s\n        run: %s\n' "$1" "$2"; }

mapfile -t POOL_USERS < <(grep -Ev '^\s*(#|$)' "$POOL_CONF" 2>/dev/null | awk '{print $1}')

run_as() { # <user> <cmd...>; returns 127 when per-account commands are disabled
  local user=$1; shift
  [[ "$SUDO_PREFIX" != none ]] || return 127
  # shellcheck disable=SC2086
  $SUDO_PREFIX -u "$user" "$@"
}

has_acl() { # <path> <acl-line-regex> : does getfacl list it
  getfacl -p "$1" 2>/dev/null | grep -Eq "$2"
}

check_reach() { # <user> <path> <test-flag> <label>: effective access as the pool account
  local u=$1 target=$2 flag=$3 label=$4 d blocked="" rc
  run_as "$u" test "$flag" "$target"; rc=$?
  [[ $rc -eq 127 ]] && return 0
  if [[ $rc -eq 0 ]]; then
    ok "$label reachable by $u"
    return 0
  fi
  d=$(dirname "$target")
  while [[ "$d" != "/" && "$d" != "." ]]; do
    run_as "$u" test -x "$d" || blocked="$blocked '$d'"
    d=$(dirname "$d")
  done
  if [[ -n "$blocked" ]]; then
    need_root "$u cannot traverse to $label" "sudo setfacl -m u:${u}:--x$blocked"
  else
    miss "$label not reachable by $u"
  fi
}

# --- 1. worktree ACLs -------------------------------------------------------
step_acl() {
  local u
  if [[ ! -d "$NM_WORKTREES" ]]; then
    if [[ $MODE == apply ]]; then
      mkdir -p "$NM_WORKTREES" && fixed "created $NM_WORKTREES"
    else
      miss "worktrees directory $NM_WORKTREES does not exist"
      return
    fi
  fi
  command -v setfacl >/dev/null 2>&1 || { miss "setfacl not installed (acl package)"; return; }
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || { miss "pool account '$u' does not exist"; continue; }
    if has_acl "$NM_WORKTREES" "^user:${u}:rwx" && has_acl "$NM_WORKTREES" "^default:user:${u}:rwx"; then
      ok "ACL (access + default) for $u on $NM_WORKTREES"
    elif [[ $MODE == apply ]]; then
      if setfacl -R -m "u:${u}:rwX" -m "d:u:${u}:rwX" "$NM_WORKTREES" 2>/dev/null; then
        fixed "ACL (access + default) for $u on $NM_WORKTREES"
      else
        need_root "cannot set ACL for $u on $NM_WORKTREES" "sudo setfacl -R -m u:${u}:rwX -m d:u:${u}:rwX '$NM_WORKTREES'"
      fi
    else
      miss "ACL (access + default) for $u on $NM_WORKTREES"
    fi
  done
  # Pool accounts must traverse the no-mistakes base directory to reach worktrees.
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    local base; base=$(dirname "$NM_WORKTREES")
    if has_acl "$base" "^user:${u}:..x"; then
      ok "traverse ACL for $u on $base"
    elif [[ $MODE == apply ]]; then
      if setfacl -m "u:${u}:--x" "$base" 2>/dev/null; then
        fixed "traverse ACL for $u on $base"
      else
        need_root "cannot set traverse ACL for $u on $base" "sudo setfacl -m u:${u}:--x '$base'"
      fi
    else
      miss "traverse ACL for $u on $base"
    fi
    check_reach "$u" "$NM_WORKTREES" -x "worktrees directory $NM_WORKTREES"
  done
}

# --- 1b. task state and data paths --------------------------------------------
# Every task shape (scout, direct-PR, local-only, no-mistakes) has its pool
# worker append to state/<task>.status, read its steering inbox, and write
# data/<task>/. The pool launcher grants the per-task data ACL at launch; what
# setup owns is that the account can reach those directories at all.
ensure_traverse() { # <user> <dir> <label>: the pool account can reach <dir>
  local u=$1 dir=$2 label=$3
  if has_acl "$dir" "^user:${u}:..x" || run_as "$u" test -x "$dir" 2>/dev/null; then
    check_reach "$u" "$dir" -x "$label"
  elif [[ $MODE == apply ]]; then
    if setfacl -m "u:${u}:--x" "$dir" 2>/dev/null; then
      fixed "traverse ACL for $u on $dir"
    else
      need_root "cannot set traverse ACL for $u on $dir" "sudo setfacl -m u:${u}:--x '$dir'"
    fi
  else
    miss "$label not traversable by $u"
  fi
}

step_task_paths() {
  local u dir
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    for dir in "$FM_STATE_DIR" "$FM_DATA_DIR"; do
      [[ -d "$dir" ]] || { ok "task directory $dir not created yet"; continue; }
      ensure_traverse "$u" "$dir" "task directory $dir"
    done
  done
}

# --- 1c. project clones ------------------------------------
# A pool worker commits through its task worktree into the project clone's
# shared git directory, so each subdirectory of the clone's .git except hooks/
# gets an rwX ACL (access + default) for the pool account. The working tree,
# the .git top level and its files, hooks/, and config stay operator-only,
# because the operator runs git there.
clone_git_dirs() { # <clone>: the writable .git subdirectories, one per line
  local e
  printf '%s\n' "$1/.git/worktrees"
  for e in "$1"/.git/*/ "$1"/.git/.[!.]*/; do
    [[ -d "$e" && ! -L "${e%/}" ]] || continue
    e=${e%/}
    case "${e##*/}" in hooks|worktrees) ;; *) printf '%s\n' "$e" ;; esac
  done
}

clone_extra_acl() { # <user> <clone>: paths that still carry an entry for <user>
  local u=$1 clone=$2 p
  for p in "$clone" "$clone/.git"; do
    [[ -e "$p" ]] && has_acl "$p" "^(default:)?user:${u}:" && printf '%s\n' "$p"
  done
  for p in "$clone"/.git/* "$clone"/.git/.[!.]*; do
    [[ -f "$p" && ! -L "$p" ]] && has_acl "$p" "^user:${u}:" && printf '%s\n' "$p"
  done
  [[ -d "$clone/.git/hooks" ]] && getfacl -R -P -p "$clone/.git/hooks" 2>/dev/null | grep -Eq "^(default:)?user:${u}:" && printf '%s\n' "$clone/.git/hooks"
}

step_projects() {
  local u pdir clone d granted extra
  pdir="${FM_PROJECTS_OVERRIDE:-$FM_HOME_DIR/projects}"
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    if [[ -d "$pdir" ]]; then
      ensure_traverse "$u" "$pdir" "projects directory $pdir"
      for clone in "$pdir"/*/; do
        clone=${clone%/}
        [[ -d "$clone/.git" ]] || continue
        granted=1
        while IFS= read -r d; do
          has_acl "$d" "^user:${u}:rwx" && has_acl "$d" "^default:user:${u}:rwx" || granted=0
        done < <(clone_git_dirs "$clone")
        extra=$(clone_extra_acl "$u" "$clone")
        if [[ $granted -eq 1 && -z "$extra" ]]; then
          ok "project clone $clone writable by $u"
        elif [[ $MODE == apply ]]; then
          if [[ -n "$extra" ]]; then
            # Older setups granted the whole clone recursively; take back the
            # working tree, the .git top level, hooks/, and config.
            if find "$clone" \( -path "$clone/.git/*" -type d ! -path "$clone/.git/hooks" ! -path "$clone/.git/hooks/*" \) -prune -o ! -type l -exec setfacl -x "u:${u}" {} + 2>/dev/null &&
               find "$clone" \( -path "$clone/.git/*" ! -path "$clone/.git/hooks" ! -path "$clone/.git/hooks/*" \) -prune -o -type d -exec setfacl -x "d:u:${u}" {} + 2>/dev/null; then
              fixed "removed $u entries from $clone working tree, .git top level, hooks, and config"
            else
              need_root "cannot remove $u entries from $clone" "sudo setfacl -R -x u:${u} '$clone' (then re-run apply)"
              continue
            fi
          fi
          if [[ $granted -eq 0 ]]; then
            local fail=0
            [[ -e "$clone/.git/worktrees" || -L "$clone/.git/worktrees" ]] || mkdir "$clone/.git/worktrees" 2>/dev/null || fail=1
            while IFS= read -r d; do
              setfacl -R -m "u:${u}:rwX" -m "d:u:${u}:rwX" "$d" 2>/dev/null || fail=1
            done < <(clone_git_dirs "$clone")
            if [[ $fail -eq 0 ]]; then
              fixed "ACL (access + default) for $u on $clone"
            else
              need_root "cannot set ACL for $u on project clone $clone" "sudo setfacl -R -m u:${u}:rwX -m d:u:${u}:rwX <each $clone/.git subdirectory except hooks>"
            fi
          fi
        elif [[ -n "$extra" ]]; then
          miss "project clone $clone grants $u more than its .git subdirectories: $(tr '\n' ' ' <<<"$extra")"
        else
          miss "project clone $clone not writable by $u"
        fi
      done
    else
      ok "projects directory $pdir not created yet"
    fi
  done
}

# --- 2. no GitHub credential for pool accounts ----------------------
# A pool account must never act as the operator on GitHub. Older setups gave
# each pool account a read ACL on the operator's gh config dir and a global git
# credential helper running the operator's gh login; apply removes both.
CRED_KEY="credential.https://github.com.helper"
cred_helper_value() { printf '!GH_CONFIG_DIR=%s %s auth git-credential' "$GH_CONFIG_DIR" "$GH_BIN"; }

step_git_auth() {
  local u have rc
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    if [[ -d "$GH_CONFIG_DIR" ]]; then
      if ! getfacl -R -P -p "$GH_CONFIG_DIR" 2>/dev/null | grep -Eq "^(default:)?user:${u}:"; then
        ok "operator gh config has no ACL for $u"
      elif [[ $MODE == apply ]]; then
        if setfacl -R -x "u:${u}" "$GH_CONFIG_DIR" 2>/dev/null &&
           find "$GH_CONFIG_DIR" -type d -exec setfacl -x "d:u:${u}" {} + 2>/dev/null; then
          fixed "removed $u ACL from operator gh config $GH_CONFIG_DIR"
        else
          need_root "cannot remove $u ACL from $GH_CONFIG_DIR" "sudo setfacl -R -x u:${u} '$GH_CONFIG_DIR'"
        fi
      else
        miss "operator gh config $GH_CONFIG_DIR has an ACL for pool account $u"
      fi
      if [[ -f "$GH_CONFIG_DIR/hosts.yml" ]]; then
        run_as "$u" test -r "$GH_CONFIG_DIR/hosts.yml" 2>/dev/null; rc=$?
        if [[ $rc -eq 0 ]]; then
          miss "operator gh credentials $GH_CONFIG_DIR/hosts.yml readable by pool account $u (fix: chmod go-rwx '$GH_CONFIG_DIR/hosts.yml')"
        elif [[ $rc -ne 127 ]]; then
          ok "operator gh credentials not readable by $u"
        fi
      fi
    fi
    have=$(run_as "$u" git config --global --get-all "$CRED_KEY" 2>/dev/null); rc=$?
    if [[ $rc -eq 127 ]]; then
      if [[ $MODE == apply ]]; then
        need_root "cannot inspect git credentials for $u" "sudo -u $u git config --global --unset-all '$CRED_KEY' 'auth git-credential'"
      else
        miss "git HTTPS credential helper for $u not inspected (cannot inspect without sudo; apply prints the command)"
      fi
    elif ! grep -q 'auth git-credential' <<<"$have"; then
      ok "no operator GitHub credential helper for $u"
    elif [[ $MODE == apply ]]; then
      if run_as "$u" git config --global --unset-all "$CRED_KEY" 'auth git-credential' 2>/dev/null; then
        fixed "removed operator GitHub credential helper for $u"
      else
        need_root "cannot remove git credential helper for $u" "sudo -u $u git config --global --unset-all '$CRED_KEY' 'auth git-credential'"
      fi
    else
      miss "pool account $u has a git credential helper using the operator's gh login"
    fi
  done
}

# --- 2b. the operator's own push credentials ------------------------------------------
# fm-deliver runs no-mistakes as the operator, so the push is authenticated by
# the operator's gh login and git credential helper, not by a pool account's.
# Check only: the operator's git config and login are never edited here.
step_operator_push_auth() {
  local filled
  if GH_CONFIG_DIR="$GH_CONFIG_DIR" "$GH_BIN" auth status --hostname github.com >/dev/null 2>&1; then
    ok "operator push credentials: gh login for $OPERATOR"
  else
    miss "operator push credentials: no working gh login for $OPERATOR in $GH_CONFIG_DIR (run: gh auth login)"
  fi
  filled=$(printf 'protocol=https\nhost=github.com\n\n' | GH_CONFIG_DIR="$GH_CONFIG_DIR" GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true fm_run_timed 20 git credential fill 2>/dev/null)
  if grep -q '^password=.' <<<"$filled"; then
    ok "operator push credentials: git credential helper for $OPERATOR"
  else
    miss "operator push credentials: no git credential for github.com served to $OPERATOR (run: git config --global --replace-all '$CRED_KEY' '$(cred_helper_value)')"
  fi
}

# --- 3. models discovery (legacy gpro-models.conf ignored) ---------------------
step_models() {
  if (( ${#POOL_USERS[@]} == 0 )); then
    miss "no pool accounts in $POOL_CONF"
    return
  fi
  ok "model discovery uses per-account cached 'agy models' catalogs in $STATE_DIR (Neon accounts reserved automatically)"
  if [[ -f "$MODELS_CONF" ]]; then
    echo "info    legacy $MODELS_CONF is present and ignored; model availability comes from per-account catalogs"
  fi
}

# --- 4. run-log readability for the operator -------------------------------------------
step_run_log() {
  if [[ -e "$USAGE_LOG" ]]; then
    if [[ -r "$USAGE_LOG" ]]; then ok "usage log readable: $USAGE_LOG"
    else need_root "usage log not readable by $OPERATOR" "sudo setfacl -m u:${OPERATOR}:r '$USAGE_LOG'"; fi
  elif [[ -d "$(dirname "$USAGE_LOG")" ]]; then
    ok "usage log not created yet (pool writes it on first run)"
  else
    need_root "usage log directory $(dirname "$USAGE_LOG") missing" "sudo install -d -m 1777 '$(dirname "$USAGE_LOG")'"
  fi
  local sys_state_dir="${FM_AGY_SYSTEM_STATE_DIR:-/var/lib/firstmate/agy-pool}"
  if [[ -d "$STATE_DIR" ]]; then
    if [[ -r "$STATE_DIR" && -x "$STATE_DIR" ]]; then ok "pool state readable: $STATE_DIR"
    else miss "pool state dir $STATE_DIR not readable by $OPERATOR"; fi
    if [[ "$STATE_DIR" == "$sys_state_dir" ]]; then
      local dir_owner bad_files
      dir_owner=$(stat -c '%U' "$STATE_DIR" 2>/dev/null || true)
      if [[ "$dir_owner" != "$OPERATOR" ]] || [[ -n "$(find "$STATE_DIR" -maxdepth 0 -perm /022 2>/dev/null)" ]]; then
        need_root "pool state dir $STATE_DIR must be owned by $OPERATOR with mode 0755 (not group/world-writable)" "sudo bin/fm-agy-pool-provision.sh"
      else
        ok "pool state dir $STATE_DIR is operator-only (0755)"
      fi
      bad_files=$(find "$STATE_DIR" -maxdepth 1 -type f -perm /022 2>/dev/null | head -n 1 || true)
      if [[ -n "$bad_files" ]]; then
        miss "pool state file $bad_files is group/world-writable (expected 0644)"
      fi
    fi
  elif [[ $MODE == apply ]]; then
    mkdir -p "$STATE_DIR" && chmod 0755 "$STATE_DIR" 2>/dev/null && fixed "created $STATE_DIR"
  else
    ok "pool state dir not created yet (pool creates it on first run)"
  fi
  # Per-run logs live in task data dirs the pool account writes; the pool chmods them 0644.
  local f bad=0
  for f in /tmp/fm-agy-run.*; do
    [[ -e "$f" ]] || continue
    [[ -r "$f" ]] || bad=$((bad + 1))
  done
  if (( bad > 0 )); then miss "$bad pool run log(s) under /tmp not readable by $OPERATOR"; else ok "pool run logs readable"; fi
}

# --- 5. no-mistakes reviewer/fixer configuration (check only) --------------------------------
step_nm_config() {
  if [[ ! -f "$NM_CONFIG" ]]; then
    miss "no-mistakes config $NM_CONFIG not found"
    return
  fi
  local nm_agy_hint="<firstmate>/bin/agy-pool/nm-agy"
  if grep -Eq '^agent_path_override:' "$NM_CONFIG" && grep -Eq '^[[:space:]]+antigravity:[[:space:]]*[^[:space:]]*nm-agy' "$NM_CONFIG"; then
    ok "antigravity launcher points at nm-agy"
  else
    miss "agent_path_override.antigravity should point at $nm_agy_hint (edit $NM_CONFIG by hand; this script never does)"
  fi
  if awk '/^review_agents:/{f=1;next} /^[^ #]/{f=0} f' "$NM_CONFIG" | grep -Eq 'agent:[[:space:]]*antigravity'; then
    ok "review_agents use antigravity"
    echo "        note: nm-agy picks review/fix models from the per-task role record, not from this file"
  else
    echo "info    review_agents do not use antigravity; Gemini review/fix is not active in $NM_CONFIG"
  fi
  if grep -Eq '^agent_args_override:' "$NM_CONFIG" && grep -Eq '^[[:space:]]+antigravity:.*--(model|account)' "$NM_CONFIG"; then
    echo "info    agent_args_override.antigravity pins --model/--account; nm-agy replaces them from firstmate roles when a role record exists"
  fi
  echo "info    firstmate's own repo sets disable_project_settings, which no-mistakes refuses for antigravity gate agents: keep Gemini gates off the firstmate repo"
}

# --- 6. optional FQD quota reporter hook presence (via permitted test only) --
step_fqd_reporter() {
  if [[ ! -e "$FQD_REPORTER_BIN" ]]; then
    ok "FQD quota reporter not installed ($FQD_REPORTER_BIN); hook check skipped"
    return
  fi
  local u user_home rc
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    user_home=$(getent passwd "$u" 2>/dev/null | cut -d: -f6 || true)
    [[ -n "$user_home" ]] || user_home="/home/$u"
    run_as "$u" /usr/bin/test -s "$user_home/.gemini/config/hooks.json"; rc=$?
    if [[ $rc -eq 127 ]]; then
      return
    elif [[ $rc -eq 0 ]]; then
      ok "FQD reporter hook present for $u"
    else
      miss "FQD reporter hook missing for $u ($user_home/.gemini/config/hooks.json); fix: sudo bin/fm-agy-pool-provision.sh"
    fi
  done
}

# --- 7. per-account rebuildable caches on second disk ------------------------
FM_CACHE_CFG_LOADED=0
ensure_cache_config() {
  if (( FM_CACHE_CFG_LOADED )); then
    return 0
  fi
  if ! fm_agy_pool_cache_load_config "$FM_CONFIG_DIR"; then
    return 1
  fi
  FM_CACHE_CFG_LOADED=1
  return 0
}

# shellcheck disable=SC2016
_pool_cache_user_check_sh='
h=$1 uc=$2
ok_flag=1
go_env="$h/.config/go/env"
grep -Fxq "GOMODCACHE=$uc/go-pkg-mod" "$go_env" 2>/dev/null || ok_flag=0
grep -Fxq "GOCACHE=$uc/go-build" "$go_env" 2>/dev/null || ok_flag=0
grep -Fxq "cache=$uc/npm" "$h/.npmrc" 2>/dev/null || ok_flag=0
grep -Fq "<localRepository>$uc/m2-repository</localRepository>" "$h/.m2/settings.xml" 2>/dev/null || ok_flag=0
pw="$h/.cache/ms-playwright"
if [ ! -L "$pw" ] || [ "$(readlink "$pw" 2>/dev/null)" != "$uc/ms-playwright" ]; then
  ok_flag=0
fi
for old in "$h/go/pkg/mod" "$h/.cache/go-build" "$h/.m2/repository" "$h/.npm"; do
  if [ -d "$old" ] && [ ! -L "$old" ]; then
    ok_flag=0
  fi
done
[ "$ok_flag" -eq 1 ]
'

# shellcheck disable=SC2016
_pool_cache_user_apply_sh='
set -e
h=$1 uc=$2
migrate_or_drop() {
  src=$1 dst=$2
  [ -d "$src" ] && [ ! -L "$src" ] || return 0
  mkdir -p "$dst"
  if [ -z "$(find "$dst" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
    for item in "$src"/* "$src"/.[!.]* "$src"/..?*; do
      [ -e "$item" ] || [ -L "$item" ] || continue
      mv "$item" "$dst/" 2>/dev/null || true
    done
  fi
  chmod -R u+rwX "$src" 2>/dev/null || true
  rm -rf "$src"
}
upsert_kv() {
  file=$1 key=$2 val=$3
  mkdir -p "${file%/*}"
  tmp="${file}.tmp.$$"
  if [ -f "$file" ]; then
    grep -Ev "^${key}=" "$file" > "$tmp" 2>/dev/null || true
  else
    : > "$tmp"
  fi
  printf "%s=%s\n" "$key" "$val" >> "$tmp"
  mv "$tmp" "$file"
}

migrate_or_drop "$h/go/pkg/mod" "$uc/go-pkg-mod"
migrate_or_drop "$h/.cache/go-build" "$uc/go-build"
migrate_or_drop "$h/.m2/repository" "$uc/m2-repository"
migrate_or_drop "$h/.npm" "$uc/npm"
if [ -d "$h/.cache/ms-playwright" ] && [ ! -L "$h/.cache/ms-playwright" ]; then
  migrate_or_drop "$h/.cache/ms-playwright" "$uc/ms-playwright"
fi

upsert_kv "$h/.config/go/env" "GOMODCACHE" "$uc/go-pkg-mod"
upsert_kv "$h/.config/go/env" "GOCACHE" "$uc/go-build"
upsert_kv "$h/.npmrc" "cache" "$uc/npm"

m2_xml="$h/.m2/settings.xml"
mkdir -p "$h/.m2"
if [ ! -f "$m2_xml" ]; then
  printf "<settings xmlns=\"http://maven.apache.org/SETTINGS/1.0.0\">\n  <localRepository>%s/m2-repository</localRepository>\n</settings>\n" "$uc" > "$m2_xml"
elif grep -Fq "<localRepository>" "$m2_xml"; then
  tmp="${m2_xml}.tmp.$$"
  sed "s|<localRepository>[^<]*</localRepository>|<localRepository>${uc}/m2-repository</localRepository>|" "$m2_xml" > "$tmp"
  mv "$tmp" "$m2_xml"
elif grep -Fq "</settings>" "$m2_xml"; then
  tmp="${m2_xml}.tmp.$$"
  awk -v repo="${uc}/m2-repository" "{ if (\$0 ~ /<\/settings>/) print \"  <localRepository>\" repo \"</localRepository>\"; print }" "$m2_xml" > "$tmp"
  mv "$tmp" "$m2_xml"
else
  printf "<settings xmlns=\"http://maven.apache.org/SETTINGS/1.0.0\">\n  <localRepository>%s/m2-repository</localRepository>\n</settings>\n" "$uc" > "$m2_xml"
fi

mkdir -p "$h/.cache"
ln -sfn "$uc/ms-playwright" "$h/.cache/ms-playwright"
'

_run_cache_sh() {
  local u=$1 user_home=$2 script=$3 user_cache=$4
  if [[ "$u" != "$OPERATOR" ]]; then
    # shellcheck disable=SC2016
    run_as "$u" /usr/bin/env "HOME=$user_home" sh -c "$script" _ "$user_home" "$user_cache"
  else
    # Single-quoted $HOME is expanded inside run_as after sudo/stubsudo sets HOME.
    # shellcheck disable=SC2016
    run_as "$u" /usr/bin/env sh -c 'script=$1; shift; sh -c "$script" _ "$HOME" "$@"' _ "$script" "$user_cache"
  fi
}

step_pool_cache() {
  if ! ensure_cache_config; then
    miss "invalid agy-pool-cache configuration in $FM_CONFIG_DIR"
    return
  fi
  if [[ "$FM_CACHE_ENABLED" == off ]]; then
    ok "pool cache relocation disabled (config/agy-pool-cache)"
    return
  fi
  local root_parent
  root_parent=$(dirname "$FM_CACHE_ROOT")
  if [[ ! -d "$FM_CACHE_ROOT" && ! -d "$root_parent" ]]; then
    ok "pool cache root parent $root_parent not present; cache relocation skipped"
    return
  fi
  if [[ ! -d "$FM_CACHE_ROOT" ]]; then
    if [[ $MODE == apply ]]; then
      if mkdir -p "$FM_CACHE_ROOT" 2>/dev/null && chmod 0755 "$FM_CACHE_ROOT" 2>/dev/null; then
        fixed "created pool cache root $FM_CACHE_ROOT"
      else
        need_root "cannot create pool cache root $FM_CACHE_ROOT" "sudo install -d -m 0755 -o '$OPERATOR' '$FM_CACHE_ROOT'"
        return
      fi
    else
      miss "pool cache root $FM_CACHE_ROOT does not exist"
      return
    fi
  fi

  local u user_home user_cache sub d acl_ok rc
  for u in "${POOL_USERS[@]}"; do
    id "$u" >/dev/null 2>&1 || continue
    user_home=$(getent passwd "$u" 2>/dev/null | cut -d: -f6 || true)
    [[ -n "$user_home" ]] || user_home="/home/$u"
    user_cache="$FM_CACHE_ROOT/$u"

    acl_ok=1
    for d in "$user_cache" $(while IFS= read -r sub; do printf '%s/%s\n' "$user_cache" "$sub"; done < <(fm_agy_pool_cache_subdirs)); do
      if [[ ! -d "$d" ]] || ! has_acl "$d" "^user:${u}:rwx" || ! has_acl "$d" "^default:user:${u}:rwx" || has_acl "$d" "^other::[^-]"; then
        acl_ok=0
        break
      fi
    done

    if [[ $acl_ok -eq 1 ]]; then
      ok "pool cache directory and ACLs for $u at $user_cache"
    elif [[ $MODE == apply ]]; then
      local dir_fail=0
      for d in "$user_cache" $(while IFS= read -r sub; do printf '%s/%s\n' "$user_cache" "$sub"; done < <(fm_agy_pool_cache_subdirs)); do
        mkdir -p "$d" 2>/dev/null || { dir_fail=1; break; }
        setfacl -m "u:${u}:rwx,u:${OPERATOR}:rwx,g::---,o::---,d:u:${u}:rwx,d:u:${OPERATOR}:rwx,d:g::---,d:o::---" "$d" 2>/dev/null || { dir_fail=1; break; }
      done
      if [[ $dir_fail -eq 0 ]]; then
        fixed "pool cache directory and ACLs for $u at $user_cache"
      else
        need_root "cannot prepare pool cache directory $user_cache" "sudo mkdir -p '$user_cache' && sudo setfacl -R -m u:${u}:rwx,u:${OPERATOR}:rwx,g::---,o::---,d:u:${u}:rwx,d:u:${OPERATOR}:rwx,d:g::---,d:o::--- '$user_cache'"
        continue
      fi
    else
      miss "pool cache directory or ACLs missing for $u at $user_cache"
    fi

    _run_cache_sh "$u" "$user_home" "$_pool_cache_user_check_sh" "$user_cache" 2>/dev/null; rc=$?
    if [[ $rc -eq 127 ]]; then
      if [[ $MODE == apply ]]; then
        need_root "cannot configure caches inside $user_home for $u" "sudo -u $u /usr/bin/env sh -c '...'"
      else
        miss "pool cache config for $u not inspected (cannot inspect without sudo)"
      fi
    elif [[ $rc -eq 0 ]]; then
      ok "pool cache config and symlinks for $u"
    elif [[ $MODE == apply ]]; then
      if _run_cache_sh "$u" "$user_home" "$_pool_cache_user_apply_sh" "$user_cache" 2>/dev/null; then
        fixed "configured pool caches for $u -> $user_cache"
      else
        miss "failed to configure pool caches for $u"
      fi
    else
      miss "pool cache config or un-migrated caches drifted for $u"
    fi
  done
}

# --- 8. periodic idle pool cache cleanup cron --------------------------------
step_cache_cron() {
  if ! ensure_cache_config; then
    return
  fi
  local tag="$FM_AGY_POOL_CACHE_CRON_TAG"
  if [[ -z "$CRONTAB_BIN" || ! -x "$CRONTAB_BIN" ]]; then
    if [[ "$FM_CACHE_ENABLED" == off ]]; then
      ok "pool cache cleanup cron skipped (disabled)"
    else
      miss "crontab command not found; cannot manage pool cache cleanup schedule"
    fi
    return
  fi
  local cur
  cur=$("$CRONTAB_BIN" -l 2>/dev/null || true)
  if [[ "$FM_CACHE_ENABLED" == off ]]; then
    if grep -Fq "$tag" <<<"$cur"; then
      if [[ $MODE == apply ]]; then
        local filtered
        filtered=$(grep -Fv "$tag" <<<"$cur" || true)
        if printf '%s\n' "$filtered" | sed '/^$/N;/^\n$/D' | "$CRONTAB_BIN" - 2>/dev/null; then
          fixed "removed pool cache cleanup cron job (disabled)"
        else
          miss "failed to remove pool cache cleanup cron job"
        fi
      else
        miss "pool cache cleanup cron job still installed while disabled"
      fi
    else
      ok "pool cache cleanup cron job not installed (disabled)"
    fi
    return
  fi

  local log_file="${FM_STATE_DIR}/agy-pool-cache-clean.log"
  local env_part="FM_HOME=${FM_HOME_DIR}"
  if [[ -n "${FM_CONFIG_OVERRIDE:-}" ]]; then
    env_part="$env_part FM_CONFIG_OVERRIDE=${FM_CONFIG_OVERRIDE}"
  fi
  local desired="${FM_CACHE_CRON_SCHED} ${env_part} ${SETUP_DIR}/fm-agy-pool-cache-clean.sh >> ${log_file} 2>&1 ${tag}"

  if grep -Fxq "$desired" <<<"$cur"; then
    ok "pool cache cleanup cron job installed ($FM_CACHE_INTERVAL)"
  elif [[ $MODE == apply ]]; then
    local filtered
    filtered=$(grep -Fv "$tag" <<<"$cur" || true)
    if { [[ -n "$filtered" ]] && printf '%s\n' "$filtered"; printf '%s\n' "$desired"; } | "$CRONTAB_BIN" - 2>/dev/null; then
      fixed "installed pool cache cleanup cron job ($FM_CACHE_INTERVAL)"
    else
      miss "failed to install pool cache cleanup cron job"
    fi
  else
    miss "pool cache cleanup cron job missing or out of date (expected interval $FM_CACHE_INTERVAL)"
  fi
}

echo "fm-agy-pool-setup: mode=$MODE operator=$OPERATOR pool=${POOL_USERS[*]:-<none>}"
step_acl
step_task_paths
step_projects
step_git_auth
step_operator_push_auth
step_models
step_run_log
step_nm_config
step_fqd_reporter
step_pool_cache
step_cache_cron

if (( PROBLEMS > 0 )); then
  echo "result: $PROBLEMS item(s) need attention"
  exit 1
fi
echo "result: all checks passed"
exit 0
