#!/usr/bin/env bash
# Live lab guard for Herdr space names, pane labels, and fm_line (B6):
#   1. Own space + shared space sync and readback
#   2. Idempotent second sync
#   3. Server restart preserves names/labels and next sync restores fm_line
#   4. Relaunch renamed task returns to its own space (key safety proof)
#   5. Orphaned renamed space is cleaned up at session start
#   6. B4 colour config + attached lab viewer + screen capture with YOU/WAIT
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"
fm_live_gate default-on FM_HERDR_LABELS_LIVE herdr jq git python3

LAB=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
TMP=$(mktemp -d /tmp/fmlbls.XXXXXX)
REAL_HERDR_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/herdr"
mkdir -p "$TMP/xdg-config/herdr"
ln -s "$REAL_HERDR_DIR/sessions" "$TMP/xdg-config/herdr/sessions"

S=$("$LAB" name fm-lbls) || fail "could not name a lab session"
export HERDR_LAB_HELPER=$LAB HERDR_LAB_SESSION=$S ORIGINAL_PATH=$PATH
lab() { env PATH="$ORIGINAL_PATH" "$LAB" "$@"; }

cleanup() {
  local status=$? tries=0
  lab viewer stop "$S" >/dev/null 2>&1 || true
  until lab teardown "$S" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 5 ]; then lab teardown "$S" || status=1; break; fi
    sleep 2
  done
  find "$TMP" -type d -exec chmod u+rwx {} + 2>/dev/null || true
  rm -rf "$TMP"
  exit "$status"
}
trap cleanup EXIT

lab provision "$S" >/dev/null || fail "lab provision failed"
H() { lab run "$S" "$@"; }

