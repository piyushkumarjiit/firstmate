#!/usr/bin/env bash
# Regression tests for fm_pr_metadata_identity_parse post-pr= field allowlist:
# pr_open= and validated pr_open_head= may follow pr=, while invalid heads and
# unrelated unknown fields after pr= stay refused.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-meta-identity)
PR_URL="https://github.com/example/repo/pull/42"
OPEN_PR_URL="https://github.com/example/repo/pull/43"
SHA40="0123456789abcdef0123456789abcdef01234567"
SHA64="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

write_meta() {
  local path=$1
  shift
  printf '%s\n' "$@" > "$path"
}

test_pr_open_and_valid_heads_after_pr_parse() {
  local meta="$TMP_ROOT/open-40.meta"
  write_meta "$meta" \
    "window=fm-task" \
    "worktree=$TMP_ROOT/wt" \
    "pr=$PR_URL" \
    "pr_head=$SHA40" \
    "control_relaunch_tx=114614.20261024T230110Z.26328" \
    "pr_open=$OPEN_PR_URL" \
    "pr_open_head=$SHA40"
  fm_pr_metadata_identity_parse "$meta" \
    || fail "record with pr_open=/pr_open_head= (40-hex) after pr= must parse"
  [ "$FM_PR_META_URL" = "$PR_URL" ] \
    || fail "expected FM_PR_META_URL=$PR_URL, got ${FM_PR_META_URL:-<empty>}"

  meta="$TMP_ROOT/open-64.meta"
  write_meta "$meta" \
    "window=fm-task" \
    "pr=$PR_URL" \
    "pr_open=$OPEN_PR_URL" \
    "pr_open_head=$SHA64"
  fm_pr_metadata_identity_parse "$meta" \
    || fail "record with pr_open=/pr_open_head= (64-hex) after pr= must parse"
  [ "$FM_PR_META_URL" = "$PR_URL" ] \
    || fail "expected FM_PR_META_URL=$PR_URL, got ${FM_PR_META_URL:-<empty>}"

  meta="$TMP_ROOT/open-only.meta"
  write_meta "$meta" \
    "window=fm-task" \
    "pr=$PR_URL" \
    "pr_open=$OPEN_PR_URL"
  fm_pr_metadata_identity_parse "$meta" \
    || fail "record with pr_open= alone after pr= must parse"
  [ "$FM_PR_META_URL" = "$PR_URL" ] \
    || fail "expected FM_PR_META_URL=$PR_URL, got ${FM_PR_META_URL:-<empty>}"

  pass "pr_open= and valid pr_open_head= after pr= parse"
}

test_invalid_pr_open_head_after_pr_refused() {
  local bad meta i=0
  for bad in "not-a-sha" "abc123def456" ""; do
    i=$((i + 1))
    meta="$TMP_ROOT/bad-open-head-$i.meta"
    write_meta "$meta" \
      "window=fm-task" \
      "pr=$PR_URL" \
      "pr_open=$OPEN_PR_URL" \
      "pr_open_head=$bad"
    ! fm_pr_metadata_identity_parse "$meta" \
      || fail "invalid pr_open_head='$bad' after pr= must be refused"
  done
  pass "invalid pr_open_head= after pr= is refused"
}

test_unrelated_unknown_line_after_pr_refused() {
  local meta="$TMP_ROOT/unknown-after-pr.meta"
  write_meta "$meta" \
    "window=fm-task" \
    "pr=$PR_URL" \
    "pr_open=$OPEN_PR_URL" \
    "pr_open_head=$SHA40" \
    "injected=value"
  ! fm_pr_metadata_identity_parse "$meta" \
    || fail "unrelated unknown line after pr= must be refused"

  meta="$TMP_ROOT/harness-after-pr.meta"
  write_meta "$meta" \
    "window=fm-task" \
    "pr=$PR_URL" \
    "harness=claude"
  ! fm_pr_metadata_identity_parse "$meta" \
    || fail "disallowed metadata line after pr= must be refused"

  pass "unrelated unknown and disallowed lines after pr= are refused"
}

test_pr_open_and_valid_heads_after_pr_parse
test_invalid_pr_open_head_after_pr_refused
test_unrelated_unknown_line_after_pr_refused

echo "# all fm-pr-meta-identity tests passed"
