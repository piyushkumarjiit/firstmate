#!/usr/bin/env bash
# Behavior tests for bin/fm-optimizer-digest.sh: empty homes, drive.log
# windowing and approval/fix counting, generic normalization, pipeline-spend
# aggregation, threshold gating, secret scrubbing, and CLI error exits.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-optimizer-digest)
DIGEST="$ROOT/bin/fm-optimizer-digest.sh"
NOW=$(date +%s)
OLD_EPOCH=$((NOW - 10 * 86400))
# Keep the no-mistakes state.sqlite source off the operator's real
# ~/.no-mistakes database; these fixtures only seed drive.log and spend data.
export NM_HOME="$TMP_ROOT/no-mistakes-absent"

make_home() {
  local d=$TMP_ROOT/$1
  mkdir -p "$d/data" "$d/state" "$d/config"
  printf '%s\n' "$d"
}

run_digest() {
  local h=$1; shift
  FM_HOME="$h" "$DIGEST" "$@"
}

latest_digest() {
  find "$1/data/optimizer-digests" -maxdepth 1 -name "*.$2" 2>/dev/null | sort | tail -n 1
}

test_empty_data_produces_no_actionable_digest() {
  local h out
  h=$(make_home empty)
  out=$(run_digest "$h")
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "expected NO_ACTIONABLE_CLUSTERS: $out"
  [ -f "$(latest_digest "$h" json)" ] || fail "missing .json digest"
  [ -f "$(latest_digest "$h" md)" ] || fail "missing .md digest"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["schema"] == "fm-optimizer-digest.v1"
assert d["summary"]["actionable_count"] == 0
assert d["actionable_clusters"] == []
PY
  pass "empty data produces NO_ACTIONABLE_CLUSTERS and valid json/md"
}

test_drive_logs_window_and_approve_vs_fix() {
  local h out
  h=$(make_home drivelog)
  mkdir -p "$h/data/t1" "$h/data/t2" "$h/data/t_old"
  fm_write_meta "$h/state/t1.meta" "project=/tmp/repos/alpha"
  fm_write_meta "$h/state/t2.meta" "project=/tmp/repos/alpha"
  fm_write_meta "$h/state/t_old.meta" "project=/tmp/repos/alpha"

  cat > "$h/data/t1/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/t1.status
[fm-deliver] Running respond in /tmp/wt1: no-mistakes axi respond --step review --action approve
LOG
  cat > "$h/data/t2/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/t2.status
[fm-deliver] Running respond in /tmp/wt2: no-mistakes axi respond --step review --action fix
LOG
  cat > "$h/data/t_old/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/t_old.status
[fm-deliver] Running respond in /tmp/wt_old: no-mistakes axi respond --step review --action approve
LOG
  fm_touch_epoch "$OLD_EPOCH" "$h/data/t_old/drive.log"

  # 1 approval in window (<2) and 2 occurrences (<3) -> NO_ACTIONABLE_CLUSTERS
  out=$(run_digest "$h" --days 7 --min-occurrences 3 --min-manual-approvals 2)
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "expected NO_ACTIONABLE_CLUSTERS when old log excluded: $out"

  # Add a second approval in window -> trips min-manual-approvals=2
  mkdir -p "$h/data/t3"
  fm_write_meta "$h/state/t3.meta" "project=/tmp/repos/alpha"
  cat > "$h/data/t3/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/t3.status
[fm-deliver] Resolved gate 'gate-review': firstmate responded approve
LOG
  out=$(run_digest "$h" --days 7 --min-occurrences 5 --min-manual-approvals 2)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected ACTIONABLE_CLUSTERS on 2 approvals: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
c = d["actionable_clusters"][0]
assert c["repo"] == "alpha"
assert c["occurrences"] == 3
assert c["manual_approvals"] == 2
PY
  pass "drive.log filters old mtimes and counts parks and approve vs fix"
}

