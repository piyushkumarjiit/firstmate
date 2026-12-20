#!/usr/bin/env bash
# Tests for C6 Collie decision cards:
#   - fm-captain-hold.sh --choice <id>=<mode>:<label> and `choices`
#   - fm-collie-ask.sh safety gates (no token, security-destructive, choiceless)
#   - fm-collie-ask.sh POST + re-hold retirement + fm-procevent-collie.sh poll/answers
#     routing `done` vs `release` and away-mode refusal of `release`
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
TASKS_AXI_BIN=$(command -v tasks-axi || true)
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "skip: curl not found"; exit 0; }

# shellcheck source=tests/captain-hold-helpers.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-collie-cards)
export FM_NTFY_DISABLED=0
CAPTAIN_HOLD="$ROOT/bin/fm-captain-hold.sh"
COLLIE_ASK="$ROOT/bin/fm-collie-ask.sh"
COLLIE_PROCEVENT="$ROOT/bin/fm-procevent-collie.sh"

new_collie_home() {
  local name=$1 home
  home=$(make_home "$name")
  mkdir -p "$home/config" "$home/state/procevent" "$home/data"
  printf 'backlog-backend=manual\n' > "$home/config/backlog"
  printf '%s\n' "$home"
}

test_captain_hold_records_and_reads_choices_with_close_mode() {
  local home out
  home=$(new_collie_home choices-mode)
  run_captain "$home" hold call-choices --title "Pick deployment mode" \
    --reason "Choose how to proceed" \
    --choice "opt_a=done:Record decision only" \
    --choice "opt_b=release:Resume and merge PR" >/dev/null \
    || fail "captain hold with --choice failed"

  out=$(FM_HOME="$home" "$CAPTAIN_HOLD" choices call-choices) \
    || fail "captain hold choices failed"
  assert_contains "$out" $'opt_a\tdone\tRecord decision only' "missing opt_a done choice"
  assert_contains "$out" $'opt_b\trelease\tResume and merge PR' "missing opt_b release choice"

  # Re-hold without --choice preserves existing choices.
  run_captain "$home" hold call-choices --reason "Clarified question" >/dev/null \
    || fail "idempotent re-hold failed"
  out=$(FM_HOME="$home" "$CAPTAIN_HOLD" choices call-choices)
  assert_contains "$out" $'opt_a\tdone\tRecord decision only' "re-hold dropped opt_a choice"

  # A hold that starts a new epoch after the call was settled, without --choice, asks a new question.
  local settled_decision="$TMP_ROOT/choices-settled.md"
  printf 'Record decision only.\n' > "$settled_decision"
  run_captain "$home" answer call-choices --decision-file "$settled_decision" --release >/dev/null \
    || fail "releasing call-choices failed"
  FM_CAPTAIN_HOLD_NOW="2026-12-19T12:00:00Z" \
    run_captain "$home" hold call-choices --reason "A different question" >/dev/null \
    || fail "new-epoch re-hold failed"
  out=$(FM_HOME="$home" "$CAPTAIN_HOLD" choices call-choices)
  [ -z "$out" ] || fail "new-epoch hold without --choice kept the previous call's choices: $out"

  # Single --choice must be rejected.
  if run_captain "$home" hold call-one --title "Bad choice count" \
    --reason "Only one option" --choice "only=done:Single option" >/dev/null 2>&1; then
    fail "single --choice should have failed"
  fi
  pass "fm-captain-hold records, validates, and reads --choice <id>=<mode>:<label>"
}

