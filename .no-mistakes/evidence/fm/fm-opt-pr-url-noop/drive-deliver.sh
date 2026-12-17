#!/usr/bin/env bash
# Drive real fm-deliver.sh (root $1) through the checks-passed and passed paths
# against a stub no-mistakes emitting v1.70.1-shaped TOON. Label $2.
set -u
ROOTDIR=$1; LABEL=$2
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-deliver-ev.XXXXXX")
fixture() { # name mode
  local d="$T/$1"; mkdir -p "$d/state" "$d/data/$1" "$d/wt" "$d/bin"
  git -C "$d/wt" init -q -b "fm/$1"; git -C "$d/wt" config user.email t@e; git -C "$d/wt" config user.name T
  echo c > "$d/wt/f"; git -C "$d/wt" add f; git -C "$d/wt" commit -qm init
  local sha; sha=$(git -C "$d/wt" rev-parse HEAD)
  printf 'endpoint_task_id=%s\nworktree=%s\nproject=%s\nbranch=fm/%s\nmode=local-only\n' "$1" "$d/wt" "$d/wt" "$1" > "$d/state/$1.meta"
  echo "done [at=1000]: committed $sha" > "$d/state/$1.status"
  printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\n' > "$d/data/$1/brief.md"
  # v1.70.1 run block, preceded by a step-list line as described in the optimizer report
  local runblk="run:\n  id: \"01EV\"\n  branch: fm/$1\n  status: running\n  head_sha: $sha\n  pr: \"https://github.com/example-org/example-repo/pull/4242\"\n  steps[3]{step,status,findings,duration_ms}:\n    push,completed,0,5\n    pr,completed,0,6\n    ci,running,0,7\n"
  if [ "$2" = green ]; then
    cat > "$d/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") echo x >> "$d/calls"; (( \$(wc -l < "$d/calls") >= 2 )) && printf 'steps:\n  pr: completed\n${runblk}outcome: checks-passed\n' ;;
  "axi status") printf 'steps:\n  pr: running\nrun:\n  id: "01EV"\n  status: running\n  head_sha: $sha\n' ;;
esac; exit 0
EOF
  else
    cat > "$d/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "axi run") exit 0 ;;
  "axi status") printf 'steps:\n  pr: completed\n$(echo "$runblk" | sed 's/status: running/status: completed/')outcome: passed\n' ;;
esac; exit 0
EOF
  fi
  printf '#!/usr/bin/env bash\nprintf "register_pr args: %%s\\n" "$*" >> "%s/prcheck.log"\n' "$d" > "$d/bin/pr-check-stub"
  chmod +x "$d/bin/"*
}
for mode in green passed; do
  name="ev_$mode"; fixture "$name" "$mode"; d="$T/$name"
  PATH="$d/bin:$PATH" FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/data" \
    FM_DELIVER_PR_CHECK="$d/bin/pr-check-stub" FM_DELIVER_PR_CHECK_RETRY_PAUSE=0 FM_MAIN_USER="$(id -un)" \
    FM_DELIVER_FOREGROUND=1 FM_DELIVER_REATTACH_PAUSE=0 FM_DELIVER_REATTACH_MAX=3 \
    timeout 120 "$ROOTDIR/bin/fm-deliver.sh" "$name" run >/dev/null 2>&1; rc=$?
  echo "=== [$LABEL] mode=$mode (fm-deliver rc=$rc)"
  echo "--- no-mistakes stub output:"; PATH="$d/bin:$PATH" no-mistakes axi status | head -3; echo "..."
  echo "--- last status line:"; tail -n1 "$d/state/$name.status"
  echo "--- PR registration calls:"; cat "$d/prcheck.log" 2>/dev/null || echo "(none)"
done
rm -rf "$T"
