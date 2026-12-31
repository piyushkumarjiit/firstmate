# docker-guard PreToolUse seatbelt

This document is the authoritative human-readable contract for the docker-guard PreToolUse seatbelt.
`bin/fm-docker-command-policy.mjs` is the single decision owner.
`bin/fm-docker-pretool-check.sh` is the stable harness transport and output renderer.
The tracked harness adapters forward command text without classifying it.

It reuses the cross-harness hook machinery of the primary-session PreToolUse guards, but unlike them it also stays active in task workers. Its siblings are the watcher-arm seatbelt (`bin/fm-arm-pretool-check.sh`, `docs/arm-pretool-check.md`), the cd-guard (`bin/fm-cd-pretool-check.sh`, `docs/cd-guard.md`), and the subagent guard (`bin/fm-subagent-pretool-check.sh`, `docs/subagent-guard.md`).

## Purpose and boundary

Docker cleanup commands act on the whole machine or daemon unless explicitly scoped.
A careless `docker system prune -af`, `docker volume rm`, or `docker rm -f` run from an agent session can delete containers, volumes, images, or build cache that belong to unrelated work on the host.
The seatbelt denies those machine-wide cleanup shapes before they run, while allowing commands scoped to the agent's own compose project through `$COMPOSE_PROJECT_NAME`.

This guard is not a general Docker sandbox or an audit of every Docker command.
It classifies shell command positions only; it never evaluates, expands, sources, or executes any byte of the submitted command.
Its threat model is agent mistakes: an accidental `docker system prune` or forced removal of another project's container, not a deliberately obfuscated bypass.
The rule is deliberately narrow: reads (`docker ps`, `docker inspect`, `docker volume ls`), scoped compose lifecycle commands (`docker compose down -v`, `docker compose rm -f`), non-forced `docker rm`, and `docker volume prune` remain allowed.

## Block vs allow

The discriminator is whether the Docker command removes machine-wide resources or forced-removes a container outside the active compose project.

The guard **blocks**:

- `docker system prune` with any flags, including global options before the subcommand (`docker --context prod system prune`, `docker -H unix:///tmp/a.sock system prune`).
- `docker volume rm` and `docker volume remove`, with any operands or flags.
- `docker rm`, `docker container rm`, `docker remove`, and `docker container remove` when a force flag (`-f`, `--force`, or `--force=`/`-f=` with any value other than Docker's false spellings `0`, `f`, and `false` in any case) is present and any operand cannot be proven to belong to the active compose project.

The guard **allows**:

- `docker system` commands that are not `prune`, and all `docker volume` commands other than `rm` and `remove`, including `docker volume prune`, `docker volume ls`, and `docker volume create`.
- `docker rm` or `docker container rm` without a force flag, regardless of container name.
- `docker rm -f <name>` when every operand is provably owned by the active compose project and looks like a container name. Under `xargs`, stdin appends operands that cannot be proven owned, so any forced removal there is denied.
- Scoped compose lifecycle commands such as `docker compose -p demo down -v`, `docker compose down`, `docker compose up -d`, and `docker compose rm -f web`.
- The same commands appearing as data in echo, grep, git commit, or quoted arguments, or in a remote SSH command argument that the local shell does not execute.
- Dormant wrappers and nested shell positions that invoke the command as a child process are still classified and denied (`sudo docker system prune`, `env FOO=bar docker system prune`, `timeout 5 docker system prune`, `xargs`, `nice`, `stdbuf`, and `ionice` forms including their `sh -c` and `eval` payloads, `bash -c 'docker system prune'`, `eval '...'`, subshells, command substitutions, heredocs, `!`-negated pipelines, `if`/`for`/function bodies).

### Compose project ownership

The active project name comes only from the hook process environment's `COMPOSE_PROJECT_NAME`, which the session already carries.
A project name the command sets itself (a leading `COMPOSE_PROJECT_NAME=other` assignment, the `env` wrapper, `export`, `declare`, a bare assignment, or `unset`, at any nesting depth) never changes ownership.
When the command mentions `COMPOSE_PROJECT_NAME` in any way other than a `$COMPOSE_PROJECT_NAME` or `${COMPOSE_PROJECT_NAME}` reference, those references can no longer be trusted to expand to the session value, so an operand built from them is not proven owned.

A container operand is owned only when its resolved name equals the project name, or begins with `${project}-` or `${project}_`, and matches a container-name shape.
The policy resolves quoted and unquoted `${COMPOSE_PROJECT_NAME}` and `$COMPOSE_PROJECT_NAME` references inside the operand and removes surrounding quotes.
Any other expansion or substitution (`"$OTHER_NAME-web-1"`, `demo-*`, `$(...)`) cannot be proven owned, so a forced removal carrying it is denied.

Known gap: ownership is decided from the container name alone, without asking the Docker daemon.
When one project name is a hyphen or underscore prefix of another, the longer project's containers look owned: with project `app`, `docker rm -f app-2-db-1` (a container of project `app-2`) is allowed.
Choose compose project names that are not prefixes of each other.

If the command cannot be tokenized or classified (for example unsupported control-keyword syntax or deep recursion), the policy falls back to a raw-text scan of the command line for the same cleanup shapes, judged against the session `COMPOSE_PROJECT_NAME`.
A malformed or unparseable transport payload, on the other hand, fails open at the wrapper before the policy runs.

### Accepted non-goals

Consistent with the agent-mistake threat model, the guard deliberately does not chase every obfuscated bypass.
A cleanup command whose executable name is constructed through an indirect variable expansion the classifier cannot resolve is allowed rather than risking a false block.
If a genuinely ambiguous command shape is found that risks a false block, the guard is not extended by guesswork; the ambiguity is escalated and the guard stays precise rather than over-eager.

## Stable reason codes

Every deny carries one stable code in square brackets before its prose reason.

| Code | Meaning |
| --- | --- |
| `docker-system-prune` | `docker system prune` removes unused containers, images, networks, and build cache on the host. |
| `docker-volume-removal` | `docker volume rm` or `docker volume remove` deletes volumes that may hold another project's data. |
| `foreign-container-removal` | Forced `docker rm` or `docker container rm` names a container outside the active compose project. |
| `docker-cleanup-unclassifiable` | Reserved for a raw-text fallback match that could not be mapped to one of the concrete cleanup shapes. |

The reason directs the caller to remove only specific resources it created or to scope the command to its own compose project through `$COMPOSE_PROJECT_NAME`.

## Transport and fail-open behavior

`bin/fm-docker-pretool-check.sh` supports every harness-engine entry shape used by the tracked adapters, with pi-signed sharing Pi's shape:

- Claude sends stdin JSON at `.tool_input.command` and adds `--claude` to preserve Claude's stderr-only deny requirement.
- Codex sends stdin JSON at `.tool_input.command` without `--claude`.
- Grok sends stdin JSON at `.toolInput.command`.
- OpenCode sends the exact command string through `--command <exact string>`.
- Pi, pi-signed, and omp send the exact command string through `--command <exact string>`.
- Cursor sends stdin JSON at `.tool_input.command` and adds `--cursor`, which renders the deny as Cursor's own returned decision object.
- Antigravity (agy) sends stdin JSON carrying `.toolCall.args.CommandLine` or `.toolCall.args.command` and adds `--agy`, which renders Antigravity's own decision object.

Processing order is cheapest-first: a strict-superset prefilter, then the Node policy owner.
Task workers carrying `FM_TASK_ID` are guarded exactly like the primary session, because the cleanup this guard blocks harms every agent on the host.
The prefilter removes ordinary single quotes, double quotes, backslashes, carriage returns, and newlines before fast-allowing any command that carries no `docker` substring and no quoting-decoder marker (`$'` ANSI-C or `$"` locale), so quoted or escaped command-word fragments delegate to the policy while most commands never pay for the Node process.
The quoting-decoder marker set is coupled to the classifier's decoder set in `bin/fm-arm-command-policy.mjs`: adding any new quote or expansion form the classifier decodes requires extending the prefilter marker set in the same change, or it stops being a strict superset.

Empty stdin, unparseable JSON, missing `jq` on the stdin path, missing Node, a missing policy owner, or an invalid policy response all fail open with exit 0 and no output.
A broken hook must never deny every shell tool call.

## Output contract

- Allow and fail-open returns exit 0 with both streams empty.
- Deny returns exit 2 and writes `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"[code] reason"}` to stderr.
- Default deny mode also writes `{"decision":"deny","reason":"[code] reason"}` to stdout for Grok.
- `--claude` suppresses stdout completely because Claude ignores a PreToolUse deny when stdout is nonempty.
- `--grok` is not a separate flag: the default deny mode emits the Grok decision object.
- `--cursor` returns exit 0 and writes `{"permission":"deny","user_message":"[code] reason"}` to stdout with empty stderr.
- `--agy` returns exit 0 and writes `{"decision":"deny","reason":"[code] reason"}` to stdout with empty stderr.
- Codex blocks on exit 2 and displays stderr.
- OpenCode throws only when the checker exits 2.
- Pi, pi-signed, and omp return `{block: true}` only when the checker exits 2.

Without `--cursor`, a Cursor-delivered payload (carrying `cursor_version`) is recognized as a foreign host by `bin/fm-hook-host-lib.sh` and stands down, because Cursor also loads the shared Claude-shaped settings entry.
`docs/arm-pretool-check.md` owns that shared predicate.

## Shared classifier ownership

`bin/fm-docker-command-policy.mjs` imports the recursive command walker `walkCommandPositions`, which carries the shared shell tokenizer and command-position analysis, from `bin/fm-arm-command-policy.mjs`, the sole owner of firstmate's shell classification.
The docker guard never duplicates shell lexing; it adds only the docker-specific decision on top of that shared classifier.
`bin/fm-arm-command-policy.mjs` runs its own CLI entry point only when invoked directly, never on import, so the sibling policies stay independent CLIs over one parser.

## Harness wiring

| Harness | Entry | Adapter behavior on checker exit 2 |
| --- | --- | --- |
| Claude | `.claude/settings.json` PreToolUse Bash hook forwarding stdin with `--claude` | Blocks the tool call; stderr deny object, stdout empty. |
| Codex | `.codex/hooks.json` PreToolUse hook that anchors from `pwd -P`, verifies the hook-loaded firstmate root, and forwards the payload | Blocks on exit 2 and displays stderr. |
| Grok | `.grok/hooks/fm-primary-docker-check.json` PreToolUse hook anchored on `${GROK_WORKSPACE_ROOT:-}` | Consumes the stdout `decision=deny` object. |
| OpenCode | `.opencode/plugins/fm-primary-docker-check.js` `tool.execute.before` on 1.x, `execute.before` for the `shell` tool on 2.x | Throws, which surfaces as the failed tool result. |
| Pi | `.pi/extensions/fm-primary-turnend-guard.ts` `tool_call` handler | Returns `{block: true}`; piggybacks on the already-loaded primary extension so no extra `-e` flag is needed. |
| omp | `.omp/extensions/fm-primary-turnend-guard.ts` `tool_call` handler | Returns `{block: true, reason}` and omp surfaces the reason to the model; runs alongside the arm/cd seatbelts in the same auto-discovered extension. |
| Cursor | `.cursor/hooks.json` `preToolUse` hook matching `tool_name` `Shell`, forwarding stdin with `--cursor` | Prints Cursor's own `{"permission":"deny","user_message":...}` object on stdout and exits 0, because Cursor reads the returned object rather than the exit status. Without `--cursor` the Cursor-delivered payload is the Claude-settings duplicate Cursor also loads, and allows. |
| Antigravity (agy) | `.agents/hooks.json` firstmate PreToolUse hook forwarding stdin with `--agy` | Prints Antigravity's `{"decision":"deny","reason":...}` object on stdout and exits 0. |

Each harness runs the docker guard alongside the other PreToolUse guards; the checks are independent, and any deny blocks the command.
Every shell variable reference in the Grok hook command carries an inline default (`${GROK_WORKSPACE_ROOT:-}`) because Grok expands the raw hook command before `bash -lc` runs it, the same requirement documented in `docs/arm-pretool-check.md`.
No registration short-circuits on `FM_TASK_ID`, so a worker session inheriting the tracked hook files (for example a firstmate-repo task worktree) stays guarded.
The Pi and omp primary extensions stay inert for task workers except for registering this guard's `tool_call` handler, and the OpenCode docker plugin installs its hook in every session.
The guard covers only sessions that load these tracked registrations; it adds no launch-time injection into other projects.

## Automated validation

`tests/fm-docker-pretool-check.test.sh` owns the acceptance matrix.
It drives the transport through the full allow/deny matrix for `system prune`, `volume rm`, forced `rm` under set, unset, and foreign compose projects, ignored command-supplied project overrides, scoped compose commands, nested shell forms, data-only mentions, quoting and escape decoding, task-worker coverage, every harness output shape, fail-open transport behavior, the prefilter strict-superset fast path, the policy CLI contract, lint cleanliness, and the per-harness wiring.
Every deny assert checks the stable code in the rendered reason.

Run:

```sh
bash -n bin/fm-docker-pretool-check.sh
shellcheck bin/fm-docker-pretool-check.sh tests/fm-docker-pretool-check.test.sh
node --check bin/fm-docker-command-policy.mjs
node --check bin/fm-arm-command-policy.mjs
tests/fm-docker-pretool-check.test.sh
tests/fm-arm-pretool-check.test.sh
tests/fm-cd-pretool-check.test.sh
```

## Live validation

No live per-harness validation record is committed for this guard yet.
The transport output shapes and every tracked registration are covered by `tests/fm-docker-pretool-check.test.sh`, and `tests/fm-primary-hook-scope.test.sh` covers the tracked hook inventory.
Validate any hook or transport change against the real harness in a scratch project or throwaway home before trusting it, as `primary-hooks.md` requires.
