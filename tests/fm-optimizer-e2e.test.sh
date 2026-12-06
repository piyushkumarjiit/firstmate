#!/usr/bin/env bash
# End-to-end tests for the recurring-failure optimizer:
# 1. Seeded actionable digest -> fm-captain-hold.sh hold for 2 proposal IDs
#    with --origin fm-optimizer-YYYY-MM-DD -> complete -> verify exits 0.
# 2. Zero-proposal --none attestation -> verify exits 0.
# 3. bin/fm-doc-audience-check.sh passes with optimizer skill registered.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-optimizer-e2e)
TASKS_AXI_BIN=$(command -v tasks-axi)
export NM_HOME="$TMP_ROOT/no-mistakes-absent"

make_home() {
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

run_captain() {
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
}

test_actionable_digest_and_captain_hold_e2e() {
  local home today origin out p1 p2
  home=$(make_home e2e)
  today=$(date -u +%Y-%m-%d)
  origin="fm-optimizer-$today"

  cat > "$home/config/optimizer.json" <<'JSON'
{
  "enabled": true,
  "cadence": "weekly",
  "thresholds": { "min_occurrences": 3, "min_manual_approvals": 2, "min_failed_minutes": 60 }
}
JSON

  for t in t1 t2 t3; do
    mkdir -p "$home/data/$t"
    fm_write_meta "$home/state/$t.meta" "project=/tmp/repos/alpha"
    cat > "$home/data/$t/drive.log" <<LOG
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/$t.status
error: /tmp/wt/$t/src/app.py:42 failed lint check
LOG
  done

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-optimizer.sh" run --force)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected ACTIONABLE_CLUSTERS: $out"
  [ -f "$home/data/optimizer-digests/$today.md" ] || fail "missing markdown digest"
  [ -f "$home/data/optimizer-digests/$today.json" ] || fail "missing json digest"

  mkdir -p "$home/data/$origin"
  fm_write_meta "$home/state/$origin.meta" "project=alpha"
  printf '# Optimizer Report\n' > "$home/data/$origin/report.md"

  p1="opt-${today//-/}-fix-lint-one"
  p2="opt-${today//-/}-fix-lint-two"
  run_captain "$home" hold "$p1" \
    --title "Fix recurring lint failure one" \
    --repo "alpha" \
    --origin "$origin" \
    --reason "Verified src/app.py:42 lint rule drift. Options: approve-as-ship | defer | dismiss"
  run_captain "$home" hold "$p2" \
    --title "Fix recurring lint failure two" \
    --repo "alpha" \
    --origin "$origin" \
    --reason "Verified secondary lint config mismatch. Options: approve-as-ship | defer | dismiss"

  run_captain "$home" complete "$origin" "$p1" "$p2"
  run_captain "$home" verify "$origin"
  pass "actionable digest -> captain hold -> complete -> verify exits 0"
}

test_zero_proposal_none_attestation() {
  local home origin
  home=$(make_home none)
  origin="fm-optimizer-2026-12-06"
  mkdir -p "$home/data/$origin"
  fm_write_meta "$home/state/$origin.meta" "project=alpha"
  printf '# Optimizer Report (no proposals)\n' > "$home/data/$origin/report.md"
  run_captain "$home" complete "$origin" --none
  run_captain "$home" verify "$origin"
  pass "zero-proposal --none attestation -> verify exits 0"
}

test_doc_audience_check_passes() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$ROOT" \
    bash "$ROOT/bin/fm-doc-audience-check.sh"
  pass "bin/fm-doc-audience-check.sh passes with optimizer skill registered"
}

test_actionable_digest_and_captain_hold_e2e
test_zero_proposal_none_attestation
test_doc_audience_check_passes