test_generic_normalization_merges_variants() {
  local h out
  h=$(make_home norm)
  mkdir -p "$h/data/n1" "$h/data/n2" "$h/data/n3"
  fm_write_meta "$h/state/n1.meta" "project=beta"
  fm_write_meta "$h/state/n2.meta" "project=beta"
  fm_write_meta "$h/state/n3.meta" "project=beta"

  cat > "$h/data/n1/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/n1.status
error: /home/alice/work/beta/src/main.py:12:4 failed at 2026-12-01T10:00:00Z on commit deadbeef1234
LOG
  cat > "$h/data/n2/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/n2.status
error: /Users/bob/work/beta/src/main.py:99:1 failed at 2026-12-02T11:22:33Z on commit 0123456789ab
LOG
  cat > "$h/data/n3/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/n3.status
error: /tmp/wt3/.treehouse/beta/src/main.py:5 failed at 2026-12-03T01:02:03Z on commit cafe0000beef
LOG

  out=$(run_digest "$h" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected merged cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
errs = [c for c in d["actionable_clusters"] if "<path>" in c["signature"]]
assert len(errs) == 1, errs
assert errs[0]["occurrences"] == 3
assert "<sha>" in errs[0]["signature"] and "<ts>" in errs[0]["signature"]
PY
  pass "generic normalization merges path, sha, line, and timestamp variants"
}

test_pipeline_spend_non_failure_statuses_are_not_failures() {
  local h out recent_iso
  h=$(make_home spendok)
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 3600))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 3600))" +%Y-%m-%dT%H:%M:%SZ)
  cat > "$h/data/pipeline-spend.jsonl" <<JSONL
{"task":"t1","recorded_at":"$recent_iso","source":"no-mistakes-state","repo":"/repos/gamma","runs":[{"id":"a","status":"running","duration_ms":3900000},{"id":"b","status":"checks_passed","duration_ms":3900000},{"id":"c","status":"handed_off","duration_ms":3900000},{"id":"d","status":"pending","duration_ms":3900000}],"purposes":[]}
JSONL
  out=$(run_digest "$h" --min-occurrences 1 --min-manual-approvals 10 --min-failed-minutes 1)
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "non-failure run statuses must not count as failures: $out"
  pass "running, checks_passed, handed_off, and pending runs are not counted as failures"
}

test_pipeline_spend_aggregation_and_thresholds() {
  local h out recent_iso old_iso
  h=$(make_home spend)
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 3600))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 3600))" +%Y-%m-%dT%H:%M:%SZ)
  old_iso=$(TZ=UTC0 date -d "@$OLD_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$OLD_EPOCH" +%Y-%m-%dT%H:%M:%SZ)

  cat > "$h/data/pipeline-spend.jsonl" <<JSONL
{"task":"t1","recorded_at":"$recent_iso","source":"no-mistakes-state","repo":"/repos/gamma","runs":[{"id":"r1","status":"failed","duration_ms":3900000}],"purposes":[]}
{"task":"t2","recorded_at":"$old_iso","source":"no-mistakes-state","repo":"/repos/gamma","runs":[{"id":"r0","status":"cancelled","duration_ms":9000000}],"purposes":[]}
not-json
JSONL

  # Below threshold (65 < 90)
  out=$(run_digest "$h" --min-occurrences 10 --min-manual-approvals 10 --min-failed-minutes 90)
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "expected NO_ACTIONABLE_CLUSTERS below threshold: $out"

  # Meeting failed_minutes threshold (65 >= 60)
  out=$(run_digest "$h" --min-occurrences 10 --min-manual-approvals 10 --min-failed-minutes 60)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected ACTIONABLE_CLUSTERS on failed_minutes: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
c = d["actionable_clusters"][0]
assert c["repo"] == "gamma"
assert c["failed_minutes"] == 65.0
PY
  pass "pipeline-spend.jsonl aggregates failed_minutes and gates on thresholds"
}

test_secret_scrubbing_and_cli_exits() {
  local h rc
  h=$(make_home scrub)
  mkdir -p "$h/data/s1" "$h/data/s2" "$h/data/s3"
  fm_write_meta "$h/state/s1.meta" "project=delta"
  fm_write_meta "$h/state/s2.meta" "project=delta"
  fm_write_meta "$h/state/s3.meta" "project=delta"
  printf '%s\n' "top-secret-codename" > "$h/config/dispatch-never-send"

  for s in s1 s2 s3; do
    cat > "$h/data/$s/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'sec', appended needs-decision to state/s.status
error: failed auth ghp_1234567890abcdef and Bearer mySecretTok99 for top-secret-codename
LOG
  done

  run_digest "$h" --min-occurrences 3 >/dev/null
  for f in "$(latest_digest "$h" json)" "$(latest_digest "$h" md)"; do
    ! grep -q 'ghp_1234567890abcdef' "$f" || fail "ghp_ token leaked in $f"
    ! grep -q 'mySecretTok99' "$f" || fail "Bearer token leaked in $f"
    ! grep -q 'top-secret-codename' "$f" || fail "never-send literal leaked in $f"
    grep -q '\[REDACTED\]' "$f" || fail "expected [REDACTED] in $f"
  done

  # --dry-run writes nothing
  rm -rf "$h/data/optimizer-digests"
  run_digest "$h" --dry-run --min-occurrences 3 >/dev/null
  [ -z "$(latest_digest "$h" json)" ] || fail "--dry-run wrote json"

  set +e
  FM_HOME="$h" "$DIGEST" --days 0 >/dev/null 2>&1; rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "expected exit 1 on --days 0, got $rc"

  set +e
  FM_HOME="$h" "$DIGEST" --bogus-flag >/dev/null 2>&1; rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "expected exit 2 on unknown flag, got $rc"

  pass "secret scrubbing, dry-run, and CLI exit codes behave as specified"
}