test_collie_ask_refuses_security_destructive_and_choiceless_holds() {
  local home log_file
  home=$(new_collie_home collie-gates)
  log_file="$TMP_ROOT/unexpected-post.log"
  : > "$log_file"

  # 1. Missing config/collie-token -> silent exit 0 no-op.
  run_captain "$home" hold call-notoken --title "No token" --reason "Proceed?" \
    --choice "a=done:Approve option A" --choice "b=release:Release work" >/dev/null \
    || fail "hold without collie-token failed"
  FM_HOME="$home" "$COLLIE_ASK" post call-notoken || fail "post without token should exit 0"
  [ ! -f "$home/state/procevent/collie-asks.tsv" ] || fail "posted without token"

  # Configure token (0600) and unreachable URL (should never be contacted when gated).
  printf 'test-collie-token\n' > "$home/config/collie-token"
  chmod 0600 "$home/config/collie-token"
  printf 'http://127.0.0.1:1\n' > "$home/config/collie-url"

  # 2. Security-destructive hold -> silent exit 0 no-op.
  run_captain "$home" hold call-sec --title "Rotate root key" --reason "Rotate?" \
    --security-destructive \
    --choice "a=done:Approve rotation" --choice "b=done:Decline rotation" >/dev/null \
    || fail "security-destructive hold failed"
  FM_HOME="$home" "$COLLIE_ASK" post call-sec || fail "post on security hold should exit 0"
  [ ! -f "$home/state/procevent/collie-asks.tsv" ] || fail "posted for security-destructive hold"

  # 3. Choiceless hold -> silent exit 0 no-op.
  run_captain "$home" hold call-nochoice --title "Freeform" --reason "What do you think?" >/dev/null \
    || fail "choiceless hold failed"
  FM_HOME="$home" "$COLLIE_ASK" post call-nochoice || fail "post on choiceless hold should exit 0"
  [ ! -f "$home/state/procevent/collie-asks.tsv" ] || fail "posted for choiceless hold"

  pass "fm-collie-ask refuses silently when token missing, security-destructive, or choiceless"
}

