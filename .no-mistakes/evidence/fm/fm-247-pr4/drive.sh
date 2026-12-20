#!/usr/bin/env bash
# Live driver for PR4 (C6 Collie cards + C7 wave gate) against a disposable lab home.
set -u
WT=$1 SCR=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$WT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || { echo "lab create failed"; exit 1; }
mkdir -p "$LAB/state/procevent" "$LAB/fakebin"
cat > "$LAB/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
done_keep = 10
TOML
printf '## In flight\n\n## Queued\n\n## Done\n' > "$LAB/data/backlog.md"
printf 'backlog-backend=manual\n' > "$LAB/config/backlog"
for t in tmux treehouse no-mistakes gh-axi; do printf '#!/bin/sh\nexit 0\n' > "$LAB/fakebin/$t"; chmod +x "$LAB/fakebin/$t"; done
SRVPID=""
cleanup() { [ -z "$SRVPID" ] || kill "$SRVPID" 2>/dev/null; wait 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT
export REAL_TASKS_AXI=$(command -v tasks-axi)
ch() { PATH="$LAB/fakebin:$PATH" FM_HOME="$LAB" "$WT/bin/fm-captain-hold.sh" "$@"; }
step() { printf '\n=== %s ===\n' "$*"; }

########## C6: Collie cards ##########
step "C6.0 mock Collie server on 127.0.0.1 (synthetic)"
python3 -I "$SCR/collie_mock.py" "$SCR/collie-state.json" "$SCR/collie.port" &
SRVPID=$!
for _ in $(seq 40); do [ -s "$SCR/collie.port" ] && break; sleep 0.1; done
PORT=$(cat "$SCR/collie.port"); echo "port=$PORT"
dump() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps({"posts":d["posts"],"deletes":d["deletes"]}))' "$SCR/collie-state.json"; }

step "C6.1 no token: card-eligible hold posts nothing (live activation stays off)"
ch hold dec-a --title "Pick deploy window" --reason "Which window?" --choice "am=done:Morning" --choice "pm=done:Evening" >/dev/null; echo "hold rc=$?"
dump; ls "$LAB/state/procevent/"

printf 'lab-token\n' > "$LAB/config/collie-token"; chmod 0600 "$LAB/config/collie-token"
printf 'http://127.0.0.1:%s\n' "$PORT" > "$LAB/config/collie-url"

step "C6.2 token minted: hold with 2 choices posts a card"
ch hold dec-b --title "Pick deploy window" --reason "Which window for the deploy?" --choice "am=done:Morning" --choice "pm=release:Evening" >/dev/null; echo "hold rc=$?"
dump
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); [print(json.dumps(a["body"])) for a in d["asks"].values()]' "$SCR/collie-state.json"
echo "TSV:"; cat "$LAB/state/procevent/collie-asks.tsv"; stat -c 'tsv mode=%a' "$LAB/state/procevent/collie-asks.tsv"

step "C6.3 security-destructive hold with choices: no card"
ch hold dec-sec --title "Drop prod DB" --reason "Drop it?" --security-destructive --choice "y=done:Yes" --choice "n=done:No" >/dev/null; echo "hold rc=$?"
dump; echo "choices(dec-sec)=[$(ch choices dec-sec)]"

step "C6.4 phone answer: tap option 1 on dec-b card -> poll -> answers -> hold settled"
python3 -I - "$SCR/collie-state.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
for a in d["asks"].values():
    if "dec-b" in a["requestId"]: a["state"]="answered"; a["answer"]={"choice":"option","option":1}
json.dump(d,open(p,"w"))
PY
FM_HOME="$LAB" FM_COLLIE_POLL_WAIT=1 timeout 30 "$WT/bin/fm-procevent-collie.sh" poll > "$SCR/poll.json"; echo "poll rc=$?"; cat "$SCR/poll.json"
ans=$(FM_HOME="$LAB" "$WT/bin/fm-procevent-collie.sh" answers "$SCR/poll.json"); echo "answers rows: $ans"
printf '%s\n' "$ans" | ch answers --any-origin --source collie-asks; echo "answers rc=$?"
echo "TSV after:"; cat "$LAB/state/procevent/collie-asks.tsv"
(cd "$LAB" && tasks-axi show dec-b --full) | grep -iE 'status|hold|answer' | head -8

step "C6.5 answer in session -> Collie card retired (DELETE) and TSV row removed"
ch hold dec-c --title "Name the release" --reason "Which name?" --choice "x=done:Xenon" --choice "y=done:Yttrium" >/dev/null
echo "TSV before:"; cat "$LAB/state/procevent/collie-asks.tsv"; dump
printf 'Go with Xenon\n' > "$SCR/decision.txt"
ch answer dec-c --decision-file "$SCR/decision.txt" >/dev/null; echo "answer rc=$?"
echo "TSV after:"; cat "$LAB/state/procevent/collie-asks.tsv"; dump

step "C6.6 adversarial: typed free-text reply on a card does not close hold"
ch hold dec-d --title "Free text" --reason "Pick?" --choice "a=done:A" --choice "b=done:B" >/dev/null
python3 -I - "$SCR/collie-state.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
for a in d["asks"].values():
    if "dec-d" in a["requestId"]: a["state"]="answered"; a["answer"]={"choice":"own","text":"just do whatever"}
