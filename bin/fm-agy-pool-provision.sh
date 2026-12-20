#!/usr/bin/env bash
# Root provisioner for the Gemini (agy) account pool: creates the isolated Linux
# pool users, the shared group, a system-wide agy copy, ACLs, and the sudoers rule.
#
# Usage: sudo bin/fm-agy-pool-provision.sh [--help]
#   Must run as root (via sudo). Idempotent: re-running changes nothing already
#   correct, and it is the same command to run again after adding an account.
#   Refuses to run when this script or its directory is owned by anyone other
#   than root or PRIMARY_USER, or is writable by group or other: it runs as
#   root, so a file a pool account could edit would hand that account root.
#
# WHAT THE POOL IS
#   One Linux user per Google AI Pro account, so each account's agy sign-in
#   (OAuth token in ~/.gemini/antigravity-cli/) and its model quota stay isolated
#   from every other account and from the operator. Firstmate's pool launcher
#   (bin/fm-agy-pool.sh) picks a pool user per Gemini call and runs agy as that
#   user through passwordless sudo, which step 4 below grants. This script is the
#   only root-needing part; bin/fm-agy-pool-setup.sh does everything else.
#
# FULL SETUP ORDER (one-time, then per added account)
#   1. Edit /etc/firstmate/gpro-pool.conf: one pool username per line, "#" comments
#      and blank lines ignored (example: docs/examples/gpro-pool.conf.example).
#      If the file is missing, this script creates it with the placeholders
#      gpro1 and gpro2; replace them with your real account names.
#   2. sudo bin/fm-agy-pool-provision.sh        (this script, as root)
#   3. bin/fm-agy-pool-setup.sh apply, then bin/fm-agy-pool-setup.sh check
#      (as the operator; non-root ACLs, git auth, model discovery, run logs).
#   4. Sign in once per pool account: sudo -H -u <poolUser> agy, and complete the
#      Google login for that account. This script reports who is still pending.
#      Model availability and Neon reservation are discovered dynamically per
#      account via `agy models`; legacy /etc/firstmate/gpro-models.conf is not needed.
#
# ENVIRONMENT VARIABLES READ (all optional)
#   POOL_CONF       pool account list         (default /etc/firstmate/gpro-pool.conf)
#   PRIMARY_USER    operator account that runs firstmate; gets the sudoers rule
#                   (default: the sudo-invoking user, SUDO_USER)
#   SHARED_GROUP    group shared by operator and pool users   (default agents)
#   SOURCE_AGY_BIN  operator's own agy binary to copy
#                   (default <PRIMARY_USER home>/.local/bin/agy)
#   AGY_BIN         system-wide copy that pool users execute  (default /usr/local/bin/agy)
#   REPO_PATHS      space-separated worktree roots pool users must read and write
#                   (default: <home>/.treehouse, <home>/treehouse, <home>/workspace,
#                   where <home> is PRIMARY_USER's home). An entry that is, holds,
#                   or sits inside the firstmate home is refused: step 3 grants
#                   that home's writable parts by name.
#   FM_HOME         operational home whose config/ holds optional overrides
#                   (default: parent directory of bin/)
#   FM_CONFIG_OVERRIDE
#                   override for the home's config/ directory
#                   (default: <FM_HOME>/config)
#   FM_AGY_SYSTEM_STATE_DIR
#                   operator-only pool state directory
#                   (default /var/lib/firstmate/agy-pool)
#   FM_AGY_FQD_REPORTER_BIN
#                   optional FQD quota reporter
#                   (default /usr/local/bin/fqd-quota-reporter.mjs)
#
# WHAT EACH STEP DOES
#   0. Creates POOL_CONF with placeholder users if missing; reads the active
#      usernames; resolves git user.name and user.email from PRIMARY_USER's
#      global git config (with optional overrides in config/agy-pool-git-identity,
#      refusing before mutating anything if either is missing); installs the "acl"
#      package if setfacl is absent; copies SOURCE_AGY_BIN to AGY_BIN (mode 0755,
#      root-owned) when absent or changed.
#   1. Ensures SHARED_GROUP exists, adds PRIMARY_USER to it, grants the group
#      traverse (x) on PRIMARY_USER's home directory, and creates the pool state
#      directory FM_AGY_SYSTEM_STATE_DIR owned by PRIMARY_USER, mode 0755.
#   2. For each pool user: creates it (home, bash shell, SHARED_GROUP member) or
#      verifies it; appends to its ~/.bashrc an "unset" of API-key and proxy
#      variables (so agy uses the subscription login) and "umask 0002"; sets git
#      safe.directory '*' and the resolved operator user.name and user.email;
#      installs the FQD quota reporter hook when FM_AGY_FQD_REPORTER_BIN exists
#      and the user's ~/.gemini/config/hooks.json is empty (a failed install
#      only warns); reports whether its OAuth token exists. Also sets safe.directory '*' for
#      PRIMARY_USER.
#   3. Permission plan (also the migration for hosts provisioned by older
#      versions, which granted SHARED_GROUP write on the whole firstmate home):
#      - writable for SHARED_GROUP (group, rwX, setgid dirs, access and default
#        ACLs): the firstmate home's state/ and data/, each REPO_PATHS root, and
#        each subdirectory of a .git directory except hooks/ (objects, refs,
#        logs, worktrees), so a pool account commits from its worktree;
#      - protected (PRIMARY_USER's group, no group or other write, default ACLs
#        without write): the firstmate home itself, every other entry in it
#        (bin/, .agents/, config/, docs/, top-level files, ...), each project
#        clone's working tree under projects/, and in every .git directory its
#        top level, top-level files, hooks/, and config, so no pool account can
#        edit or rename what the operator and root execute.
#      The .git directories planned are the firstmate home's, each projects/
#      clone's, and those found within three levels of a REPO_PATHS root; each
#      also gets core.sharedRepository=group (set as PRIMARY_USER). A path
#      already matching the plan is left untouched.
#   4. Writes /etc/sudoers.d/firstmate-gpro letting PRIMARY_USER run only
#      /usr/bin/env, AGY_BIN, and the absolute paths of test, find and git
#      (resolved with type -P; the pool launcher runs these via sudo -n) as the
#      listed pool users without a password. The rule is built in a temp file,
#      validated with visudo, then moved into place; an invalid rule never
#      replaces the current one. AGY_BIN must be an absolute path with no
#      whitespace and no sudoers separator (comma, colon, equals, quote).
#
# ADD OR REMOVE AN ACCOUNT
#   Add: append the username to POOL_CONF, re-run this script, then
#   bin/fm-agy-pool-setup.sh apply, then sign in as the new user (setup order 4);
#   its model catalog is discovered automatically on first use.
#   Remove from rotation: delete the username from POOL_CONF and re-run this
#   script (the sudoers rule shrinks to the remaining users). The Linux user and
#   its home are left in place.
#
# HOW TO UNDO (manual; this script never deletes anything)
#   sudo rm /etc/sudoers.d/firstmate-gpro
#   sudo userdel -r <poolUser>          (each pool user; deletes its home and login)
#   sudo gpasswd -d <PRIMARY_USER> <SHARED_GROUP>; sudo groupdel <SHARED_GROUP>
#   sudo rm <AGY_BIN>                   (only if nothing else uses it)
#   sudo setfacl -R -b <repo path>      (each REPO_PATHS entry, state/, data/,
#                                        and .git subdirectory, to drop the ACLs)
#   sudo rm /etc/firstmate/gpro-pool.conf
#   sudo rm -r /var/lib/firstmate/agy-pool   (pool state; the pool then falls
#                                        back to /tmp/fm-agy-pool)

