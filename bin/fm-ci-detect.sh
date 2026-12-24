#!/usr/bin/env bash
# Propose whether a project clone has CI and whether its default branch already
# declares no_ci: true, for project-setup intake.
# Prints exactly one line to stdout:
#   ci=present declared=yes|no evidence=<fact>
#   ci=none declared=yes|no evidence=<what was checked>
#   ci=unknown declared=yes|no|unknown evidence=<what could not be read>
# and exits 0; a missing or non-git directory exits 2 with an error on stderr.
#
# PROPOSAL ONLY. Never inspects the working tree, never modifies the clone or
# registry, and never writes .no-mistakes.yaml itself.
#
# Usage: fm-ci-detect.sh <clone-dir>
#        fm-ci-detect.sh -h | --help
set -eu

case "${1:-}" in
  -h|--help)
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

DIR=${1:?usage: fm-ci-detect.sh <clone-dir>}
if [ ! -d "$DIR" ] || ! git -C "$DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "error: $DIR is not a git work tree" >&2
  exit 2
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

# Parse a GitHub git remote URL (https://, ssh://, or git@host:owner/repo)
# into host, PR_OWNER, and PR_REPO, verifying host via fm_github_host_allowed.
parse_github_remote() {
  local raw=$1 host='' path='' owner='' repo=''
  case "$raw" in
    https://*)
      host=${raw#https://}
      path=${host#*/}
      host=${host%%/*}
      ;;
    ssh://*@*)
      host=${raw#ssh://*@}
      path=${host#*/}
      host=${host%%/*}
      ;;
    *@*:*)
      host=${raw#*@}
      path=${host#*:}
      host=${host%%:*}
      ;;
    *) return 1 ;;
  esac
  host=${host%%:*}
  path=${path%.git}
  path=${path%/}
  owner=${path%%/*}
  repo=${path#*/}
  [ -n "$host" ] && [ -n "$owner" ] && [ -n "$repo" ] || return 1
  case "$repo" in */*) return 1 ;; esac
  fm_github_host_allowed "$host" || return 1
  fm_pr_github_host_export "$host"
  PR_OWNER=$owner
  PR_REPO=$repo
}

# 1. Resolve default branch from refs/remotes/origin/HEAD (never working tree).
if ! sym_ref=$(git -C "$DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) \
  || [ -z "$sym_ref" ]; then
  printf 'ci=unknown declared=unknown evidence=origin/HEAD is missing or non-symbolic\n'
  exit 0
fi
default_branch=${sym_ref#origin/}
if ! git -C "$DIR" rev-parse --verify "refs/remotes/origin/$default_branch^{commit}" >/dev/null 2>&1; then
  printf 'ci=unknown declared=unknown evidence=origin/%s has no commit\n' "$default_branch"
  exit 0
fi
tree_ref="refs/remotes/origin/$default_branch"

# 2. Check no_ci declaration on the default branch.
declared=no
if git -C "$DIR" cat-file -e "$tree_ref:.no-mistakes.yaml" 2>/dev/null; then
  if git -C "$DIR" show "$tree_ref:.no-mistakes.yaml" 2>/dev/null | fm_nm_config_declares_no_ci; then
    declared=yes
  fi
fi

# 3. Check tracked CI config files on the default branch.
ci_file=$(git -C "$DIR" ls-tree -r --name-only "$tree_ref" 2>/dev/null \
  | grep -E "$FM_CI_CONFIG_PATH_RE" | head -n1 || true)
if [ -n "$ci_file" ]; then
  printf 'ci=present declared=%s evidence=tracked CI config %s\n' "$declared" "$ci_file"
  exit 0
fi

# 4. Require an allowed GitHub origin remote for API checks.
origin_url=$(git -C "$DIR" config --get remote.origin.url 2>/dev/null || true)
if ! parse_github_remote "$origin_url"; then
  printf 'ci=unknown declared=%s evidence=origin remote is not an allowed GitHub repository\n' "$declared"
  exit 0
fi
FM_PR_GH_PROJECT=$(fm_gh_project_id "$DIR")
GH_CONFIG=$(_fm_pr_gh_config_dir)

# 5. Active GitHub Actions workflows (excluding dynamic Dependabot/Pages).
if ! wf_json=$(fm_gh_exec "$GH_CONFIG" "$FM_PR_GH_PROJECT" gh api --paginate "repos/$PR_OWNER/$PR_REPO/actions/workflows" 2>/dev/null) \
  || [ -z "$wf_json" ] \
  || ! active_wf=$(printf '%s' "$wf_json" | jq -s '
    [ .[] | if (.workflows | type) == "array" then .workflows[] else error("invalid workflows") end
      | select(.state == "active"
          and ((.path // "") | startswith("dynamic/dependabot/") or startswith("dynamic/pages/") | not)) ]
    | length' 2>/dev/null); then
  printf 'ci=unknown declared=%s evidence=actions/workflows could not be read\n' "$declared"
  exit 0
fi
if [ "$active_wf" -gt 0 ]; then
  printf 'ci=present declared=%s evidence=active GitHub Actions workflow found\n' "$declared"
  exit 0
fi

# 6. Required status checks on default branch.
if ! github_read_required_contexts "$default_branch"; then
  printf 'ci=unknown declared=%s evidence=required status checks could not be read\n' "$declared"
  exit 0
fi
if [ "$FM_PR_GITHUB_REQUIRED" != '[]' ]; then
  printf 'ci=present declared=%s evidence=required status checks configured on %s\n' "$declared" "$default_branch"
  exit 0
fi

# 7. Recent PRs with any reported statusCheckRollup.
if ! prs_json=$(fm_gh_exec "$GH_CONFIG" "$FM_PR_GH_PROJECT" gh pr list --repo "$PR_OWNER/$PR_REPO" --state all --limit 10 --json statusCheckRollup 2>/dev/null) \
  || [ -z "$prs_json" ] \
  || ! has_checks=$(printf '%s' "$prs_json" | jq -r '
    if type != "array" then error("invalid pr list") else
      any(.[]; (.statusCheckRollup | type) == "array" and (.statusCheckRollup | length) > 0)
    end' 2>/dev/null); then
  printf 'ci=unknown declared=%s evidence=recent PR status checks could not be read\n' "$declared"
  exit 0
fi
if [ "$has_checks" = true ]; then
  printf 'ci=present declared=%s evidence=recent PR has reported status checks\n' "$declared"
  exit 0
fi

# 8. All clean.
printf 'ci=none declared=%s evidence=checked tracked CI configs, active workflows, required checks, and recent PRs\n' "$declared"
