---
name: validation-supervision
description: Load when a ship starts or already has an active no-mistakes validation run, including a mid-run requirement change or finding, and before deciding or answering any ask-user finding.
user-invocable: false
metadata:
  internal: true
---

# Validation supervision

For a no-mistakes ship, trigger validation on the same worker after its implementation commit, using the harness invocation owned by `harness-adapters`.
The task worker that starts a no-mistakes run drives the pipeline and owns every `no-mistakes axi run` and `no-mistakes axi respond` call through the next gate or outcome.
Firstmate never invokes `no-mistakes axi respond` for a crew-owned run.
When a `builder=pool` ship worker reports `done: committed <sha>`, the pool worker leaves no-mistakes to firstmate, and `bin/fm-spawn.sh` has already armed `bin/fm-deliver.sh <task> autostart` to run validation as the main account the moment that line lands.
Start `bin/fm-deliver.sh <task> run` yourself only when the spawn reported it could not arm the autostart.
Firstmate answers only the gates that still reach it via `bin/fm-deliver.sh <task> respond`, never passing `--yes`.
Firstmate gives every ignored finding a checkable reason via `--ignore-reason` (see `bin/fm-deliver.sh` usage).
For `builder=pool` tasks, firstmate answers the gate decisions itself; the decision procedure below owns how.
At a terminal run outcome, `bin/fm-deliver.sh` synchronizes the branch with `no-mistakes axi sync` and appends `done:` or `blocked:` to the status file.
When checks pass on a PR while no-mistakes' CI monitor still waits on merge, it appends a `done:` line naming the PR and its green checks at once, without a terminating sync, instead of reporting the run as still in progress.
`bin/fm-dod-lib.sh` owns the worker-side `--intent` contract.
Once validation starts, prefer routing new requirements to follow-up work rather than expanding the current task, unless a new requirement completely invalidates the work being validated; however, the smallest downstream changes needed to keep already accepted product or engineering behavior correct, add behavioral tests where an executable contract exists, or keep documentation accurate remain within the current task even when they touch files not named at intake, and corrections required to satisfy already accepted intent are not new requirements.

Only a current, explicit captain instruction that completely invalidates the work being validated keeps the task with the same worker instead of routing it to follow-up work or handing it to a replacement.
That worker cancels the active run through no-mistakes axi's supported abort command and confirms through axi status that the run has stopped before changing any code.
The worker then follows `branch_sync.next_action` from structured axi status: use axi sync's supported guarded recovery only when its code is `recover_custody`, and otherwise proceed only when structured status confirms that branch ownership is already returned and no recovery is required.
Custody recovery settles branch ownership, not content: the worker must replace the obsolete work from the correct pre-invalidation base rather than building on top of the recovered-but-obsolete head, keeping the obsolete run's own pipeline-fix commits out of what gets validated and shipped.
Apart from that single supported abort, do not hand-edit, commit, restart, or start a second validation run while the obsolete run still owns the branch.
Once ownership is settled, validate exactly once against that final head so no obsolete or intermediate head is ever treated as authoritative.

An ask-user finding returns as `needs-decision`; firstmate loads `ask-user-authority` and either decides or escalates per that skill.
For worker-owned runs, send the same worker one exact decision naming the decision key, step, action, affected finding IDs, instructions where needed, and exact response command, passing `--resolve-key` so the worker's open decision record closes at answer time.
A `check: fix-ladder` wake or a `fix-ladder due` gate note means the home's fix-escalation policy in `data/captain.md` applies before another plain `fix` respond.
For `builder=pool` tasks, gate decisions (`key=gate-*`) are answered on the operator side via `bin/fm-deliver.sh <task> respond` (or `bin/fm-send.sh <task> --resolve-key <gate-*>`, which routes there) and must never be steered into the pool worker's inbox.
Require the matching `resolved` event, forbid `--yes`, and require the worker to process every synchronous return until completion or a genuinely new escalation.
Resume fleet supervision immediately after the decision lands.

Judge validation by the resolved state line from [`bin/fm-crew-state.sh`](../../../bin/fm-crew-state.sh), whose header owns outcome mappings and CI-monitor/daemon exceptions, never by shell liveness, the last status event, or a raw run record.
Workers parked at approval or fix-review must follow the active gate help.
A worker hand-editing, committing, aborting, or restarting during an active validation run duplicates pipeline ownership outside the supersession sequence above; steer it back to the gate response flow.
The worker reports the PR when CI first becomes green rather than waiting for merge monitoring to finish.

## Evidence status

- Measured: `tests/fm-deliver.test.sh` (gate park note prefixing, `config/fix-ladder-rounds` threshold/fallback, `check: fix-ladder` wake queueing and dedup, and `--ignore-reason` validation/logging).
- Unproven: a live pool gate re-park in an active delivery run.