set -euo pipefail

# Prints the active usernames (first field of each non-comment, non-blank line)
# of the pool config $1, one per line. Sourceable so tests can call it directly.
fm_agy_pool_parse_conf() {
  grep -Ev '^[[:space:]]*(#|$)' "$1" | awk '{print $1}' || true
}

# Succeeds when $1 is an absolute path with no whitespace or sudoers separators.
fm_agy_pool_valid_agy_bin() {
  [[ "$1" == /* && "$1" != *[[:space:]]* && "$1" != *[,:=\\\"]* ]]
}

# Prints the sudoers rule text: pool config $1, operator $2, comma-separated pool
# users $3, then the absolute command paths $4... the operator may run as them.
fm_agy_pool_sudoers_rule() {
  local conf="$1" primary="$2" users="$3" cmds
  shift 3
  cmds=$(IFS=,; echo "$*")
  cmds=${cmds//,/, }
  cat <<EOF
# Auto-generated by bin/fm-agy-pool-provision.sh from $conf
Defaults:${primary} env_keep += "TERM COLORTERM LANG LC_ALL"
${primary} ALL=(${users}) NOPASSWD: ${cmds}
EOF
}

# Prints the absolute PATH location of each command named in $@, one per line;
# fails if any is missing (type -P, since command -v returns builtin names).
fm_agy_pool_resolve_helpers() {
  local c p
  for c in "$@"; do
    p=$(type -P "$c") && [[ "$p" == /* ]] || return 1
    echo "$p"
  done
}

# Trims leading and trailing whitespace from $1.
fm_agy_pool_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Resolves git user.name and user.email for pool accounts into
# FM_AGY_POOL_GIT_NAME, FM_AGY_POOL_GIT_EMAIL, and FM_AGY_POOL_GIT_SOURCE.
# Reads optional <config_dir>/agy-pool-git-identity first, then fills any unset
# field from <primary_user>'s global git config; refuses with non-zero status
# if the override file is invalid or either field remains unset.
fm_agy_pool_resolve_git_identity() {
  local primary_user="$1" config_dir="$2"
  local override_file="${config_dir%/}/agy-pool-git-identity"
  local override_name="" override_email=""
  local seen_name=0 seen_email=0

  FM_AGY_POOL_GIT_NAME=""
  FM_AGY_POOL_GIT_EMAIL=""
  FM_AGY_POOL_GIT_SOURCE=""

  if [[ -e "$override_file" || -L "$override_file" ]]; then
    if [[ -L "$override_file" || ! -f "$override_file" || ! -r "$override_file" ]]; then
      echo "ERROR: $override_file must be a readable regular file" >&2
      return 1
    fi
    local line key val lineno=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      lineno=$((lineno + 1))
      line=$(fm_agy_pool_trim "$line")
      [[ -n "$line" ]] || continue
      [[ "$line" != \#* ]] || continue
      if [[ "$line" != *=* ]]; then
        echo "ERROR: invalid line $lineno in $override_file (expected user.name=<value> or user.email=<value>)" >&2
        return 1
      fi
      key=$(fm_agy_pool_trim "${line%%=*}")
      val=$(fm_agy_pool_trim "${line#*=}")
      case "$key" in
        user.name)
          if [[ $seen_name -eq 1 ]]; then
            echo "ERROR: duplicate user.name in $override_file (line $lineno)" >&2
            return 1
          fi
          if [[ -z "$val" ]]; then
            echo "ERROR: empty user.name in $override_file (line $lineno)" >&2
            return 1
          fi
          seen_name=1
          override_name="$val"
          ;;
        user.email)
          if [[ $seen_email -eq 1 ]]; then
            echo "ERROR: duplicate user.email in $override_file (line $lineno)" >&2
            return 1
          fi
          if [[ -z "$val" ]]; then
            echo "ERROR: empty user.email in $override_file (line $lineno)" >&2
            return 1
          fi
          seen_email=1
          override_email="$val"
          ;;
        *)
          echo "ERROR: unknown key '$key' in $override_file (line $lineno; expected user.name or user.email)" >&2
          return 1
          ;;
      esac
    done < "$override_file"
  fi

  local op_name="" op_email="" rc=0
  if [[ -z "$override_name" ]]; then
    op_name=$(sudo -H -u "$primary_user" git config --global --get user.name 2>/dev/null) || rc=$?
    if [[ $rc -ne 0 && $rc -ne 1 ]]; then
      echo "ERROR: failed to read global git user.name for '$primary_user' (exit $rc)" >&2
      return 1
    fi
    op_name=$(fm_agy_pool_trim "$op_name")
  fi

  rc=0
  if [[ -z "$override_email" ]]; then
    op_email=$(sudo -H -u "$primary_user" git config --global --get user.email 2>/dev/null) || rc=$?
    if [[ $rc -ne 0 && $rc -ne 1 ]]; then
      echo "ERROR: failed to read global git user.email for '$primary_user' (exit $rc)" >&2
      return 1
    fi
    op_email=$(fm_agy_pool_trim "$op_email")
  fi

  FM_AGY_POOL_GIT_NAME="${override_name:-$op_name}"
  FM_AGY_POOL_GIT_EMAIL="${override_email:-$op_email}"

  local missing=()
  [[ -n "$FM_AGY_POOL_GIT_NAME" ]] || missing+=("user.name")
  [[ -n "$FM_AGY_POOL_GIT_EMAIL" ]] || missing+=("user.email")
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "ERROR: operator git identity is not configured (missing: ${missing[*]}). Set git config --global user.name and user.email for '$primary_user', or configure $override_file." >&2
    FM_AGY_POOL_GIT_NAME=""
    FM_AGY_POOL_GIT_EMAIL=""
    return 1
  fi

  if [[ -n "$override_name" && -n "$override_email" ]]; then
    FM_AGY_POOL_GIT_SOURCE="override ($override_file)"
  elif [[ -n "$override_name" || -n "$override_email" ]]; then
    FM_AGY_POOL_GIT_SOURCE="override ($override_file) + operator ($primary_user global git config)"
  else
    FM_AGY_POOL_GIT_SOURCE="operator ($primary_user global git config)"
  fi
}

# Refuses (status 1, naming the path) unless every path in $2... is owned by
# root or uid $1 and grants no write to group or other. The provisioner runs as
# root, so a script or directory a pool account could edit would hand it root.
fm_agy_pool_check_integrity() {
  local allowed_uid="$1" path uid mode
  shift
  for path in "$@"; do
    if ! read -r uid mode < <(stat -L -c '%u %a' -- "$path" 2>/dev/null); then
      echo "ERROR: cannot stat $path; refusing to run" >&2
      return 1
    fi
    if [[ "$uid" != 0 && "$uid" != "$allowed_uid" ]]; then
      echo "ERROR: $path is owned by uid $uid, not root or the operator; refusing to run" >&2
      return 1
    fi
    if (( 8#$mode & 8#022 )); then
      echo "ERROR: $path is writable by group or other (mode $mode); refusing to run. Fix: chmod go-w '$path'" >&2
      return 1
    fi
  done
}

# Prints the permission plan for one git directory $1: its top level, its
# top-level files, hooks/, and config are protected, so a pool account can
# neither edit nor rename them away; its other subdirectories (objects, refs,
# logs, worktrees, ...) are writable so a linked worktree can commit.
fm_agy_pool_plan_gitdir() {
  local g="$1" e
  echo "top $g"
  for e in "$g"/* "$g"/.[!.]* "$g"/..?*; do
    [[ -e "$e" || -L "$e" ]] || continue
    case "${e##*/}" in
      hooks|config) echo "protect $e" ;;
      *) [[ -d "$e" && ! -L "$e" ]] && echo "writable $e" || echo "protect $e" ;;
    esac
  done
}

