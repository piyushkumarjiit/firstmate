#!/usr/bin/env bash
# Behavior tests for PR 3 enrichment sources in bin/fm-optimizer-digest.sh:
# read-only no-mistakes state.sqlite (with drive.log run_id deduplication and
# fail-open missing/partial schemas), fleet-ledger.jsonl clustering, backlog.md
# tracking suppression, and learnings.md workaround elevation.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-optimizer-digest-sources)
DIGEST="$ROOT/bin/fm-optimizer-digest.sh"
NOW=$(date +%s)
TODAY=$(TZ=UTC0 date -d "@$NOW" +%Y-%m-%d 2>/dev/null || TZ=UTC0 date -r "$NOW" +%Y-%m-%d)

make_home() {
  local d=$TMP_ROOT/$1
  mkdir -p "$d/home/data" "$d/home/state" "$d/home/config" "$d/nm"
  printf '%s\n' "$d"
}

run_digest() {
  local d=$1; shift
  FM_HOME="$d/home" NM_HOME="$d/nm" "$DIGEST" --date "$TODAY" "$@"
}

latest_json() {
  find "$1/home/data/optimizer-digests" -maxdepth 1 -name "*.json" 2>/dev/null | sort | tail -n 1
}

test_sqlite_reads_and_dedups_drive_log() {
  local d out
  d=$(make_home sqlite_ok)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY'
import sqlite3, sys
db_path, now = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect(db_path)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL,
                       status TEXT NOT NULL, created_at INTEGER NOT NULL);
    CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,
                               status TEXT NOT NULL, error TEXT, duration_ms INTEGER, failure_cause TEXT);
    CREATE TABLE step_rounds (id TEXT PRIMARY KEY, step_result_id TEXT NOT NULL,
                              round INTEGER NOT NULL, trigger_type TEXT NOT NULL);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/gamma');
    INSERT INTO runs VALUES ('run-dup-1', 'r1', 'b1', 'failed', %d);
    INSERT INTO runs VALUES ('run-new-2', 'r1', 'b2', 'failed', %d);
    INSERT INTO runs VALUES ('run-new-3', 'r1', 'b3', 'awaiting_approval', %d);
    INSERT INTO runs VALUES ('run-new-4', 'r1', 'b4', 'failed', %d);
    INSERT INTO step_results VALUES ('sr1', 'run-dup-1', 'lint', 'failed', 'unused import foo', 60000, NULL);
    INSERT INTO step_results VALUES ('sr2', 'run-new-2', 'lint', 'failed', 'unused import foo', 120000, NULL);
    INSERT INTO step_results VALUES ('sr3', 'run-new-3', 'lint', 'parked', 'unused import foo', 60000, NULL);
    INSERT INTO step_results VALUES ('sr4', 'run-new-4', 'lint', 'failed', 'unused import foo', 60000, NULL);
    INSERT INTO step_rounds VALUES ('rr1', 'sr3', 1, 'initial');
    INSERT INTO step_rounds VALUES ('rr2', 'sr3', 2, 'user_fix');
""" % (now - 100, now - 90, now - 80, now - 70))
db.commit()
PY

  # drive.log already covers run-dup-1 -> should be deduplicated from state.sqlite
  mkdir -p "$d/home/data/t_dup"
  fm_write_meta "$d/home/state/t_dup.meta" "project=gamma"
  cat > "$d/home/data/t_dup/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/t_dup.status
[fm-deliver] Running respond in /tmp/wt: no-mistakes axi respond --run run-dup-1 --step lint --action fix
LOG

  out=$(run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected ACTIONABLE_CLUSTERS: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"] == "ok", d["sources_status"]
nm = [c for c in d["actionable_clusters"] if c["source_kind"] == "no_mistakes_db"]
assert len(nm) >= 1, d["actionable_clusters"]
# run-dup-1 must not be counted in no_mistakes_db (only run-new-2 and run-new-3)
tasks = {t for c in nm for t in c["sample_tasks"]}
assert "run-dup-1" not in tasks, tasks
assert "run-new-2" in tasks and "run-new-3" in tasks, tasks
PY
  pass "state.sqlite reads failed/parked steps via mode=ro and deduplicates drive.log run_id"
}

test_sqlite_missing_and_partial_schema_fail_open() {
  local d out
  d=$(make_home sqlite_missing)
  # 1) Completely missing state.sqlite
  out=$(run_digest "$d")
  printf '%s\n' "$out" | grep -q 'status=NO_ACTIONABLE_CLUSTERS' || fail "expected NO_ACTIONABLE_CLUSTERS: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"].startswith("unavailable"), d["sources_status"]
PY

  # 2) Partial schema (repos + runs only, missing step_results and step_rounds)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
now = int(sys.argv[2])
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/delta');
    INSERT INTO runs VALUES ('run-1', 'r1', 'failed', %d);
    INSERT INTO runs VALUES ('run-2', 'r1', 'failed', %d);
    INSERT INTO runs VALUES ('run-3', 'r1', 'failed', %d);
""" % (now - 30, now - 20, now - 10))
db.commit()
PY
  out=$(run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected fallback runs clustering: $out"
  pass "missing state.sqlite and partial schemas fail open cleanly"
}

