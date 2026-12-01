# shellcheck shell=bash
# Per-project GitHub token file lookup and command-scoped GH_TOKEN execution.
# Usage: . bin/fm-gh-token-lib.sh
#
# This file is the single owner of the config/project-gh-token file format,
# token-file validation, and command-scoped GH_TOKEN injection.
# docs/configuration.md "Per-project GitHub token" is the operator reference.
#
# Declaration: config/project-gh-token in the active home's config directory
# (FM_CONFIG_OVERRIDE when non-empty, otherwise $FM_HOME/config). Each
# non-empty, non-comment line maps one registered project id to an absolute
# token-file path:
#   <project-id> <absolute-token-file-path>
# <project-id> is the project's registered name (the basename of its clone
# directory, such as `shelfr`), and <absolute-token-file-path> is the rest of
# the line after the separating whitespace, trimmed. Blank lines and `#` comment
# lines are ignored. Duplicate project ids, malformed lines, relative token-file
# paths, and an unreadable or symlinked config file fail closed rather than
# guessing or falling back to the global gh login.
#
# Token file contract:
#   - When config/project-gh-token is absent or names no entry for the project,
#     nothing changes and gh/gh-axi keep their ambient/global authentication.
#   - When the project is configured, the named file must exist, be a readable
#     regular file, and contain a single non-empty line with no internal
#     whitespace or control characters after outer whitespace is trimmed.
#   - An unreadable, missing, empty, or malformed token file is a clear error,
#     never a silent fallback to the global token.
#
# Secret containment:
#   - The token value never leaves this helper except via an exported GH_TOKEN
#     inside a short-lived subshell running the single gh/gh-axi command.
#   - It is never passed in command-line arguments visible in process listings
#     (never `env GH_TOKEN=...`), never exported into the caller's shell, and
#     never written to stdout, stderr, logs, status lines, or briefs.
#
# No side effects on source. Compatible with Bash 3.2+ and `set -eu`.

FM_GH_TOKEN_FILE=
FM_GH_TOKEN=

# Normalize a project name or directory path to its registered project id
# (the final path component, with any trailing slashes stripped).
fm_gh_project_id() {  # <project-or-path>
  local p=${1:-}
  while :; do
    case "$p" in
      */) p=${p%/} ;;
      *) break ;;
    esac
  done
  [ -n "$p" ] || return 0
  printf '%s\n' "${p##*/}"
}