# Prints the permission plan, one "<action> <path>" line per target:
#   writable  every group-shared directory: pool group, rwx, setgid, access + default ACL
#             for the pool group, so files created there inherit group write;
#             existing files keep their modes (an operator-private 0600 file
#             stays private). Never touches a .git directory entry, its
#             hooks/, or its config
#   protect   recursive: operator's group, no group or other write, default
#             ACLs without write
#   top       the same as protect, for the directory entry itself only
# $1 is the firstmate home; $2... are worktree roots (REPO_PATHS). Inside the
# home only state/, data/, and the .git object stores are writable; every other
# entry, including each project clone's working tree, is protected. Each .git
# directory found within three levels of a worktree root is planned the same way.
fm_agy_pool_acl_plan() {
  local home="$1" root entry clone sub
  shift
  echo "top $home"
  for entry in "$home"/* "$home"/.[!.]* "$home"/..?*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    case "${entry##*/}" in
      state|data) [[ -d "$entry" && ! -L "$entry" ]] && echo "writable $entry" || echo "protect $entry" ;;
      .git) [[ -d "$entry" && ! -L "$entry" ]] && fm_agy_pool_plan_gitdir "$entry" || echo "protect $entry" ;;
      projects)
        if [[ -d "$entry" && ! -L "$entry" ]]; then
          echo "top $entry"
          for clone in "$entry"/* "$entry"/.[!.]* "$entry"/..?*; do
            [[ -e "$clone" || -L "$clone" ]] || continue
            if [[ -d "$clone/.git" && ! -L "$clone" && ! -L "$clone/.git" ]]; then
              echo "top $clone"
              for sub in "$clone"/* "$clone"/.[!.]* "$clone"/..?*; do
                [[ -e "$sub" || -L "$sub" ]] || continue
                [[ "${sub##*/}" == .git ]] && fm_agy_pool_plan_gitdir "$sub" || echo "protect $sub"
              done
            else
              echo "protect $clone"
            fi
          done
        else
          echo "protect $entry"
        fi
        ;;
      *) echo "protect $entry" ;;
    esac
  done
  for root in "$@"; do
    [[ -d "$root" ]] || continue
    echo "writable $root"
    while IFS= read -r sub; do
      fm_agy_pool_plan_gitdir "$sub"
    done < <(find "$root" -maxdepth 3 -name .git -type d 2>/dev/null | sort)
  done
}