json.dump(d,open(p,"w"))
PY
FM_HOME="$LAB" FM_COLLIE_POLL_WAIT=1 timeout 30 "$WT/bin/fm-procevent-collie.sh" poll > "$SCR/poll2.json"; echo "poll rc=$?"
ans=$(FM_HOME="$LAB" "$WT/bin/fm-procevent-collie.sh" answers "$SCR/poll2.json"); echo "answers rows: [$ans]"
echo "dec-d still open? $(ch open dec-d >/dev/null 2>&1 && echo yes || echo no)"

########## C7: wave gate ##########
step "C7.0 gh stub (logs every call) + charter + wave tasks"
API="$SCR/api"; mkdir -p "$API" "$SCR/ghbin"
cat > "$SCR/ghbin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SCR/gh-calls.log"
[ "\${1:-}" = api ] || { echo "non-api gh call refused by stub" >&2; exit 1; }
ep=\${!#}
case "\$ep" in
  repos/org/app/pulls/10) cat "$API/pr.json" ;;
  "repos/org/app/actions/runs?head_sha="*) cat "$API/runs.json" ;;
  repos/org/app/actions/runs/*/jobs*) id=\${ep#repos/org/app/actions/runs/}; id=\${id%%/*}; cat "$API/jobs-\$id.json" ;;
  repos/org/app/compare/*) cat "$API/compare.json" ;;
  *) echo "unexpected \$ep" >&2; exit 1 ;;
esac
EOF
chmod +x "$SCR/ghbin/gh"
echo '{"merged":true,"merge_commit_sha":"abc123","merged_at":"2026-12-19T10:00:00Z","base":{"sha":"base0"}}' > "$API/pr.json"
echo '{"files":[{"filename":"src/x.py"}]}' > "$API/compare.json"
printf 'Wave 1: ship X\n' > "$SCR/charter.md"
ch hold charter-w1 --title "Approve wave 1 charter" --reason "Sign" >/dev/null
ch answer charter-w1 --decision-file "$SCR/charter.md" >/dev/null
(cd "$LAB" && tasks-axi add w1-a "Wave1 A" --repo app && tasks-axi add w2-a "Wave2 A" --repo app --blocked-by w1-a) >/dev/null
printf 'pr=https://github.com/org/app/pull/10\n' > "$LAB/state/w1-a.meta"
gate() { PATH="$SCR/ghbin:$LAB/fakebin:$PATH" FM_HOME="$LAB" "$WT/bin/fm-wave-gate.sh" app w1 --charter "$SCR/charter.md" --charter-task charter-w1 --job e2e --wave-tasks w1-a --next-tasks w2-a "$@"; }
cnt() { cat "$LAB/state/wave-gate-app-w1.failures" 2>/dev/null || echo none; }

step "C7.1 no Actions run yet -> pending exit 3, counter untouched"
echo '{"workflow_runs":[]}' > "$API/runs.json"
gate; echo "rc=$? failures=$(cnt)"
step "C7.2 job in_progress -> pending exit 3 (twice), counter untouched, no hold"
echo '{"workflow_runs":[{"id":7,"status":"in_progress"}]}' > "$API/runs.json"
echo '{"jobs":[{"name":"e2e","status":"in_progress","conclusion":null}]}' > "$API/jobs-7.json"
gate; echo "rc=$? failures=$(cnt)"; gate; echo "rc=$? failures=$(cnt)"
echo "w2-a held? $(ch open w2-a >/dev/null 2>&1 && echo yes || echo no)"
step "C7.3 adversarial: failed job + unrelated waiting run -> failure exit 1 (not masked as pending)"
echo '{"workflow_runs":[{"id":7,"status":"completed"},{"id":8,"status":"waiting"}]}' > "$API/runs.json"
echo '{"jobs":[{"name":"e2e","status":"completed","conclusion":"failure"}]}' > "$API/jobs-7.json"
echo '{"jobs":[{"name":"deploy","status":"waiting"}]}' > "$API/jobs-8.json"
gate; echo "rc=$? failures=$(cnt)"
step "C7.4 second failure -> exit 2 and captain hold on first next task"
gate; echo "rc=$? failures=$(cnt)"
echo "w2-a held? $(ch open w2-a >/dev/null 2>&1 && echo yes || echo no)"
(cd "$LAB" && tasks-axi show w2-a --full) | grep -i 'wave gate' | head -2
step "C7.5 CI green -> pass exit 0, next task unblocked, receipt written"
(cd "$LAB" && tasks-axi unhold w2-a) >/dev/null 2>&1 || PATH="$LAB/fakebin:$PATH" FM_HOME="$LAB" "$WT/bin/fm-tasks-axi.sh" unhold w2-a >/dev/null 2>&1
echo '{"jobs":[{"name":"e2e","status":"completed","conclusion":"success"}]}' > "$API/jobs-7.json"
echo '{"workflow_runs":[{"id":7,"status":"completed"}]}' > "$API/runs.json"
printf '<testsuite tests="4" failures="0" errors="0" skipped="0"/>\n' > "$SCR/junit.xml"
gate --junit "$SCR/junit.xml" --test-paths tests/acceptance/; echo "rc=$? failures=$(cnt)"
cat "$LAB/state/wave-gate-app-w1.passed"
(cd "$LAB" && tasks-axi show w2-a --full) | grep -iE 'blocked' || echo "w2-a: no blocked-by remaining"
step "C7.6 never merges: every gh call issued by the gate"
sort -u "$SCR/gh-calls.log"
grep -Eiq 'merge[^_]|pr merge|-X (PUT|POST|PATCH)|--method' "$SCR/gh-calls.log" && echo "WRITE/MERGE CALL FOUND" || echo "no merge or write API calls"
