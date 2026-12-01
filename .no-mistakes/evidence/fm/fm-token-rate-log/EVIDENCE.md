# Live validation - token-rate, progress, and repetition logging (log-only)

All drives ran against disposable, marked lab homes created with `bin/fm-lab-home.sh create`
(`/tmp/fm-lab.*`), with isolated transcript/session roots, and were torn down in the same turn.
No operator home, credentials, or default tmux/Herdr session was touched.

| Scenario | Artifact |
| --- | --- |
| Real `bin/fm-watch.sh` loop samples a live task on cadence and records rate + progress | `watch-integration.log` |
| Real Claude Code transcripts: usage matched to an independent unique-message oracle, duplicate per-content-block lines counted once | `claude-real-transcript-dedupe.log` |
| Repeated identical commands/errors flagged at the limit; one below the limit not flagged; unmeasured harness records nulls (never 0) | `repetition-and-unmeasured.log` |
| Adversarial: task burns 60M+ tokens/10s with zero progress - logged only, no wake, no escalation, worker process survives | `token-burn-log-only-guard.log` |
| 32 MiB log cap rotates to `token-rate.jsonl.1`; `logging:false` stops sampling | `rotation-and-logging-off.log` |

Reproduction commands per artifact are embedded in each log.