test_fleet_ledger_clusters_direct_pr_blocks() {
  local d out
  d=$(make_home ledger)
  python3 - "$d/home/state/fleet-ledger.jsonl" "$NOW" <<'PY'
import json, sys
path, now = sys.argv[1], int(sys.argv[2])
rows = [
    {"v": 1, "ts": now - 500, "event": "task.dispatched", "task": "t1", "project": "omega", "kind": "ship"},
    {"v": 1, "ts": now - 400, "event": "task.status", "task": "t1", "state": "blocked", "key": None, "text": "missing CI secret"},
    {"v": 1, "ts": now - 300, "event": "task.dispatched", "task": "t2", "project": "omega", "kind": "ship"},
    {"v": 1, "ts": now - 200, "event": "task.status", "task": "t2", "state": "blocked", "key": None, "text": "missing CI secret"},
    {"v": 1, "ts": now - 100, "event": "task.dispatched", "task": "t3", "project": "omega", "kind": "ship"},
    {"v": 1, "ts": now - 50, "event": "task.status", "task": "t3", "state": "blocked", "key": None, "text": "missing CI secret"},
]
with open(path, "w") as fh:
    for r in rows:
        fh.write(json.dumps(r) + "\n")
PY

  out=$(run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected fleet-ledger cluster: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["fleet_ledger"] == "ok", d["sources_status"]
c = d["actionable_clusters"][0]
assert c["repo"] == "omega" and c["source_kind"] == "fleet_ledger" and c["occurrences"] == 3, c
PY
  pass "fleet-ledger.jsonl clusters blocked/needs-decision events for non-nm projects"
}

test_backlog_and_learnings_cross_reference() {
  local d out
  d=$(make_home xref)
  mkdir -p "$d/home/data/a1" "$d/home/data/a2" "$d/home/data/a3" "$d/home/data/b1" "$d/home/data/b2" "$d/home/data/b3"
  for t in a1 a2 a3; do
    fm_write_meta "$d/home/state/$t.meta" "project=sigma"
    cat > "$d/home/data/$t/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'build', appended needs-decision to state/task.status
error: missing container registry credentials
LOG
  done
  for t in b1 b2 b3; do
    fm_write_meta "$d/home/state/$t.meta" "project=theta"
    cat > "$d/home/data/$t/drive.log" <<'LOG'
[fm-deliver] Parked at gate 'test', appended needs-decision to state/task.status
error: flaky port bind timeout on worker
LOG
  done

  cat > "$d/home/data/backlog.md" <<'MD'
# Backlog
## Queued
- [ ] fix-sigma-build - Fix missing container registry credentials in sigma build gate (repo: sigma)
MD
  cat > "$d/home/data/learnings.md" <<'MD'
# Learnings
- theta test gate: retry once when flaky port bind timeout on worker occurs. <!--a:2026-12-05-->
MD

  out=$(run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected theta cluster actionable: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
# sigma must be in tracked_clusters (suppressed from actionable)
tracked_repos = {c["repo"]: c["tracked"] for c in d["tracked_clusters"]}
assert tracked_repos.get("sigma") == "fix-sigma-build", d["tracked_clusters"]
act_repos = {c["repo"]: c for c in d["actionable_clusters"]}
assert "sigma" not in act_repos, act_repos
assert "theta" in act_repos, act_repos
assert act_repos["theta"]["workaround_in_learnings"], act_repos["theta"]
PY
  pass "backlog.md suppresses tracked clusters and learnings.md tags workaround without suppressing"
}

test_tasks_axi_backlog_fallback_suppresses_tracked() {
  local d fakebin out
  d=$(make_home axi)
  fakebin=$(fm_fakebin "$d")
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = list ] || exit 0
printf 'count: 2\n'
printf 'tasks[2]{id,state,kind,repo,title}:\n'
printf '  fix-sigma-build,queued,ship,sigma,"Fix missing container registry credentials, sigma build gate"\n'
printf '  old-theta,done,ship,theta,"theta test gate flaky port bind timeout"\n'
SH
  chmod +x "$fakebin/tasks-axi"
  for t in a1 a2 a3 b1 b2 b3; do
    mkdir -p "$d/home/data/$t"
    case $t in
      a*) fm_write_meta "$d/home/state/$t.meta" "project=sigma"
          printf '%s\n' "[fm-deliver] Parked at gate 'build', appended needs-decision to state/task.status" \
            "error: missing container registry credentials" > "$d/home/data/$t/drive.log" ;;
      b*) fm_write_meta "$d/home/state/$t.meta" "project=theta"
          printf '%s\n' "[fm-deliver] Parked at gate 'test', appended needs-decision to state/task.status" \
            "error: flaky port bind timeout on worker" > "$d/home/data/$t/drive.log" ;;
    esac
  done

  out=$(PATH="$fakebin:$PATH" run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected theta actionable: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
tracked = {c["repo"]: c["tracked"] for c in d["tracked_clusters"]}
assert tracked.get("sigma") == "fix-sigma-build", d["tracked_clusters"]
act = {c["repo"] for c in d["actionable_clusters"]}
assert "sigma" not in act and "theta" in act, act
PY

  printf 'manual\n' > "$d/home/config/backlog-backend"
  rm -rf "$d/home/data/optimizer-digests"
  PATH="$fakebin:$PATH" run_digest "$d" --min-occurrences 3 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert not d["tracked_clusters"], d["tracked_clusters"]
assert {"sigma", "theta"} <= {c["repo"] for c in d["actionable_clusters"]}, d["actionable_clusters"]
PY
  pass "tasks-axi backlog fallback marks open TOON rows as tracked; manual backend skips it"
}