test_findings_table_parsed_by_header_columns() {
  local h out
  h=$(make_home findings)
  for t in f1 f2 f3; do
    mkdir -p "$h/data/$t"
    fm_write_meta "$h/state/$t.meta" "project=epsilon"
  done
  cat > "$h/data/f1/drive.log" <<'LOG'
findings[1]{id,severity,file,line,action,description}:
  F1,warning,bin/x.sh,12,ask-user,missing quote around variable
[fm-deliver] Parked at gate 'review', appended needs-decision to state/f1.status
LOG
  cat > "$h/data/f2/drive.log" <<'LOG'
findings[1]{id,severity,file,line,action,description}:
  F1,warning,bin/x.sh,40,auto-fix,missing quote around variable
[fm-deliver] Parked at gate 'review', appended needs-decision to state/f2.status
LOG
  cat > "$h/data/f3/drive.log" <<'LOG'
findings[1]{id,severity,file,line,action,description}:
  F2,info,bin/y.sh,7,no-op,missing quote around variable
[fm-deliver] Parked at gate 'review', appended needs-decision to state/f3.status
LOG
  out=$(run_digest "$h" --min-occurrences 2)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected one merged finding cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d["actionable_clusters"]
assert len(cs) == 1, cs
assert cs[0]["signature"] == "missing quote around variable", cs[0]["signature"]
assert cs[0]["step"] == "review"
assert cs[0]["occurrences"] == 2
assert cs[0]["manual_approvals"] == 0
PY
  pass "findings table description column clusters across actions and lines"
}

test_findings_table_description_before_trailing_columns() {
  local h out
  h=$(make_home findings_mid)
  for t in g1 g2 g3; do
    mkdir -p "$h/data/$t"
    fm_write_meta "$h/state/$t.meta" "project=zeta"
  done
  cat > "$h/data/g1/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  F1,warning,bin/x.sh,12,missing quote, around variable,ask-user
[fm-deliver] Parked at gate 'review', appended needs-decision to state/g1.status
LOG
  cat > "$h/data/g2/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  F1,warning,bin/x.sh,40,missing quote, around variable,auto-fix
[fm-deliver] Parked at gate 'review', appended needs-decision to state/g2.status
LOG
  cat > "$h/data/g3/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  F2,info,bin/y.sh,7,missing quote, around variable,no-op
[fm-deliver] Parked at gate 'review', appended needs-decision to state/g3.status
LOG
  out=$(run_digest "$h" --min-occurrences 2)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected one merged finding cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d["actionable_clusters"]
assert len(cs) == 1, cs
assert cs[0]["signature"] == "missing quote, around variable", cs[0]["signature"]
assert cs[0]["occurrences"] == 2
PY2
  pass "findings table description column excludes trailing columns"
}

test_date_anchors_window_for_backfill() {
  local h out
  h=$(make_home backfill)
  mkdir -p "$h/data/b1" "$h/data/b2"
  fm_write_meta "$h/state/b1.meta" "project=zeta"
  fm_write_meta "$h/state/b2.meta" "project=zeta"
  printf '%s\n' "[fm-deliver] Parked at gate 'test', appended needs-decision to state/b1.status" > "$h/data/b1/drive.log"
  printf '%s\n' "[fm-deliver] Parked at gate 'test', appended needs-decision to state/b2.status" > "$h/data/b2/drive.log"
  fm_touch_epoch "$(python3 -c 'import datetime as d; print(int(d.datetime(2026,10,30,12,tzinfo=d.timezone.utc).timestamp()))')" "$h/data/b1/drive.log"
  out=$(FM_HOME="$h" "$DIGEST" --date 2026-11-01 --days 7 --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'actionable=1 ' || fail "expected only the in-window log for --date 2026-11-01: $out"
  python3 - "$h/data/optimizer-digests/2026-11-01.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["date"] == "2026-11-01"
c = d["actionable_clusters"]
assert len(c) == 1 and c[0]["sample_tasks"] == ["b1"], c
PY
  pass "--date anchors the window end so backfills exclude newer records"
}

test_fix_purpose_counts_invocations() {
  local h out recent_iso
  h=$(make_home invocations)
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)
  cat > "$h/data/pipeline-spend.jsonl" <<JSONL
{"task":"t1","recorded_at":"$recent_iso","source":"no-mistakes-state","repo":"/repos/eta","runs":[],"purposes":[{"purpose":"review-fix","invocations":8,"exit":{"0":8},"duration_ms":60000}]}
JSONL
  out=$(run_digest "$h" --min-occurrences 8 --min-manual-approvals 10 --min-failed-minutes 600)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected 8 fix invocations to count as 8 occurrences: $out"
  pass "fix purpose records count each invocation as an occurrence"
}

