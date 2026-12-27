#!/usr/bin/env bash
# Live lab guard for Herdr space names, pane labels, and fm_line
# (bin/fm-herdr-labels.sh, and the renamed-space paths of bin/fm-spawn.sh and
# bin/fm-herdr-session-cleanup.sh) against a real Herdr server.
#
# Usage: tests/live/fm-herdr-labels.live.sh
#
#   1. Own spaces and a shared space are labelled and read back.
#   2. A second sync writes nothing.
#   3. A server restart keeps names and labels; the next sync restores fm_line.
#   6. The colour block draws YOU and WAIT in different colours in a viewer.
#   4. A renamed task is recovered, then relaunched, inside its own space.
#   5. An orphaned renamed space is removed by session-start cleanup.
#
# Step 6 runs before 4 and 5 because it needs the labelled spaces they change.
# Every Herdr call goes through bin/fm-herdr-lab.sh against one named lab
# session, by the shim pattern of tests/live/fm-herdr-deliver-tab.live.sh.
# Workers are plain shell loops, so the guard spends no model tokens.
# FM_HERDR_LABELS_CAPTURE=<file> keeps the raw step 6 screen capture.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
fm_live_gate default-on FM_HERDR_LABELS_LIVE herdr jq git python3 script tasks-axi
herdr_forget_inherited_pane

LAB=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
S=$("$LAB" name fm-lbls) || fail "could not name a lab session"
TMP=$(mktemp -d /tmp/fmlbls.XXXXXX)
REAL_HERDR=$(command -v herdr)
export HERDR_LAB_HELPER=$LAB HERDR_LAB_SESSION=$S ORIGINAL_PATH=$PATH REAL_HERDR
export HERDR_CALLS=$TMP/herdr.calls CAPTURE=$TMP/viewer.ansi
# The lab server and viewer read this file, never the user's own config.
export HERDR_CONFIG_PATH=$TMP/config.toml
# The helper itself must reach the real Herdr, never the shim installed below.
lab() { env PATH="$ORIGINAL_PATH" "$LAB" "$@"; }

cleanup() {
  local status=$? tries=0
  lab viewer stop "$S" >/dev/null 2>&1 || true
  # A just-stopped server can outlive the helper's first delete attempt.
  until lab teardown "$S" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ "$tries" -ge 5 ]; then lab teardown "$S" || status=1; break; fi
    sleep 2
  done
  # Spawn makes its git-hook directories read-only.
  find "$TMP" -type d -exec chmod u+rwx {} + 2>/dev/null
  rm -rf "$TMP"
  exit "$status"
}
trap cleanup EXIT

H() { lab run "$S" "$@"; }
# run <what> <command...>: fail with the command's own output.
run() {
  local what=$1
  shift
  "$@" > "$TMP/run.log" 2>&1 || { cat "$TMP/run.log" >&2; fail "$what"; }
}
restart_server() {
  run "$1: lab stop" lab stop "$S"
  run "$1: lab restart" lab provision "$S"
}
wait_for() {  # <seconds> <command...>
  local i limit=$(($1 * 4))
  shift
  for ((i = 0; i < limit; i++)); do
    "$@" && return 0
    sleep 0.25
  done
  return 1
}

{
  printf 'onboarding = false\n\n'
  "$ROOT/bin/fm-herdr-labels.sh" config-block
} > "$HERDR_CONFIG_PATH"
run "the colour block is not valid Herdr config" herdr config check
run "lab provision" lab provision "$S"

mkdir -p "$TMP/bin" "$TMP/viewer-bin" "$TMP/project"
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
printf '%s\n' "${args[*]}" >> "$HERDR_CALLS"
exec env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]}"
EOF
# The lab helper's guarded viewer discards its screen, so for `viewer start`
# only, record the one attach call it makes. Everything else passes through.
cat > "$TMP/viewer-bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [ "$*" = "--session $HERDR_LAB_SESSION" ]; then
  export TERM=xterm-256color COLORTERM=truecolor
  exec script -qfe -c "$(printf '%q ' "$REAL_HERDR" "$@")" "$CAPTURE"
fi
exec "$REAL_HERDR" "$@"
EOF
# Each task gets a private clone; the real Treehouse pool is never touched.
cat > "$TMP/bin/treehouse" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  get) printf '%s\n' "$TEST_SLOT" ;;
  return) exit 0 ;;
  *) echo 'live guard refuses pool administration' >&2; exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nsleep 300\n' > "$TMP/bin/codex"
