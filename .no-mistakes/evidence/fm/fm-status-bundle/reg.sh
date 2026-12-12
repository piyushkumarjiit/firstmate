#!/usr/bin/env bash
set -u
R=$1; LAB=$2; T=demo
export FM_HOME=$LAB NMLAB=$LAB/nm
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_ROOT_OVERRIDE
FB=$LAB/fakebin; WT=$LAB/projects/demo
SHA=$(git -C "$WT" rev-parse HEAD)
cp "$LAB/meta.bak" "$LAB/state/$T.meta"; : > "$NMLAB/runs"
printf 'run:\n  id: "01LABRUN0000000000000000OK"\n  branch: fm/%s\n  status: completed\n  head_sha: %s\noutcome: passed\npr: https://github.com/piyushkumarjiit/firstmate/pull/35\n' "$T" "$SHA" > "$NMLAB/status"
echo "done [at=2000]: committed $SHA" >> "$LAB/state/$T.status"
off=$(wc -c < "$LAB/data/$T/drive.log")
echo "===== S7 deliver: run passed with a PR -> done line + registration through real bin/fm-pr-check.sh ====="
PATH="$FB:$PATH" FM_DELIVER_RETRY=1 FM_DELIVER_FOREGROUND=1 FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 "$R/bin/fm-deliver.sh" $T run; echo "fm-deliver exit=$?"
echo "--- status tail ---"; tail -1 "$LAB/state/$T.status"
echo "--- drive.log new lines ---"; tail -c +$((off+1)) "$LAB/data/$T/drive.log"
echo "--- meta after ---"; grep -E '^pr(_head)?=' "$LAB/state/$T.meta" || echo "(no pr= recorded)"
ls "$LAB/state" | grep -i -E "pr|check" || true