# find(1) arguments selecting what a writable grant changes: directories,
# except a .git directory entry itself. Pruned with everything beneath them:
# any .git/hooks, any directory its owner made read-only (such as the
# spawn-owned state/<id>.git-hooks), and any directory that gives its group no
# access (an operator-private 0700 lock or record directory); a grant must
# never reopen or widen those.
FM_AGY_POOL_GIT_PRUNE=( \( -path '*/.git/hooks' -o \( -type d \( ! -perm -u=w -o ! -perm /070 \) \) \) -prune -o )
FM_AGY_POOL_GIT_SKIP=( -type d ! -name .git )

# Succeeds when <action> on <path> already matches the plan; $3 is the pool
# group and $4 the operator's group.
fm_agy_pool_plan_ok() {
  local action="$1" path="$2" pool_group="$3" op_group="$4" depth=() recurse=(-R)
  case "$action" in
    top|protect)
      [[ "$action" == top ]] && { depth=(-maxdepth 0); recurse=(); }
      [[ -z $(find "$path" "${depth[@]}" \( ! -group "$op_group" -o \( ! -type l -perm /022 \) \) -print -quit 2>/dev/null) ]] || return 1
      ! getfacl "${recurse[@]}" -P -p "$path" 2>/dev/null | grep -Eq "^default:(mask|group|other)::.w|^(default:)?group:${pool_group}:"
      ;;
    writable)
      [[ -z $(find "$path" "${FM_AGY_POOL_GIT_PRUNE[@]}" "${FM_AGY_POOL_GIT_SKIP[@]}" \
        \( ! -group "$pool_group" -o ! -perm -g=rwx -o ! -perm -g+s \) -print -quit 2>/dev/null) ]] || return 1
      [[ ! -d "$path" ]] && return 0
      getfacl -p "$path" 2>/dev/null | grep -Eq "^group:${pool_group}:rw" || return 1
      getfacl -p "$path" 2>/dev/null | grep -Eq "^default:group:${pool_group}:rwx"
      ;;
    *) return 1 ;;
  esac
}