fm_fake_exit0 "$TMP/bin" gh gh-axi >/dev/null
chmod +x "$TMP/bin/"* "$TMP/viewer-bin/herdr"
export PATH="$TMP/bin:$PATH"

git init -q -b main "$TMP/project"
git -C "$TMP/project" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
PARENT=$(H workspace create --cwd "$TMP/project" --label firstmate --focus) || fail "firstmate workspace"
PARENT_WS=$(jq -er .result.workspace.workspace_id <<<"$PARENT") || fail "firstmate workspace id"

FMH=$TMP/home
fm_test_spawn_home "$FMH" codex
printf 'on\n' > "$FMH/config/herdr-labels"
# Spawns leave the backlog alone, so a held task can be recovered in step 4.
printf 'manual\n' > "$FMH/config/backlog-backend"
cat > "$FMH/data/backlog.md" <<'EOF'
# Backlog

## In flight

- [ ] own1 - project: own, "quoted" task (repo: project) (kind: ship)
- [ ] own2 - project: waiting task (repo: project) (kind: ship)
- [ ] shr1 - project: shared task (repo: project) (kind: ship)

## Queued

## Done
EOF
run "hold own1" env FM_HOME="$FMH" bash "$ROOT/bin/fm-tasks-axi.sh" hold own1 --kind captain --reason pick

spawn() {  # <id> [fm-spawn arguments...]
  local id=$1
  shift
  env FM_HOME="$FMH" FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 FM_GATE_REFUSE_BYPASS=1 HERDR_SESSION="$S" \
    TEST_SLOT="$TMP/slot-$id" bash "$ROOT/bin/fm-spawn.sh" "$id" "$@"
}
spawn_new() {
  spawn "$1" "$TMP/project" "sh -c 'while :; do sleep 60; done'" --backend herdr --mode no-mistakes --yolo off
}
sync() { run "$1: sync" env FM_HOME="$FMH" bash "$ROOT/bin/fm-herdr-labels.sh" sync; }
meta() { sed -n "s/^$2=//p" "$FMH/state/$1.meta"; }
space() { H workspace list | jq -r --arg w "$1" ".result.workspaces[] | select(.workspace_id == \$w) | $2"; }
pane() { H pane list | jq -r --arg p "$1" ".result.panes[] | select(.pane_id == \$p) | $2"; }
eq() { [ "$2" = "$3" ] || fail "$1: expected '$3', got '$2'"; }
labels() {  # every space name, fm_line, and pane label in the session
  H workspace list | jq -r '.result.workspaces[] | [.workspace_id, .label, .tokens.fm_line // ""] | @tsv'
  H pane list | jq -r '.result.panes[] | [.pane_id, .label // ""] | @tsv'
}

# Step 1: two tasks in their own space and one in firstmate's shared space.
for id in own1 own2 shr1; do
  git clone -q "$TMP/project" "$TMP/slot-$id"
  fm_test_spawn_brief "$FMH" "$id"
  case "$id" in shr1) echo off ;; *) echo on ;; esac > "$FMH/config/herdr-presentation-spaces"
  run "step 1: spawn $id" spawn_new "$id"
done
echo on > "$FMH/config/herdr-presentation-spaces"
printf 'needs-decision [key=k1]: pick\n' | tee "$FMH/state/own2.status" > "$FMH/state/shr1.status"
OWN_WS=$(meta own1 herdr_workspace_id)
OWN_PANE=$(meta own1 herdr_pane_id)
SHR_PANE=$(meta shr1 herdr_pane_id)
TOKEN=$(sed -n 's/^projection_id=//p' "$FMH/state/own1.herdr-presentation")
[ -n "$TOKEN" ] && [ "$OWN_WS" != "$PARENT_WS" ] || fail "step 1: own1 did not get its own space"
eq "step 1: shr1 space" "$(meta shr1 herdr_workspace_id)" "$PARENT_WS"
AGENT=$(meta own1 harness)
[ -n "$AGENT" ] || fail "step 1: own1 recorded no harness"
sync "step 1"
OWN_NAME="└ YOU project · own, quoted task · $AGENT · p:$TOKEN"
eq "step 1: own space" "$(space "$OWN_WS" .label)" "$OWN_NAME"
eq "step 1: fm_line" "$(space "$OWN_WS" .tokens.fm_line)" "$AGENT · own, quoted task"
eq "step 1: own pane" "$(pane "$OWN_PANE" .label)" "YOU project · build · $AGENT"
eq "step 1: shared pane" "$(pane "$SHR_PANE" .label)" "WAIT project · build · $AGENT"
eq "step 1: shared space" "$(space "$PARENT_WS" .label)" firstmate
pass "step 1: '$OWN_NAME' | fm_line '$(space "$OWN_WS" .tokens.fm_line)' | panes '$(pane "$OWN_PANE" .label)', '$(pane "$SHR_PANE" .label)'"

