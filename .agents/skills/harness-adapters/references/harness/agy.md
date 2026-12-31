# Antigravity CLI

Antigravity's `agy` TUI, verified end to end with agy 1.2.0+ on Linux through the Herdr backend; on macOS only the agy 1.5.20 process name `antigravity` was observed.
Verified as a full Firstmate harness (Primary, Secondmate, and Crewmate/Scout).
`../../../../../docs/verification/agy.md` owns how every fact below was established and what is still unproven.

## Operating facts

| Fact | Value |
|---|---|
| Binary | Absolute `agy` from `PATH`, refused if absent; the live process name is `agy` (agy 1.2.0 on Linux) or `antigravity` (agy 1.5.20 from Homebrew on macOS). |
| Launch | `agy --prompt-interactive "<brief>" --model <id> --effort <level> --dangerously-skip-permissions`, with the resolved absolute binary; the brief auto-submits with no extra Enter. The spawn pre-registers the worktree in agy's trust store first, then waits for a busy turn (answering the folder-trust dialog if it renders anyway) before reporting success. |
| Busy state | No hook or plugin writer, so nothing is armed and no record is seeded; on Herdr the native `working` status classifies busy, and everywhere else the `agy-regex` rendered-tail fallback in `../../../../../bin/fm-busy-lib.sh` does. |
| Rendered tail | Busy status row carries `esc to cancel` on the left; the idle row shows `? for shortcuts` instead. A live background task also reads busy: a `● [HH:MM:SS] ... running` row above the bottom rule or a `<N> task(s) · /tasks` footer with N >= 1. The `Generating...` word beside the braille spinner is free-floating output and is not a signal. |
| Turn end | No turn-end hook or notification touch exists; completion arrives through the worker status protocol and, on Herdr, the native return to `idle`. |
| Exit | `/quit`, one Enter; the process exits. Exit and relaunch are supported once firstmate re-verifies live. |
| Interrupt | Single `Escape`, which prints the Interrupted row and leaves an idle composer with no repollution, so no clear key follows. |
| Skill | No verified slash-skill form; use natural language. |
| Autonomy | `--dangerously-skip-permissions` auto-approves tool calls for the run. |
| Marker | None; a live TUI carries no `AGY_*` or `ANTIGRAVITY_*` variable. |
| Resume | `--continue` and `--conversation` exist but carry no verified pane-resume contract; use deterministic relaunch. |
| Model | `--model <id>` with the bare catalog id from `agy models` (for example `gemini-3.8-flash-high`); on plain `agy`, `bin/fm-spawn.sh` refuses a requested id a reachable listing omits and launches unvalidated with a notice if unreachable, while on the pool launcher it checks cached per-account catalogs read-only (`--check-model` or `--check-account`) with no live query, refusing when a fresh catalog omits the id and allowing with a notice when the catalog is missing or stale. |
| Effort | `--effort low\|medium\|high`; `xhigh` and `max` stay in task metadata under the record-and-omit contract. |
| Composer | An agy-scoped empty-composer recognition reads the idle screen (horizontal rule, bare `>` row, horizontal rule, footer with `? for shortcuts` or model name and NOT `esc to cancel`) as `empty`; typed text and queued doorbells read `pending`. Without agy scope, the dead-shell rule preserves `unknown`. |

## Trust, and where the decision persists