# Brings <action> on <path> to the plan; $3 pool group, $4 operator's group.
fm_agy_pool_plan_fix() {
  local action="$1" path="$2" pool_group="$3" op_group="$4"
  case "$action" in
    top)
      chgrp -h "$op_group" "$path"
      [[ -L "$path" ]] && return 0
      setfacl -x "g:${pool_group}" "$path"
      [[ ! -d "$path" ]] || setfacl -x "d:g:${pool_group}" "$path"
      chmod go-w "$path"
      [[ ! -d "$path" ]] || setfacl -d -m g::rx,m::rx,o::rx "$path"
      ;;
    protect)
      chgrp -R -h "$op_group" "$path"
      [[ -L "$path" ]] && return 0
      find "$path" ! -type l -exec setfacl -x "g:${pool_group}" {} +
      find "$path" -type d -exec setfacl -x "d:g:${pool_group}" {} +
      chmod -R go-w "$path"
      find "$path" -type d -exec setfacl -d -m g::rx,m::rx,o::rx {} +
      ;;
    writable)
      find "$path" "${FM_AGY_POOL_GIT_PRUNE[@]}" "${FM_AGY_POOL_GIT_SKIP[@]}" -exec chgrp "$pool_group" {} + &&
      find "$path" "${FM_AGY_POOL_GIT_PRUNE[@]}" "${FM_AGY_POOL_GIT_SKIP[@]}" -exec chmod g+rwxs {} + &&
      find "$path" "${FM_AGY_POOL_GIT_PRUNE[@]}" "${FM_AGY_POOL_GIT_SKIP[@]}" -exec setfacl -m "g:${pool_group}:rwx" -m "d:g:${pool_group}:rwx" {} +
      ;;
  esac
}

# Runs the plan read from stdin: mode "dry-run" reports, "apply" fixes. Prints
# "ok <action> <path>" or "change"/"would change" per line, plus a summary.
fm_agy_pool_apply_plan() {
  local mode="$1" pool_group="$2" op_group="$3" action path changes=0
  while read -r action path; do
    [[ -n "$action" ]] || continue
    if fm_agy_pool_plan_ok "$action" "$path" "$pool_group" "$op_group"; then
      echo "ok           $action $path"
    elif [[ "$mode" == dry-run ]]; then
      changes=$((changes + 1))
      echo "would change $action $path"
    else
      changes=$((changes + 1))
      fm_agy_pool_plan_fix "$action" "$path" "$pool_group" "$op_group" || { echo "ERROR: could not apply $action to $path" >&2; return 1; }
      echo "changed      $action $path"
    fi
  done
  echo "permission plan: $changes change(s) $([[ "$mode" == dry-run ]] && echo pending || echo applied)"
}

