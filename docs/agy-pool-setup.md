# Gemini (agy) account pool setup

Gemini work runs from separate Linux accounts through the pool launcher, so the host needs a few one-time grants, split between one root provisioning step and one operator command.

## First-time provisioning

Run `sudo bin/fm-agy-pool-provision.sh` first.
It creates the isolated Linux pool users listed in `/etc/firstmate/gpro-pool.conf` ([example](examples/gpro-pool.conf.example)), the shared group, the system `agy` copy, the operator-only `/var/lib/firstmate/agy-pool` state directory (`0755`), the ACLs, and the sudoers rule, and installs the optional FQD quota reporter hook per pool account when `/usr/local/bin/fqd-quota-reporter.mjs` is present.
Running `sudo bin/fm-agy-pool-provision.sh` also migrates hosts provisioned by older versions: it takes back the whole-home write grant they gave the pool group and prints an `ok` or `changed` line for each path it checks. Until it has run, `bin/fm-deliver.sh` refuses to deliver from any project whose `.git` or `.git/config` a pool account can still write.
Its header owns the full setup order, the environment variables, adding or removing an account, and how to undo.

## Commands

- `bin/fm-agy-pool-setup.sh check` is read-only and exits 1 when anything is missing.
- `bin/fm-agy-pool-setup.sh apply` does every step that needs no root and prints the exact command for each step that does.
- Run `check` before an operator-side Gemini run starts, and run `apply` again after adding a pool account.

## What it covers