test_collie_ask_posts_and_procevent_routes_done_vs_release_and_refuses_away_release() {
  local home srv_state srv_pid port_file port
  home=$(new_collie_home collie-e2e)
  srv_state="$TMP_ROOT/collie-server-state.json"
  port_file="$TMP_ROOT/collie-server.port"

  python3 -I - "$srv_state" "$port_file" <<'PY' &
import http.server, json, sys, urllib.parse

state_path, port_path = sys.argv[1:3]
data = {"asks": {}, "posts": [], "deletes": [], "seq": 0}
def save():
    with open(state_path, "w") as f:
        json.dump(data, f)
save()

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def authorized(self):
        if self.headers.get("Authorization") == "Bearer test-collie-token":
            return True
        self.send_response(401); self.end_headers()
        return False
    def do_POST(self):
        if not self.authorized(): return
        if self.path != "/api/client/ask":
            self.send_response(404); self.end_headers(); return
        ln = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(ln).decode())
        data["seq"] += 1
        aid = f"ask-{data['seq']}"
        req_id = body["requestId"]
        data["asks"][aid] = {"id": aid, "requestId": req_id, "state": "open", "body": body, "answer": None}
        data["posts"].append(req_id)
        save()
        resp = json.dumps({"id": aid, "requestId": req_id, "state": "open"}).encode()
        self.send_response(201)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(resp)
    def do_GET(self):
        if not self.authorized(): return
        parsed = urllib.parse.urlparse(self.path)
        if not parsed.path.startswith("/api/client/ask/"):
            self.send_response(404); self.end_headers(); return
        aid = parsed.path.split("/")[-1]
        entry = data["asks"].get(aid)
        if not entry:
            self.send_response(404); self.end_headers(); return
        # Read latest state from disk in case test updated answer
        with open(state_path) as f:
            disk = json.load(f)
        cur = disk["asks"].get(aid, entry)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"id": aid, "state": cur["state"], "answer": cur.get("answer")}).encode())
    def do_DELETE(self):
        if not self.authorized(): return
        aid = self.path.split("/")[-1]
        data["deletes"].append(aid)
        if aid in data["asks"]:
            data["asks"][aid]["state"] = "withdrawn"
        save()
        self.send_response(200); self.end_headers()

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
  srv_pid=$!
  # shellcheck disable=SC2064
  trap "kill $srv_pid 2>/dev/null || true" RETURN

  local tries=0
  while [ ! -s "$port_file" ] && [ "$tries" -lt 40 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  [ -s "$port_file" ] || fail "mock Collie server did not start"
  port=$(cat "$port_file")

  printf 'test-collie-token\n' > "$home/config/collie-token"
  chmod 0600 "$home/config/collie-token"
  printf 'http://127.0.0.1:%s\n' "$port" > "$home/config/collie-url"

  # Hold task 1 with done + release choices; hook posts ask-1.
  FM_CAPTAIN_HOLD_NOW="2026-12-19T10:00:00Z" \
    run_captain "$home" hold call-e2e-1 --title "Ship PR 4?" --reason "Merge or hold?" \
    --choice "ship=release:Merge the PR now" \
    --choice "defer=done:Defer decision" >/dev/null || fail "hold call-e2e-1 failed"

  [ -s "$home/state/procevent/collie-asks.tsv" ] || fail "collie-asks.tsv was not written"
  assert_contains "$(cat "$home/state/procevent/collie-asks.tsv")" "call-e2e-1" "TSV missing call-e2e-1"

  # Re-hold with a new hold-set timestamp -> retires ask-1 and posts ask-2.
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" unhold call-e2e-1 >/dev/null 2>&1 || fail "unhold failed"
  FM_CAPTAIN_HOLD_NOW="2026-12-19T10:05:00Z" \
    run_captain "$home" hold call-e2e-1 --reason "Re-opened: Merge or hold?" \
    --choice "ship=release:Merge the PR now" \
    --choice "defer=done:Defer decision" >/dev/null \
    || fail "re-hold call-e2e-1 failed"

  python3 -I - "$srv_state" <<'PY' || fail "re-hold did not retire ask-1 and post ask-2"
import json, sys
d = json.load(open(sys.argv[1]))
assert "ask-1" in d["deletes"], d
assert len(d["posts"]) == 2, d
PY

  # Mark ask-2 answered with option 1 (ship=release) and poll.
  python3 -I - "$srv_state" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["asks"]["ask-2"]["state"] = "answered"
d["asks"]["ask-2"]["answer"] = {"choice": "option", "option": 1}
with open(p, "w") as f:
    json.dump(d, f)
PY

  local result_file="$TMP_ROOT/poll-result-1.json"
  FM_HOME="$home" FM_COLLIE_POLL_WAIT=1 "$COLLIE_PROCEVENT" poll > "$result_file" \
    || fail "collie procevent poll failed"
  [ "$(FM_HOME="$home" "$COLLIE_PROCEVENT" classify "$result_file")" = "answered" ] || fail "unexpected classify"
  grep -q 'call-e2e-1' "$home/state/procevent/collie-asks.tsv" \
    || fail "poll dropped the ask before its captured answer was fed, so a failed capture would lose the answer"

  local answers_out
  answers_out=$(FM_HOME="$home" "$COLLIE_PROCEVENT" answers "$result_file") \
    || fail "collie procevent answers failed"
  assert_contains "$answers_out" $'call-e2e-1\tship\tMerge the PR now\trelease' "missing release mode in answers"
  [ ! -s "$home/state/procevent/collie-asks.tsv" ] || fail "TSV row was not deleted after answers"

  # Away mode must refuse `release` via fm-captain-hold.sh answers.
  FM_HOME="$home" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null 2>&1 || fail "afk enter failed"
  local away_out
  away_out=$(printf '%s\n' "$answers_out" | FM_HOME="$home" "$CAPTAIN_HOLD" answers --source "collie-asks")
  assert_contains "$away_out" "refused: call-e2e-1" "away mode did not refuse release"
  rm -f "$home/state/.afk-contract"

  # A security-destructive hold marked only by the reason tag must not post a card.
  run_captain "$home" hold call-e2e-sec --title "Rotate prod key" \
    --reason "[security-destructive] rotate prod key?" \
    --choice "a=release:Rotate" --choice "b=done:Skip" >/dev/null || fail "tagged security hold failed"
  python3 -I - "$srv_state" <<'PY' || fail "tagged security-destructive hold posted a Collie card"
import json, sys
d = json.load(open(sys.argv[1]))
assert len(d["posts"]) == 2, d
PY

  # Now test `done` mode (option 2) closes the hold cleanly.
  FM_CAPTAIN_HOLD_NOW="2026-12-19T10:10:00Z" \
    run_captain "$home" hold call-e2e-2 --title "Choose mode" --reason "Pick one" \
    --choice "go=release:Release work" \
    --choice "close_it=done:Close decision" >/dev/null || fail "hold call-e2e-2 failed"
  python3 -I - "$srv_state" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["asks"]["ask-3"]["state"] = "answered"
d["asks"]["ask-3"]["answer"] = {"choice": "option", "option": 2}
with open(p, "w") as f:
    json.dump(d, f)
PY
  local tsv_file="$home/state/procevent/collie-asks.tsv" ghost_tmp="$TMP_ROOT/collie-asks-ghost.tsv"
  { printf 'fm-call-ghost-0\tcall-ghost\t0\task-999\n'; cat "$tsv_file"; } > "$ghost_tmp"
  mv -f "$ghost_tmp" "$tsv_file"
  local result_file2="$TMP_ROOT/poll-result-2.json"
  FM_HOME="$home" FM_COLLIE_POLL_WAIT=1 "$COLLIE_PROCEVENT" poll > "$result_file2" || fail "poll 2 failed"
  local answers_out2
  answers_out2=$(FM_HOME="$home" "$COLLIE_PROCEVENT" answers "$result_file2")
  assert_contains "$answers_out2" $'call-e2e-2\tclose_it\tClose decision\tdone' "missing done mode in answers"
  if grep -q 'call-ghost' "$tsv_file"; then
    fail "poll kept tracking an ask the server no longer knows (404)"
  fi
  local close_out
  close_out=$(printf '%s\n' "$answers_out2" | FM_HOME="$home" "$CAPTAIN_HOLD" answers --source "collie-asks")
  assert_contains "$close_out" "closed: call-e2e-2" "done mode did not close call-e2e-2"

  # Escalating a still-held carded call to security-destructive retires its live card.
  local esc_id esc_ask esc_flag
  for esc_id in call-esc-flag call-esc-tag; do
    run_captain "$home" hold "$esc_id" --title "Escalate $esc_id" --reason "Go ahead?" \
      --choice "go=release:Go" --choice "skip=done:Skip" >/dev/null || fail "hold $esc_id failed"
    esc_ask=$(awk -F'\t' -v id="$esc_id" '$2 == id { print $4 }' "$tsv_file")
    [ -n "$esc_ask" ] || fail "$esc_id did not post a card before escalation"
    if [ "$esc_id" = call-esc-flag ]; then
      run_captain "$home" hold "$esc_id" --reason "Go ahead? (destructive)" --security-destructive >/dev/null \
        || fail "flag escalation of $esc_id failed"
    else
      run_captain "$home" hold "$esc_id" --reason "[security-destructive] Go ahead?" >/dev/null \
        || fail "tag escalation of $esc_id failed"
    fi
    python3 -I - "$srv_state" "$esc_ask" <<'PY' || fail "escalated $esc_id kept its live Collie card"
import json, sys
d = json.load(open(sys.argv[1]))
assert sys.argv[2] in d["deletes"], d
PY
    if grep -q "$esc_id" "$tsv_file"; then
      fail "escalated $esc_id is still tracked in collie-asks.tsv"
    fi
    esc_flag=$(FM_HOME="$home" "$CAPTAIN_HOLD" choices "$esc_id") || fail "choices $esc_id failed"
    [ -z "$esc_flag" ] || fail "security-destructive $esc_id still offers remote choices: $esc_flag"
  done

  # Documented re-hold flow: ask-A is being polled, the task is re-held, ask-B is posted,
  # then ask-A settles. Feeding ask-A's settled result must not untrack ask-B.
  local old_req old_ask new_req new_ask settled_file
  FM_CAPTAIN_HOLD_NOW="2026-12-19T11:00:00Z" \
    run_captain "$home" hold call-rehold --title "Pick DB" --reason "Which DB?" \
    --choice "pg=done:Postgres" --choice "my=done:MySQL" >/dev/null || fail "hold call-rehold failed"
  old_req=$(awk -F'\t' '$2 == "call-rehold" { print $1 }' "$tsv_file")
  old_ask=$(awk -F'\t' '$2 == "call-rehold" { print $4 }' "$tsv_file")
  [ -n "$old_req" ] || fail "call-rehold did not post its first card"
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" unhold call-rehold >/dev/null 2>&1 || fail "unhold call-rehold failed"
  FM_CAPTAIN_HOLD_NOW="2026-12-19T11:05:00Z" \
    run_captain "$home" hold call-rehold --reason "Which DB, again?" \
    --choice "pg=done:Postgres" --choice "my=done:MySQL" >/dev/null || fail "re-hold call-rehold failed"
  new_req=$(awk -F'\t' '$2 == "call-rehold" { print $1 }' "$tsv_file")
  [ -n "$new_req" ] && [ "$new_req" != "$old_req" ] || fail "re-hold did not post a new card"
  settled_file="$TMP_ROOT/poll-result-settled.json"
  python3 -I -c 'import json,sys; print(json.dumps({"requestId": sys.argv[1], "taskId": "call-rehold", "askId": sys.argv[2], "state": "withdrawn", "answer": None, "choices": []}))' \
    "$old_req" "$old_ask" > "$settled_file"
  FM_HOME="$home" "$COLLIE_PROCEVENT" reconciles "$settled_file" >/dev/null || fail "reconciles on settled ask failed"
  FM_HOME="$home" "$COLLIE_PROCEVENT" answers "$settled_file" >/dev/null || fail "answers on settled ask failed"
  [ "$(awk -F'\t' '$2 == "call-rehold" { print $1 }' "$tsv_file")" = "$new_req" ] \
    || fail "settling the retired ask untracked the live card for the re-held question"

  # A still-held re-hold with a different --choice list is a new question: retire and re-post.
  new_ask=$(awk -F'\t' '$2 == "call-rehold" { print $4 }' "$tsv_file")
  run_captain "$home" hold call-rehold --reason "Which DB, final?" \
    --choice "pg=done:Postgres" --choice "lite=done:SQLite" >/dev/null || fail "choice-change re-hold failed"
  python3 -I - "$srv_state" "$new_ask" <<'PY' || fail "changed choices did not retire the previous card"
import json, sys
d = json.load(open(sys.argv[1]))
assert sys.argv[2] in d["deletes"], d
PY
  local changed_req
  changed_req=$(awk -F'\t' '$2 == "call-rehold" { print $1 }' "$tsv_file")
  [ -n "$changed_req" ] && [ "$changed_req" != "$new_req" ] || fail "changed choices did not post a new card"

  # A free-text answer never closes or releases a hold; only explicit choices do.
  local own_file own_out
  own_file="$TMP_ROOT/poll-result-own.json"
  python3 -I -c 'import json,sys; print(json.dumps({"requestId": sys.argv[1], "taskId": "call-rehold", "askId": "x", "state": "answered", "answer": {"choice": "own", "text": "not now, ask me tomorrow"}, "choices": [{"id": "pg", "mode": "done", "label": "Postgres"}, {"id": "lite", "mode": "done", "label": "SQLite"}]}))' \
    "fm-own-text-fixture" > "$own_file"
  own_out=$(FM_HOME="$home" "$COLLIE_PROCEVENT" answers "$own_file") || fail "answers on own text failed"
  [ -z "$own_out" ] || fail "free-text Collie answer produced a closing keyed answer: $own_out"

  # Settling the call in the Firstmate session retires its live Collie card and TSV row.
  local live_ask live_decision="$TMP_ROOT/rehold-decision.md"
  live_ask=$(awk -F'\t' '$2 == "call-rehold" { print $4 }' "$tsv_file")
  [ -n "$live_ask" ] || fail "call-rehold has no live card before the in-session answer"
  printf 'Use Postgres.\n' > "$live_decision"
  run_captain "$home" answer call-rehold --decision-file "$live_decision" >/dev/null \
    || fail "in-session answer of call-rehold failed"
  python3 -I - "$srv_state" "$live_ask" <<'PY' || fail "in-session answer left the Collie card open"
import json, sys
d = json.load(open(sys.argv[1]))
assert sys.argv[2] in d["deletes"], d
PY
  if grep -q 'call-rehold' "$tsv_file"; then
    fail "in-session answer left call-rehold tracked in collie-asks.tsv"
  fi

  pass "fm-collie-ask posts, retires on re-hold, and fm-procevent-collie routes done vs release"
}

