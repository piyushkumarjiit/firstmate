#!/usr/bin/env bash
# Usage: drive.sh <fm_root> <variant>   variant: ordered-before | open-after-pr | injected-after-pr | badhead-after-pr
set -u
ROOT=$1; VARIANT=$2; EV=$(dirname "$0")
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
FB="$LAB/fakebin"; mkdir -p "$FB" "$LAB/wt"
{ echo '#!/usr/bin/env bash'; cat "$EV/gh-stub.sh"; } > "$FB/gh"; chmod +x "$FB/gh"
git -C "$LAB/wt" init -q; git -C "$LAB/wt" commit -q --allow-empty -m init
git -C "$LAB/wt" update-ref refs/remotes/origin/main "$(git -C "$LAB/wt" rev-parse HEAD)"
HEAD_SHA=$(git -C "$LAB/wt" rev-parse HEAD)
URL=https://github.com/o/r/pull/1
printf '%s\n' "window=firstmate:fm-task-a" "endpoint_task_id=task-a" "worktree=$LAB/wt" "kind=ship" > "$LAB/state/task-a.meta"
export FM_HOME="$LAB" FM_TEST_GH_LOG="$LAB/gh.log" FM_TEST_JQ="$(command -v jq)" FM_TEST_GH_HEAD="$HEAD_SHA"
P="$FB:/usr/bin:/bin:/usr/sbin:/sbin"
echo "== arm: fm-pr-check.sh task-a $URL"
env -u NO_MISTAKES_GATE -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE PATH="$P" "$ROOT/bin/fm-pr-check.sh" task-a "$URL"; echo "arm rc=$?"
case "$VARIANT" in
  ordered-before)
    # hand-reordered workaround: pr_open lines BEFORE pr=
    { grep -v '^pr' "$LAB/state/task-a.meta"; printf 'pr_open=https://github.com/o/r/pull/2\npr_open_head=%s\n' "$HEAD_SHA"; grep '^pr' "$LAB/state/task-a.meta"; } > "$LAB/m"; cat "$LAB/m" > "$LAB/state/task-a.meta" ;;
  open-after-pr)
    # as fm-deliver set_open_pr_meta writes it after a relaunch: appended after pr=
    printf 'control_relaunch_tx=114614.20261024T230110Z.26328\npr_open=https://github.com/o/r/pull/2\npr_open_head=%s\n' "$HEAD_SHA" >> "$LAB/state/task-a.meta" ;;
  injected-after-pr)
    printf 'pr_open=https://github.com/o/r/pull/2\ninjected=value\n' >> "$LAB/state/task-a.meta" ;;
  badhead-after-pr)
    printf 'pr_open=https://github.com/o/r/pull/2\npr_open_head=not-a-sha\n' >> "$LAB/state/task-a.meta" ;;
esac
echo "== state/task-a.meta"; cat "$LAB/state/task-a.meta"
echo "== fm-watch.sh one check sweep (forge reports MERGED)"
timeout 60 env -u NO_MISTAKES_GATE -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
  FM_CHECK_INTERVAL=0 FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 FM_TEST_GH_STATE=MERGED FM_TEST_GH_POLL_STATE=MERGED \
  PATH="$P" "$ROOT/bin/fm-watch.sh" 2>"$LAB/watch.err"; echo "watch rc=$?"
echo "== watch stderr (tail)"; tail -5 "$LAB/watch.err"
echo "== poll artifacts left"; ls "$LAB/state" | grep task-a
rm -rf "$LAB"
