---
name: standin
description: >-
  Enter and run stand-in mode when the captain invokes /standin or `state/.standin` exists.
  Load it at once in the /standin turn before any other work, when `state/.standin` is reported at session start, and before settling or escalating a decision while stand-in mode is active.
user-invocable: true
metadata:
  internal: true
---

# standin

Stand-in mode keeps the main firstmate session awake and leading with full chat context while delegating eligible captain-decision forks to a bounded, read-only stand-in scout.
It never parks main to the supervision host, Pi supervision branch, or away daemon, and `bin/fm-standin.sh` owns the `state/.standin` record, profile lookup, spawn gate, and morning ledger.
See [`docs/configuration.md`](../../../docs/configuration.md#stand-in-mode-configstandinjson) for `config/standin.json` setup and [`bin/fm-standin.sh --help`](../../../bin/fm-standin.sh) for exact CLI flags.

## Entering: `/standin [overrides]`

1. Run `bin/fm-standin.sh enter [--until <ISO-8601>] [--max-workers <N>] [--dispatch-rule <match>] [--allow-class <cls>] [--deny-class <cls>] [--note <text>]` in the same turn before any other work.
   Entry is immediate with no confirmation gate, and it fails closed if `config/standin.json` is missing or invalid, `config/crew-dispatch.json` yields no matching profile, or away posture is active.
2. On refusal, report the concrete missing requirement or conflict in `AGENTS.md` section 9 language without creating `state/.standin`.
3. On success, give a concise read-back in `AGENTS.md` section 9 language covering the stand-in profile source, effective worker cap, active delegable classes, end time, and any session overrides, then continue supervising.

## Mid-session chat, inspection, and expiry

- On `/standin status` or `/standin ledger`, run `bin/fm-standin.sh status` or `bin/fm-standin.sh ledger --markdown` and relay the result in section 9 language without exiting.
- Before `end_time` when `auto_exit_on_captain_chat` is `false`, handle ordinary captain chat normally without exiting stand-in mode.
  Apply any new chat overrides with `bin/fm-standin.sh update-overrides` (all override flags except `--dispatch-rule`, which is entry-only).
  When the captain answers a pre-existing non-security hold directly in chat during stand-in, record their words with `bin/fm-captain-hold.sh answer <id> --decision-file <path> --release --captain-present` (never during a wake turn or from a stand-in verdict; `--security-destructive` holds still require `/standin off`).
- When `end_time` passes (`bin/fm-standin.sh expired` exits `0` or `supervision-host: standin-expired` arrives), stop delegating new decisions to stand-in scouts and hold them for the captain instead.
  Continue routine supervision (plus `spawn-gate` deferral of new non-scout spawns when `end_behavior` is `pause_new_dispatch`), and exit automatically on the captain's next message.

## Bounded read-only stand-in review protocol

When a decision would normally escalate to the captain while `state/.standin` is active and not expired:

1. **Classify against policy and the hard floor.**
   Check whether the decision belongs to one of `effective_delegable_classes` in `state/.standin` (`fm_standin_class_allowed`) and stays clear of the never-delegable floor.
   Never delegate destructive actions, irreversible actions, security-sensitive waivers or boundary changes, red-CI or missing-check or no-pipeline or async merges, `--force` teardown, local-only landing, releasing pre-existing or `--security-destructive` captain holds, non-`yolo` merges, secondmate provisioning or retirement, or direct edits to `projects/`.
   Sending a security finding back to a worker to fix is ordinary remediation, not a waiver; only accepting or waiving a security risk is never-delegable.
   If the decision is not allowed, hits the never-delegable floor, or has already reached `max_standin_rounds_per_decision`, do not spawn a stand-in: hold the task via `bin/fm-captain-hold.sh hold` (with `--security-destructive` where applicable) and record `ESCALATED_BY_POLICY` via `bin/fm-standin.sh record-verdict`.
2. **Resolve the stand-in profile.**
   Run `bin/fm-standin.sh resolve-profile` to read the candidate array from `config/crew-dispatch.json`, then choose a concrete profile using `quota-array-dispatch` and `bin/fm-dispatch-resolve.sh`.
3. **Scaffold and spawn a bounded read-only scout.**
   File a queued backlog item when the transition gate applies, scaffold with `bin/fm-brief.sh <standin-id> <repo> --scout`, and fill `## Captain's intent` with the originating task's intent plus the single question to settle.
   Fill `## Firstmate spec` with the read-only constraint (no code edits, no pushes, no PRs), exact evidence pointers, and the required YAML verdict block at the top of `data/<standin-id>/report.md`:
   - `verdict`: `APPROVE | FIX | REJECT | ESCALATE`
   - `confidence`: `high | medium | low`
   - `rationale`: 2 to 4 plain sentences
   - `action_instructions`: concrete instructions for main or the worker, or `none`
   - `evidence`: list of `file:line`, command, or URL pointers
   Instruct the scout to return `verdict: ESCALATE` if uncertain, if scope materially expands accepted intent, or if any security, destructive, or irreversible risk appears.
   Spawn with `bin/fm-spawn.sh <standin-id> <repo> --scout --standin-scout ...`, which admits 1 reserved stand-in scout above the builder cap when `reserve_standin_slot` is `true`.
4. **Enforce the timeout bound.**
   If the stand-in scout wedges, fails, or exceeds `standin_timeout_seconds`, stop it via `bin/fm-control.sh <standin-id> exit`, record `ESCALATE` in the ledger, hold the originating task via `bin/fm-captain-hold.sh hold`, attest `bin/fm-captain-hold.sh complete <standin-id> --none`, and tear down the scratch scout cleanly.
5. **Apply the verdict and update the morning ledger.**
   When the stand-in scout reports `done:`, read `data/<standin-id>/report.md`.
   If `verdict` is `APPROVE`, `FIX`, or `REJECT` and stays clear of the never-delegable floor, apply it through existing guarded plumbing (`bin/fm-deliver.sh <task> respond` for pool-built gates, `bin/fm-send.sh <task> --resolve-key <key>` for worker-owned runs or questions, or `bin/fm-pr-merge.sh` once a `+yolo` PR is green).
   If `verdict` is `ESCALATE`, missing, or malformed, hold the originating task via `bin/fm-captain-hold.sh hold`.
   Record one row via `bin/fm-standin.sh record-verdict`, attest `bin/fm-captain-hold.sh complete <standin-id> --none` for the scout itself, and clean up the scratch scout via ordinary `bin/fm-teardown.sh <standin-id>`.

## Context growth and crash recovery

- Pair `/standin` homes with `config/warm-compact`, `config/supervision-handoff-ack`, and `config/stow-guard` so long unattended runs stay bounded.
- When `bin/fm-stow-guard.sh` requests `/stow`, run `/stow` autonomously without modifying `state/.standin` or `state/standin-sessions/`.
- After any compaction or `/stow`, run `bin/fm-standin.sh context` to reload active overrides, delegable classes, open stand-in scouts, and ledger count.
- On restart, if `bin/fm-session-start.sh` reports `STANDIN: active`, load this skill, run `bin/fm-standin.sh context`, reconcile any in-flight `standin_scout=1` tasks, drain wakes, and resume leading.
- If `bin/fm-session-start.sh` reports `STANDIN: expired`, run `bin/fm-standin.sh exit` and present the morning ledger to the captain.

## Exiting: `/standin off`, `"I'm back"`, or expired return

1. Run `bin/fm-standin.sh exit`, which renders `data/standin-ledger-<YYYY-MM-DD>-<session-id>.md` and archives `state/.standin` to `state/standin-sessions/<session-id>.standin`.
2. Relay the morning ledger summary in `AGENTS.md` section 9 language: decisions settled by the stand-in, items held for the captain, landed PRs with full URLs, and any open blockers or failures.

## Evidence status

Measured: `tests/fm-standin-guards.test.sh` exercises `--captain-present` release of pre-existing holds in a live captain turn and refusal on wake turns, `/standin` prompts, stale prompts, crewmates, branch turns, `--security-destructive` holds, missing mirrors, disabled mirror writers, and missing `--release`.
Unproven: live-home Claude hook mirror timing across real `/standin` chat sessions beyond the deterministic test harness.
