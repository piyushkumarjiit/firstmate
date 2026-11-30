#!/usr/bin/env bash
# Disposable-home builder for the per-project GitHub token live lab.
# Sourced by the scenario drivers. Everything it writes lives under $LAB.
set -eu

ROOT=${ROOT:?ROOT must point at the firstmate worktree under test}
LAB=${LAB:?LAB must point at the disposable lab root}
BASE_PATH=${BASE_PATH:?BASE_PATH must name the pre-lab PATH}

build_home() { # <home-dir> <project-name>
  local dir=$1 proj=$2
  rm -rf -- "$dir"
  mkdir -p "$dir/config" "$dir/data" "$dir/state" "$dir/projects/$proj" "$dir/tokens" "$dir/fakebin"
  cat > "$dir/.tasks.toml" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
TOML
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  mkdir -p "$dir/wt"
  git -C "$dir/wt" init -q -b main
  printf '# worktree\n' > "$dir/wt/README.md"
  git -C "$dir/wt" add README.md
  git -C "$dir/wt" -c user.name='fm lab' -c user.email='lab@example.invalid' commit -qm initial
  git -C "$dir/wt" update-ref refs/remotes/origin/main "$(git -C "$dir/wt" rev-parse HEAD)"
  git -C "$dir/projects/$proj" init -q -b main
  printf '# %s\n' "$proj" > "$dir/projects/$proj/README.md"
  git -C "$dir/projects/$proj" add README.md
  git -C "$dir/projects/$proj" -c user.name='fm lab' -c user.email='lab@example.invalid' commit -qm initial
  git -C "$dir/projects/$proj" remote add origin "https://github.com/o/r.git"
  printf '#!/bin/sh\nexit 1\n' > "$dir/fakebin/tmux"
  printf '#!/bin/sh\nexit 0\n' > "$dir/fakebin/no-mistakes"
  chmod +x "$dir/fakebin/tmux" "$dir/fakebin/no-mistakes"
  printf '%s\n' "$dir"
}

write_meta() { # <home> <task-id> <project-name>
  local dir=$1 id=$2 proj=$3
  cat > "$dir/state/$id.meta" <<META
window=fm-$id
worktree=$dir/wt
project=$dir/projects/$proj
kind=ship
mode=no-mistakes
META
}

home_env() { # <home> ; sets the exported FM_* isolation for one product run
  local dir=$1
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT"
  export FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data"
  export FM_CONFIG_OVERRIDE="$dir/config" FM_PROJECTS_OVERRIDE="$dir/projects"
  export PATH="$dir/fakebin:$LAB/fakebin:$BASE_PATH"
  export FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_AXI_LOG="$dir/gh-axi.log"
  export FM_TEST_GH_DENY_LOG="$dir/denied.log"
  export FM_TEST_HEAD_SHA="${FM_TEST_HEAD_SHA:-1111111111111111111111111111111111111111}"
}
