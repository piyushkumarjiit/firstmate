#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016
# Behavior tests for the docker-guard PreToolUse seatbelt (docs/docker-guard.md).
#
# bin/fm-docker-command-policy.mjs owns the block/allow decision and reuses the
# shared shell classifier from bin/fm-arm-command-policy.mjs.
# bin/fm-docker-pretool-check.sh is the stable transport: it guards task workers too
# and drives every harness entry form. This suite proves the decision matrix,
# harness output shaping, task-worker coverage, fail-open transport behavior,
# the prefilter fast path, the policy CLI contract, and per-harness wiring.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-docker-pretool-check)
CHECK="$ROOT/bin/fm-docker-pretool-check.sh"
POLICY="$ROOT/bin/fm-docker-command-policy.mjs"
OUT=""
ERR=""
RC=0

run_checked() { # <project-or-empty> <mode-flags> <command>
  local project=$1 flags=$2 cmd=$3
  local -a envs=(env -u FM_TASK_ID -u GROK_AGENT -u GROK_HOOK_EVENT)
  if [ -n "$project" ]; then
    envs+=(COMPOSE_PROJECT_NAME="$project")
  else
    envs+=(-u COMPOSE_PROJECT_NAME)
  fi
  # shellcheck disable=SC2086 # flags is intentionally split into words
  OUT=$("${envs[@]}" "$CHECK" $flags --command "$cmd" 2>"$TMP_ROOT/err")
  RC=$?
  ERR=$(cat "$TMP_ROOT/err")
}

run_stdin() { # <payload> <mode-flags> [task-id]
  local payload=$1 flags=$2 task_id=${3-}
  local -a envs=(env -u GROK_AGENT -u GROK_HOOK_EVENT)
  if [ -n "$task_id" ]; then
    envs+=(FM_TASK_ID="$task_id")
  else
    envs+=(-u FM_TASK_ID)
  fi
  # shellcheck disable=SC2086 # flags is intentionally split into words
  OUT=$(printf '%s' "$payload" | "${envs[@]}" "$CHECK" $flags 2>"$TMP_ROOT/err")
  RC=$?
  ERR=$(cat "$TMP_ROOT/err")
}

expect_deny() { # <label> <project> <command> <code-prefix>
  local label=$1 project=$2 cmd=$3 code=$4
  run_checked "$project" "" "$cmd"
  [ "$RC" -eq 2 ] || fail "$label: expected deny exit 2 for '$cmd', got $RC (stdout: $OUT stderr: $ERR)"
  printf '%s' "$OUT" | jq -e '.decision == "deny"' >/dev/null 2>&1 \
    || fail "$label: default deny must put Grok decision JSON on stdout: $OUT"
  printf '%s' "$ERR" | jq -e --arg code "[$code]" '.hookSpecificOutput.permissionDecision == "deny" and (.systemMessage | startswith($code))' >/dev/null 2>&1 \
    || fail "$label: stderr deny JSON missing expected [$code] reason for '$cmd': $ERR"
}

expect_allow() { # <label> <project> <command>
  local label=$1 project=$2 cmd=$3
  run_checked "$project" "" "$cmd"
  [ "$RC" -eq 0 ] || fail "$label: expected allow exit 0 for '$cmd', got $RC (stderr: $ERR)"
  [ -z "$OUT" ] && [ -z "$ERR" ] || fail "$label: allow must be silent for '$cmd', got stdout='$OUT' stderr='$ERR'"
}