test_never_send_term_with_digits_is_scrubbed() {
  local h
  h=$(make_home scrubdigits)
  for t in Acme-1234567-a Acme-1234567-b Acme-1234567-c; do
    mkdir -p "$h/data/$t"
    fm_write_meta "$h/state/$t.meta" "project=theta"
    printf '%s\n' "[fm-deliver] Parked at gate 'sec', appended needs-decision" "error: upstream acme-1234567 refused" > "$h/data/$t/drive.log"
  done
  printf '%s\n' "acme-1234567" > "$h/config/dispatch-never-send"
  run_digest "$h" --min-occurrences 3 >/dev/null
  for f in "$(latest_digest "$h" json)" "$(latest_digest "$h" md)"; do
    ! grep -qi 'acme' "$f" || fail "never-send term with digits leaked in $f"
  done
  pass "never-send terms containing digit runs are scrubbed from signatures and sample_tasks"
}

test_failed_then_retried_approval_counts_once() {
  local h out
  h=$(make_home retry)
  mkdir -p "$h/data/r1"
  fm_write_meta "$h/state/r1.meta" "project=iota"
  cat > "$h/data/r1/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/r1.status
[fm-deliver] Running respond in /tmp/wr1: no-mistakes axi respond --step review --action approve
[fm-deliver] respond failed (exit 1); leaving the gate open
[fm-deliver] Running respond in /tmp/wr1: no-mistakes axi respond --step review --action=approve
[fm-deliver] Resolved gate 'gate-review': firstmate responded approve
[fm-deliver] Resolved gate 'gate-review-2': firstmate responded approve
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected the parked cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d["actionable_clusters"]
assert len(cs) == 1, cs
assert cs[0]["occurrences"] == 1
assert cs[0]["manual_approvals"] == 1, cs[0]
PY

  mkdir -p "$h/data/r2"
  fm_write_meta "$h/state/r2.meta" "project=kappa"
  cat > "$h/data/r2/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/r2.status
[fm-deliver] Running respond in /tmp/wr2: no-mistakes axi respond --step review --action approve
[fm-deliver] respond failed (exit 1); leaving the gate open
LOG
  run_digest "$h" --min-occurrences 1 >/dev/null
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
c = [c for c in d["actionable_clusters"] if c["repo"] == "kappa"]
assert len(c) == 1 and c[0]["manual_approvals"] == 0, c
PY
  pass "failed approve respond is not counted and a retry with several Resolved lines counts once"
}

test_unresolved_approve_is_credited_before_next_park_or_respond() {
  local h
  h=$(make_home flush)
  mkdir -p "$h/data/p1" "$h/data/p2"
  fm_write_meta "$h/state/p1.meta" "project=lambda"
  fm_write_meta "$h/state/p2.meta" "project=mu"
  cat > "$h/data/p1/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/p1.status
[fm-deliver] Running respond in /tmp/wp1: no-mistakes axi respond --step review --action approve
[fm-deliver] Parked at gate 'document', appended needs-decision to state/p1.status
LOG
  cat > "$h/data/p2/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'review', appended needs-decision to state/p2.status
[fm-deliver] Running respond in /tmp/wp2: no-mistakes axi respond --step review --action approve
[fm-deliver] Running respond in /tmp/wp2: no-mistakes axi respond --step review --action approve
LOG
  run_digest "$h" --min-occurrences 1 --min-manual-approvals 1 >/dev/null
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
by = {(c["repo"], c["step"], c["signature"]): c for c in d["actionable_clusters"]}
assert by[("lambda", "review", "parked at gate review")]["manual_approvals"] == 1, by
assert by[("lambda", "document", "parked at gate document")]["manual_approvals"] == 0, by
mu = [c for c in d["actionable_clusters"] if c["repo"] == "mu"]
assert sum(c["manual_approvals"] for c in mu) == 2, mu
assert by[("mu", "review", "parked at gate review")]["manual_approvals"] == 1, by
PY
  pass "an approve respond without a Resolved line is credited before the next park or respond"
}

test_approval_credited_only_to_ask_user_findings() {
  local h out
  h=$(make_home askuser_only)
  mkdir -p "$h/data/a1" "$h/data/a2"
  fm_write_meta "$h/state/a1.meta" "project=nu"
  fm_write_meta "$h/state/a2.meta" "project=xi"
  cat > "$h/data/a1/drive.log" <<'LOG'
findings[2]{id,severity,file,line,description,action}:
  FG008-doc-coverage,info,,0,doc-coverage not configured,no-op
  SC002-cap,warning,,0,Diff size exceeds cap,ask-user
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/a1.status
[fm-deliver] Running respond in /tmp/wa1: no-mistakes axi respond --step lint --action approve
[fm-deliver] Resolved gate 'gate-lint': firstmate responded approve
LOG
  cat > "$h/data/a2/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  FG008-doc-coverage,info,,0,doc-coverage not configured,no-op
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/a2.status
[fm-deliver] Running respond in /tmp/wa2: no-mistakes axi respond --step lint --action approve
[fm-deliver] Resolved gate 'gate-lint': firstmate responded approve
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected actionable clusters: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
by = {(c["repo"], c["signature"]): c for c in d["actionable_clusters"]}
assert ("nu", "doc-coverage not configured") not in by, by
assert by[("nu", "diff size exceeds cap")]["manual_approvals"] == 1, by
assert ("xi", "doc-coverage not configured") not in by, by
PY
  pass "manual approvals are credited only to ask-user findings, never to no-op/info rows"
}