fm_gh_token_trim() {  # <value>
  local LC_ALL=C
  local s=${1:-}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# Look up the configured token file path for <project-id> in <config-dir>.
# Sets FM_GH_TOKEN_FILE to the configured path or empty when unconfigured.
# Returns 1 with an error on stderr when config/project-gh-token is unreadable,
# symlinked, or malformed.
fm_gh_token_lookup() {  # <config-dir> <project-id>
  local cfg_dir=${1:-} proj=$2 cfg line lineno=0 pname rest tpath seen=$'\n'
  local LC_ALL=C
  FM_GH_TOKEN_FILE=
  cfg="${cfg_dir%/}/project-gh-token"
  if [ ! -e "$cfg" ] && [ ! -L "$cfg" ]; then
    return 0
  fi
  if [ ! -f "$cfg" ] || [ -L "$cfg" ] || [ ! -r "$cfg" ]; then
    printf 'error: %s is not a readable regular file\n' "$cfg" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=$(fm_gh_token_trim "$line")
    case "$line" in
      ''|'#'*) continue ;;
    esac
    pname=${line%%[[:space:]]*}
    rest=${line#"$pname"}
    tpath=$(fm_gh_token_trim "$rest")
    if [ -z "$pname" ] || [ -z "$tpath" ] || [ "$rest" = "$line" ]; then
      printf 'error: %s line %d must be "<project-id> <absolute-token-file-path>"\n' "$cfg" "$lineno" >&2
      FM_GH_TOKEN_FILE=
      return 1
    fi
    case "$tpath" in
      /*) ;;
      *)
        printf 'error: %s line %d token file path for %s must be absolute\n' "$cfg" "$lineno" "$pname" >&2
        FM_GH_TOKEN_FILE=
        return 1
        ;;
    esac
    case "$seen" in
      *$'\n'"$pname"$'\n'*)
        printf 'error: %s line %d names project %s a second time\n' "$cfg" "$lineno" "$pname" >&2
        FM_GH_TOKEN_FILE=
        return 1
        ;;
    esac
    seen="$seen$pname"$'\n'
    if [ -n "$proj" ] && [ "$pname" = "$proj" ]; then
      FM_GH_TOKEN_FILE=$tpath
    fi
  done < "$cfg" || {
    printf 'error: %s could not be read\n' "$cfg" >&2
    FM_GH_TOKEN_FILE=
    return 1
  }
  return 0
}

# Read and validate a configured token file, setting FM_GH_TOKEN (unexported).
# Never echoes any token bytes on stdout or stderr.
fm_gh_token_read() {  # <token-file> <project-id>
  local tok_file=$1 proj=$2 line trimmed token='' count=0 bad=0
  local LC_ALL=C
  FM_GH_TOKEN=
  if [ ! -e "$tok_file" ]; then
    printf 'error: GitHub token file %s for project %s does not exist\n' "$tok_file" "$proj" >&2
    return 1
  fi
  if [ ! -f "$tok_file" ] || [ ! -r "$tok_file" ]; then
    printf 'error: GitHub token file %s for project %s is not a readable regular file\n' "$tok_file" "$proj" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$(fm_gh_token_trim "$line")
    [ -n "$trimmed" ] || continue
    count=$((count + 1))
    if [ "$count" -gt 1 ]; then
      bad=1
      break
    fi
    token=$trimmed
  done < "$tok_file" || {
    printf 'error: GitHub token file %s for project %s could not be read\n' "$tok_file" "$proj" >&2
    return 1
  }
  if [ "$bad" -eq 1 ]; then
    printf 'error: GitHub token file %s for project %s must contain a single-line token\n' "$tok_file" "$proj" >&2
    return 1
  fi
  if [ -z "$token" ]; then
    printf 'error: GitHub token file %s for project %s is empty\n' "$tok_file" "$proj" >&2
    return 1
  fi
  case "$token" in
    *[[:space:]]*|*[[:cntrl:]]*)
      printf 'error: GitHub token file %s for project %s contains invalid whitespace or control characters\n' "$tok_file" "$proj" >&2
      return 1
      ;;
  esac
  FM_GH_TOKEN=$token
  return 0
}

# Resolve both FM_GH_TOKEN_FILE and FM_GH_TOKEN for <config-dir> and <project-or-path>.
# Absent config or unconfigured project clears both and returns 0.
fm_gh_token_resolve() {  # <config-dir> <project-or-path>
  local cfg_dir=${1:-} proj_id
  FM_GH_TOKEN_FILE=
  FM_GH_TOKEN=
  proj_id=$(fm_gh_project_id "${2:-}")
  fm_gh_token_lookup "$cfg_dir" "$proj_id" || return 1
  [ -n "$FM_GH_TOKEN_FILE" ] || return 0
  fm_gh_token_read "$FM_GH_TOKEN_FILE" "$proj_id" || {
    FM_GH_TOKEN=
    return 1
  }
  return 0
}

# Validate per-project token configuration without retaining FM_GH_TOKEN in the caller.
fm_gh_token_validate() {  # <config-dir> <project-or-path>
  local FM_GH_TOKEN='' FM_GH_TOKEN_FILE=''
  fm_gh_token_resolve "$1" "$2"
}

# Execute <cmd> [args...] with GH_TOKEN scoped solely to that command's
# subshell environment when the project configures a token file.
# Never passes GH_TOKEN on argv or exports it into the caller's environment.
fm_gh_exec() {  # <config-dir> <project-or-path> <cmd> [args...]
  local cfg_dir=$1 proj=$2
  local FM_GH_TOKEN='' FM_GH_TOKEN_FILE=''
  shift 2
  fm_gh_token_resolve "$cfg_dir" "$proj" || return 1
  if [ -n "$FM_GH_TOKEN" ]; then
    (
      export GH_TOKEN="$FM_GH_TOKEN"
      unset FM_GH_TOKEN FM_GH_TOKEN_FILE
      "$@"
    )
  else
    "$@"
  fi
}