test_policy_cli_contract() {
  local out rc
  out=$(env -u FM_TASK_ID -u COMPOSE_PROJECT_NAME node "$POLICY" --command 'docker system prune' 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "policy CLI must exit 0 for deny output, got $rc: $out"
  [ "$(printf '%s' "$out" | cut -f1)" = deny ] || fail "policy CLI deny first field must be deny: $out"
  [ "$(printf '%s' "$out" | cut -f2)" = docker-system-prune ] || fail "policy CLI deny code changed: $out"
  out=$(env -u FM_TASK_ID -u COMPOSE_PROJECT_NAME node "$POLICY" --command 'docker compose down -v' 2>&1)
  [ "$out" = allow ] || fail "policy CLI allow must print allow: $out"
  pass "docker policy CLI honors the deny/allow output contract"
}

test_system_prune_denied() {
  expect_deny "system prune" "" 'docker system prune' docker-system-prune
  expect_deny "system prune -af" "" 'docker system prune -af --volumes' docker-system-prune
  expect_deny "docker context system prune" "" 'docker --context prod system prune' docker-system-prune
  expect_deny "short host option system prune" "" 'docker -H unix:///tmp/a.sock system prune' docker-system-prune
  expect_deny "wrapped env system prune" "" 'env FOO=bar docker system prune' docker-system-prune
  expect_deny "wrapped sudo system prune" "" 'sudo -u root docker system prune' docker-system-prune
  expect_deny "wrapped command system prune" "" 'command docker system prune' docker-system-prune
  expect_deny "wrapped timeout system prune" "" 'timeout 5 docker system prune' docker-system-prune
  expect_deny "wrapped nice system prune" "" 'nice docker system prune' docker-system-prune
  expect_deny "wrapped stdbuf system prune" "" 'stdbuf -o0 docker system prune' docker-system-prune
  expect_deny "wrapped ionice system prune" "" 'ionice -c3 docker system prune' docker-system-prune
  pass "docker system prune is denied across global options and wrappers"
}

test_volume_removal_denied() {
  expect_deny "volume rm" "" 'docker volume rm data' docker-volume-removal
  expect_deny "volume remove" "" 'docker volume remove data' docker-volume-removal
  expect_deny "volume rm flags" "" 'docker volume rm -f data cache' docker-volume-removal
  expect_deny "container volume form" "" 'sudo docker volume rm data' docker-volume-removal
  expect_allow "volume ls" "" 'docker volume ls'
  expect_allow "volume create" "" 'docker volume create logs'
  expect_allow "volume prune not in scope" "" 'docker volume prune'
  pass "docker volume rm/remove is denied and other volume commands stay allowed"
}

test_forced_rm_project_scoping() {
  expect_deny "rm -f unset project" "" 'docker rm -f demo-db-1' foreign-container-removal
  expect_deny "rm --force unset project" "" 'docker rm --force demo-db-1' foreign-container-removal
  expect_deny "container rm -f unset project" "" 'docker container rm -f demo-db-1' foreign-container-removal
  expect_deny "rm -f foreign under project" demo 'docker rm -f other-db-1' foreign-container-removal
  expect_deny "rm -f mixed operands" demo 'docker rm -f demo-web-1 other-db-1' foreign-container-removal
  expect_deny "rm -f unresolved variable" demo 'docker rm -f "$OTHER_NAME-web-1"' foreign-container-removal
  expect_deny "rm -f glob" demo 'docker rm -f demo-*' foreign-container-removal
  expect_allow "rm without force" demo 'docker rm demo-web-1'
  expect_allow "rm -v without force" demo 'docker rm -v other-db-1'
  expect_allow "rm -f own hyphen name" demo 'docker rm -f demo-web-1'
  expect_allow "rm -f own underscore name" demo 'docker rm -f demo_web_1'
  expect_allow "rm --force own name" demo 'docker rm --force demo-web-1'
  expect_allow "container rm -f own name" demo 'docker container rm -f demo-web-1'
  expect_allow "rm -f quoted env expansion" demo 'docker rm -f "${COMPOSE_PROJECT_NAME}-web-1"'
  expect_allow "rm -f unquoted env expansion" demo 'docker rm -f $COMPOSE_PROJECT_NAME-web-1'
  expect_deny "rm -f inline project assignment ignored" "" 'COMPOSE_PROJECT_NAME=demo docker rm -f demo-web-1' foreign-container-removal
  expect_deny "rm -f env wrapper assignment ignored" "" 'env COMPOSE_PROJECT_NAME=demo docker rm -f demo-web-1' foreign-container-removal
  expect_deny "rm -f exported project assignment ignored" "" 'export COMPOSE_PROJECT_NAME=demo; docker rm -f demo-web-1' foreign-container-removal
  expect_deny "rm -f inline override of session project" demo 'COMPOSE_PROJECT_NAME=other docker rm -f other-db-1' foreign-container-removal
  expect_deny "rm -f bare assignment override" demo 'COMPOSE_PROJECT_NAME=other; docker rm -f other-db-1' foreign-container-removal
  expect_deny "rm -f declare override" demo 'declare -x COMPOSE_PROJECT_NAME=other; docker rm -f other-db-1' foreign-container-removal
  expect_deny "rm -f child shell export" demo "bash -c 'export COMPOSE_PROJECT_NAME=other'; docker rm -f other-1" foreign-container-removal
  expect_deny "rm -f wrapped child shell export" demo "nice sh -c 'export COMPOSE_PROJECT_NAME=other'; docker rm -f other-1" foreign-container-removal
  expect_deny "rm -f subshell export" demo '(export COMPOSE_PROJECT_NAME=other); docker rm -f other-1' foreign-container-removal
  expect_deny "rm -f expansion after export override" demo 'export COMPOSE_PROJECT_NAME=other; docker rm -f "$COMPOSE_PROJECT_NAME-web-1"' foreign-container-removal
  expect_allow "rm -f own name despite unrelated override" demo 'COMPOSE_PROJECT_NAME=other docker rm -f demo-web-1'
  expect_allow "rm -f after double dash" demo 'docker rm -f -- demo-web-1'
  expect_deny "rm -f after double dash foreign" demo 'docker rm -f -- other-web-1' foreign-container-removal
  expect_deny "rm --force=1 foreign" demo 'docker rm --force=1 other-db-1' foreign-container-removal
  expect_deny "rm -f=1 foreign" demo 'docker rm -f=1 other-db-1' foreign-container-removal
  expect_deny "rm -f=t foreign" demo 'docker rm -f=t other-db-1' foreign-container-removal
  expect_deny "container rm --force=TRUE foreign" demo 'docker container rm --force=TRUE other-db-1' foreign-container-removal
  expect_deny "rm --force=True foreign" demo 'docker rm --force=True other-db-1' foreign-container-removal
  expect_allow "rm --force=false foreign" demo 'docker rm --force=false other-db-1'
  expect_allow "rm -f=0 foreign" demo 'docker rm -f=0 other-db-1'
  expect_deny "xargs rm -f from stdin" demo 'docker ps -aq | xargs docker rm -f' foreign-container-removal
  expect_deny "xargs -r rm -f from stdin" demo 'docker ps -aq | xargs -r docker rm -f' foreign-container-removal
  expect_deny "xargs volume rm" "" 'xargs docker volume rm < vols' docker-volume-removal
  expect_deny "rm -f with no operands" demo 'docker rm -f' foreign-container-removal
  expect_deny "xargs rm -f own name plus stdin" demo 'docker ps -aq | xargs docker rm -f demo-web-1' foreign-container-removal
  expect_deny "xargs -n1 rm -f own name plus stdin" demo 'docker ps -aq | xargs -n1 docker rm -f demo-web-1' foreign-container-removal
  expect_deny "xargs container rm -f own name plus stdin" demo 'docker ps -aq | xargs docker container rm -f demo-web-1' foreign-container-removal
  expect_deny "nice xargs rm -f own name plus stdin" demo 'docker ps -aq | nice xargs docker rm -f demo-web-1' foreign-container-removal
  expect_allow "xargs rm without force" demo 'docker ps -aq | xargs docker rm'
  pass "docker rm -f is denied only for containers outside the active compose project"
}

test_compose_commands_allowed() {
  expect_allow "compose down -v" demo 'docker compose down -v'
  expect_allow "compose explicit project down -v" "" 'docker compose -p demo down -v'
  expect_allow "compose up" demo 'docker compose up -d'
  expect_allow "compose rm -f" demo 'docker compose rm -f web'
  expect_allow "docker ps" demo 'docker ps -aq'
  expect_allow "docker inspect" demo 'docker inspect demo-web-1'
  pass "scoped compose commands and ordinary docker reads stay allowed"
}

test_nested_and_compound_shell_denied() {
  expect_deny "bash -c payload" "" "bash -c 'docker system prune'" docker-system-prune
  expect_deny "bash -lc payload" "" "bash -lc 'docker volume rm data'" docker-volume-removal
  expect_deny "eval payload" "" "eval 'docker system prune'" docker-system-prune
  expect_deny "heredoc payload" "" $'bash <<\'EOF\'\ndocker system prune\nEOF' docker-system-prune
  expect_deny "command substitution" "" 'echo $(docker volume rm data)' docker-volume-removal
  expect_deny "backtick substitution" "" 'echo `docker system prune`' docker-system-prune
  expect_deny "subshell" "" '(docker system prune)' docker-system-prune
  expect_deny "if body" "" 'if true; then docker system prune; fi' docker-system-prune
  expect_deny "for body" "" 'for x in 1; do docker volume rm data; done' docker-volume-removal
  expect_deny "function body" "" 'function cleanup { docker system prune; }' docker-system-prune
  expect_deny "nice shell payload" "" "nice sh -c 'docker system prune'" docker-system-prune
  expect_deny "negated system prune" "" '! docker system prune' docker-system-prune
  expect_deny "negated volume rm" "" '! docker volume rm v' docker-volume-removal
  expect_deny "negated foreign rm after and-list" demo 'docker ps && ! docker rm -f other' foreign-container-removal
  expect_deny "negated shell payload" "" "! sh -c 'docker system prune'" docker-system-prune
  expect_allow "negated own rm" demo '! docker rm -f demo-web-1'
  expect_deny "xargs shell payload" "" "echo x | xargs sh -c 'docker system prune -af'" docker-system-prune
  expect_deny "stdbuf eval payload" "" "stdbuf -o0 eval 'docker volume rm data'" docker-volume-removal
  expect_deny "if body shell payload" "" "if true; then bash -c 'docker system prune'; fi" docker-system-prune
  expect_allow "nice shell payload own rm" demo "nice sh -c 'docker rm -f demo-web-1'"
  expect_allow "xargs shell payload harmless" "" "echo x | xargs sh -c 'docker ps'"
  expect_allow "compound own rm" demo 'if true; then docker rm -f demo-web-1; fi'
  expect_deny "compound foreign rm" demo 'if true; then docker rm -f other-web-1; fi' foreign-container-removal
  pass "nested shell forms and compound commands preserve the same docker rules"
}

test_data_only_mentions_allowed() {
  expect_allow "echo text" "" "echo 'docker system prune -af'"
  expect_allow "commit message" "" "git commit -m 'fix docker rm -f handling'"
  expect_allow "grep search" "" "rg -n 'docker volume rm' docs tests"
  expect_allow "printf data" "" "printf '%s\\n' 'docker system prune'"
  expect_allow "quoted remote command data" "" "ssh host 'docker system prune'"
  pass "docker cleanup text in data or echo arguments is not mistaken for a command"
}

test_quoting_and_escapes_reach_classifier() {
  expect_deny "quoted command word" "" 'd"o"cker system prune' docker-system-prune
  expect_deny "backslash command word" "" 'd\ocker system prune' docker-system-prune
  expect_deny "ANSI-C quoted command" "" $'$\'\\x64\'ocker system prune' docker-system-prune
  expect_deny "locale quoted command" "" '$"d"ocker system prune' docker-system-prune
  expect_deny "line continuation" "" $'doc\\\nker system prune' docker-system-prune
  expect_deny "split docker word" "" 'doc"ker" system prune' docker-system-prune
  pass "quoted, escaped, locale-quoted, and line-continued docker commands reach the classifier"
}

test_task_workers_are_guarded() {
  OUT=$(env -u GROK_AGENT -u GROK_HOOK_EVENT -u COMPOSE_PROJECT_NAME FM_TASK_ID=task-1 "$CHECK" --command 'docker system prune' 2>"$TMP_ROOT/err"); RC=$?
  ERR=$(cat "$TMP_ROOT/err")
  [ "$RC" -eq 2 ] || fail "task worker docker system prune must be denied with exit 2, got rc=$RC out='$OUT' err='$ERR'"
  printf '%s' "$ERR" | jq -e '.systemMessage | startswith("[docker-system-prune]")' >/dev/null 2>&1 \
    || fail "task worker deny must carry [docker-system-prune]: $ERR"
  OUT=$(env -u GROK_AGENT -u GROK_HOOK_EVENT COMPOSE_PROJECT_NAME=task1 FM_TASK_ID=task-1 "$CHECK" --command 'docker rm -f task1-web-1' 2>"$TMP_ROOT/err"); RC=$?
  ERR=$(cat "$TMP_ROOT/err")
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ -z "$ERR" ] || fail "task worker removing its own container must be allowed, got rc=$RC out='$OUT' err='$ERR'"
  pass "task workers carrying FM_TASK_ID are guarded like the primary session"
}