test_fleet_ledger_skips_drive_log_tasks_and_dedups() {
  local d out
  d=$(make_home ledger_dedup)
  for t in p1 p2 p3; do
    mkdir -p "$d/home/data/$t"
    fm_write_meta "$d/home/state/$t.meta" "project=kappa"
    printf '%s\n' "[fm-deliver] Parked at gate 'review', appended needs-decision to state/task.status" > "$d/home/data/$t/drive.log"
  done
  python3 - "$d/home/state/fleet-ledger.jsonl" "$NOW" <<'PY'
import json, sys
path, now = sys.argv[1], int(sys.argv[2])
rows = []
for i, t in enumerate(("p1", "p2", "p3")):
    rows.append({"v": 1, "ts": now - 900 + i, "event": "task.dispatched", "task": t, "project": "kappa", "kind": "ship"})
    rows.append({"v": 1, "ts": now - 800 + i, "event": "task.status", "task": t, "state": "needs-decision",
                 "key": "gate-review", "text": "review findings"})
    rows.append({"v": 1, "ts": now - 750 + i, "event": "task.status", "task": t, "state": "blocked",
                 "key": None, "text": "registry credentials missing"})
for i, t in enumerate(("q1", "q2")):
    rows.append({"v": 1, "ts": now - 700 + i, "event": "task.dispatched", "task": t, "project": "lambda", "kind": "ship"})
    rec = {"v": 1, "ts": now - 600 + i, "event": "task.status", "task": t, "state": "needs-decision",
           "key": f"paused-overdue-{t}", "text": "paused past deadline"}
    rows.append(rec)
    rows.append(dict(rec))
with open(path, "w") as fh:
    for r in rows:
        fh.write(json.dumps(r) + "\n")
PY

  out=$(run_digest "$d" --min-occurrences 3)
  printf '%s\n' "$out" | grep -q 'status=ACTIONABLE_CLUSTERS' || fail "expected drive_log kappa cluster: $out"
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
allc = d["actionable_clusters"] + d.get("tracked_clusters", [])
kappa = [c for c in allc if c["repo"] == "kappa"]
park = [c for c in kappa if c["source_kind"] == "drive_log"]
assert len(park) == 1 and park[0]["occurrences"] == 3, kappa
blk = [c for c in kappa if c["source_kind"] == "fleet_ledger"]
assert len(blk) == 1 and blk[0]["step"] == "blocked" and blk[0]["occurrences"] == 3, kappa
assert "review findings" not in blk[0]["signature"], kappa
lam = [c for c in allc if c["repo"] == "lambda"]
assert not lam, lam
PY

  run_digest "$d" --min-occurrences 2 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
lam = [c for c in d["actionable_clusters"] if c["repo"] == "lambda"]
assert len(lam) == 1 and lam[0]["occurrences"] == 2 and lam[0]["source_kind"] == "fleet_ledger", lam
PY
  pass "fleet-ledger skips gate parks already in drive.log, keeps worker blockers, merges per-task keys, and dedups repeated records"
}

