---
name: optimizer
description: >-
  Run or handle recurring-failure optimization reviews.
  Load when the captain invokes /optimizer or on a check wake whose line contains optimizer-due.
user-invocable: true
metadata:
  internal: true
---

# optimizer

Handle `optimizer-due` wakes and manual `/optimizer` invocations by dispatching one bounded read-only scout over the generated recurrence digest and filing up to `max_proposals` (<=5) captain-held fix proposals.
Nothing here auto-edits repositories, opens PRs, or mutates `AGENTS.md` or `data/learnings.md`.

## Wake and manual workflow

1. Read `data/optimizer-digests/<YYYY-MM-DD>.md` (and `.json` when structured fields are needed).
   If `/optimizer` was invoked manually without a fresh digest, run `bin/fm-optimizer.sh run --force` first.
   If the run reports `NO_ACTIONABLE_CLUSTERS`, report that cleanly to the captain and stop without spawning a scout.
2. Check idempotency before dispatching.
   If a live or completed scout `fm-optimizer-<YYYY-MM-DD>` already exists for this digest date, do not spawn a duplicate.
3. Select the scout target repository.
   If all actionable clusters belong to one registered project `P`, target `projects/P` so the scout gets a disposable worktree of `P`.
   If actionable clusters span multiple projects or include Firstmate plumbing, target the primary `firstmate` repository; the scout reads implicated `$FM_HOME/projects/<repo>` read-only.
4. Scaffold and dispatch one read-only scout.
   Run `bin/fm-brief.sh fm-optimizer-<YYYY-MM-DD> <repo> --scout`.
   Populate `## Captain's intent` with the recurring-failure review request for `<YYYY-MM-DD>` and `## Firstmate spec` with:
   - The exact paths to `$FM_HOME/data/optimizer-digests/<YYYY-MM-DD>.md` and `.json`.
   - The configured `dispatch_hint` from `config/optimizer.json`, if set.
   - Strict read-only rules: never edit any repository, never open a PR, and never edit `data/learnings.md`, `data/memory-archive.md`, or `AGENTS.md`.
   - The hard cap of at most `max_proposals` (<=5) ranked fix proposals.
   - The verification rule: every proposal's root cause must be verified directly in target code or config (`file:line`), never guessed from log prose alone.
   Resolve the reviewer profile through `bin/fm-dispatch-resolve.sh data/fm-optimizer-<YYYY-MM-DD>/brief.md` (or `config/crew-dispatch.json` + `quota-array-dispatch`, falling back to `config/crew-harness`).
   Spawn via `bin/fm-spawn.sh fm-optimizer-<YYYY-MM-DD> <project-dir> --scout --harness <h> [--model <m>] [--effort <e>]`.

## Required scout report format

Require `data/fm-optimizer-<YYYY-MM-DD>/report.md` to structure each of the `<= 5` ranked proposals with these fields:

- **Proposal ID slug:** `opt-<YYYYMMDD>-<short-slug>` (a valid `fm_pr_task_id_valid` task id).
- **Target repo:** `<repo>` (or `firstmate`).
- **Fix class:** one of `repo-code-or-config` | `pipeline-config` | `firstmate-plumbing` | `instruction-or-memory` (use `instruction-or-memory` only when root cause is genuinely behavioral, never to paper over broken tooling).
- **Verified root cause:** exact `file:line` citations plus command or config evidence.
- **Smallest concrete fix:** bounded implementation scope suitable for a single ship task.
- **Estimated toil saved:** occurrences per period, manual approvals per period, and wasted minutes per period.
- **Related `learnings.md` workaround (if any):** exact line to retire once the fix lands.

## Captain-hold filing and completion gate

Follow `captain-hold-lifecycle` as the policy owner for every proposal gate:

1. On scout completion, read `data/fm-optimizer-<YYYY-MM-DD>/report.md`.
2. For each proposal `1..K` (`K <= max_proposals <= 5`), file a separate captain-held task:
   ```bash
   FM_HOME="$FM_HOME" bash bin/fm-captain-hold.sh hold "<proposal-id>" \
     --title "<concise fix title>" \
     --repo "<target-repo>" \
     --origin "fm-optimizer-<YYYY-MM-DD>" \
     --reason "<1-line root cause + smallest fix + toil saved; report: data/fm-optimizer-<YYYY-MM-DD>/report.md. Options: approve-as-ship | defer | dismiss>"
   ```
3. Attest the scout's completion inventory:
   ```bash
   FM_HOME="$FM_HOME" bash bin/fm-captain-hold.sh complete "fm-optimizer-<YYYY-MM-DD>" <proposal-id-1> ... <proposal-id-K>
   ```
   Pass `--none` instead of proposal ids if the scout verified every cluster was transient or already resolved and proposed 0 fixes.
4. Surface the held proposals to the captain via Bearings / Captain's Call (`AGENTS.md` section 9):
   - **Approve:** `bin/fm-captain-hold.sh answer <proposal-id> --decision-file <file> --release` promotes it to an ordinary ship task under normal intake, mode, and merge authority (respecting `firstmate-self-repo` when targeting `firstmate`).
   - **Defer:** `bin/fm-captain-hold.sh hold <proposal-id> --reason "..." --until <YYYY-MM-DD>`.
   - **Dismiss:** `bin/fm-captain-hold.sh answer <proposal-id> --decision-file <file>`.

## Relationship to `/stow`

`bin/fm-optimizer-digest.sh` tags clusters matching `data/learnings.md` with `workaround_in_learnings` so recurring toil stays actionable rather than suppressed.
Once an approved fix lands and the failure stops recurring, `/stow` archives the retired workaround to `data/memory-archive.md`; the optimizer never edits memory files directly.
