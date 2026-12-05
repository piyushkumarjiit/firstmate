#!/usr/bin/env bash
set -u; WT="$1"; LAB=$(mktemp -d); trap 'rm -rf "$LAB"' EXIT; mkdir -p $LAB/data
cat > $LAB/data/pipeline-spend.jsonl <<'J'
{"source":"no-mistakes-state","recorded_at":"2026-11-21T10:00:00Z","repo":"/x/widget","task":"t1","runs":[{"id":"r1","status":"failed","duration_ms":3000000},{"id":"r2","status":"completed","duration_ms":10}],"purposes":[{"purpose":"review-fix","invocations":2,"duration_ms":600000}]}
{"source":"no-mistakes-state","recorded_at":"2026-10-01T10:00:00Z","repo":"/x/widget","task":"old","runs":[{"id":"r9","status":"failed","duration_ms":99999999}]}
not json
J
env -u FM_DATA_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME=$LAB "$WT/bin/fm-optimizer-digest.sh" --date 2026-11-22 --out-dir $LAB/o --min-occurrences 1; echo exit=$?
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));[print(c["step"],c["occurrences"],c["failed_minutes"],c["sample_tasks"]) for c in d["actionable_clusters"]]' $LAB/o/2026-11-22.json