# Step 2: an unchanged fleet costs reads only.
BEFORE=$(labels)
: > "$HERDR_CALLS"
sync "step 2"
[ -s "$HERDR_CALLS" ] || fail "step 2: the second sync never reached Herdr"
if grep -vE '^(workspace|tab|pane) list$' "$HERDR_CALLS" >&2; then fail "step 2: the second sync wrote the calls above"; fi
eq "step 2: labels" "$(labels)" "$BEFORE"
pass "step 2: second sync made $(wc -l < "$HERDR_CALLS") list calls, no write, and every value is unchanged"

# Step 3: names and pane labels are durable; fm_line is not, and sync restores it.
restart_server "step 3"
eq "step 3: own space" "$(space "$OWN_WS" .label)" "$OWN_NAME"
eq "step 3: own pane" "$(pane "$OWN_PANE" .label)" "YOU project · build · $AGENT"
eq "step 3: shared pane" "$(pane "$SHR_PANE" .label)" "WAIT project · build · $AGENT"
LOST=$(space "$OWN_WS" '.tokens.fm_line // "absent"')
sync "step 3"
eq "step 3: labels after sync" "$(labels)" "$BEFORE"
pass "step 3: restart kept the space name and pane labels; fm_line was '$LOST' and sync restored '$(space "$OWN_WS" .tokens.fm_line)'"

# Step 6: draw the captured screen into a grid and read each word's own colour.
run "step 6: viewer start" env PATH="$TMP/viewer-bin:$ORIGINAL_PATH" "$LAB" viewer start "$S"
screen_colours() {
  python3 - "$CAPTURE" > "$TMP/colours" <<'PY'
import re, sys, unicodedata
data = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
grid, row, col, fg = {}, 1, 1, "default"
token = re.compile(r"\x1b\[([0-9:;<=>?]*)[ -/]*([@-~])|\x1b[\]P_^].*?(?:\x07|\x1b\\)|\x1b[ -/]*[0-~]|(.)", re.S)
for m in token.finditer(data):
    args, final, char = m.groups()
    if final in ("H", "f"):
        nums = [int(n or 1) for n in (args or "1;1").split(";")] + [1]
        row, col = nums[0], nums[1]
    elif final == "C":
        col += int(args or 1)
    elif final == "J" and args in ("2", "3"):
        grid.clear()
    elif final == "m":
        codes = [int(c or 0) for c in re.split("[;:]", args or "0")]
        while codes:
            code = codes.pop(0)
            if code in (38, 48):
                size = 3 if codes[:1] == [2] else 1
                value, codes = codes[1:1 + size], codes[1 + size:]
                if code == 38:
                    fg = "#%02x%02x%02x" % tuple(value) if size == 3 else "index %d" % value[0]
            elif code in (0, 39):
                fg = "default"
            elif 30 <= code <= 37 or 90 <= code <= 97:
                fg = "index %d" % code
    elif char == "\r":
        col = 1
    elif char == "\n":
        row += 1
    elif char and char >= " ":
        grid[row, col] = (char, fg)
        col += 2 if unicodedata.east_asian_width(char) in "WF" else 1
for r in sorted({r for r, _ in grid}):
    cells = [grid.get((r, c), (" ", "")) for c in range(1, 121)]
    line = "".join(c for c, _ in cells)
    for m in re.finditer(r"└ (YOU|WAIT) project ", line):
        colours = sorted({cells[i][1] for i in range(m.start(1), m.end(1))})
        print(m.group(1), ",".join(colours), line[m.start():36].rstrip(), sep="\t")
PY
  grep -q '^YOU' "$TMP/colours" && grep -q '^WAIT' "$TMP/colours"
}
wait_for 15 screen_colours || fail "step 6: YOU and WAIT never both appeared on the captured screen: $(cat "$TMP/colours")"
run "step 6: viewer stop" lab viewer stop "$S"
[ -z "${FM_HERDR_LABELS_CAPTURE:-}" ] || cp "$CAPTURE" "$FM_HERDR_LABELS_CAPTURE"
colour_of() { sed -n "s/^$1\t\([^\t]*\)\t.*/\1/p" "$TMP/colours" | sort -u; }
eq "step 6: YOU colour" "$(colour_of YOU)" "#f38ba8"
eq "step 6: WAIT colour" "$(colour_of WAIT)" "#9399b2"
pass "step 6: attached viewer drew YOU in $(colour_of YOU) and WAIT in $(colour_of WAIT)"

