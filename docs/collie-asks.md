# Collie decision cards

Collie decision cards post non-security explicit-choice captain holds to Collie's program-ask API and route selected answers back into `bin/fm-captain-hold.sh answers`.
Collie stays inactive by default until `config/collie-token` (`0600`) is minted after binding Collie to loopback or tailnet.

## Safety boundaries

- Holds carrying `--security-destructive` (or a `[security-destructive]` reason marker) or missing 2 to 5 explicit `--choice <id>=<mode>:<label>` entries never post a Collie card; `bin/fm-captain-hold.sh choices` lists no choices for a security-destructive hold, so a card answer can never map onto one.
- Each choice declares an explicit close mode (`done` for decision-only calls, `release` for work-item approvals).
- Away mode refuses `release` choices through `bin/fm-captain-hold.sh`'s `release_attended` check.
- Re-holding a task with a new hold-set timestamp, or re-holding it as no longer card-eligible (security-destructive or without valid choices), retires the previous ask and removes its row from `state/procevent/collie-asks.tsv`.
- A tracked ask's row is removed only after its captured answer is fed (`answers`/`reconciles`), or with a warning when Collie answers HTTP 404 or 410 for it.

## Setup and binding

1. Bind Collie to loopback or tailnet before minting `config/collie-token` with mode `0600` (and optional `config/collie-url`, defaulting to `http://127.0.0.1:8787`).
2. Bind the source once per home with `bin/fm-captain-hold.sh bind collie-asks`.
3. Arm the polling adapter with `bin/fm-procevent-collie.sh arm`; arming refuses while `collie-asks` is unbound.
