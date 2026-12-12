#!/usr/bin/env bash
# Lab driver: real fm-deliver.sh / fm-crew-state.sh / fm-pr-check.sh in a disposable FM_HOME.
set -u
R=$1; LAB=$2
cd "$R"
"$R/bin/fm-lab-home.sh" create "$LAB" >/dev/null
export FM_HOME=$LAB
unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_ROOT_OVERRIDE
git config --global --get user.name >/dev/null || true
FB=$LAB/fakebin; mkdir -p "$FB"
# Stub of the external no-mistakes pipeline CLI: serves records from files.
cat > "$FB/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "axi run") echo "pipeline: run requested"; exit 1 ;;
  "axi status") cat "$NMLAB/status"; exit 0 ;;
  "axi ") cat "$NMLAB/status"; exit 0 ;;
  "runs "*) cat "$NMLAB/runs" 2>/dev/null; exit 0 ;;
  "daemon "*) echo "  ● daemon running (pid 4242)"; exit 0 ;;
esac
exit 0
SH
chmod +x "$FB/no-mistakes"
export NMLAB=$LAB/nm; mkdir -p "$NMLAB"; : > "$NMLAB/runs"
T=demo
WT=$LAB/projects/demo
git init -q -b fm/$T "$WT"
git -C "$WT" -c user.email=lab@x -c user.name=lab commit -q --allow-empty -m "worker change"
SHA=$(git -C "$WT" rev-parse HEAD)
git -C "$WT" update-ref refs/remotes/origin/main "$SHA"
cat > "$LAB/state/$T.meta" <<EOF
endpoint_task_id=$T
kind=ship
worktree=$WT
project=$WT
branch=fm/$T
mode=no-mistakes
EOF
mkdir -p "$LAB/data/$T"
echo "done [at=1000]: committed $SHA" > "$LAB/state/$T.status"
printf '# Task\n## Captain'"'"'s intent\nLab status-accuracy check\n## Firstmate spec\nn/a\n' > "$LAB/data/$T/brief.md"

toon() {  # <failing-step-table>
cat <<EOF
run:
  id: "01LABRUN0000000000000000PR"
  branch: fm/$T
  status: failed
  head: ${SHA:0:8}
  head_sha: $SHA
  error: "step pr failed: gh pr create: Resource not accessible by personal access token"
outcome: failed
steps[9]{step,status}:
$1
EOF
}
PRONLY='  intent,completed
  rebase,completed
  review,completed
  test,completed
  document,completed
  lint,completed
  push,completed
  pr,failed
  ci,pending'
toon "$PRONLY" > "$NMLAB/status"
cs() { PATH="$FB:$PATH" "$R/bin/fm-crew-state.sh" "$T"; }
banner() { printf '\n===== %s =====\n' "$1"; }

banner "S1 deliver: run validated through push, failed only at pr"
PATH="$FB:$PATH" FM_DELIVER_FOREGROUND=1 "$R/bin/fm-deliver.sh" $T run; echo "fm-deliver exit=$?"
echo "--- state/$T.status (tail) ---"; tail -2 "$LAB/state/$T.status"
echo "--- state/$T.nm-blocker ---"; cat "$LAB/state/$T.nm-blocker"
echo "--- drive.log [fm-deliver] lines ---"; grep '\[fm-deliver\]' "$LAB/data/$T/drive.log"
banner "S1b status reader after delivery (no PR recorded)"
cs
banner "S1c blind rerun on same head is refused"
PATH="$FB:$PATH" FM_DELIVER_FOREGROUND=1 "$R/bin/fm-deliver.sh" $T run; echo "fm-deliver exit=$?"

banner "S2 hand-opened PR recorded (pr= real merged PR #35, pr_head descends from validated head)"
git -C "$WT" -c user.email=lab@x -c user.name=lab commit -q --allow-empty -m "captain fixup on PR"
PRHEAD=$(git -C "$WT" rev-parse HEAD)
git -C "$WT" reset -q --hard "$SHA"
cp "$LAB/state/$T.meta" "$LAB/meta.bak"
printf 'pr=https://github.com/piyushkumarjiit/firstmate/pull/35\npr_head=%s\n' "$PRHEAD" >> "$LAB/state/$T.meta"
cs
banner "S3 recorded PR that does NOT contain the validated head"
cp "$LAB/meta.bak" "$LAB/state/$T.meta"
git -C "$WT" -c user.email=lab@x -c user.name=lab commit -q --allow-empty -m "newer validated head"
SHA_OLD=$SHA; SHA=$(git -C "$WT" rev-parse HEAD); toon "$PRONLY" > "$NMLAB/status"
printf 'pr=https://github.com/piyushkumarjiit/firstmate/pull/35\npr_head=%s\n' "$SHA_OLD" >> "$LAB/state/$T.meta"
cs
banner "S4 recorded PR closed without merging (gh stub answers CLOSED)"
cp "$LAB/meta.bak" "$LAB/state/$T.meta"
printf 'pr=https://github.com/o/r/pull/7\npr_head=%s\n' "$SHA" >> "$LAB/state/$T.meta"
mkdir -p "$LAB/ghbin"; cat > "$LAB/ghbin/gh" <<'SH'
#!/usr/bin/env bash
[ "$1 $2" = "api graphql" ] && { printf 'state=CLOSED\nmerged=false\n'; exit 0; }
exit 1
SH
chmod +x "$LAB/ghbin/gh"
PATH="$LAB/ghbin:$FB:$PATH" "$R/bin/fm-crew-state.sh" "$T"
banner "S5 adversarial: code failure (test step) with a recorded open-looking PR stays failed"
toon '  intent,completed
  rebase,completed
  review,completed
  test,failed
  document,pending
  lint,pending
  push,pending
  pr,pending
  ci,pending' > "$NMLAB/status"
cs
banner "S6 newer completed run beats the old PR-not-opened run (ledger row)"
cp "$LAB/meta.bak" "$LAB/state/$T.meta"
toon "$PRONLY" > "$NMLAB/status"
echo "completed fm/$T ${SHA:0:8} 2026-12-12 12:00 https://github.com/piyushkumarjiit/firstmate/pull/35" > "$NMLAB/runs"
cs