test_harness_output_shaping() {
  local cursor_dup cursor_own agy_payload
  run_checked "" "" 'docker system prune'
  [ "$RC" -eq 2 ] || fail "default deny must exit 2"
  printf '%s' "$OUT" | jq -e '.decision == "deny"' >/dev/null 2>&1 \
    || fail "default deny must put Grok decision JSON on stdout: $OUT"
  printf '%s' "$ERR" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
    || fail "default deny must put Claude-shaped deny JSON on stderr: $ERR"

  run_checked "" "--claude" 'docker system prune'
  [ "$RC" -eq 2 ] || fail "--claude deny must exit 2"
  [ -z "$OUT" ] || fail "--claude deny must leave stdout empty: $OUT"
  printf '%s' "$ERR" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
    || fail "--claude deny must carry hookSpecificOutput deny on stderr: $ERR"

  run_checked "" "--claude" 'docker compose down -v'
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ -z "$ERR" ] || fail "--claude allow must be silent"

  cursor_dup='{"cursor_version":"2026.08.11-e8db854","tool_input":{"command":"docker system prune"}}'
  run_stdin "$cursor_dup" ""
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ -z "$ERR" ] || fail "Cursor duplicate must stand down without --cursor, got rc=$RC out='$OUT' err='$ERR'"
  run_stdin "$cursor_dup" "--cursor"
  [ "$RC" -eq 0 ] || fail "--cursor deny must exit 0"
  printf '%s' "$OUT" | jq -e '.permission == "deny" and (.user_message | contains("[docker-system-prune]"))' >/dev/null 2>&1 \
    || fail "--cursor deny must emit Cursor decision JSON: $OUT"
  [ -z "$ERR" ] || fail "--cursor deny must leave stderr empty: $ERR"

  agy_payload='{"toolCall":{"args":{"CommandLine":"docker system prune"}}}'
  run_stdin "$agy_payload" "--agy"
  [ "$RC" -eq 0 ] || fail "--agy deny must exit 0"
  printf '%s' "$OUT" | jq -e '.decision == "deny" and (.reason | contains("[docker-system-prune]"))' >/dev/null 2>&1 \
    || fail "--agy deny must emit agy decision JSON: $OUT"
  [ -z "$ERR" ] || fail "--agy deny must leave stderr empty: $ERR"

  run_stdin '{"tool_input":{"command":"docker compose ps"}}' "--claude"
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ -z "$ERR" ] || fail "Claude stdin allow must be silent"
  run_stdin '{"tool_name":"Bash","tool_input":{"command":"docker system prune"}}' "--claude"
  [ "$RC" -eq 2 ] || fail "Claude stdin deny must exit 2"
  [ -z "$OUT" ] || fail "Claude stdin deny must leave stdout empty: $OUT"
  pass "harness deny/allow output shaping matches the arm/cd transport contract"
}