# Sets pool user $1's global git user.name ($2) and user.email ($3) idempotently.
fm_agy_pool_set_user_git_identity() {
  local user="$1" git_name="$2" git_email="$3" cur_name cur_email
  cur_name=$(sudo -H -u "$user" git config --global --get-all user.name 2>/dev/null || true)
  if [[ "$cur_name" != "$git_name" ]]; then
    sudo -H -u "$user" git config --global --replace-all user.name "$git_name"
  fi
  cur_email=$(sudo -H -u "$user" git config --global --get-all user.email 2>/dev/null || true)
  if [[ "$cur_email" != "$git_email" ]]; then
    sudo -H -u "$user" git config --global --replace-all user.email "$git_email"
  fi
}

# Creates the operator-only pool state directory $1 (mode 0755, owner $2,
# group $3) under a 0755 parent.
fm_agy_pool_ensure_state_dir() {
  local dir="$1" owner="$2" group="$3"
  mkdir -p "$(dirname "$dir")"
  chmod 0755 "$(dirname "$dir")"
  install -d -m 0755 -o "$owner" -g "$group" "$dir"
}

# Installs the optional FQD quota reporter hook for pool user $1 (home $2) with
# reporter $3: skipped when the reporter is absent, left alone when the user's
# hooks.json is already non-empty, and never fatal when the install fails.
fm_agy_pool_install_fqd_reporter() {
  local user="$1" home="$2" reporter="$3" hooks
  [[ -f "$reporter" ]] || return 0
  hooks="$home/.gemini/config/hooks.json"
  if [[ -s "$hooks" ]]; then
    echo "    -> FQD reporter hook: present ($hooks)"
  elif sudo -H -u "$user" node "$reporter" --install --providers antigravity; then
    echo "    -> FQD reporter hook: installed ($hooks)"
  else
    echo "    -> FQD reporter hook: install FAILED for $user" >&2
  fi
}