test_collie_arm_refuses_unbound_source() {
  local home out
  home=$(new_collie_home collie-arm-unbound)
  printf 'test-collie-token\n' > "$home/config/collie-token"
  chmod 0600 "$home/config/collie-token"
  if out=$(FM_HOME="$home" "$COLLIE_PROCEVENT" arm 2>&1); then
    fail "arm succeeded while collie-asks is unbound: $out"
  fi
  assert_contains "$out" "not bound" "arm refusal did not name the missing binding"
  pass "fm-procevent-collie arm refuses while collie-asks is unbound"
}

test_collie_ask_posts_option_labels_exactly_as_declared() {
  # Oracle: the card option labels are the --choice labels the captain call declared,
  # verbatim and in order; a stray line ending from the choices listing must not leak in.
  local home body_file port_file srv_pid port tries=0
  home=$(new_collie_home collie-labels)
  body_file="$TMP_ROOT/collie-labels-post.json"
  port_file="$TMP_ROOT/collie-labels.port"
  python3 -I - "$body_file" "$port_file" <<'PY' &
import http.server, json, sys
body_path, port_path = sys.argv[1:3]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with open(body_path, "wb") as f: f.write(b)
        out = json.dumps({"id": "ask-1"}).encode()
        self.send_response(201); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(port_path, "w") as f: f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
  srv_pid=$!
  # shellcheck disable=SC2064
  trap "kill $srv_pid 2>/dev/null || true" RETURN
  while [ ! -s "$port_file" ] && [ "$tries" -lt 40 ]; do sleep 0.1; tries=$((tries + 1)); done
  [ -s "$port_file" ] || fail "label mock Collie server did not start"
  port=$(cat "$port_file")
  printf 'test-collie-token\n' > "$home/config/collie-token"
  chmod 0600 "$home/config/collie-token"
  printf 'http://127.0.0.1:%s\n' "$port" > "$home/config/collie-url"

  run_captain "$home" hold call-labels --title "Pick a database" --reason "Which database?" \
    --choice "pg=done:Postgres" --choice "lite=done:SQLite" --choice "later=release:Decide later" >/dev/null \
    || fail "hold call-labels failed"
  [ -s "$body_file" ] || fail "no Collie card was posted for call-labels"
  python3 -I - "$body_file" <<'PY' || fail "posted option labels differ from the declared --choice labels"
import json, sys
labels = [o["label"] for o in json.load(open(sys.argv[1]))["options"]]
assert labels == ["Postgres", "SQLite", "Decide later"], labels
PY
  pass "fm-collie-ask posts option labels exactly as the --choice labels declare"
}

test_captain_hold_records_and_reads_choices_with_close_mode
test_collie_arm_refuses_unbound_source
test_collie_ask_refuses_security_destructive_and_choiceless_holds
test_collie_ask_posts_and_procevent_routes_done_vs_release_and_refuses_away_release
test_collie_ask_posts_option_labels_exactly_as_declared

echo "# fm-collie-cards.test.sh: all assertions passed"
