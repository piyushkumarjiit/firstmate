# ntfy paging live validation (fm/fm-ntfy-build @ 66feeeaf)

## How it was driven

- **Product under test:** `bin/fm-notify.sh` / `bin/fm-notify-lib.sh` plus the real
  lifecycle entry points that call them: `bin/fm-captain-hold.sh` (`hold`),
  `bin/fm-wake-lib.sh` (`fm_wake_append`, the path `fm-watch` uses),
  `bin/fm-supervise-daemon.sh` (`wedge_alarm_notify`, Hook E), and
  `bin/fm-afk-contract.sh` (`/afk` posture).
- **Transport:** real `curl` publishing to a disposable loopback ntfy.sh publish-API
  emulator (`POST /<topic>` with `Title`, `Priority`, `Tags`, `Click`,
  `Authorization`; JSON body). Every page in the logs below is an HTTP request the
  product actually sent; the emulator recorded the exact headers and body.
- **Isolation:** a throwaway `FM_HOME` (`/tmp/fm-ntfy-lab.*`) with its own
  `config/ntfy` (0600), `state/`, `data/`, and synthetic task metas. Nothing read or
  wrote the operator's real fleet home or credentials. The lab was removed after the
  runs.
- `FM_NTFY_SYNC=1` was used so each hook delivers inside the run the evidence was
  captured from (the documented synchronous seam); `FM_NTFY_RETRY_BACKOFF_SECS="0 0"`
  was used only for the failure-path scenario to avoid real backoff sleeps.

## Scenarios and where the evidence is

| Log | Scenario | Result |
| --- | --- | --- |
| `s1-captain-hold-away.log` | Real `fm-captain-hold.sh hold` while `/afk` pages P4 "Decision needed: <project>", plain body, secrets scrubbed | pass |
| `s2-raw-worker-wakes-suppressed.log` | `failed:`/`blocked:`/`needs-decision:`/`done:` signal wakes plus routine `stale:`, heartbeat and inbox checks page nothing | pass |
| `s3-priority5-explicit-signal.log` | delete/drop/prod/force free text stays P4; `--security-destructive` is P5; away wedge alarm is P5 with fixed plain wording | pass |
| `s4-one-page-per-decision.log` | one PR across Hook C + Hook D pages once (both orders); distinct verdicts each page; repeat occurrences/overdue reminders stay quiet; new opening pages | pass |
| `s5-quiet-hours-morning-summary.log` | quiet hours queue routine P4/P3, P5 breaks through, ending quiet hours flushes one plain P2 digest naming projects (no ids/keys/ages) | pass |
| `s6-flush-rate-budget.log` | locally rate-limited flush keeps queued rows; admitted flush drops rows even on HTTP 500 and spends exactly one rate slot, no retry storm | pass |
| `s7-wake-path-captain-events.log` | `NEEDS_GH_AUTH` P4, stalled secondmate P5, failed auto-relaunch P5, permanently-wedged window mapped to its project at P4 | pass |
| `s8-opt-in-strict-posture.log` | unconfigured home pages nothing, kill switch works, strict mode hides project/URL, present suppresses P3 while real `/afk` enables it | pass |
| `s9-token-auth-permissions.log` | token sent as `Authorization: Bearer`, world-readable token refused, audit log free of topic/token | pass |

Baseline targeted suites that also ran: `tests/fm-notify.test.sh`,
`tests/fm-watch-open-decisions.test.sh`, `tests/fm-afk-contract.test.sh` (all
`FM_TEST_COMPLETE`, exit 0). `tests/fm-captain-hold-lifecycle.test.sh` is a large
unrelated lifecycle suite that exceeded its time cap in this environment and was not
used as evidence; the ntfy integration inside `fm-captain-hold.sh` was instead driven
live through the real CLI in scenarios 1, 3 and 8.

No UI surface exists for this change, so no screenshot artifact is possible: the
end-user surface is the push payload, captured verbatim in the emulator records.