test_sqlite_counts_step_once_per_run_and_ignores_alias_columns() {
  local d
  d=$(make_home sqlite_rounds)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY'
import sqlite3, sys
db_path, now = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect(db_path)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
    CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,
                               status TEXT NOT NULL, error TEXT, duration_ms INTEGER, failure_cause TEXT);
    CREATE TABLE step_rounds (id TEXT PRIMARY KEY, step_result_id TEXT NOT NULL,
                              round INTEGER NOT NULL, trigger_type TEXT NOT NULL);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/epsilon');
    INSERT INTO runs VALUES ('run-a', 'r1', 'failed', %d);
    INSERT INTO step_results VALUES ('s1', 'run-a', 'lint', 'failed', 'unused import bar', 60000, NULL);
    INSERT INTO step_rounds VALUES ('x1', 's1', 1, 'initial');
    INSERT INTO step_rounds VALUES ('x2', 's1', 2, 'auto_fix');
    INSERT INTO step_rounds VALUES ('x3', 's1', 3, 'auto_fix');
""" % (now - 100,))
db.commit()
PY
  run_digest "$d" --min-occurrences 3 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"] == "ok", d["sources_status"]
assert not d["actionable_clusters"], d["actionable_clusters"]
PY

  d=$(make_home sqlite_alias)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY'
import sqlite3, sys
db_path, now = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect(db_path)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, path TEXT NOT NULL);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/zeta');
    INSERT INTO runs VALUES ('run-1', 'r1', 'failed', %d);
    INSERT INTO runs VALUES ('run-2', 'r1', 'failed', %d);
    INSERT INTO runs VALUES ('run-3', 'r1', 'failed', %d);
""" % (now - 30, now - 20, now - 10))
db.commit()
PY
  run_digest "$d" --min-occurrences 3 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"].startswith("unavailable"), d["sources_status"]
assert not d["actionable_clusters"], d["actionable_clusters"]
PY
  pass "state.sqlite counts a failing step once per run and reads only known no-mistakes columns"
}

test_sqlite_ignores_unreached_pending_steps() {
  # Real no-mistakes layout: a failed run leaves its downstream steps in
  # 'pending' (never reached) and a live run has 'running' steps. Only the
  # step that actually failed is a recurring failure.
  local d
  d=$(make_home sqlite_pending)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY2'
import sqlite3, sys
db_path, now = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect(db_path)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL);
    CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL,
                               step_order INTEGER NOT NULL, status TEXT NOT NULL, duration_ms INTEGER);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/eta');
""")
for i in range(3):
    rid = f"run-{i}"
    db.execute("INSERT INTO runs VALUES (?, 'r1', 'failed', ?)", (rid, now - 100 + i))
    for order, (step, st) in enumerate([("review", "completed"), ("lint", "failed"), ("push", "pending"), ("ci", "pending")]):
        db.execute("INSERT INTO step_results VALUES (?, ?, ?, ?, ?, ?)", (f"{rid}-{step}", rid, step, order, st, 60000))
for i in range(3):
    rid = f"live-{i}"
    db.execute("INSERT INTO runs VALUES (?, 'r1', 'running', ?)", (rid, now - 50 + i))
    db.execute("INSERT INTO step_results VALUES (?, ?, 'test', 0, 'running', NULL)", (f"{rid}-test", rid))
db.commit()
PY2
  run_digest "$d" --min-occurrences 3 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"] == "ok", d["sources_status"]
steps = sorted(c["step"] for c in d["actionable_clusters"] + d["tracked_clusters"])
assert steps == ["lint"], steps
PY2
  pass "state.sqlite ignores unreached pending and in-flight running steps"
}

test_sqlite_real_schema_signature_and_retry_rounds() {
  # Mirrors the no-mistakes v1.106.1 schema: failure text lives in
  # step_results.error (failure_cause as fallback) and step_rounds links via
  # step_result_id with trigger_type instead of run_id/step_name/decision.
  local d
  d=$(make_home sqlite_real)
  python3 - "$d/nm/state.sqlite" "$NOW" <<'PY'
import sqlite3, sys
db_path, now = sys.argv[1], int(sys.argv[2])
db = sqlite3.connect(db_path)
db.executescript("""
    CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE, upstream_url TEXT, default_branch TEXT, created_at INTEGER);
    CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT NOT NULL, branch TEXT NOT NULL, head_sha TEXT, base_sha TEXT,
                       status TEXT NOT NULL, error TEXT, created_at INTEGER NOT NULL, updated_at INTEGER);
    CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, step_name TEXT NOT NULL, step_order INTEGER NOT NULL,
                               status TEXT NOT NULL, exit_code INTEGER, duration_ms INTEGER, log_path TEXT, findings_json TEXT,
                               error TEXT, failure_cause TEXT, override_reason TEXT, approval_reason TEXT);
    CREATE TABLE step_rounds (id TEXT PRIMARY KEY, step_result_id TEXT NOT NULL, round INTEGER NOT NULL,
                              trigger_type TEXT NOT NULL, findings_json TEXT, fix_summary TEXT, duration_ms INTEGER, created_at INTEGER);
    INSERT INTO repos VALUES ('r1', '/tmp/repos/theta', NULL, 'main', 0);