- Access and default ACLs for each pool account on the no-mistakes worktrees directory, plus traverse access on its parent, so pool agents can work in run worktrees.
- Traverse access from each pool account into this home's `state/` and `data/`, and access plus default ACLs on the `.git` subdirectories (objects, refs, logs, worktrees) of every clone under `projects/`, so any task shape can record status, read its steering inbox, and commit; the clone's working tree, `.git` top level, hooks, and config get no pool-account entry, and `apply` removes one an older setup left.
- No GitHub credential in any pool account: `apply` removes a pool account's ACL on the operator's `gh` config directory and the git credential helper an older setup pointed at the operator's `gh` login, and `check` reports either one, or an operator `hosts.yml` a pool account can read.
- The operator account's own push credentials (check only): a working `gh` login and a git credential helper, because `fm-deliver` runs no-mistakes, and so the push, as the operator. A failed push reports a blocker naming these `operator push credentials` check lines.
- Model discovery via per-account cached `agy models` catalogs under `FM_AGY_STATE_DIR` (accounts whose catalog lists any Neon model are reserved for Neon preference, while legacy `/etc/firstmate/gpro-models.conf` is ignored); [`bin/fm-agy-model-census.sh`](../bin/fm-agy-model-census.sh) can refresh every account's catalog daily under the pool's live-query lock and pacing ([configuration](configuration.md#agy-pool-model-census-fm-agy-model-censussh)).
- Operator read access to the pool usage log and per-run logs, plus operator-only ownership (`0755`/`0644`) on `/var/lib/firstmate/agy-pool` when provisioned.
- Optional FQD quota reporter hook presence (`~/.gemini/config/hooks.json`, checked via `/usr/bin/test -s` when `/usr/local/bin/fqd-quota-reporter.mjs` exists on the host).
- A report of the no-mistakes reviewer and fixer configuration for Gemini runs, including whether `agent_path_override.antigravity` points at `bin/agy-pool/nm-agy`.
  That file is edited by hand; this step is check-only and the script never writes the no-mistakes config.
- Per-account rebuildable cache relocation (`go/pkg/mod`, `.cache/go-build`, `.m2/repository`, `.cache/ms-playwright`, `.npm`) to private per-user directories under `/mnt/hdd-storage/fm-pool-cache/<user>` (configured via [agy pool cache](configuration.md#agy-pool-cache-configagy-pool-cache)), migrating or dropping existing root-disk caches and skipping cleanly when the target disk parent is absent; optional shared root-SSD `uv` and Hugging Face caches are configured in the same file ([shared caches](configuration.md#shared-read-mostly-caches-shared_uv_cache-shared_hf_home)).
- A periodic user crontab entry (default `6h`) running `bin/fm-agy-pool-cache-clean.sh` to clear those rebuildable caches only on idle pool accounts (no live process owned by the user and no in-flight pool task).
  Each account is cleaned under an exclusive per-account lock (`cache-clean.<user>.lock` in the pool state directory) that `fm-agy-pool.sh` holds shared for every run, so a launch waits for a running cleanup and a cleanup skips an account in use.
  Cleanup runs every command as the pool account through the sudoers-permitted `/usr/bin/env`, because Go leaves its module cache read-only to everyone but the owner.
- `~/.gemini/antigravity-cli` is deliberately not relocated, shared, or cleaned: almost all of its size is per-account `conversations/` and `brain/` state that conversation ownership depends on, and the `agy` binary itself is already one shared system copy.

## What changes with a pool configured

The pool takes over on a home whose pool config lists at least one account, for every firstmate-launched `agy` `no-mistakes` ship, `local-only` ship, or scout; `direct-PR` ship spawns are refused at `bin/fm-spawn.sh` (use `--mode no-mistakes` with `fm-brief.sh --pool-build`, or a non-pool harness).
A secondmate (which keeps the plain `agy` launcher and runs as the operator, and for which `--account` is refused), a raw launch command, and every non-agy harness keep their existing launch.
Only the `no-mistakes` ship needs the pool-builder brief below; the other shapes keep their ordinary brief and delivery contract.
Name the account for one task with `--account <pool account>` on `bin/fm-spawn.sh` (a Linux account name from the pool config, never a Google address).
The spawn checks it read-only through `bin/agy-pool/agy --check-account <account> [model]` before any pane exists: it must be listed, exist, be signed in, pass the cached model catalog check (refusing if a fresh catalog omits the model, allowing with a notice if unknown), and not be marked exhausted, or the spawn refuses and never picks another account.
It is recorded as `account=` in the task record, handed to the launcher as `FM_AGY_USER`, and reused on relaunch unless a new `--account` moves it; without `--account` the automatic choice applies.
The launcher grants the selected account an ACL on that task's `data/<task>/` only (a scout's `report.md`), and `bin/fm-agy-pool-setup.sh` checks and applies traverse access on `state/` and `data/` (step `task-paths`).
When it starts `agy` inside a no-mistakes pipeline worktree, the launcher also grants that account, for that run only, write access to the parts of the project's pipeline store under `~/.no-mistakes/repos/` that a commit or rebase needs (objects, refs, logs, and the run's own worktree entry), never the store root, hooks, or gate settings; it revokes the grant on exit, hands created files back to the operator, and sweeps leftover grants at the next launch. The [`bin/fm-agy-pool.sh`](../bin/fm-agy-pool.sh) scoped pipeline-store grant comment owns the exact paths and revoke rules, and `tests/fm-agy-pool-store-grant.test.sh` verifies them.
Pool-routed scouts and ships use the pool account's quota, not the operator's own agy sign-in, and their commits are authored under the operator's git identity copied during provisioning (or overridden via [agy pool git identity](configuration.md#agy-pool-git-identity-configagy-pool-git-identity)).
Before a spawn creates any pane, `bin/agy-pool/agy --check-capacity [account] [model]` (read-only, no pool state written) refuses a launch beyond the pool limits with exit 75, so the task stays queued.
When a `no-mistakes` pool builder's latest lifecycle line is its `done: committed <sha>` report with no unresolved decision or blocker key, `bin/fm-deliver.sh run` exits that builder through `bin/fm-control.sh` as validation starts, once per committed sha, so its account slot frees without an operator stop: a builder relaunched to a new commit is exited again, and a refused exit is logged to the drive log without stopping delivery.
`bin/fm-pool-exit.sh`, armed by `bin/fm-spawn.sh`, independently stops a finished pool worker (`local-only` included) once its latest status is `done` (a scout counts only once `data/<task>/report.md` exists), which frees its slot too; unlike other harnesses, an agy pool worker therefore cannot be steered after `done` until `bin/fm-control.sh <task> relaunch` brings it back (on its recorded account, with the pool capacity checked before the old agent stops when the old agent was not an agy one or the relaunch moves to a different account). A secondmate is not routed through the pool.
Cleanup ends a finished task's Gemini processes: `bin/fm-teardown.sh` calls `bin/agy-pool/agy --release <task>`, which stops only the pool-account `agy` processes launched for that task - the no-mistakes review and fix calls included - and reports how many it ended, so a repeated or unmatched release reports `0 agy process(es)` and changes nothing.
`bin/agy-pool/nm-agy` attributes its review and fix calls to the task id, so they are matched even on a task with no `state/<task>.nm-roles` roles entry.
Run `bin/fm-agy-pool-setup.sh apply` after adding a project: step `projects` gives each pool account write access to that clone's `.git` subdirectories so a pool worker can commit from its worktree; `check` reports what is missing.
A pool account holds no GitHub credential, so `bin/fm-spawn.sh` refuses `direct-PR` ship spawns on the pool, and the launcher prints a note when it starts an interactive `local-only` ship worker.
A local-only worker never needs GitHub; route work that must reach GitHub from a pool account through a `no-mistakes` ship, whose delivery pushes as the operator.

- Scaffold a `no-mistakes` ship with `bin/fm-brief.sh --pool-build`, and `bin/fm-spawn.sh` refuses a spawn whose brief and launcher disagree.
  The worker builds, commits on its task branch, and reports `done: committed <sha>` without running no-mistakes, pushing, or opening a PR.
- Firstmate then drives validation through `bin/fm-deliver.sh`, which runs as the operator account, so delivery's push and pull request use the operator's own git credential and `gh` login rather than a pool account's; a run that validates through push and fails only at `pr` is recorded as a `pr-not-opened` blocker.
- Review and fix models come from the `roles` lists in `config/crew-dispatch.json` ([schema](configuration.md#crew-dispatch-profiles-configcrew-dispatchjson)).
- Pool limits live in `gpro-limits.conf` beside `POOL_CONF`: `hydrogen_accounts=2` and `neon_accounts=2` cap the accounts in use per model family, and `agents_per_account=3` caps live `agy` processes on one account. Those defaults apply while the file is absent, and creating or editing it takes effect on the next call with no restart; the [`bin/fm-agy-pool.sh`](../bin/fm-agy-pool.sh) header owns the overrides and exact rules. A call over those limits exits 75, which `bin/fm-deliver.sh` reports as a blocker instead of restarting the run, and `bin/agy-pool/agy --status` prints the limits and per-account agent counts.
- On Herdr, each review and fix call opens a read-only `review: <task> (<model>)` or `fix: <task> (<model>)` tab, and delivery opens a `deliver: <task>` tab, so the agent runs under the pool accounts are visible in the task's workspace.

## Threat model

Pool accounts are a login-separation boundary, not a sandbox: they keep each Google account's sign-in and quota apart from the others and from the operator, and they keep pool agents from editing what the operator and root execute or from acting as the operator on GitHub.
The operator-to-pool `sudo` rule is full trust by design: the operator can run `agy`, `git`, `find`, `test`, and `env` as any pool account, so anything a pool account owns is the operator's to read and change.

What a pool account can write:

- this home's `state/` and `data/` (status, steering inboxes, scratch, and `data/<task>/`), except operator-private entries such as read-only `state/<task>.git-hooks` directories and `0700` lock directories;
- the worktree roots in the provisioner's `REPO_PATHS` (by default `~/.treehouse`, `~/treehouse`, and `~/workspace` of the operator), which hold the task worktrees;
- the `.git` subdirectories (objects, refs, logs, worktrees) of this home and of each clone under `projects/` and each repository near a worktree root, so a linked worktree can commit;
- the no-mistakes worktrees directory, and for one run only the pipeline-store paths the launcher grants;
- its own home directory.

What a pool account can read but not write: this home's code and configuration (`bin/`, `.agents/`, `config/`, `docs/`, top-level files), each project clone's working tree, and in every planned `.git` directory its top level, top-level files, `hooks/`, and `config`, which the operator runs git against; the provisioner refuses to run when it or its directory is writable by group or other.

What a pool account cannot read: the operator's `gh` login and git credentials, and other pool accounts' sign-ins.

Content a pool account wrote is untrusted input to the operator: the operator, or a worker running as the operator, that runs git, tests, or scripts inside a pool-writable worktree or reads a pool-writable record acts on that content.
`bin/fm-deliver.sh` guards the redirected-gitdir path to operator code execution: before it uses a task worktree, it anchors on the `project=` repository the task meta names, or, when the meta names none and the worktree is a standalone repository (its git directory is its common directory), on the worktree's own `.git`; a linked worktree whose meta names no project is refused. It then refuses unless that common `.git` and `.git/config` are owned by the operator and writable by no other account, and the worktree's git directory and common directory resolve inside that `.git`; so neither rewriting the worktree's `.git` file or `commondir` nor editing the pool-writable task meta (dropping `project=` or pointing it at a repository a pool account controls) can make the operator's git read a config a pool account wrote. Every git call it makes on the worktree itself also runs with `core.fsmonitor` and `core.hooksPath` disabled. The `no-mistakes` calls it makes in the worktree (status, run, reattach, respond, sync, abort) run git with no-mistakes' own settings, not those overrides; fm-deliver re-runs the same git-directory and project `.git` check immediately before each of them and refuses, recording the task as blocked, if the worktree's `.git` file or `commondir` now resolves anywhere else. This does not cover a change made in the instant between that check and the `no-mistakes` call, nor one made while a `no-mistakes` call is already running. On a host provisioned by an older version, where project `.git` directories are still pool-writable, it refuses every delivery until `sudo bin/fm-agy-pool-provision.sh` has migrated them.
For `builder=pool` ships, `bin/fm-deliver.sh` runs its pre-validation format/lint gate (discovery, including `make -n`, and the check command itself) as the task's resolved pool account via `sudo -n -u <pool-user> -H /usr/bin/env ...`, never as the operator; [`config/pool-format-gate-opt-out`](configuration.md#pool-builder-format-gate-opt-out-configpool-format-gate-opt-out) turns this off per project.
The pool user comes only from the `task-<task>.user` record that `bin/fm-agy-pool.sh` writes in its pool state directory when it launches the builder; if that record is missing or names an account outside the pool, or `sudo -n` fails, `bin/fm-deliver.sh` skips the gate with a logged notice and proceeds to `no-mistakes` without running any project command as the operator.

## Limits

- Gemini cannot be a gate agent on the firstmate repository itself, because agy cannot ignore the repository's `AGENTS.md` and no-mistakes refuses it there.
- The setup script does not install or log in the pool accounts, and it does not write anything under `/etc`; the provisioner creates the accounts, and each one still needs its own interactive `agy` sign-in.

## Overrides

Paths and accounts can be redirected with `POOL_CONF`, the legacy model-map path `MODELS_CONF` (reported and ignored), `FM_NM_WORKTREES`, `FM_NM_CONFIG`, `FM_AGY_USAGE_LOG`, `FM_AGY_STATE_DIR`, `FM_HOME`, `FM_STATE_OVERRIDE`, `FM_DATA_OVERRIDE`, `FM_PROJECTS_OVERRIDE`, `FM_CONFIG_OVERRIDE`, `FM_AGY_POOL_CACHE_CONF`, `FM_AGY_POOL_CACHE_ENABLED`, `FM_AGY_POOL_CACHE_ROOT`, `FM_AGY_POOL_CACHE_INTERVAL`, `FM_CRONTAB_BIN`, `FM_GH_CONFIG_DIR`, `FM_GH_BIN`, and `FM_SETUP_SUDO` (set to `none` to print per-account commands instead of running them).
The script header owns the exact list.
Verification lives in `tests/fm-agy-pool-setup.test.sh`, `tests/fm-agy-pool-cache-clean.test.sh`, `tests/fm-agy-pool-provision.test.sh`, and `tests/fm-agy-model-census.test.sh`.
For large review prompts see [`contrib/no-mistakes-antigravity-stdin/README.md`](../contrib/no-mistakes-antigravity-stdin/README.md).