test_failopen_transport() {
  local dir fakebin rc real tool payload
  payload='{"tool_input":{"command":"docker system prune"}}'
  printf '' | env -u FM_TASK_ID "$CHECK" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || fail "empty stdin must fail open, got $rc"
  printf 'not json {{{' | env -u FM_TASK_ID "$CHECK" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || fail "unparseable stdin must fail open, got $rc"

  dir=$(fm_test_tmproot fm-docker-pretool-failopen)
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  for tool in bash cat; do
    real=$(command -v "$tool")
    ln -sf "$real" "$fakebin/$tool"
  done
  printf '%s' "$payload" | env -u FM_TASK_ID PATH="$fakebin" "$CHECK" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || fail "missing jq must fail open, got $rc"

  rm -f "$fakebin"/*
  for tool in bash dirname; do
    real=$(command -v "$tool")
    ln -sf "$real" "$fakebin/$tool"
  done
  env -u FM_TASK_ID PATH="$fakebin" "$CHECK" --command 'docker system prune' >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || fail "missing node must fail open, got $rc"
  pass "malformed input and missing jq/node fail open"
}

test_prefilter_is_strict_superset() {
  local dir fakebin rc
  dir=$(fm_test_tmproot fm-docker-pretool-prefilter)
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  local tool real
  for tool in bash dirname; do
    real=$(command -v "$tool")
    ln -sf "$real" "$fakebin/$tool"
  done
  cat > "$fakebin/node" <<'SH'
#!/usr/bin/env bash
printf 'called\n' >> "${NODE_CALLED:?}"
printf 'allow\n'
SH
  chmod +x "$fakebin/node"
  rm -f "$dir/called"
  env -u FM_TASK_ID NODE_CALLED="$dir/called" PATH="$fakebin" "$CHECK" --command 'echo hello' >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || fail "non-docker command must fast-allow, got $rc"
  [ ! -e "$dir/called" ] || fail "non-docker command must not invoke the classifier"

  for cmd in 'docker system prune' 'd"o"cker system prune' 'doc\ker system prune' $'doc\\\nker system prune' $'$\'docker\' system prune'; do
    rm -f "$dir/called"
    env -u FM_TASK_ID NODE_CALLED="$dir/called" PATH="$fakebin" "$CHECK" --command "$cmd" >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || fail "prefilter probe must delegate then allow with stub node for: $cmd (rc=$rc)"
    [ -e "$dir/called" ] || fail "prefilter fast-allowed a docker/quoted-decoder command instead of delegating: $cmd"
  done
  pass "transport prefilter fast-allows non-docker commands and delegates deniable forms"
}

test_scripts_are_shellcheck_clean() {
  local out
  command -v shellcheck >/dev/null 2>&1 || { pass "shellcheck not installed, skipping"; return; }
  out=$("$ROOT/bin/fm-lint.sh" "$CHECK" 2>&1) \
    || fail "bin/fm-docker-pretool-check.sh is not lint-clean under the pinned definition: $out"
  pass "bin/fm-docker-pretool-check.sh is clean under bin/fm-lint.sh"
}

test_per_harness_wiring() {
  jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | contains("fm-docker-pretool-check.sh --claude")) | .command | (contains("GROK_AGENT") and contains("GROK_HOOK_EVENT"))' "$ROOT/.claude/settings.json" >/dev/null \
    || fail ".claude/settings.json must register the docker guard for Bash with grok gating"
  jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | contains("fm-docker-pretool-check.sh"))' "$ROOT/.codex/hooks.json" >/dev/null \
    || fail ".codex/hooks.json must register the docker guard for Bash"
  jq -e '.hooks.preToolUse[] | select(.command | contains("fm-docker-pretool-check.sh --cursor"))' "$ROOT/.cursor/hooks.json" >/dev/null \
    || fail ".cursor/hooks.json must register the docker guard"
  jq -e '.firstmate.PreToolUse[] | select(.matcher | contains("Bash")) | .hooks[] | select(.command | contains("fm-docker-pretool-check.sh --agy"))' "$ROOT/.agents/hooks.json" >/dev/null \
    || fail ".agents/hooks.json must register the docker guard"
  jq -e '.hooks.PreToolUse[] | .hooks[] | select(.command | contains("fm-docker-pretool-check.sh")) | .command | contains("GROK_WORKSPACE_ROOT")' "$ROOT/.grok/hooks/fm-primary-docker-check.json" >/dev/null \
    || fail ".grok/hooks/fm-primary-docker-check.json must register the docker guard"
  pass "every tracked JSON harness registration invokes the docker guard owner"
}

write_stub_docker_checker() { # <repo>
  local repo=$1 owner
  mkdir -p "$repo/bin"
  for owner in fm-cd-pretool-check.sh fm-arm-pretool-check.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/$owner"
  done
  cat > "$repo/bin/fm-docker-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --command ] || exit 0
case "${2:-}" in
  *DENY_ME*) printf 'docker stub denied\n' >&2; exit 2 ;;
esac
exit 0
SH
  chmod +x "$repo/bin/"*.sh
}

test_opencode1_adapter_blocks_on_checker_exit_2() {
  local repo out status
  repo="$TMP_ROOT/opencode1-adapter"
  write_stub_docker_checker "$repo"
  out=$(env -u FM_TASK_ID PLUGIN="$ROOT/.opencode/plugins/fm-primary-docker-check.js" WORKTREE="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
const hooks = await mod.FmPrimaryDockerCheck({ worktree: process.env.WORKTREE });
const hook = hooks["tool.execute.before"];
let blocked = false;
try {
  await hook({ tool: "bash" }, { args: { command: "echo DENY_ME" } });
} catch (error) {
  blocked = String(error.message).includes("docker stub denied");
}
if (!blocked) throw new Error("checker exit 2 did not block the bash tool");
await hook({ tool: "bash" }, { args: { command: "echo allowed" } });
await hook({ tool: "read" }, { args: { command: "echo DENY_ME" } });
EOF
)
  status=$?
  expect_code 0 "$status" "OpenCode 1.x docker adapter must throw only when the checker exits 2: $out"
  pass "OpenCode 1.x docker adapter blocks the bash tool exactly when the checker exits 2"
}

test_pi_adapter_blocks_on_checker_exit_2() {
  local repo out status
  repo="$TMP_ROOT/pi-adapter"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$repo/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$repo/.pi/extensions/lib/"
  write_stub_docker_checker "$repo"
  out=$(env -u FM_TASK_ID EXT="$repo/.pi/extensions/fm-primary-turnend-guard.ts" FM_HOME="$repo" FM_ROOT_OVERRIDE="$repo" \
    node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const handlers = new Map();
const pi = { on(name, handler) { handlers.set(name, handler); }, sendMessage() {} };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
const toolCall = handlers.get("tool_call");
if (!toolCall) throw new Error("tool_call handler was not registered");
const blocked = await toolCall({ type: "tool_call", toolName: "bash", input: { command: "echo DENY_ME" } });
if (blocked.block !== true || !blocked.reason.includes("docker stub denied")) throw new Error(`checker exit 2 did not block: ${JSON.stringify(blocked)}`);
const allowed = await toolCall({ type: "tool_call", toolName: "bash", input: { command: "echo allowed" } });
if (allowed.block) throw new Error(`an allowed command was blocked: ${JSON.stringify(allowed)}`);
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "pi docker adapter must block only when the checker exits 2: $out"
  pass "pi docker adapter returns block exactly when the checker exits 2"
}

test_policy_cli_contract
test_system_prune_denied
test_volume_removal_denied
test_forced_rm_project_scoping
test_compose_commands_allowed
test_nested_and_compound_shell_denied
test_data_only_mentions_allowed
test_quoting_and_escapes_reach_classifier
test_task_workers_are_guarded
test_harness_output_shaping
test_failopen_transport
test_prefilter_is_strict_superset
test_scripts_are_shellcheck_clean
test_per_harness_wiring
test_opencode1_adapter_blocks_on_checker_exit_2
test_pi_adapter_blocks_on_checker_exit_2