Every task worktree is a path agy has never seen, so an unregistered launch stops on `Do you trust the contents of this project?` with the safe choice `Yes, I trust this folder` preselected, and an unanswered dialog sends the turn into agy's scratch directory instead of the worktree.
There is no launch flag that suppresses the dialog, but agy honours a `trustedWorkspaces` entry in the captain's own `~/.gemini/antigravity-cli/settings.json` written ahead of launch (verified live), so `../../../../../bin/fm-spawn.sh` pre-registers the worktree through `../../../../../bin/fm-agy-trust.sh` before launch, the claude shape: the helper refuses anything but a linked worktree of the spawning project, records both the logical pane path and its resolved form because agy compares the logical cwd, and preserves every other key in the store.
The post-launch readiness gate is the backstop: it answers a dialog that renders anyway with a single Enter, then requires a busy verdict (Herdr's native `working` status or the pinned `esc to cancel` row) before the spawn reports success, and on a path that was not pre-registered it never counts a busy verdict as ready until the dialog has been answered, because Herdr's native verdict can precede the dialog.
A pane whose brief cannot be confirmed to run in the worktree fails the spawn, records the failure in the task status, persists the redacted last 40 pane lines and `fm_busy_classify` verdict to `data/<task-id>/agy-start-failure.log` (`0600`), and closes the endpoint.
Never steer into a pane still showing the dialog; a spawn that reported success has already cleared it.

## Credential precondition

A verified agy worker ran under a signed-in Google account with no key export and no dialog.
The unauthenticated failure mode was not observed, so treat any auth prompt or refusal as a credential blocker under `../../../../../AGENTS.md` section 9, fix the environment, and retire the endpoint rather than typing into it.

## Detection

Detected by ancestry alone: `../../../../../bin/fm-harness.sh` matches the anchored process names `agy` and `antigravity`, never `*agy*` or `*antigravity*`.
No environment marker is promoted: `AGENT=1` observed on a live TUI is an inherited launcher value, not an agy identity, and agy does not clear an inherited `CLAUDECODE` - but a structural agy ancestor now outranks that retained marker, which `../../../../../bin/fm-harness.sh` decides without depending on the spawn's own launch-boundary marker clearing.
agy is included in the session-lock name vocabulary in `../../../../../bin/fm-session-lock-lib.sh`, allowing an agy session to hold a home session lock.

## Worker busy state and turn end

`../../../../../bin/fm-spawn.sh` arms no busy generation for agy and writes no sidecar, exactly because no writer could ever clear a seeded record.
`fm_busy_agy_tail_busy` matches the pinned `esc to cancel` status row or a live background-task indicator, hardcoded with no environment override, and `fm_busy_classify` reports `unknown agy-regex` rather than idle when all are absent, because a long turn can scroll the marker out of the captured tail.
Because the pane never reads idle, `../../../../../bin/fm-crew-state.sh` judges a `mode=local-only` agy ship's `done:` through the guarded named-head gate without an opt-in; see `../../../../../docs/configuration.md` "Codex done head latch".
Teardown removes nothing agy-specific because the spawn leaves nothing behind.

## Primary and secondmate integration

Antigravity CLI loads `<workspace>/.agents/hooks.json` for hook lifecycle events, running each command from `.agents/` itself.
agy 1.4.9 reads every top-level key as a named hook spec (firstmate ships one, `firstmate`), with flat `SessionStart` and `Stop` handler lists and `PreToolUse` grouped under `matcher` and `hooks`; any other top-level key, such as a `version` field, silently disables the whole file (verified live).
A PreToolUse handler that prints nothing allows the call, while a printed object without a `decision` denies it, so the seatbelts print only on deny.
SessionStart executes `bin/fm-sessionstart-agy.sh` to inject the session-start digest into model context.
PreToolUse invokes `bin/fm-arm-pretool-check.sh --agy`, `bin/fm-cd-pretool-check.sh --agy`, `bin/fm-docker-pretool-check.sh --agy`, and `bin/fm-subagent-pretool-check.sh --agy`.
Stop executes `bin/fm-turnend-guard-agy.sh`, which parks on a home-scoped watcher cycle through `bin/fm-watch-arm.sh` (or `bin/fm-supervision-host.sh park` on a home that runs the host) under the registered 28800s hook timeout and delivers actionable wake output; only an optional `FM_AGY_PARK_TIMEOUT` bound re-arms via `{"decision":"continue","reason":"..."}` with `[supervision-park]`, and `FM_AGY_TURNEND_LOOP_CEILING` (default 180) bounds hook-driven turns.
A bounded 3-block repair nag is enforced via `bin/fm-turnend-guard.sh --agy` before failing open with `{}`.
See `../../../../../docs/supervision-protocols/agy.md` for the complete supervision protocol (including the default synchronous park and opt-in background wake channel).

## Account pool quota

Account selection reads pool quota first from the local FQD snapshot (a read-only `GET /api/quota`; selection never posts to FQD), which carries no provider-ban risk; `bin/fm-agy-pool.sh`'s header owns the `FM_AGY_QUOTA_SOURCE`, `FM_AGY_FQD_MAX_AGE`, and `FM_AGY_FQD_*` settings.
When `FM_AGY_FQD_MAX_AGE` is set (default `0` opt-in; recommended `300` seconds), readings older than that age, or of unknown age, are treated as missing so the 15% quota floor holds if FQD's reporter stops refreshing.
An account FQD marks non-operational, errored, held, or cooling down is skipped without being recorded as exhausted, including after a fall back to live checks.
A quota exit, or an interactive or signal-stopped run whose log tail shows agy's `Individual quota reached` line, marks the account exhausted until the parsed reset (else the `FM_AGY_WINDOW_SEC` fallback) and reports only the matching lines to FQD.
Worker output from any other failed, interrupted, or interactive run (catalog-drift exits excepted), and the stderr of a failed live query that shows a Google verification refusal, are reported to FQD through the installed reporter's `--report-error` entry point so the dashboard can show the account's state.
When FQD is unreachable, lists none of the pool's accounts, or leaves a needed account with neither an FQD nor a cached reading, selection falls back to paced live checks and the launch pane prints `Waiting for account selection (FQD fallback, paced live quota checks)`; the same marker appears after waiting `FM_AGY_LOCK_MARKER_WAIT` seconds (default 10) on the host-wide selection lock.
While that marker shows, `bin/fm-spawn.sh` extends its 120s start wait (`FM_AGY_READY_TIMEOUT`) to `FM_AGY_SELECT_TIMEOUT` (default 900s), and a pool `ERROR:` line fails the spawn immediately.
Live pool quota is read only via `bin/agy-pool/agy --usage <account>`; never call Google endpoints or other workarounds.
Per-account model availability and pool state live under `FM_AGY_STATE_DIR` (operator-only `/var/lib/firstmate/agy-pool` mode `0755` with `0644` state files when provisioned, else `/tmp/fm-agy-pool`), with `<account>.models.json` cached for `FM_AGY_MODELS_TTL` (default 24h) and refreshed one account at a time via `agy models`; legacy `/etc/firstmate/gpro-models.conf` is ignored.
An `invalid model selection ... not recognized` failure records a per-(account, model) cooldown in `<account>.drift.json` for `FM_AGY_DRIFT_COOLDOWN_SEC` seconds (default 7200) without mutating `<account>.models.json`, filters drifted pairs after model-support resolution on both FQD and live-catalog paths, and rotates once with stdin replay for non-interactive unpinned calls.
A pool-routed spawn that fails to start after an account was selected records a start failure against that account (`--record-start-failure`), and repeated failures put it in a start cooldown that selection skips (the [`bin/fm-agy-pool.sh`](../../../../../bin/fm-agy-pool.sh) header owns the `FM_AGY_START_*` thresholds).
`bin/agy-pool/agy --mark-exhausted <account> --verification` holds a verification-blocked account out of rotation past the quota window until a live `/usage` check answers above the floor or `--clear-exhausted <account>` lifts it, which also clears any start cooldown.
An account whose catalog lists any Neon model is reserved; non-Neon models (Flash, Hydrogen, and others) prefer non-reserved accounts and fall back to reserved accounts only when no non-reserved account can serve, while Neon routes only to accounts whose catalog lists it, apart from the already-running reuse below.
A launch fills idle accounts up to the model family's account limit, then reuses a running account that still has a free agent slot after one start quota reading (FQD, else live) on that same account ([pool setup](../../../../../docs/agy-pool-setup.md)).
Idle accounts outrank running ones: the sticky last-active account leads the idle ones, then candidates follow their newest FQD or recorded quota reading for that model's usage group (`Gemini Models` or `Claude and GPT models`), and accounts at or below the quota floor (`FM_AGY_MIN_PCT`, default 15%) are skipped until their reset.
A reading at or below the floor removes it from reuse: another eligible account may still be chosen, and a launch left with none exits 75.
A catalog that cannot be refreshed there counts as uncertainty rather than refusal, so that reuse can precede catalog confirmation.
All live `agy models` and `agy -p /usage` calls serialize under one machine-wide flock with a minimum cross-account gap (`FM_AGY_PACING_SEC`, default 60s; same-account calls are not gapped); the lock and pacing files live in FQD's `FQD_AGY_STATE_DIR` from `/etc/fqd/agy-lock.conf` (`FM_AGY_FQD_LOCK_CONF`), else in `FM_AGY_STATE_DIR`, and a lock wait past `FM_AGY_LIVE_LOCK_WAIT` (default 30s) skips the remaining live queries of that selection attempt ([`bin/fm-agy-pool.sh`](../../../../../bin/fm-agy-pool.sh) owns the fallback rules).
At launch (`usage_check`, which also records FQD-sourced readings with a `source` field) and, only when selection fell back to live checks, at task end (`quota_end`), group readings (weekly and five-hour pct and reset) are appended to `FM_AGY_USAGE_LOG`; while FQD is active no `quota_end` record is written.
Pool launches pass `queuedMessages=send-immediately` so steering doorbells land after the current step.
On a home whose pool config (`POOL_CONF`, default `/etc/firstmate/gpro-pool.conf`) lists at least one account, an `agy` `no-mistakes` ship launches through `bin/agy-pool/agy` and its brief must be scaffolded with `fm-brief.sh --pool-build`; `bin/fm-spawn.sh` refuses either mismatch.
`local-only` ships and scouts launch through the same launcher with their ordinary brief, while `direct-PR` ship spawns are refused on the pool because pool accounts hold no GitHub credential; a raw launch command keeps its own command line, and a secondmate is not routed through the pool, keeps the plain binary, and refuses `--account`.
`--account <pool account>` names the account for an agy task: `bin/fm-spawn.sh` validates it read-only with `bin/agy-pool/agy --check-account`, refuses rather than falling back, records `account=`, passes `FM_AGY_USER`, and a relaunch reuses it unless a new `--account` moves it.
A relaunch never moves silently: when the recorded account is exhausted or cannot serve a switched `--model`, it refuses, and `fm-control.sh <task> relaunch --account <other>` is the recovery.
Pool-routed tasks spend pool quota rather than the operator's own agy sign-in, and their commits carry the operator's git identity copied during provisioning (the optional `config/agy-pool-git-identity` override, its format, and its refusal rules are owned by `../../../../../docs/configuration.md` "Agy pool git identity").
