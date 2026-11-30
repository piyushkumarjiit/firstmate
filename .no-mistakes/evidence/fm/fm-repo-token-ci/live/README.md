# Live lab evidence: per-project GitHub token scoping (`config/project-gh-token`)

Everything here was driven against the firstmate scripts in the gate worktree
(`bin/fm-pr-check.sh`, `bin/fm-pr-merge.sh`, `bin/fm-pr-poll.sh` via the
published `state/<id>.check.sh`, `bin/fm-watch.sh`, and
`bin/fm-contributions.sh` including its generated `contributions.check.sh`).
Each scenario runs in a throwaway home under `/tmp/fm-ghtok-live.*` that is
removed after the run. No operator home, fleet state, credential store, or
default tmux/Herdr session was touched.

## The forged boundary

Real GitHub is not reachable from this gate (no credential may be minted or
used), so the lab replaces the *external* GitHub CLI boundary only: `gh` and
`gh-axi` in `live/` are disposable CLIs that:

- log the `GH_TOKEN` value, full argv, and `/proc/<pid>/cmdline` of every
  invocation, so evidence shows which credential each command received and
  that no token travelled in process arguments;
- with `FM_LIVE_403_GLOBAL=1`, answer check-rollup reads
  (`--json ...statusCheckRollup`, `/check-runs`, `/statuses`) with GitHub's
  real denial for the ambient token:
  `gh: Resource not accessible by personal access token (HTTP 403)`. This is
  the reported failure mode: the global fine-grained token cannot read the
  BayMap check rollup.

The firstmate product code under test is unmodified and is what decides which
credential each command sees.

## Files

- `gh`, `gh-axi` - the disposable GitHub CLI boundary.
- `lab-lib.sh` - builds one isolated home (config/data/state/projects, a git
  worktree, a project clone) and exports the isolation variables.
- `s1-watcher-rollup.sh` - the armed merge watch reads a failing rollup: blind
  under the ambient token, reports the failing check under the project token,
  and picks up a rotated token file on the next poll without re-arming.
- `s2-merge.sh` - `fm-pr-merge.sh`: refuses to merge on the 403 under the
  ambient token; merges under the project token with `gh pr merge` carrying it.
- `s3-fail-closed.sh` - seven invalid token configurations (missing, empty,
  multi-line, relative, duplicate, malformed, symlinked) refuse with a clear
  error, never call the forge, never fall back to the global token.
- `s4-sweep-isolation.sh` - one real `fm-watch.sh` sweep over a configured and
  an unconfigured project: each task's rollup read and the contributions reads
  use only that project's credential; no token in state or process argv.
- `s5-contributions.sh` - the observer resolves pull requests to projects from
  the backlog repo field and from the clone's `git remote`, uses that project's
  token for every read, and the armed `contributions.check.sh` does the same.
- `s6-ambiguous-project.sh` - the same PR attributed to two projects with
  different token files: the observer refuses the ambiguity instead of guessing
  a credential, and never reaches the forge.
- `live-transcript.log` - one clean end-to-end run of all six scenarios.
- `scenario-*.log` - the per-scenario assertion evidence.
- `repo-test-fm-gh-token.log` - the repository's own targeted behavior test
  (`tests/fm-gh-token.test.sh`) run against the same worktree.

Reproduce (from this directory): build a lab root with a `fakebin` symlinking
`gh`/`gh-axi`, then for each `s*.sh` run with `ROOT=<worktree> LAB=<lab>
BASE_PATH=$PATH bash s<N>-....sh`.