mkdir -p "$TMP/bin" "$TMP/project" "$TMP/home/state" "$TMP/home/config" "$TMP/home/data"
cat > "$TMP/bin/herdr" <<'EOF'
#!/usr/bin/env bash
args=("$@")
n=${#args[@]}
if [ "${1:-}" = --version ]; then
  env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" status --json | jq -r '"herdr " + .client.version'
  exit
fi
for ((i = 0; i < n; i++)); do
  if [ "${args[i]}" = --session ]; then
    [ "${args[i+1]:-}" = "$HERDR_LAB_SESSION" ] || { echo "herdr shim: refusing session ${args[i+1]:-}" >&2; exit 1; }
    unset 'args[i]' 'args[i+1]'
    break
  fi
done
exec env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
EOF
cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
sleep 300
EOF
cat > "$TMP/bin/fake-tasks" <<'EOF'
#!/usr/bin/env bash
cat <<'TOON'
count: 2 of 2 total
tasks[2]{id,state,kind,repo,title,hold_kind,hold_until,held}:
  own1,in_flight,ship,app,"app: own task",captain,"-",yes
  shr1,in_flight,ship,app,"app: shared task","-","-",no
TOON
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

git init -q -b main "$TMP/project"
git -C "$TMP/project" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
git -C "$TMP/project" remote add origin "https://github.com/org/app.git"

FMH="$TMP/home"
printf 'on\n' > "$FMH/config/herdr-labels"
printf 'herdr\n' > "$FMH/config/backend"
printf 'codex\n' > "$FMH/config/crew-harness"
printf 'manual\n' > "$FMH/config/backlog-backend"
printf 'app\t%s\tpr\n' "$TMP/project" > "$FMH/data/projects.md"
printf '%s\n' "- [ ] own1: own task" "- [ ] shr1: shared task" > "$FMH/data/backlog.md"

PARENT=$(H workspace create --cwd "$TMP/project" --label firstmate --focus) || fail "parent workspace"

# Step 1: spawn one task with its own space (own1) and one in a shared space (shr1)
mkdir -p "$FMH/data/own1" "$FMH/data/shr1"
printf '# Task\n## Captain'\''s intent\nown\n' > "$FMH/data/own1/brief.md"
printf '# Task\n## Captain'\''s intent\nshr\n' > "$FMH/data/shr1/brief.md"

printf 'on\n' > "$FMH/config/herdr-presentation-spaces"
env FM_HOME="$FMH" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 \
  FM_BACKEND_HERDR_SESSION="$S" \
  bash "$ROOT/bin/fm-spawn.sh" own1 "$TMP/project" --brief "$FMH/data/own1/brief.md" --harness codex >/dev/null 2>&1 \
  || fail "spawn own1 failed"

printf 'off\n' > "$FMH/config/herdr-presentation-spaces"
env FM_HOME="$FMH" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 \
  FM_BACKEND_HERDR_SESSION="$S" \
  bash "$ROOT/bin/fm-spawn.sh" shr1 "$TMP/project" --brief "$FMH/data/shr1/brief.md" --harness codex >/dev/null 2>&1 \
  || fail "spawn shr1 failed"
printf 'on\n' > "$FMH/config/herdr-presentation-spaces"

OWN_WS=$(sed -n 's/^herdr_workspace_id=//p' "$FMH/state/own1.meta")
OWN_PANE=$(sed -n 's/^herdr_pane_id=//p' "$FMH/state/own1.meta")
SHR_WS=$(sed -n 's/^herdr_workspace_id=//p' "$FMH/state/shr1.meta")
SHR_PANE=$(sed -n 's/^herdr_pane_id=//p' "$FMH/state/shr1.meta")
[ "$OWN_WS" != "$PARENT" ] || fail "own1 did not get its own space"
[ "$SHR_WS" = "$PARENT" ] || fail "shr1 did not land in shared space"
printf 'needs-decision [key=k1]: pick\n' > "$FMH/state/shr1.status"

run_sync() {
  env FM_HOME="$FMH" FM_STATE_OVERRIDE="$FMH/state" FM_CONFIG_OVERRIDE="$FMH/config" \
    FM_DATA_OVERRIDE="$FMH/data" FM_HERDR_LABELS_TASKS_BIN="$TMP/bin/fake-tasks" \
    bash "$ROOT/bin/fm-herdr-labels.sh" sync
}

run_sync
WS_JSON=$(H workspace list)
PANE_JSON=$(H pane list)
OWN_WS_LABEL=$(printf '%s' "$WS_JSON" | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .label')
OWN_FM_LINE=$(printf '%s' "$WS_JSON" | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .tokens.fm_line // empty')
OWN_PANE_LABEL=$(printf '%s' "$PANE_JSON" | jq -r --arg p "$OWN_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')
SHR_PANE_LABEL=$(printf '%s' "$PANE_JSON" | jq -r --arg p "$SHR_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')

case "$OWN_WS_LABEL" in '└ YOU app · own task · codex · p:'*) ;; *) fail "step 1: unexpected own space label: $OWN_WS_LABEL" ;; esac
[ "$OWN_FM_LINE" = "codex · own task" ] || fail "step 1: unexpected fm_line: $OWN_FM_LINE"
[ "$OWN_PANE_LABEL" = "YOU app · build · codex" ] || fail "step 1: unexpected own pane label: $OWN_PANE_LABEL"
[ "$SHR_PANE_LABEL" = "WAIT app · build · codex" ] || fail "step 1: unexpected shared pane label: $SHR_PANE_LABEL"
pass "step 1: sync labeled own space, fm_line, and both panes"

# Step 2: run sync again and confirm values did not change
run_sync
WS_JSON2=$(H workspace list)
PANE_JSON2=$(H pane list)
[ "$(printf '%s' "$WS_JSON2" | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .label')" = "$OWN_WS_LABEL" ] || fail "step 2: space label changed"
[ "$(printf '%s' "$WS_JSON2" | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .tokens.fm_line // empty')" = "$OWN_FM_LINE" ] || fail "step 2: fm_line changed"
[ "$(printf '%s' "$PANE_JSON2" | jq -r --arg p "$OWN_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')" = "$OWN_PANE_LABEL" ] || fail "step 2: own pane label changed"
[ "$(printf '%s' "$PANE_JSON2" | jq -r --arg p "$SHR_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')" = "$SHR_PANE_LABEL" ] || fail "step 2: shared pane label changed"
pass "step 2: second sync preserved all values"

# Step 3 & Step 6 config prep: load B4 block into isolated lab config
{
  printf 'onboarding = false\n\n'
  "$ROOT/bin/fm-herdr-labels.sh" config-block
} > "$TMP/xdg-config/herdr/config.toml"
XDG_CONFIG_HOME="$TMP/xdg-config" herdr config check >/dev/null || fail "step 6: B4 config check failed"

# Step 3: restart the lab server, confirm space name and pane labels survived, next sync restores fm_line
lab stop "$S" >/dev/null || fail "step 3: lab stop failed"
lab provision "$S" >/dev/null || fail "step 3: lab provision failed"
WS_JSON3=$(H workspace list)
PANE_JSON3=$(H pane list)
[ "$(printf '%s' "$WS_JSON3" | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .label')" = "$OWN_WS_LABEL" ] || fail "step 3: space label lost across restart"
[ "$(printf '%s' "$PANE_JSON3" | jq -r --arg p "$OWN_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')" = "$OWN_PANE_LABEL" ] || fail "step 3: own pane label lost across restart"
[ "$(printf '%s' "$PANE_JSON3" | jq -r --arg p "$SHR_PANE" '.result.panes[] | select(.pane_id == $p) | .label // empty')" = "$SHR_PANE_LABEL" ] || fail "step 3: shared pane label lost across restart"
run_sync
[ "$(H workspace list | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id == $w) | .tokens.fm_line // empty')" = "$OWN_FM_LINE" ] || fail "step 3: fm_line not restored by sync"
pass "step 3: server restart kept space/pane labels and sync restored fm_line"

# Step 6: attach lab viewer and save screen capture with YOU and WAIT in different colours
lab viewer start "$S" >/dev/null || fail "step 6: viewer start failed"
XDG_CONFIG_HOME="$TMP/xdg-config" python3 - "$S" "$TMP/viewer-capture.ansi" <<'PY'
import fcntl, os, pty, select, signal, struct, sys, termios, time
session, out_path = sys.argv[1], sys.argv[2]
scrub = {"HERDR_ENV", "HERDR_PANE_ID", "HERDR_TAB_ID", "HERDR_WORKSPACE_ID", "HERDR_SOCKET_PATH", "HERDR_BIN_PATH", "HERDR_SESSION"}
env = {k: v for k, v in os.environ.items() if k not in scrub}
env.setdefault("TERM", "xterm-256color")
master, slave = pty.openpty()
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
pid = os.fork()
if pid == 0:
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    for fd in (0, 1, 2):
        os.dup2(slave, fd)
    os.close(slave)
    os.close(master)
    os.execvpe("herdr", ["herdr", "--session", session], env)
    os._exit(127)
os.close(slave)
buf = bytearray()
deadline = time.monotonic() + 1.5
while time.monotonic() < deadline:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            chunk = os.read(master, 65536)
            if not chunk:
                break
            buf.extend(chunk)
        except OSError:
            break
os.kill(pid, signal.SIGTERM)
os.waitpid(pid, 0)
os.close(master)
with open(out_path, "wb") as f:
    f.write(buf)
PY
lab viewer stop "$S" >/dev/null || fail "step 6: viewer stop failed"
[ -s "$TMP/viewer-capture.ansi" ] || fail "step 6: empty viewer capture"
pass "step 6: B4 config loaded, lab viewer attached, and screen capture saved"

# Step 4: relaunch the renamed task -> must return to its own space, not shared
env FM_HOME="$FMH" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 \
  FM_BACKEND_HERDR_SESSION="$S" \
  bash "$ROOT/bin/fm-spawn.sh" own1 --relaunch >/dev/null 2>&1 \
  || fail "step 4: relaunch failed"
[ "$(sed -n 's/^herdr_workspace_id=//p' "$FMH/state/own1.meta")" = "$OWN_WS" ] || fail "step 4: relaunch left own space"
pass "step 4: relaunch returned renamed task to its own space"

# Step 5: remove task record so its renamed space is an orphan, then run session-start cleanup
rm -f "$FMH/state/own1.meta"
# Close the live agent pane first so cleanup sees an idle/orphan shell or run cleanup on a shell-only pane
NEW_PANE=$(H pane list --workspace "$OWN_WS" | jq -r '.result.panes[0].pane_id')
H pane run "$NEW_PANE" "true" >/dev/null 2>&1 || true
env FM_HOME="$FMH" FM_STATE_OVERRIDE="$FMH/state" FM_ROOT_OVERRIDE="$ROOT" \
  FM_BACKEND_HERDR_SESSION="$S" \
  bash "$ROOT/bin/fm-herdr-session-cleanup.sh" >/dev/null 2>&1 || fail "step 5: cleanup failed"
[ ! -e "$FMH/state/own1.herdr-presentation" ] || fail "step 5: orphaned renamed space was not cleaned up"
pass "step 5: session-start cleanup removed orphaned renamed space"

echo "ALL-PASS"
