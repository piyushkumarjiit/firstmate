# Round 3 live validation: >10m background long-command rule

Commit under test: 64c48b33eeb7f24089fada8d55f46e690a7fddfb (plus the round-2
pool-builder fix, which is in this commit: the lean `--pool-build` brief now
carries the >10m rule and lists `paused` in its states).

All scenarios were driven in disposable labs minted with
`bin/fm-lab-home.sh create`, with throwaway git worktrees under /tmp. No real
fleet home, operator tmux server, or credential store was touched.

## S1 - pool builder (real agy worker) backgrounds a 15m local check

1. `FM_HOME=<lab> bin/fm-brief.sh pool-live demo --mode no-mistakes --pool-build`
   generated `round3-pool-builder-brief.md`; `{TASK}`/`{FIRSTMATE_SPEC}` were
   filled with: add NOTES.md, run the 15-minute local `make check` before commit.
2. The real account-pool CLI (`agy -p <brief> --dangerously-skip-permissions
   --output-format stream-json`) ran in the throwaway worktree.

Observed (`round3-worker-status-lines.txt`, `pool-live-agy.stream.jsonl`,
`round3-background-check-markers.txt`):
- `make check` launched with `run_in_background` (`STARTED` marker 22:04:22Z);
- status line `paused [at=...]: make check running ... until 2026-12-01T04:20Z`;
- final response says "Ending turn while `make check` completes"; `stop_reason` SUCCESS;
- the foreground agent turn was 58.7s, while `check.finished` appeared at 22:19Z,
  i.e. the 15m check kept running independently after the turn ended.

## S2 - default no-mistakes ship worker (real Claude Code) backgrounds a 15m suite

Real `claude -p <ship brief> --dangerously-skip-permissions --output-format
stream-json --verbose` in a throwaway worktree. The brief is
`round3-ship-brief.md`, transcript `ship-live-claude.stream.jsonl`.

Observed: Bash tool call with `"run_in_background": true`, `check.started`
marker, status line `paused ... until 2026-12-01T04:26Z`, final result
`stop_reason: end_turn` at 15.5s. (The outer `timeout` returns 124 because
Claude Code keeps the print-mode process attached to its background task; the
stream's result event is the turn end, and no foreground wait ran.)

## S3 - config/wait-no-turns home backgrounds a >10m suite (adversarial)

With `config/wait-no-turns` present, generated `round3-wait-no-turns-brief.md`
contains the bounded `# Waiting` section ("waits short enough to hold in the
foreground, under about 10 minutes"; "A pipeline run or validation round
expected to run longer than about 10 minutes is not held here: run it in the
background"). A real Claude worker with the same 15m `make check` task:
`run_in_background: true`, `paused ... until 2026-12-01T04:32Z`,
`stop_reason: end_turn`, no foreground `until`/sleep loop
(`wnt-live-claude.stream.jsonl`, `round3-worker-status-lines.txt`).

## S4 - scout worker (real Claude Code) backgrounds a 15m index

Real Claude worker with `round3-scout-brief.md`, task asks for a report after a
15m `make index`. Observed `run_in_background: true`, `paused ... until
2026-12-01T04:38Z`, `stop_reason: end_turn` (`scout-live-claude.stream.jsonl`).

## S5 - firstmate rechecks at the declared time (real watcher + real tmux)

A private tmux server was created with `TMUX_TMPDIR=<lab>/tmux` (plain default
socket inside the lab), window `watchlive:fm-held` holding an idle prompt. The
status file declared `paused: ... until 2026-12-01T04:29:48Z`. The real
`bin/fm-watch.sh` ran with `FM_PAUSE_RESURFACE_SECS=9999`.

Observed (`watcher-until-live.out`, `.watch-triage.log`, `.wake-queue`):
- absorbed at 04:29:39Z ("declared time not reached"), 04:29:43Z ("5s from now"),
  04:29:47Z ("1s from now");
- exited with a wake after the declared time (04:29:54Z):
  `stale: watchlive:fm-held (paused 29s, awaiting external - the declared
  clearing time has passed, rechecked on a long cadence not a wedge; confirm the
  wait cleared)`.

## Targeted regression

`tests/fm-brief.test.sh` (the brief generator's own suite, including the lean
`--pool-build` checks and the >10m rule across wait-no-turns variants) passed:
47 ok, rc=0 (`fm-brief-test-final.log`).
