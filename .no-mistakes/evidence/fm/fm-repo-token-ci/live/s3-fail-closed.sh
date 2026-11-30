#!/usr/bin/env bash
# Scenario 3 (adversarial, fail closed): a configured project whose token file
# or config entry is missing, empty, multi-line, relative, duplicated,
# malformed, or symlinked must refuse with a clear error, must never fall back
# to the ambient global token, and must never reach the forge.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
LAB=${LAB:?LAB required}
ROOT=${ROOT:?ROOT required}
BASE_PATH=${BASE_PATH:-$PATH}
GLOBAL_TOKEN='ghp_ambient_global_0000'
BAYMAP_TOKEN='ghp_baymap_classic_9999'
URL='https://github.com/o/r/pull/8'
# shellcheck source=lab-lib.sh
. "$HERE/lab-lib.sh"
export FM_LIVE_GLOBAL_TOKEN=$GLOBAL_TOKEN FM_LIVE_403_GLOBAL=0
export FM_TEST_HEAD_SHA=1111111111111111111111111111111111111111

echo '=== scenario 3: invalid per-project token configuration fails closed ==='
: > "$LAB/s3.log"
FAILED=0

# prepare <label>: build the home, the task, the two good token files, and
# leave the variant a setup function to finish.
prepare() {
  PREP_DIR=$LAB/s3-$1
  build_home "$PREP_DIR" baymap >/dev/null
  write_meta "$PREP_DIR" task-1 baymap
  printf '%s\n' "$BAYMAP_TOKEN" > "$PREP_DIR/tokens/baymap.pat"
  printf '%s\n' "$BAYMAP_TOKEN" > "$PREP_DIR/tokens/other.pat"
}

run_case() { # <label> <expected-error-fragment> <setup-function>
  local label=$1 want=$2 setup=$3 dir rc=0 out
  prepare "$label"
  dir=$PREP_DIR
  "$setup" "$dir"
  (
    home_env "$dir"
    export GH_TOKEN=$GLOBAL_TOKEN
    set +e
    out=$("$ROOT/bin/fm-pr-check.sh" task-1 "$URL" 2>&1)
    rc=$?
    set -e
    out=$(printf '%s' "$out" | grep -v '^●' | grep -v 'WATCHER DOWN' | tr '\n' '|')
    printf 'exit=%s\n' "$rc"
    printf 'error=%s\n' "$out"
    printf 'gh-calls=%s\n' "$(grep -c '^token=' "$dir/gh.log" 2>/dev/null || echo 0)"
    printf 'armed-check=%s\n' "$(test -e "$dir/state/task-1.check.sh" && echo yes || echo no)"
    printf 'recorded-pr=%s\n' "$(sed -n 's/^pr=//p' "$dir/state/task-1.meta" | tail -1 || true)"
    printf 'leaked-project-token=%s\n' "$(printf '%s' "$out" | grep -c -- "$BAYMAP_TOKEN" || true)"
  ) | sed "s/^/[$label] /" | tee -a "$LAB/s3.log"
  if grep -qx "\[$label\] exit=0" "$LAB/s3.log"; then echo "FAIL[$label]: expected a nonzero exit"; FAILED=1; fi
  if ! grep -F "[$label] error=" "$LAB/s3.log" | grep -qF -- "$want"; then echo "FAIL[$label]: error did not name '$want'"; FAILED=1; fi
  if ! grep -qx "\[$label\] gh-calls=0" "$LAB/s3.log"; then echo "FAIL[$label]: reached gh instead of failing closed"; FAILED=1; fi
  if ! grep -qx "\[$label\] armed-check=no" "$LAB/s3.log"; then echo "FAIL[$label]: armed a watch despite a bad token config"; FAILED=1; fi
  if ! grep -qx "\[$label\] leaked-project-token=0" "$LAB/s3.log"; then echo "FAIL[$label]: error text leaked the token"; FAILED=1; fi
}

setup_missing() {
  printf 'baymap %s\n' "$1/tokens/absent.pat" > "$1/config/project-gh-token"
}
setup_empty() {
  : > "$1/tokens/baymap.pat"
  printf 'baymap %s\n' "$1/tokens/baymap.pat" > "$1/config/project-gh-token"
}
setup_multiline() {
  printf '%s\nextra-line\n' "$BAYMAP_TOKEN" > "$1/tokens/baymap.pat"
  printf 'baymap %s\n' "$1/tokens/baymap.pat" > "$1/config/project-gh-token"
}
setup_relative() {
  printf 'baymap tokens/baymap.pat\n' > "$1/config/project-gh-token"
}
setup_duplicate() {
  printf 'baymap %s\nbaymap %s\n' "$1/tokens/baymap.pat" "$1/tokens/other.pat" > "$1/config/project-gh-token"
}
setup_malformed() {
  printf 'baymap\n' > "$1/config/project-gh-token"
}
setup_symlinked() {
  printf 'baymap %s\n' "$1/tokens/baymap.pat" > "$1/real-token-config"
  ln -s "$1/real-token-config" "$1/config/project-gh-token"
}

run_case missing-file 'does not exist' setup_missing
run_case empty-file 'is empty' setup_empty
run_case multiline 'single-line token' setup_multiline
run_case relative-path 'must be absolute' setup_relative
run_case duplicate-project 'a second time' setup_duplicate
run_case malformed-line 'must be' setup_malformed
run_case symlinked-config 'not a readable regular file' setup_symlinked

echo
if [ "$FAILED" -ne 0 ]; then echo 'SCENARIO 3: FAIL'; exit 1; fi
echo 'SCENARIO 3: PASS (7 invalid configurations refused without a forge call or global fallback)'