""")
# lint fails in run-0 (error text) and run-1 (failure_cause only);
# in run-2 lint ends completed but needed auto_fix rounds (retry signal).
db.execute("INSERT INTO runs VALUES ('run-0', 'r1', 'b', NULL, NULL, 'failed', NULL, ?, NULL)", (now - 90,))
db.execute("INSERT INTO runs VALUES ('run-1', 'r1', 'b', NULL, NULL, 'failed', NULL, ?, NULL)", (now - 80,))
db.execute("INSERT INTO runs VALUES ('run-2', 'r1', 'b', NULL, NULL, 'completed', NULL, ?, NULL)", (now - 70,))
db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, duration_ms, error) VALUES ('s0', 'run-0', 'lint', 1, 'failed', 60000, 'golangci: unused import foo')")
db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, duration_ms, failure_cause) VALUES ('s1', 'run-1', 'lint', 1, 'failed', 60000, 'golangci: unused import foo')")
db.execute("INSERT INTO step_results (id, run_id, step_name, step_order, status, duration_ms) VALUES ('s2', 'run-2', 'lint', 1, 'completed', 60000)")
db.execute("INSERT INTO step_rounds (id, step_result_id, round, trigger_type) VALUES ('x0', 's2', 1, 'initial')")
db.execute("INSERT INTO step_rounds (id, step_result_id, round, trigger_type) VALUES ('x1', 's2', 2, 'auto_fix')")
db.execute("INSERT INTO step_rounds (id, step_result_id, round, trigger_type) VALUES ('x2', 's2', 3, 'auto_fix')")
db.commit()
PY
  run_digest "$d" --min-occurrences 1 >/dev/null
  python3 - "$(latest_json "$d")" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["sources_status"]["no_mistakes_db"] == "ok", d["sources_status"]
cl = [c for c in d["actionable_clusters"] + d["tracked_clusters"] if c["source_kind"] == "no_mistakes_db" and c["step"] == "lint"]
# run-0 (error) and run-1 (failure_cause fallback) share the real failure text
top = [c for c in cl if "unused import foo" in c["signature"]]
assert len(top) == 1 and top[0]["occurrences"] == 2, cl
assert sorted(top[0]["sample_tasks"]) == ["run-0", "run-1"], top
# run-2's two auto_fix rounds are a retry signal counted once for that run
retry = [c for c in cl if "run-2" in c["sample_tasks"]]
assert len(retry) == 1 and retry[0]["occurrences"] == 1, cl
PY
  pass "state.sqlite reads real v1.106.1 error/failure_cause text and trigger_type retries"
}

test_sqlite_reads_and_dedups_drive_log
test_sqlite_missing_and_partial_schema_fail_open
test_fleet_ledger_clusters_direct_pr_blocks
test_backlog_and_learnings_cross_reference
test_tasks_axi_backlog_fallback_suppresses_tracked
test_fleet_ledger_skips_drive_log_tasks_and_dedups
test_sqlite_counts_step_once_per_run_and_ignores_alias_columns
test_sqlite_ignores_unreached_pending_steps
test_sqlite_real_schema_signature_and_retry_rounds