test_normalize_sig_clusters_sc002_diff_cap() {
  local h out
  h=$(make_home sc002_cluster)
  for t in s1 s2 s3; do
    mkdir -p "$h/data/$t"
    fm_write_meta "$h/state/$t.meta" "project=omicron"
  done
  cat > "$h/data/s1/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  SC002-cap,warning,,0,Diff size of 669 lines exceeds cap of 600 lines. Top files by changed lines: tests/a.py (341), src/b.py (328),ask-user
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/s1.status
LOG
  cat > "$h/data/s2/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  SC002-cap,warning,,0,Diff size of 1204 lines exceeds cap of 600 lines. Top files by changed lines: benchmarks/keys/k1.json (900), src/c.py (304),ask-user
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/s2.status
LOG
  cat > "$h/data/s3/drive.log" <<'LOG'
findings[1]{id,severity,file,line,description,action}:
  SC002-cap,warning,,0,Diff size of 712 lines exceeds cap of 600 lines. Top files by changed lines: viewer-app/test/app.test.ts (500), src/d.py (212),ask-user
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/s3.status
LOG
  out=$(run_digest "$h" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected SC002 diff-cap events to cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d["actionable_clusters"]
assert len(cs) == 1, cs
assert cs[0]["occurrences"] == 3, cs[0]
assert cs[0]["signature"] == "diff size of <n> lines exceeds cap of <n> lines.", cs[0]["signature"]
PY
  pass "normalize_sig normalises bare numbers and cuts at Top files by changed lines:"
}

test_wait_elapsed_not_counted_as_error() {
  local h out
  h=$(make_home wait_elapsed)
  for t in w1 w2 w3; do
    mkdir -p "$h/data/$t"
    fm_write_meta "$h/state/$t.meta" "project=pi"
    cat > "$h/data/$t/drive.log" <<LOG
[fm-deliver] Parked at gate 'ci', appended needs-decision to state/$t.status
[fm-deliver] Run still in progress; reattaching (1/15)
error: wait of 8m0s elapsed while driving the run
LOG
  done
  out=$(run_digest "$h" --min-occurrences 3)
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
waits = [c for c in d["actionable_clusters"] if "wait of" in c["signature"]]
assert not waits, waits
PY
  pass "wait of <N>m<N>s elapsed while driving the run is not counted as an error"
}

test_wait_elapsed_seconds_and_hours_not_counted_as_error() {
  local h
  h=$(make_home wait_elapsed_short)
  local i=0
  for dur in 20s 45s 1h0m0s; do
    i=$((i + 1))
    mkdir -p "$h/data/ws$i"
    fm_write_meta "$h/state/ws$i.meta" "project=rho"
    cat > "$h/data/ws$i/drive.log" <<LOG
[fm-deliver] Parked at gate 'ci', appended needs-decision to state/ws$i.status
[fm-deliver] Run still in progress; reattaching (1/15)
error: wait of $dur elapsed while driving the run
LOG
  done
  run_digest "$h" --min-occurrences 1 >/dev/null
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
waits = [c for c in d["actionable_clusters"] if "wait of" in c["signature"]]
assert not waits, waits
PY
  pass "wait of 20s/45s/1h0m0s elapsed while driving the run is not counted as an error"
}

test_real_toon_order_credits_only_ask_user() {
  local h out
  h=$(make_home real_toon_askuser)
  mkdir -p "$h/data/r1"
  fm_write_meta "$h/state/r1.meta" "project=sigma"
  cat > "$h/data/r1/drive.log" <<'LOG'
  findings[2]{id,severity,file,action,description}:
    SC002-cap,warning,"",ask-user,"Diff size of 669 lines exceeds cap of 600 lines. Top files by changed lines: tests/test_ai_audit_unit.py (341), src/arch_indexer/checks/ai_audit.py (328)."
    FG008-doc-coverage,info,"",no-op,Gate 'doc-coverage' not configured at base (section absent)
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/r1.status
[fm-deliver] Running respond in /tmp/wr1: no-mistakes axi respond --step lint --action approve
[fm-deliver] Resolved gate 'gate-lint': firstmate responded approve
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected actionable clusters: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
by = {c["signature"]: c for c in d["actionable_clusters"] if c["repo"] == "sigma"}
assert by["diff size of <n> lines exceeds cap of <n> lines."]["manual_approvals"] == 1, by
assert "gate 'doc-coverage' not configured at base (section absent)" not in by, by
PY
  pass "real {id,severity,file,action,description} rows credit the approval to ask-user only"
}

test_real_toon_order_clusters_quoted_sc002() {
  local h out i=0
  h=$(make_home real_toon_sc002)
  for size in 669 1204 712; do
    i=$((i + 1))
    mkdir -p "$h/data/q$i"
    fm_write_meta "$h/state/q$i.meta" "project=tau"
    cat > "$h/data/q$i/drive.log" <<LOG
  findings[1]{id,severity,file,action,description}:
    SC002-cap,warning,"",ask-user,"Diff size of $size lines exceeds cap of 600 lines. Top files by changed lines: src/f$i.py (${size}), tests/t$i.py (1)."
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/q$i.status
LOG
  done
  out=$(run_digest "$h" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected quoted SC002 events to cluster: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d["actionable_clusters"]
assert len(cs) == 1, cs
assert cs[0]["occurrences"] == 3, cs[0]
assert cs[0]["signature"] == "diff size of <n> lines exceeds cap of <n> lines.", cs[0]["signature"]
PY
  pass "quoted SC002 rows in real column order form one cluster"
}

test_real_toon_empty_action_credits_approval() {
  local h out
  h=$(make_home real_toon_empty_action)
  mkdir -p "$h/data/e1"
  fm_write_meta "$h/state/e1.meta" "project=upsilon"
  cat > "$h/data/e1/drive.log" <<'LOG'
  findings[1]{id,severity,file,action,description}:
    lint-1,warning,"","",linter found issues (exit code 1)
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/e1.status
[fm-deliver] Running respond in /tmp/we1: no-mistakes axi respond --action approve
[fm-deliver] Resolved gate 'gate-lint': firstmate responded approve
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected actionable clusters: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = [c for c in d["actionable_clusters"] if c["repo"] == "upsilon"]
by = {c["signature"]: c for c in cs}
assert by["linter found issues (exit code <n>)"]["manual_approvals"] == 1, cs
assert not any(c["signature"].startswith("manual approval at") for c in cs), cs
PY
  pass "a real row with an empty quoted action keeps the approval credit"
}

test_drive_log_event_time_window_excludes_old_stamped_events() {
  local h out
  h=$(make_home ev_excl)
  mkdir -p "$h/data/ev1"
  fm_write_meta "$h/state/ev1.meta" "project=omega"
  cat > "$h/data/ev1/drive.log" <<'LOG'
2026-10-01T12:00:00Z [fm-deliver] Parked at gate 'review', appended needs-decision to state/ev1.status
2026-10-01T12:01:00Z [fm-deliver] Running respond in /tmp/ev1: no-mistakes axi respond --step review --action approve
2026-10-01T12:02:00Z [fm-deliver] Resolved gate 'gate-review': firstmate responded approve
LOG
  # File mtime is inside the 2026-11-01 window, but stamped events are old.
  fm_touch_epoch "$(python3 -c 'import datetime as d; print(int(d.datetime(2026,10,30,12,tzinfo=d.timezone.utc).timestamp()))')" "$h/data/ev1/drive.log"
  out=$(FM_HOME="$h" "$DIGEST" --date 2026-11-01 --days 7 --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "old stamped events must be excluded despite recent mtime: $out"
  pass "stamped drive.log events outside the window are excluded despite recent mtime"
}

test_drive_log_event_time_window_counts_in_window_events_in_old_file() {
  local h out
  h=$(make_home ev_backfill)
  mkdir -p "$h/data/ev2"
  fm_write_meta "$h/state/ev2.meta" "project=omega"
  cat > "$h/data/ev2/drive.log" <<'LOG'
2026-10-30T12:00:00Z [fm-deliver] Parked at gate 'review', appended needs-decision to state/ev2.status
2026-10-30T12:01:00Z [fm-deliver] Running respond in /tmp/ev2: no-mistakes axi respond --step review --action approve
2026-10-30T12:02:00Z [fm-deliver] Resolved gate 'gate-review': firstmate responded approve
LOG
  # File mtime is after the 2026-11-01 window end, but stamped events are inside.
  fm_touch_epoch "$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,10,12,tzinfo=d.timezone.utc).timestamp()))')" "$h/data/ev2/drive.log"
  out=$(FM_HOME="$h" "$DIGEST" --date 2026-11-01 --days 7 --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "in-window stamped events in later-touched file must be counted: $out"
  pass "stamped drive.log events inside the window are counted even when mtime is after window end"
}

test_drive_log_unstamped_legacy_lines_keep_mtime_window() {
  local h out
  h=$(make_home ev_legacy)
  mkdir -p "$h/data/ev3"
  fm_write_meta "$h/state/ev3.meta" "project=omega"
  cat > "$h/data/ev3/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'test', appended needs-decision to state/ev3.status
LOG
  fm_touch_epoch "$(python3 -c 'import datetime as d; print(int(d.datetime(2026,10,30,12,tzinfo=d.timezone.utc).timestamp()))')" "$h/data/ev3/drive.log"
  out=$(FM_HOME="$h" "$DIGEST" --date 2026-11-01 --days 7 --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'actionable=1 ' || fail "legacy unstamped drive.log must keep mtime windowing: $out"
  pass "unstamped legacy drive.log lines keep mtime windowing"
}

test_drive_log_cross_boundary_park_approve_not_misattributed() {
  local h out
  h=$(make_home ev_cross)
  mkdir -p "$h/data/ev4"
  fm_write_meta "$h/state/ev4.meta" "project=omega"
  cat > "$h/data/ev4/drive.log" <<'LOG'
2026-10-01T12:00:00Z [fm-deliver] Parked at gate 'review', appended needs-decision to state/ev4.status
2026-10-30T12:00:00Z [fm-deliver] Running respond in /tmp/ev4: no-mistakes axi respond --step review --action approve
2026-10-30T12:01:00Z [fm-deliver] Resolved gate 'gate-review': firstmate responded approve
LOG
  fm_touch_epoch "$(python3 -c 'import datetime as d; print(int(d.datetime(2026,10,30,12,tzinfo=d.timezone.utc).timestamp()))')" "$h/data/ev4/drive.log"
  out=$(FM_HOME="$h" "$DIGEST" --date 2026-11-01 --days 7 --min-occurrences 1)
  python3 - "$h/data/optimizer-digests/2026-11-01.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = d.get("actionable_clusters", []) + d.get("suppressed_clusters", [])
assert not any(c["signature"] == "manual approval at unknown" for c in cs), cs
PY
  pass "cross-boundary park/approve does not misattribute as manual approval at unknown"
}

test_drive_log_noop_row_counts_zero_occurrences() {
  local h out recent_iso
  h=$(make_home noop_zero_occ)
  mkdir -p "$h/data/n1"
  fm_write_meta "$h/state/n1.meta" "project=upsilon"
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ)
  cat > "$h/data/n1/drive.log" <<LOG
  findings[2]{id,severity,file,action,description}:
    FG008-doc-coverage,info,"",no-op,Gate 'doc-coverage' not configured at base (section absent)
    SC002-cap,warning,"",ask-user,"Diff size of 669 lines exceeds cap of 600 lines. Top files by changed lines: src/a.py (400), tests/test_a.py (269)."
$recent_iso [fm-deliver] Parked at gate 'lint', appended needs-decision to state/n1.status
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected ask-user row to be actionable: $out"
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cs = [c for c in d["actionable_clusters"] if c["repo"] == "upsilon"]
assert len(cs) == 1, cs
assert cs[0]["signature"] == "diff size of <n> lines exceeds cap of <n> lines.", cs[0]
assert cs[0]["occurrences"] == 1, cs[0]
PY
  pass "no-op finding rows contribute occ=0 while ask-user rows contribute occ=1"
}

test_empty_data_produces_no_actionable_digest
test_drive_logs_window_and_approve_vs_fix
test_generic_normalization_merges_variants
test_pipeline_spend_aggregation_and_thresholds
test_pipeline_spend_non_failure_statuses_are_not_failures
test_secret_scrubbing_and_cli_exits
test_findings_table_parsed_by_header_columns
test_findings_table_description_before_trailing_columns
test_date_anchors_window_for_backfill
test_fix_purpose_counts_invocations
test_never_send_term_with_digits_is_scrubbed
test_failed_then_retried_approval_counts_once
test_unresolved_approve_is_credited_before_next_park_or_respond
test_approval_credited_only_to_ask_user_findings
test_normalize_sig_clusters_sc002_diff_cap
test_wait_elapsed_not_counted_as_error
test_wait_elapsed_seconds_and_hours_not_counted_as_error
test_real_toon_order_credits_only_ask_user
test_real_toon_order_clusters_quoted_sc002
test_real_toon_empty_action_credits_approval
test_drive_log_event_time_window_excludes_old_stamped_events
test_drive_log_event_time_window_counts_in_window_events_in_old_file
test_drive_log_unstamped_legacy_lines_keep_mtime_window
test_drive_log_cross_boundary_park_approve_not_misattributed
test_drive_log_noop_row_counts_zero_occurrences

test_ignored_findings_attach_to_parked_cluster() {
  local h out recent_iso
  h=$(make_home "ign_attach")
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$h/data/n1"
  cat > "$h/data/n1/drive.log" <<LOG
  findings[1]{id,severity,file,action,description}:
    lint-1,warning,a.sh,ask-user,"Parked lint description"
$recent_iso [fm-deliver] Parked at gate 'lint', appended needs-decision to state/n1.status
$recent_iso [fm-deliver] Running respond in $h/wt: no-mistakes axi respond --action fix --ignore lint-1
  findings[1]{id,severity,file,action,description}:
    lint-1,warning,a.sh,ask-user,"Next round new description"
$recent_iso [fm-deliver] Ignored finding 'lint-1' at gate 'gate-lint' [at=10] checked=syntax class=cmd: run: make check exit code 0 on HEAD
$recent_iso [fm-deliver] Resolved gate 'gate-lint': firstmate responded fix ignore=lint-1 reasons=1/1
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["summary"]["ignored_total"] == 1, d["summary"]
assert d["summary"]["ignored_without_checkable_reason"] == 0, d["summary"]
parked = [c for c in d["actionable_clusters"] if c["signature"] == "parked lint description"]
assert len(parked) == 1, d["actionable_clusters"]
assert parked[0]["occurrences"] == 1, parked[0]
assert parked[0]["ignored"] == 1 and parked[0]["ignored_checkable"] == 1, parked[0]
err_cs = [c for c in d["actionable_clusters"] if "exit code" in c["signature"]]
assert not err_cs, f"reason text must not create error cluster: {err_cs}"
PY
  pass "ignored findings attach to parked cluster without inflating occurrences or error clusters"
}

test_repeatedly_ignored_section_and_scrubbing() {
  local h out recent_iso md1 j1 j2
  h=$(make_home "ign_rep")
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ)
  for t in n1 n2 n3; do
    mkdir -p "$h/data/$t"
    cat > "$h/data/$t/drive.log" <<LOG
  findings[1]{id,severity,file,action,description}:
    f1,warning,a.sh,ask-user,"Recurring ignored warning"
$recent_iso [fm-deliver] Parked at gate 'review', appended needs-decision to state/$t.status
$recent_iso [fm-deliver] Ignored finding 'f1' at gate 'gate-review' [at=10] checked=none class=none: token ghp_123456789012345678901234567890123456 skipped
LOG
  done
  out=$(run_digest "$h" --min-occurrences 3)
  j1=$(cat "$(latest_digest "$h" json)")
  md1=$(cat "$(latest_digest "$h" md)")
  assert_contains "$md1" "## Repeatedly Ignored Findings" "Markdown must include Repeatedly Ignored Findings"
  if printf '%s' "$j1$md1" | grep -q "ghp_123456"; then
    fail "ghp_ token must be redacted in digest output"
  fi
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert len(d["repeatedly_ignored_clusters"]) == 1, d
assert d["repeatedly_ignored_clusters"][0]["ignored"] == 3, d
PY
  run_digest "$h" --min-occurrences 3 >/dev/null
  j2=$(cat "$(latest_digest "$h" json)")
  [ "$(printf '%s' "$j1" | sed 's/"generated_at": "[^"]*"//')" = "$(printf '%s' "$j2" | sed 's/"generated_at": "[^"]*"//')" ] || \
    fail "digest output must be deterministic across runs"
  pass "repeatedly ignored section and secret scrubbing are deterministic"
}

test_ignored_line_edge_cases() {
  local h out recent_iso
  h=$(make_home "ign_edge")
  recent_iso=$(TZ=UTC0 date -d "@$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || TZ=UTC0 date -r "$((NOW - 300))" +%Y-%m-%dT%H:%M:%SZ)
  mkdir -p "$h/data/n1"
  cat > "$h/data/n1/drive.log" <<LOG
  findings[3]{description,severity,id,action}:
    "Non-first id column",warning,f_mid,ask-user
    "Third column id",warning,f_desc0,ask-user
$recent_iso [fm-deliver] Parked at gate 'review', appended needs-decision to state/n1.status
$recent_iso [fm-deliver] Ignored finding 'f_mid' at gate 'gate-review' [at=10] checked=syntax class=count: count 0 callers
$recent_iso [fm-deliver] Ignored finding 'bad' malformed line
$recent_iso [fm-deliver] Ignored finding 'f_nopark' at gate 'unknown' [at=11] checked=none class=none: (no reason)
LOG
  out=$(run_digest "$h" --min-occurrences 1)
  python3 - "$(latest_digest "$h" json)" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["summary"]["ignored_total"] == 2, d["summary"]
assert d["summary"]["ignored_without_checkable_reason"] == 1, d["summary"]
nopark = [c for c in d["actionable_clusters"] if "f_nopark" in c["signature"]]
assert not nopark, f"occ=0 fallback must not enter actionable_clusters: {nopark}"
PY
  pass "ignored line edge cases handle non-first id, desc_idx=0, malformed lines, and no-park fallback"
}

test_ignored_findings_attach_to_parked_cluster
test_repeatedly_ignored_section_and_scrubbing
test_ignored_line_edge_cases