# Step 4: recover the renamed task, then relaunch it. Both must stay home.
in_own_space() {  # <what> <old pane>
  local new
  new=$(meta own1 herdr_pane_id)
  eq "$1: recorded space" "$(meta own1 herdr_workspace_id)" "$OWN_WS"
  eq "$1: live space of pane $new" "$(pane "$new" .workspace_id)" "$OWN_WS"
  eq "$1: journal pane" "$(sed -n 's/^pane_id=//p' "$FMH/state/own1.herdr-presentation")" "$new"
  eq "$1: space name" "$(space "$OWN_WS" .label)" "$OWN_NAME"
  eq "$1: panes in the space" "$(space "$OWN_WS" .pane_count)" 1
  eq "$1: task tabs in the session" "$(H tab list | jq '[.result.tabs[] | select(.label == "fm-own1")] | length')" 1
}
run "step 4: recovery spawn" spawn_new own1
RECOVERED=$(meta own1 herdr_pane_id)
[ "$RECOVERED" != "$OWN_PANE" ] || fail "step 4: recovery did not replace the old pane $OWN_PANE"
in_own_space "step 4: recovery"
sync "step 4"
eq "step 4: recovered pane label" "$(pane "$RECOVERED" .label)" "YOU project · build · $AGENT"
restart_server "step 4"
sed -i 's/^harness=.*/harness=codex/' "$FMH/state/own1.meta"
run "step 4: relaunch" spawn own1 --relaunch
in_own_space "step 4: relaunch"
pass "step 4: renamed task stayed in its own space $OWN_WS: recovery moved pane $OWN_PANE to $RECOVERED, relaunch used $(meta own1 herdr_pane_id)"

# Step 5: with its record gone and its shell idle, the renamed space is an orphan.
restart_server "step 5"
eq "step 5: orphan before cleanup" "$(space "$OWN_WS" .label)" "$OWN_NAME"
OTHERS=$(H workspace list | jq -r --arg w "$OWN_WS" '.result.workspaces[] | select(.workspace_id != $w) | .workspace_id + " " + .label')
rm -f "$FMH/state/own1.meta"
run "step 5: cleanup" env FM_HOME="$FMH" FM_ROOT_OVERRIDE="$ROOT" HERDR_SESSION="$S" bash "$ROOT/bin/fm-herdr-session-cleanup.sh"
SPACES=$(H workspace list) || fail "step 5: could not list spaces after cleanup"
jq -e --arg w "$OWN_WS" --arg t "$TOKEN" '(.result.workspaces | type == "array")
  and all(.result.workspaces[]; .workspace_id != $w and (.label | contains($t) | not))' <<<"$SPACES" >/dev/null \
  || { cat "$TMP/run.log" >&2; fail "step 5: the renamed space $OWN_WS is still open"; }
GONE=$(H workspace get "$OWN_WS" 2>&1) && fail "step 5: Herdr still returns space $OWN_WS"
[ ! -e "$FMH/state/own1.herdr-presentation" ] || fail "step 5: the journal was not retired"
eq "step 5: other spaces" "$(jq -r '.result.workspaces[] | .workspace_id + " " + .label' <<<"$SPACES")" "$OTHERS"
pass "step 5: cleanup removed space $OWN_WS ($(grep -o '"code":"[^"]*"' <<<"$GONE" | head -n 1)), retired its journal, and kept the other $(wc -l <<<"$OTHERS") spaces"

echo "Herdr $(H status --json | jq -r .client.version) lab $S: ALL-PASS"
