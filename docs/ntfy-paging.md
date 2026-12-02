# ntfy Phone Paging (`config/ntfy`)

Firstmate supports opt-in, default-off outbound phone paging through [ntfy](https://docs.ntfy.sh/).
When configured, Firstmate sends short, plain-English push notifications to your phone for captain-level events without requiring any new daemon or inbound network port.
Unconfigured homes pay one file check and never fork the notifier.

## What triggers a page

Only captain-level events page your phone:

- **Supervisor stalled (`wedge_alarm`, priority 5):** Away-mode supervision wedge alarm, or a secondmate wake-loop or auto-relaunch failure.
- **Task stuck (`wedge_alarm`, priority 4):** A permanently wedged worker task, paged in plain words under its project name.
  It pages at priority 4, so during quiet hours it joins the morning summary instead of breaking through.
- **Security or destructive approval (`security_destructive`, priority 5):** Captain hold explicitly flagged with `--security-destructive` (or `[security-destructive]` reason marker).
  The flag only classifies the page; it records nothing extra on the hold.
- **Login needed (`credential_needed`, priority 4):** Startup network check reporting `NEEDS_GH_AUTH`.
- **Decision needed (`decision_needed`, priority 3, or 4 while `/afk`):** Captain holds, overdue open decisions, and supervision-branch captain verdicts.
- **Review ready (`review_ready`, priority 3):** Pull requests ready for review (`yolo=off`).
- **Waiting summary (`away_waiting`, priority 2):** Batched digest of non-urgent items after `batch_secs` or at the end of quiet hours.

Raw worker status lines (`failed:`, `blocked:`, `needs-decision:`, `done:`) and routine `stale:` wakes do not page directly.
Repeat pages are suppressed by identity: the PR-ready and captain-verdict hooks share one `pr:<hash>` key, and an overdue reminder carries its decision's opening time, so the watcher's backoff reminders for the same decision do not page again.
Approvals, merges, and hold releases stay in your Firstmate session.

## Setup (about 5 minutes)

1. Generate a 128-bit random topic and create `config/ntfy` with `0600` permissions in your Firstmate home:

```bash
TOPIC="fm-$(openssl rand -hex 16)"
echo "Copy this topic to your phone (keep it private): $TOPIC"

umask 077
cat > config/ntfy <<EOF
server=https://ntfy.sh
topic=$TOPIC
enabled=true
label=FM
posture_policy=away_and_urgent
redact_mode=standard
batch_secs=300
rate_max_per_hour=12
rate_max_per_day=80
quiet_hours=22:00-07:00
quiet_allow_high=false
EOF
chmod 600 config/ntfy
```

2. Optional: if you use a paid `ntfy.sh` account or a self-hosted server with access control, put your token (`tk_...` or `Basic ...`) in `config/ntfy-token` with `chmod 600`.
3. Install the **ntfy** app on iOS (App Store) or Android (Google Play / F-Droid).
4. In the ntfy app, tap `+` and subscribe to the exact `fm-...` topic string.
5. Optional Do Not Disturb (DND) override for priority 5 urgent alerts:
   - **iOS:** Open Settings -> Focus -> Do Not Disturb -> Apps and add **ntfy** (or enable Time Sensitive notifications in Settings -> Notifications -> ntfy).
   - **Android:** Open Settings -> Apps -> ntfy -> Notifications -> Max priority channel and enable Override Do Not Disturb (also disable battery optimization for ntfy).
6. Verify setup from your Firstmate home:

```bash
bin/fm-notify.sh doctor
bin/fm-notify.sh test
```

You should see `OK`, `sent (HTTP 200)`, and `[FM] Test notification` on your phone.
Run `bin/fm-notify.sh test --priority 5` to verify urgent DND behavior if you enabled it.

## Posture, quiet hours, and privacy

- **`posture_policy=away_and_urgent` (default):** Priority 4 and 5 events page anytime; priority 3 events (`review_ready`, routine `decision_needed`) page only while `/afk` is active.
  Other options are `always` (all classes anytime) and `away_only` (suppress all paging while present or in `/quiet`).
- **`quiet_hours=22:00-07:00` and `quiet_allow_high=false`:** Only priority 5 pages break through quiet hours; everything lower, including the priority 4 stuck-task page, queues and arrives in one summary after quiet hours end.
  Set `quiet_allow_high=true` to let priority 4 through, and `tz` (for example `America/New_York`) to read the window in that zone instead of the host's local time.
- **`rate_max_per_hour=12` and `rate_max_per_day=80`:** Cap pages below priority 5 per hour and per day; an alert still goes out unless 200 pages went out in the last day.
  A page over the cap is dropped, and at most one `Paging throttled` notice an hour says so.
- **`immediate_review=true`:** Pages `review_ready` as soon as it arrives instead of holding it for the batch digest; the default `false` batches it with the rest.
- **`redact_mode=standard` (default):** Sends the project name, a scrubbed one-line summary (capped at 512 bytes), and the canonical PR URL.
  Set `redact_mode=strict` on client-isolated homes to send only the generic event class and home label with no project names or URLs.
- **Secondmates:** a secondmate home does not inherit this paging config; [`configuration.md`](configuration.md#paging-notifications-configntfy) owns that inheritance rule.

## Security notes

Public `ntfy.sh` uses capability-URL security for unauthenticated topics: anyone who learns the topic string can read cached messages or spoof notifications.
Keep `config/ntfy` and `config/ntfy-token` at mode `0600` (group/world-readable files are refused).
Never share your topic string, and rotate it immediately in `config/ntfy` and your phone app if you ever suspect exposure.

## CLI reference

Run `bin/fm-notify.sh` without arguments for usage and environment overrides (`FM_NTFY_DISABLED=1`, `FM_NTFY_DRY_RUN=1`).
See [`examples/ntfy`](examples/ntfy) for a copyable config template and [`configuration.md`](configuration.md#paging-notifications-configntfy) for key details.
