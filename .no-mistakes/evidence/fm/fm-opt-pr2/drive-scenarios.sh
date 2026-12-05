#!/usr/bin/env bash
# Live driver: runs bin/fm-optimizer-digest.sh against a disposable FM_HOME.
set -u
WT="$1"; S="$WT/bin/fm-optimizer-digest.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-opt-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
D=$LAB/data; mkdir -p $D $LAB/state $LAB/config
run() { echo "\$ fm-optimizer-digest.sh $*"; env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME=$LAB "$S" "$@"; echo "exit=$?"; }
ts() { touch -d "2026-11-20T12:00:00Z" "$1"; }

echo "=== S1: empty home -> NO_ACTIONABLE_CLUSTERS ==="
run --date 2026-11-22 --out-dir $LAB/out0
cat $LAB/out0/2026-11-22.md

echo; echo "=== S2: recurring review finding across 3 tasks + spend failures -> actionable ==="
for t in t1 t2 t3; do mkdir -p $D/$t; printf 'project=~/code/widget\n' > $LAB/state/$t.meta
cat > $D/$t/drive.log <<L
[fm-deliver] Running axi run in ~/.treehouse/wt-$t: no-mistakes axi run
findings[1]{id,severity,file,line,description,action}:
  F1,warning,bin/x.sh,12,Missing quote around \$VAR at ~/.treehouse/wt-$t/bin/x.sh:12 token=ghp_abcdEFGH1234,auto-fix
[fm-deliver] Parked at gate 'review', appended needs-decision to /x/status
L
ts $D/$t/drive.log; done
cat > $D/pipeline-spend.jsonl <<'J'
{"source":"no-mistakes-state","recorded_at":"2026-11-21T10:00:00Z","repo":"~/code/widget","task":"t1","runs":[{"id":"r1","status":"failed","duration_ms":3000000},{"id":"r2","status":"completed","duration_ms":10}],"purposes":[{"purpose":"review-fix","invocations":2,"duration_ms":600000}]}
{"source":"no-mistakes-state","recorded_at":"2026-10-01T10:00:00Z","repo":"~/code/widget","task":"old","runs":[{"id":"r9","status":"failed","duration_ms":99999999}]}
J
run --date 2026-11-22 --out-dir $LAB/out1
cat $LAB/out1/2026-11-22.md
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(json.dumps({"summary":d["summary"],"sources_status":d["sources_status"],"clusters":[{k:c[k] for k in ("repo","source_kind","step","signature","occurrences","manual_approvals","failed_minutes","sample_tasks","sample_excerpts")} for c in d["actionable_clusters"]]},indent=1))' $LAB/out1/2026-11-22.json
echo "--- leak check (expect no ghp_ / ~ / old run 99999999):"; grep -c 'ghp_abcd\|~\|99999999' $LAB/out1/2026-11-22.* || true
rm -f $D/pipeline-spend.jsonl; rm -rf $D/t1 $D/t2 $D/t3

echo; echo "=== S3: respond failed then retry -> exactly 1 approval ==="
mkdir -p $D/a1; cat > $D/a1/drive.log <<'L'
[fm-deliver] Parked at gate 'review', appended needs-decision to /x/status
[fm-deliver] Running respond in /wt/a1: no-mistakes axi respond --step review --action approve
[fm-deliver] respond failed (exit 1); leaving the gate open
[fm-deliver] Running respond in /wt/a1: no-mistakes axi respond --step review --action approve
[fm-deliver] Resolved gate 'gate-review': firstmate responded approve
[fm-deliver] Resolved gate 'gate-review': firstmate responded approve
L
ts $D/a1/drive.log
run --date 2026-11-22 --out-dir $LAB/out3 --min-manual-approvals 1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print([(c["step"],c["occurrences"],c["manual_approvals"]) for c in d["actionable_clusters"]+d["tracked_clusters"]])' $LAB/out3/2026-11-22.json
rm -rf $D/a1

echo; echo "=== S4: --action=approve with no Resolved, then a new Park -> review approval kept ==="
mkdir -p $D/a2; cat > $D/a2/drive.log <<'L'
[fm-deliver] Parked at gate 'review', appended needs-decision to /x/status
[fm-deliver] Running respond in /wt/a2: no-mistakes axi respond --step review --action=approve
[fm-deliver] Parked at gate 'document', appended needs-decision to /x/status
L
ts $D/a2/drive.log
run --date 2026-11-22 --out-dir $LAB/out4 --min-manual-approvals 1 --min-occurrences 1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(sorted((c["step"],c["occurrences"],c["manual_approvals"]) for c in d["actionable_clusters"]))' $LAB/out4/2026-11-22.json
rm -rf $D/a2

echo; echo "=== S5: drive.log with mtime outside window is ignored; --no-drive-logs disables ==="
mkdir -p $D/o1; printf "error: boom\nerror: boom\nerror: boom\n" > $D/o1/drive.log; touch -d 2026-10-01T00:00:00Z $D/o1/drive.log
run --date 2026-11-22 --out-dir $LAB/out5
touch -d 2026-11-20T00:00:00Z $D/o1/drive.log
run --date 2026-11-22 --out-dir $LAB/out5b
run --date 2026-11-22 --out-dir $LAB/out5c --no-drive-logs
python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["sources_status"])' $LAB/out5c/2026-11-22.json

echo; echo "=== S6: determinism - two runs give identical JSON except generated_at ==="
run --date 2026-11-22 --out-dir $LAB/d1 >/dev/null; run --date 2026-11-22 --out-dir $LAB/d2 >/dev/null
diff <(grep -v generated_at $LAB/d1/2026-11-22.json) <(grep -v generated_at $LAB/d2/2026-11-22.json) && echo "identical"

echo; echo "=== S7: guards ==="
run --dry-run --date 2026-11-22 --out-dir $LAB/dry; ls $LAB/dry 2>&1
run --date 2026-02-30
run --days 0
run --max-proposals 6
run --bogus
run --date
