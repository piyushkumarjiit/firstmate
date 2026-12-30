#!/usr/bin/env bash
# usage: fm-agy-lab.sh <firstmate-root> <mode> <dirty:0|1> <label>
set -u
ROOT=$1 MODE=$2 DIRTY=$3 LABEL=$4
ID=site-build
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$LAB"
"$PWD/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/tmux"; export TMUX_TMPDIR="$LAB/tmux"
unset TMUX NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$LAB"
P="$LAB/projects/site"; WT="$LAB/projects/site-wt"
git init -q -b main "$P"; git -C "$P" -c user.name=t -c user.email=t@x commit -q --allow-empty -m init
git -C "$P" worktree add -q -b "fm/$ID" "$WT"
echo '<h1>part 1</h1>' > "$WT/index.html"; git -C "$WT" add index.html; git -C "$WT" -c user.name=t -c user.email=t@x commit -q -m 'website part 1'
[ "$DIRTY" = 1 ] && echo wip > "$WT/wip.txt"
SHA=$(git -C "$WT" rev-parse HEAD)
printf 'window=fm:fm-%s\nworktree=%s\nproject=%s\nkind=ship\nmode=%s\nharness=agy\nbackend=tmux\n' "$ID" "$WT" "$P" "$MODE" > "$LAB/state/$ID.meta"
echo "done: ready in branch fm/$ID" > "$LAB/state/$ID.status"
# a real tmux pane on the lab-private socket showing an idle agy-style screen
tmux new-session -d -s fm -n "fm-$ID" "printf 'Task complete. Branch fm/$ID is ready.\n\n> \n'; sleep 600"
sleep 1
echo "=== [$LABEL] firstmate root: $ROOT | mode=$MODE dirty=$DIRTY | worker head $SHA"
echo "--- fm-crew-state.sh $ID:"
"$ROOT/bin/fm-crew-state.sh" "$ID"; echo "(exit $?)"
echo "--- meta local_done_head after reading:"; grep '^local_done_head=' "$LAB/state/$ID.meta" || echo "(none)"
echo "--- fm-merge-local.sh $ID:"
"$ROOT/bin/fm-merge-local.sh" "$ID" 2>&1 | tail -5; echo "(exit ${PIPESTATUS[0]})"
echo "--- project main after merge attempt: $(git -C "$P" rev-parse main) (worker head $SHA)"
tmux kill-server 2>/dev/null
rm -rf "$LAB"
