#!/usr/bin/env bash
set -u
R=$1; LAB=$2
"$R/bin/fm-lab-home.sh" create "$LAB" >/dev/null
export FM_HOME=$LAB
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_ROOT_OVERRIDE
cat > "$LAB/config/optimizer.json" <<'J'
{"enabled": true, "cadence": "weekly", "lookback_days": 14, "max_proposals": 5,
 "thresholds": {"min_occurrences": 2, "min_manual_approvals": 2, "min_failed_minutes": 60},
 "dispatch_hint": "recurring failure optimization review",
 "sources": {"drive_logs": true, "pipeline_spend": false, "no_mistakes_db": false, "fleet_ledger": false}}
J
mkdir -p "$LAB/data/t1" "$LAB/state"
printf 'worktree=/nonexistent\nproject=lab/repo\nbranch=fm/t1\n' > "$LAB/state/t1.meta"
old=$(date -u -d '-40 days' +%Y-%m-%dT%H:%M:%SZ); new=$(date -u -d '-1 days' +%Y-%m-%dT%H:%M:%SZ)
{
  for i in 1 2 3; do echo "$old [fm-deliver] Parked at gate 'lint', appended needs-decision to x"; done
  for i in 1 2; do echo "$new [fm-deliver] Parked at gate 'review', appended needs-decision to x"; done
} > "$LAB/data/t1/drive.log"
echo "--- lab drive.log ---"; cat "$LAB/data/t1/drive.log"
echo "--- config helper emits digest CLI flags ---"
( . "$R/bin/fm-optimizer-config-lib.sh"; fm_optimizer_config_load "$LAB/config" && fm_optimizer_config_digest_flags | tr '\n' ' '; echo )
echo "--- fm-optimizer.sh run --force ---"
"$R/bin/fm-optimizer.sh" run --force; echo "exit=$?"
echo "--- fm-optimizer.sh status ---"; "$R/bin/fm-optimizer.sh" status
echo "--- optimizer-state.json ---"; cat "$LAB/state/optimizer-state.json"; echo
for f in "$LAB"/data/optimizer-digests/*.json; do echo "--- $f (drive_log events) ---"; jq -c '[.. | objects | select(has("step")) | {step, occurrences: (.occurrences // .occ // null)}] | unique' "$f" 2>/dev/null; done
grep -h -iE "lint|review" "$LAB"/data/optimizer-digests/*.md | head -20