fm_agy_pool_provision_usage() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# Refuses (status 1) when any worktree root in $2... is, holds, or sits inside
# the firstmate home $1: only that home's state/, data/, and .git directories
# are made writable, by name.
fm_agy_pool_check_repo_paths() {
  local home="$1" repo
  shift
  for repo in "$@"; do
    repo=$(cd "$repo" 2>/dev/null && pwd -P) || continue
    if [[ "$home" == "$repo" || "$home" == "$repo"/* || "$repo" == "$home"/* ]]; then
      echo "ERROR: REPO_PATHS entry $repo overlaps the firstmate home $home; only its state/, data/, and .git directories are made writable, by name" >&2
      return 1
    fi
  done
}

fm_agy_pool_provision_main() {
  case "${1:-}" in
    -h|--help) fm_agy_pool_provision_usage; return 0 ;;
    '') ;;
    *) echo "ERROR: unknown argument: $1 (see --help)" >&2; return 2 ;;
  esac

  if [[ $EUID -ne 0 ]]; then
    echo "ERROR: must run as root: sudo $0" >&2
    return 1
  fi

  POOL_CONF="${POOL_CONF:-/etc/firstmate/gpro-pool.conf}"
  PRIMARY_USER="${PRIMARY_USER:-${SUDO_USER:-}}"
  if [[ -z "$PRIMARY_USER" || "$PRIMARY_USER" == root ]]; then
    echo "ERROR: set PRIMARY_USER to the operator account (run via sudo from that account)" >&2
    return 1
  fi
  local primary_home
  primary_home=$(getent passwd "$PRIMARY_USER" | cut -d: -f6)
  if [[ -z "$primary_home" ]]; then
    echo "ERROR: PRIMARY_USER '$PRIMARY_USER' does not exist" >&2
    return 1
  fi
  SHARED_GROUP="${SHARED_GROUP:-agents}"
  SOURCE_AGY_BIN="${SOURCE_AGY_BIN:-$primary_home/.local/bin/agy}"
  AGY_BIN="${AGY_BIN:-/usr/local/bin/agy}"
  if ! fm_agy_pool_valid_agy_bin "$AGY_BIN"; then
    echo "ERROR: AGY_BIN must be an absolute path without whitespace: $AGY_BIN" >&2
    return 1
  fi
  REPO_PATHS="${REPO_PATHS:-$primary_home/.treehouse $primary_home/treehouse $primary_home/workspace}"
  local script_dir fm_home_dir config_dir self primary_uid primary_group
  script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  self="$script_dir/$(basename "${BASH_SOURCE[0]}")"
  fm_home_dir="${FM_HOME:-$(cd "$script_dir/.." && pwd)}"
  fm_home_dir=$(cd "$fm_home_dir" && pwd -P) || { echo "ERROR: firstmate home not found" >&2; return 1; }
  config_dir="${FM_CONFIG_OVERRIDE:-$fm_home_dir/config}"
  primary_uid=$(id -u "$PRIMARY_USER")
  primary_group=$(id -gn "$PRIMARY_USER")

  # The provisioner runs as root: refuse if a pool account could have edited it.
  fm_agy_pool_check_integrity "$primary_uid" "$self" "$script_dir" || return 1

  # shellcheck disable=SC2086
  fm_agy_pool_check_repo_paths "$fm_home_dir" $REPO_PATHS || return 1

  # 0. Initialize POOL_CONF if missing
  mkdir -p "$(dirname "$POOL_CONF")"
  if [[ ! -f "$POOL_CONF" ]]; then
    cat > "$POOL_CONF" <<'EOF'
# /etc/firstmate/gpro-pool.conf
# Add one isolated Linux username per line for each Google AI Pro subscription.
# Re-run `sudo bin/fm-agy-pool-provision.sh` after adding new accounts.
gpro1
gpro2
EOF
    chmod 0644 "$POOL_CONF"
    echo "[+] Initialized default pool config at $POOL_CONF"
  fi

  local GPRO_USERS
  mapfile -t GPRO_USERS < <(fm_agy_pool_parse_conf "$POOL_CONF")
  if [[ ${#GPRO_USERS[@]} -eq 0 ]]; then
    echo "ERROR: No active users found in $POOL_CONF" >&2
    return 1
  fi

  fm_agy_pool_resolve_git_identity "$PRIMARY_USER" "$config_dir" || return 1

  # Ensure acl package is installed
  if ! command -v setfacl >/dev/null 2>&1; then
    echo "[+] Installing 'acl' package..."
    apt-get update -qq && apt-get install -y -qq acl
  fi

  # Ensure system-wide executable copy of agy exists (update if source is newer)
  if [[ -x "$SOURCE_AGY_BIN" ]]; then
    if [[ ! -x "$AGY_BIN" ]] || ! cmp -s "$SOURCE_AGY_BIN" "$AGY_BIN"; then
      echo "[+] Installing/updating $SOURCE_AGY_BIN -> $AGY_BIN (0755)..."
      install -m 0755 -o root -g root "$SOURCE_AGY_BIN" "$AGY_BIN"
    fi
  elif [[ ! -x "$AGY_BIN" ]]; then
    echo "ERROR: Neither $AGY_BIN nor $SOURCE_AGY_BIN exists." >&2
    return 1
  fi

  echo "=== Dynamic Pool Sync Summary ==="
  echo "POOL_CONF    : $POOL_CONF"
  echo "PRIMARY_USER : $PRIMARY_USER"
  echo "ACTIVE_USERS : ${GPRO_USERS[*]}"
  echo "AGY_BIN      : $AGY_BIN"
  echo "GIT_IDENTITY : $FM_AGY_POOL_GIT_NAME <$FM_AGY_POOL_GIT_EMAIL> ($FM_AGY_POOL_GIT_SOURCE)"
  echo "================================="

  # 1. Ensure shared group, home traverse ACL, and operator-only pool state dir exist
  getent group "$SHARED_GROUP" >/dev/null || groupadd "$SHARED_GROUP"
  usermod -aG "$SHARED_GROUP" "$PRIMARY_USER"
  setfacl -m "g:${SHARED_GROUP}:x" "$primary_home"
  fm_agy_pool_ensure_state_dir "${FM_AGY_SYSTEM_STATE_DIR:-/var/lib/firstmate/agy-pool}" "$PRIMARY_USER" "$SHARED_GROUP"

  # 2. Idempotently provision every user listed in POOL_CONF
  local u u_home PROFILE_FILE TOKEN_FILE FQD_REPORTER_BIN
  FQD_REPORTER_BIN="${FM_AGY_FQD_REPORTER_BIN:-/usr/local/bin/fqd-quota-reporter.mjs}"
  for u in "${GPRO_USERS[@]}"; do
    if ! id "$u" >/dev/null 2>&1; then
      useradd -m -s /bin/bash -G "$SHARED_GROUP" "$u"
      echo "[+] Created new isolated user: $u"
    else
      usermod -aG "$SHARED_GROUP" "$u"
      echo "[=] Verified existing user: $u"
    fi
    u_home=$(getent passwd "$u" | cut -d: -f6 || true)
    [[ -n "$u_home" ]] || u_home="/home/$u"

    PROFILE_FILE="$u_home/.bashrc"
    if ! grep -q "unset GEMINI_API_KEY GOOGLE_API_KEY" "$PROFILE_FILE" 2>/dev/null; then
      {
        echo ""
        echo "# Enforce Google AI Pro subscription OAuth (strip proxy & API key overrides)"
        echo "unset GEMINI_API_KEY GOOGLE_API_KEY ANTHROPIC_BASE_URL OPENAI_BASE_URL LITELLM_BASE_URL"
        echo "umask 0002"
      } >> "$PROFILE_FILE"
      chown "$u:$u" "$PROFILE_FILE"
    fi

    # Idempotent git safe.directory check
    if ! sudo -H -u "$u" git config --global --get-all safe.directory 2>/dev/null | grep -Fxq '*'; then
      sudo -H -u "$u" git config --global --add safe.directory '*'
    fi
    fm_agy_pool_set_user_git_identity "$u" "$FM_AGY_POOL_GIT_NAME" "$FM_AGY_POOL_GIT_EMAIL"

    fm_agy_pool_install_fqd_reporter "$u" "$u_home" "$FQD_REPORTER_BIN"

    # Check if OAuth token already exists so operator knows who still needs login
    TOKEN_FILE="$u_home/.gemini/antigravity-cli/antigravity-oauth-token"
    if [[ -f "$TOKEN_FILE" ]]; then
      echo "    -> OAuth status: AUTHENTICATED ($TOKEN_FILE)"
    else
      echo "    -> OAuth status: PENDING LOGIN (run interactive 'agy' as $u once)"
    fi
  done

  if ! sudo -H -u "$PRIMARY_USER" git config --global --get-all safe.directory 2>/dev/null | grep -Fxq '*'; then
    sudo -H -u "$PRIMARY_USER" git config --global --add safe.directory '*'
  fi

  # 3. Writable task paths and worktrees for the pool group; protected code paths
  local gitdir plan
  # shellcheck disable=SC2086
  plan=$(fm_agy_pool_acl_plan "$fm_home_dir" $REPO_PATHS)
  while read -r _ gitdir; do
    gitdir=${gitdir%/config}
    if [[ "$(sudo -H -u "$PRIMARY_USER" git --git-dir="$gitdir" config --get core.sharedRepository 2>/dev/null)" != group ]]; then
      sudo -H -u "$PRIMARY_USER" git --git-dir="$gitdir" config core.sharedRepository group || true
    fi
    [[ -e "$gitdir/worktrees" || -L "$gitdir/worktrees" ]] || sudo -H -u "$PRIMARY_USER" mkdir "$gitdir/worktrees" || true
  done < <(grep -E '^protect .*/\.git/config$' <<<"$plan")
  # shellcheck disable=SC2086
  plan=$(fm_agy_pool_acl_plan "$fm_home_dir" $REPO_PATHS)
  fm_agy_pool_apply_plan apply "$SHARED_GROUP" "$primary_group" <<<"$plan" || return 1

  # 4. Regenerate passwordless sudoers rule dynamically for all active POOL_CONF users
  local SUDOERS_FILE="/etc/sudoers.d/firstmate-gpro" USER_LIST_CSV
  USER_LIST_CSV=$(IFS=,; echo "${GPRO_USERS[*]}")

  local helper_out helper_paths
  if ! helper_out=$(fm_agy_pool_resolve_helpers test find git); then
    echo "ERROR: cannot resolve test, find and git to absolute paths" >&2
    exit 1
  fi
  mapfile -t helper_paths <<<"$helper_out"

  # sudo ignores names containing '.', so the temp file is never read while unvalidated.
  local sudoers_tmp
  sudoers_tmp=$(mktemp /etc/sudoers.d/.firstmate-gpro.XXXXXX)
  fm_agy_pool_sudoers_rule "$POOL_CONF" "$PRIMARY_USER" "$USER_LIST_CSV" \
    /usr/bin/env "$AGY_BIN" "${helper_paths[@]}" > "$sudoers_tmp"

  chmod 0440 "$sudoers_tmp"
  if ! visudo -cf "$sudoers_tmp"; then
    rm -f "$sudoers_tmp"
    echo "ERROR: generated sudoers rule is invalid; $SUDOERS_FILE left unchanged." >&2
    exit 1
  fi
  mv -f "$sudoers_tmp" "$SUDOERS_FILE"
  echo "[+] Updated sudoers rule for: $USER_LIST_CSV"
  echo "Next: bin/fm-agy-pool-setup.sh apply, then check; sign in as each pending user."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  fm_agy_pool_provision_main "$@"
fi
