#!/usr/bin/env bash
# fm-optimizer-digest.sh - build a deterministic, zero-token recurrence digest
# from Firstmate's local operational logs, spend ledger, fleet ledger, and the
# no-mistakes state.sqlite (read-only), enriched with open backlog tasks and
# data/learnings.md workarounds, plus ignored-finding reasons from drive.log.
#
# Usage:
#   fm-optimizer-digest.sh [--date YYYY-MM-DD] [--days N] [--out-dir <dir>]
#     [--min-occurrences N] [--min-manual-approvals N]
#     [--min-failed-minutes N] [--max-proposals N]
#     [--drive-logs | --no-drive-logs]
#     [--pipeline-spend | --no-pipeline-spend]
#     [--no-mistakes-db | --no-no-mistakes-db]
#     [--fleet-ledger | --no-fleet-ledger]
#     [--dry-run]
#
# Known limitation: legacy unstamped drive.log lines written before fm-deliver
# added UTC timestamp prefixes still fall back to whole-file mtime windowing.
# Stamped lines (and any unstamped tool output following them) are windowed by
# event timestamp, while files whose mtime precedes the window start are skipped.
#
# Exit status:
#   0  digest built cleanly (stdout: status=..., digest_md=..., digest_json=...,
#      actionable=..., total_clusters=..., top_score=...)
#   1  invalid flag value, unreadable/unwritable output dir, or internal error
#   2  bad CLI usage
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
need_arg() { [ "$#" -ge 2 ] || { echo "fm-optimizer-digest: missing value for $1" >&2; exit 2; }; }

DATE_STR="" DAYS=7 OUT_DIR="$DATA/optimizer-digests"
MIN_OCCURRENCES=3 MIN_MANUAL_APPROVALS=2 MIN_FAILED_MINUTES=60 MAX_PROPOSALS=5
SRC_DRIVE_LOGS=1 SRC_PIPELINE_SPEND=1 SRC_NO_MISTAKES_DB=1 SRC_FLEET_LEDGER=1 DRY_RUN=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --date) need_arg "$@"; DATE_STR=$2; shift 2 ;;
    --days) need_arg "$@"; DAYS=$2; shift 2 ;;
    --out-dir) need_arg "$@"; OUT_DIR=$2; shift 2 ;;
    --min-occurrences) need_arg "$@"; MIN_OCCURRENCES=$2; shift 2 ;;
    --min-manual-approvals) need_arg "$@"; MIN_MANUAL_APPROVALS=$2; shift 2 ;;
    --min-failed-minutes) need_arg "$@"; MIN_FAILED_MINUTES=$2; shift 2 ;;
    --max-proposals) need_arg "$@"; MAX_PROPOSALS=$2; shift 2 ;;
    --drive-logs) SRC_DRIVE_LOGS=1; shift ;;
    --no-drive-logs) SRC_DRIVE_LOGS=0; shift ;;
    --pipeline-spend) SRC_PIPELINE_SPEND=1; shift ;;
    --no-pipeline-spend) SRC_PIPELINE_SPEND=0; shift ;;
    --no-mistakes-db) SRC_NO_MISTAKES_DB=1; shift ;;
    --no-no-mistakes-db) SRC_NO_MISTAKES_DB=0; shift ;;
    --fleet-ledger) SRC_FLEET_LEDGER=1; shift ;;
    --no-fleet-ledger) SRC_FLEET_LEDGER=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "fm-optimizer-digest: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

command -v python3 >/dev/null 2>&1 || { echo "fm-optimizer-digest: python3 is required" >&2; exit 1; }
[ -n "$DATE_STR" ] || DATE_STR=$(TZ=UTC0 date +%Y-%m-%d)

NM_STATE_DB=""
if [ "$SRC_NO_MISTAKES_DB" = 1 ] && [ -f "$SCRIPT_DIR/fm-nm-run-lib.sh" ]; then
  # shellcheck source=bin/fm-nm-run-lib.sh
  . "$SCRIPT_DIR/fm-nm-run-lib.sh"
  NM_STATE_DB=$(fm_nm_state_db "$FM_HOME" 2>/dev/null || true)
fi

export FM_HOME STATE DATA CONFIG
export OPT_DATE="$DATE_STR" OPT_DAYS="$DAYS" OPT_OUT_DIR="$OUT_DIR"
export OPT_MIN_OCC="$MIN_OCCURRENCES" OPT_MIN_APP="$MIN_MANUAL_APPROVALS"
export OPT_MIN_FAIL_MIN="$MIN_FAILED_MINUTES" OPT_MAX_PROP="$MAX_PROPOSALS"
export OPT_SRC_DRIVE="$SRC_DRIVE_LOGS" OPT_SRC_SPEND="$SRC_PIPELINE_SPEND"
export OPT_SRC_NM="$SRC_NO_MISTAKES_DB" OPT_SRC_LEDGER="$SRC_FLEET_LEDGER"
export OPT_NM_STATE_DB="$NM_STATE_DB" OPT_TASKS_AXI="$SCRIPT_DIR/fm-tasks-axi.sh"
export OPT_DRY_RUN="$DRY_RUN" OPT_TIMEOUT="${FM_OPTIMIZER_TIMEOUT:-20}"

exec python3 - <<'PY'
from __future__ import annotations
from contextlib import closing
import csv, datetime as dt, glob, hashlib, json, os, re, signal, sqlite3, subprocess, sys, tempfile
from pathlib import Path

def fail(msg: str) -> None:
    sys.stderr.write(f"fm-optimizer-digest: {msg}\n")
    sys.exit(1)

def pos_int(raw: str, name: str, max_val: int | None = None) -> int:
    if not re.fullmatch(r"[0-9]+", raw):
        fail(f"invalid {name}: {raw!r}")
    val = int(raw)
    if val < 1 or (max_val is not None and val > max_val):
        fail(f"invalid {name}: {raw!r}")
    return val

timeout_sec = pos_int(os.environ["OPT_TIMEOUT"], "FM_OPTIMIZER_TIMEOUT")
signal.signal(signal.SIGALRM, lambda *_: fail(f"timed out after {timeout_sec}s"))
signal.alarm(timeout_sec)

date_str = os.environ["OPT_DATE"]
if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date_str):
    fail(f"invalid --date: {date_str!r}")
try:
    date_val = dt.date.fromisoformat(date_str)
except ValueError:
    fail(f"invalid --date calendar date: {date_str!r}")

days = pos_int(os.environ["OPT_DAYS"], "--days")
min_occ = pos_int(os.environ["OPT_MIN_OCC"], "--min-occurrences")
min_app = pos_int(os.environ["OPT_MIN_APP"], "--min-manual-approvals")
min_fail_min = pos_int(os.environ["OPT_MIN_FAIL_MIN"], "--min-failed-minutes")
max_prop = pos_int(os.environ["OPT_MAX_PROP"], "--max-proposals", max_val=5)

fm_home = os.environ["FM_HOME"]
state_dir, data_dir, config_dir = Path(os.environ["STATE"]), Path(os.environ["DATA"]), Path(os.environ["CONFIG"])
out_dir, dry_run = Path(os.environ["OPT_OUT_DIR"]), os.environ["OPT_DRY_RUN"] == "1"
src_drive, src_spend = os.environ["OPT_SRC_DRIVE"] == "1", os.environ["OPT_SRC_SPEND"] == "1"
src_nm, src_ledger = os.environ["OPT_SRC_NM"] == "1", os.environ["OPT_SRC_LEDGER"] == "1"
window_end_epoch = dt.datetime.combine(date_val + dt.timedelta(days=1), dt.time(), tzinfo=dt.timezone.utc).timestamp()
cutoff_epoch = window_end_epoch - (days * 86400)

def in_window(epoch: float) -> bool:
    return cutoff_epoch <= epoch < window_end_epoch

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]|\x1b\][^\x07]*\x07")
TS_RE = re.compile(r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b")
UUID_RE = re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b")
SHA_RE = re.compile(r"\b[0-9a-fA-F]{7,40}\b")
LINE_COL_RE = re.compile(r":\d+(?::\d+)?")
LINE_WORD_RE = re.compile(r"\bline\s+\d+\b", re.IGNORECASE)
DUR_RE = re.compile(r"\b\d+(?:\.\d+)?(?:ms|s|m)\b")
NUM_RE = re.compile(r"\b\d+\b")
TOP_FILES_RE = re.compile(r"\s*Top files by changed lines:.*", re.IGNORECASE | re.DOTALL)
PATH_RE = re.compile(r"(?:/home/[^/\s]+|/Users/[^/\s]+|/tmp)(?:/[^\s:'\",)]*)?|[^\s]*\.treehouse(?:/[^\s:'\",)]*)?")
SECRET_PATTERNS = [
    (re.compile(r"\b(?:ghp|gho|github_pat)_[A-Za-z0-9_]+\b"), "[REDACTED]"),
    (re.compile(r"\bsk-[A-Za-z0-9_-]{8,}\b"), "[REDACTED]"),
    (re.compile(r"(?i)\bBearer\s+\S+"), "Bearer [REDACTED]"),
    (re.compile(r"(?i)\bAuthorization:\s*[^\r\n,;]+"), "Authorization: [REDACTED]"),
    (re.compile(r"(?i)\btoken=\S+"), "token=[REDACTED]"),
]

never_send_res: list[re.Pattern[str]] = []
ns_path = config_dir / "dispatch-never-send"
if ns_path.is_file() and not ns_path.is_symlink():
    try:
        for ln in ns_path.read_text(encoding="utf-8", errors="replace").splitlines():
            s = re.sub(r"\s+", " ", ln.strip())
            if s and not s.startswith("#"):
                never_send_res.append(re.compile(r"\s+".join(re.escape(p) for p in s.split(" ")), re.IGNORECASE))
    except OSError:
        pass

def scrub(text: str) -> str:
    for pat, repl in SECRET_PATTERNS:
        text = pat.sub(repl, text)
    for pat in never_send_res:
        text = pat.sub("[REDACTED]", text)
    return text

def normalize_sig(text: str) -> str:
    s = ANSI_RE.sub("", text)
    s = TOP_FILES_RE.sub("", s)
    if fm_home:
        s = s.replace(fm_home, "<path>")
    for pat, repl in ((PATH_RE, "<path>"), (TS_RE, "<ts>"), (UUID_RE, "<uuid>"), (SHA_RE, "<sha>"),
                      (LINE_COL_RE, ":<n>"), (LINE_WORD_RE, "line <n>"), (DUR_RE, "<dur>"), (NUM_RE, "<n>")):
        s = pat.sub(repl, s)
    return re.sub(r"\s+", " ", s).strip().lower()[:120]

def parse_iso_epoch(raw: str) -> float | None:
    if not raw or not isinstance(raw, str):
        return None
    try:
        s = raw.strip()
        parsed = dt.datetime.fromisoformat(s[:-1] + "+00:00" if s.endswith("Z") else s)
        return (parsed.replace(tzinfo=dt.timezone.utc) if parsed.tzinfo is None else parsed).timestamp()
    except ValueError:
        return None

def finding_occ(action: str | None) -> int:
    return 0 if action and action.lower() == "no-op" else 1

clusters: dict[tuple[str, str, str, str], dict] = {}
def add_event(repo: str, kind: str, step: str, raw_sig: str, occ: int = 0, app: int = 0,
              fmin: float = 0.0, task_id: str | None = None, excerpt: str | None = None) -> tuple[str, str, str, str]:
    sig = normalize_sig(scrub(raw_sig)) or "unspecified"
    key = (scrub(repo or "unknown"), kind, scrub(step or "unknown"), sig)
    c = clusters.get(key)
    if c is None:
        cid = "c-" + hashlib.sha256("|".join(key).encode("utf-8")).hexdigest()[:12]
        c = {"cluster_id": cid, "repo": key[0], "source_kind": key[1], "step": key[2], "signature": sig,
             "occurrences": 0, "manual_approvals": 0, "failed_minutes": 0.0, "sample_tasks": [],
             "sample_excerpts": [], "workaround_in_learnings": None, "tracked": None,
             "ignored": 0, "ignored_checkable": 0, "sample_ignore_reasons": []}
        clusters[key] = c
    c["occurrences"] += occ
    c["manual_approvals"] += app
    c["failed_minutes"] += fmin
    task_id = scrub(task_id) if task_id else None
    if task_id and task_id not in c["sample_tasks"] and len(c["sample_tasks"]) < 5:
        c["sample_tasks"].append(task_id)
    if excerpt:
        clean = re.sub(r"\s+", " ", scrub(ANSI_RE.sub("", excerpt))).strip()[:240]
        if clean and clean not in c["sample_excerpts"] and len(c["sample_excerpts"]) < 2:
            c["sample_excerpts"].append(clean)
    return key

task_to_repo: dict[str, str] = {}
drive_run_ids: set[str] = set()
drive_task_ids: set[str] = set()
sources_status = {
    "drive_logs": "ok" if src_drive else "disabled",
    "pipeline_spend": "ok" if src_spend else "disabled",
    "no_mistakes_db": "ok" if src_nm else "disabled",
    "fleet_ledger": "ok" if src_ledger else "disabled",
}

def repo_name(raw: str) -> str:
    s = raw.strip().rstrip("/")
    return os.path.basename(s) if "/" in s else (s or "unknown")

def repo_from_meta(task_id: str) -> str | None:
    meta = state_dir / f"{task_id}.meta"
    if not meta.is_file() or meta.is_symlink():
        return None
    try:
        for ln in meta.read_text(encoding="utf-8", errors="replace").splitlines():
            if ln.startswith("project=") and ln.split("=", 1)[1].strip():
                return repo_name(ln.split("=", 1)[1])
    except OSError:
        pass
    return None

spend_path = data_dir / "pipeline-spend.jsonl"
if src_spend and spend_path.is_file() and not spend_path.is_symlink():
    try:
        for raw_line in spend_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if not raw_line.strip():
                continue
            try:
                rec = json.loads(raw_line)
            except json.JSONDecodeError:
                continue
            if not isinstance(rec, dict) or rec.get("source") != "no-mistakes-state":
                continue
            ts = parse_iso_epoch(rec.get("recorded_at", ""))
            if ts is None or not in_window(ts):
                continue
            r_name, t_id = repo_name(str(rec.get("repo") or "unknown")), str(rec.get("task") or "")
            if t_id:
                task_to_repo[t_id] = r_name
            for run in rec.get("runs") or []:
                if isinstance(run, dict) and str(run.get("status") or "unknown") not in ("completed", "passed", "ok", "success", "checks_passed", "handed_off", "pending", "running"):
                    st, dur = str(run.get("status") or "unknown"), float(run.get("duration_ms") or 0)
                    add_event(r_name, "pipeline_spend", f"run:{st}", f"run status {st}", occ=1, fmin=dur / 60000.0,
                              task_id=t_id or None, excerpt=f"run {run.get('id', '?')} status={st} duration_ms={int(dur)}")
            for purp in rec.get("purposes") or []:
                if isinstance(purp, dict):
                    pn = str(purp.get("purpose") or "")
                    if pn == "fix" or pn.endswith("-fix"):
                        dur = float(purp.get("duration_ms") or 0)
                        add_event(r_name, "pipeline_spend", pn, f"fix invocations ({pn})", occ=int(purp.get("invocations") or 1), fmin=dur / 60000.0,
                                  task_id=t_id or None, excerpt=f"purpose={pn} duration_ms={int(dur)}")
    except OSError:
        sources_status["pipeline_spend"] = "unavailable: read error"

STAMP_RE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) \[fm-deliver\]")
PARK_RE = re.compile(r"\[fm-deliver\]\s+Parked at gate '([^']+)'")
RESOLVED_RE = re.compile(r"\[fm-deliver\]\s+Resolved gate '([^']+)':\s*(.+)$")
RESPOND_RE = re.compile(r"\[fm-deliver\]\s+Running respond in (.+?):\s+no-mistakes axi respond\b.*--action(?:=|\s+)(\S+)")
RESPOND_FAILED_RE = re.compile(r"\[fm-deliver\]\s+respond failed \(exit")
RUNNING_IN_RE = re.compile(r"\[fm-deliver\]\s+Running \S+ in ([^\s:]+)")
TOON_HDR_RE = re.compile(r"^\s*findings\[(\d+)\]\{([^}]*)\}:")
IGNORED_RE = re.compile(
    r"\[fm-deliver\]\s+Ignored finding '([A-Za-z0-9_-]+)' at gate '([^']+)'(?:\s+\[at=(\d+)\])?\s+checked=(\w+)\s+class=(\w+):\s?(.*)$"
)
ERR_LINE_RE = re.compile(
    r"^\s*(?!error:\s*wait of (?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?s elapsed while driving the run\b)(?:error:\s*(.+)|.*\bexit code\s+\d+.*)$",
    re.IGNORECASE,
)
DRIVE_RUN_ID_RE = re.compile(r"(?:--run(?:=|\s+)|\brun_id[:=]\s*|\bid:\s*)['\"]?([0-9a-fA-F-]{8,64}|[A-Za-z0-9._-]{6,64})['\"]?")

def credit_approval(parked_keys: list, repo: str, step: str, task_id: str, excerpt: str) -> None:
    if parked_keys:
        for k in parked_keys:
            clusters[k]["manual_approvals"] += 1
        parked_keys.clear()
    else:
        add_event(repo, "drive_log", step, f"manual approval at {step}", app=1, task_id=task_id, excerpt=excerpt)

if src_drive and data_dir.is_dir():
    for log_str in sorted(glob.glob(str(data_dir / "*" / "drive.log"))):
        lp = Path(log_str)
        if not lp.is_file() or lp.is_symlink():
            continue
        try:
            mtime = lp.stat().st_mtime
            if mtime < cutoff_epoch:
                continue
            lines = lp.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        legacy_in_window = in_window(mtime)
        task_id = lp.parent.name
        repo = task_to_repo.get(task_id) or repo_from_meta(task_id)
        if not repo:
            for ln in lines:
                m = RUNNING_IN_RE.search(ln)
                if m:
                    repo = repo_name(m.group(1))
                    break
        repo = repo or "unknown"
        findings_left, id_idx, desc_idx, desc_tail, action_idx, pending, last_step = 0, -1, -1, 0, -1, [], "unknown"
        parked_desc: dict[str, dict[str, str]] = {}
        last_parked_keys: list[tuple[str, str, str, str]] = []
        approve_pending: tuple[str, str] | None = None
        approval_done = False
        cur_epoch: float | None = None
        cur_in_win = legacy_in_window
        saw_in_window = False
        for ln in lines:
            m_stamp = STAMP_RE.match(ln)
            if m_stamp:
                parsed_ep = parse_iso_epoch(m_stamp.group(1))
                if parsed_ep is not None:
                    new_in_win = in_window(parsed_ep)
                    if cur_in_win and not new_in_win:
                        if approve_pending:
                            credit_approval(last_parked_keys, repo, approve_pending[0], task_id, approve_pending[1])
                        for _fid, desc, raw, action in pending:
                            add_event(repo, "drive_log", last_step, desc, occ=finding_occ(action), task_id=task_id, excerpt=raw)
                        pending.clear()
                        last_parked_keys.clear()
                        approve_pending, approval_done = None, False
                    elif not cur_in_win and new_in_win:
                        pending.clear()
                        last_parked_keys.clear()
                        approve_pending, approval_done = None, False
                    cur_epoch = parsed_ep
                    cur_in_win = new_in_win
            m_ign = IGNORED_RE.search(ln)
            if m_ign:
                if cur_in_win:
                    fid, gate_raw, _, chk, _, reason_raw = m_ign.groups()
                    step = gate_raw[5:] if gate_raw.startswith("gate-") else gate_raw
                    desc = parked_desc.get(step, {}).get(fid, f"ignored finding {fid}")
                    k = add_event(repo, "drive_log", step, desc, occ=0, task_id=task_id)
                    c = clusters[k]
                    c["ignored"] += 1
                    if chk in ("verified", "syntax"):
                        c["ignored_checkable"] += 1
                    r_clean = re.sub(r"\s+", " ", scrub(ANSI_RE.sub("", reason_raw))).strip()[:160]
                    if r_clean and r_clean not in c["sample_ignore_reasons"] and len(c["sample_ignore_reasons"]) < 2:
                        c["sample_ignore_reasons"].append(r_clean)
                continue
            if cur_in_win:
                saw_in_window = True
                for m_rid in DRIVE_RUN_ID_RE.finditer(ln):
                    drive_run_ids.add(m_rid.group(1))
            m_hdr = TOON_HDR_RE.match(ln)
            if m_hdr:
                cols = [c.strip() for c in m_hdr.group(2).split(",")]
                id_idx = cols.index("id") if "id" in cols else 0
                desc_idx = cols.index("description") if "description" in cols else -1
                desc_tail = len(cols) - 1 - desc_idx if desc_idx >= 0 else 0
                action_idx = cols.index("action") if "action" in cols else -1
                findings_left = int(m_hdr.group(1))
                continue
            if findings_left > 0:
                if cur_in_win:
                    parts = ln.strip().split(",", desc_idx) if desc_idx >= 0 else []
                    if len(parts) > desc_idx >= 0:
                        tail = parts[desc_idx].rsplit(",", desc_tail)
                        desc = tail[0].strip().strip('"')
                        if id_idx < 0:
                            fid = ""
                        elif id_idx < desc_idx:
                            fid = parts[id_idx].strip().strip('"')
                        elif id_idx > desc_idx and len(tail) > id_idx - desc_idx:
                            fid = tail[id_idx - desc_idx].strip().strip('"')
                        else:
                            fid = ""
                        if action_idx < 0:
                            action = None
                        elif action_idx < desc_idx:
                            action = parts[action_idx].strip()
                        elif action_idx > desc_idx and len(tail) > action_idx - desc_idx:
                            action = tail[action_idx - desc_idx].strip()
                        else:
                            action = None
                        action = (action or "").strip('"') or None
                        pending.append((fid, desc, ln.strip(), action))
                findings_left -= 1
                continue
            m_park = PARK_RE.search(ln)
            if m_park:
                if cur_in_win:
                    if approve_pending:
                        credit_approval(last_parked_keys, repo, approve_pending[0], task_id, approve_pending[1])
                    last_step, last_parked_keys = m_park.group(1), []
                    approve_pending, approval_done = None, False
                    if pending:
                        parked_desc[last_step] = {fid: desc for fid, desc, _, _ in pending if fid}
                    for _fid, desc, raw, action in (pending or [("", f"parked at gate {last_step}", ln.strip(), "ask-user")]):
                        k = add_event(repo, "drive_log", last_step, desc, occ=finding_occ(action), task_id=task_id, excerpt=raw)
                        if action is None or action.lower() == "ask-user":
                            last_parked_keys.append(k)
                    pending.clear()
                else:
                    last_step = m_park.group(1)
                continue
            if not cur_in_win:
                continue
            m_resp = RESPOND_RE.search(ln)
            if m_resp:
                if approve_pending:
                    credit_approval(last_parked_keys, repo, approve_pending[0], task_id, approve_pending[1])
                approve_pending = (last_step, ln.strip()) if m_resp.group(2) == "approve" else None
                approval_done = False
                continue
            if RESPOND_FAILED_RE.search(ln):
                approve_pending = None
                continue
            m_res = RESOLVED_RE.search(ln)
            if m_res:
                step = m_res.group(1)[5:] if m_res.group(1).startswith("gate-") else m_res.group(1)
                if not approval_done and (approve_pending or "approve" in m_res.group(2).lower()):
                    credit_approval(last_parked_keys, repo, step, task_id, ln.strip())
                    approval_done = True
                approve_pending = None
                continue
            m_err = ERR_LINE_RE.match(ln)
            if m_err:
                add_event(repo, "drive_log", last_step, (m_err.group(1) or ln).strip(), occ=1, task_id=task_id, excerpt=ln.strip())
        if cur_in_win:
            if approve_pending:
                credit_approval(last_parked_keys, repo, approve_pending[0], task_id, approve_pending[1])
            for _fid, desc, raw, action in pending:
                add_event(repo, "drive_log", last_step, desc, occ=finding_occ(action), task_id=task_id, excerpt=raw)
        if saw_in_window:
            drive_task_ids.add(task_id)

def known_col(cols: set[str], name: str) -> str | None:
    return name if name in cols else None

def parse_db_epoch(val: object) -> float | None:
    if isinstance(val, (int, float)):
        return float(val)
    if isinstance(val, str):
        return float(val) if re.fullmatch(r"\d+(?:\.\d+)?", val.strip()) else parse_iso_epoch(val)
    return None

if src_nm:
    nm_raw = os.environ.get("OPT_NM_STATE_DB", "").strip()
    if not nm_raw:
        sources_status["no_mistakes_db"] = "unavailable: path unresolved"
    else:
        db_path = Path(nm_raw)
        try:
            if not db_path.is_file() or db_path.is_symlink():
                sources_status["no_mistakes_db"] = "unavailable: missing"
            elif not os.access(db_path, os.R_OK):
                sources_status["no_mistakes_db"] = "unavailable: permission denied"
            else:
                with closing(sqlite3.connect(db_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=15)) as db:
                    db.row_factory = sqlite3.Row
                    tcols = lambda t: {r["name"] for r in db.execute(f"PRAGMA table_info({t})")}
                    repos_c, runs_c, sr_c, rnd_c = tcols("repos"), tcols("runs"), tcols("step_results"), tcols("step_rounds")
                    repo_path_c = known_col(repos_c, "working_path")
                    if not ({"id"}.issubset(repos_c) and repo_path_c and {"id", "repo_id", "status"}.issubset(runs_c)):
                        sources_status["no_mistakes_db"] = "unavailable: missing required tables"
                    else:
                        repo_map = {str(r["id"]): repo_name(str(r[repo_path_c] or "unknown"))
                                    for r in db.execute(f"SELECT id, {repo_path_c} FROM repos")}
                        t_col = known_col(runs_c, "created_at")
                        run_sel = f"id, repo_id, status{', ' + t_col if t_col else ''}"
                        sr_step, sr_dur = known_col(sr_c, "step_name"), known_col(sr_c, "duration_ms")
                        sr_err, sr_cause = known_col(sr_c, "error"), known_col(sr_c, "failure_cause")
                        rnd_trig, rnd_num_c = known_col(rnd_c, "trigger_type"), known_col(rnd_c, "round")
                        rnd_ok = "step_result_id" in rnd_c and bool(rnd_trig or rnd_num_c)
                        for run in db.execute(f"SELECT {run_sel} FROM runs"):
                            rid = str(run["id"])
                            if rid in drive_run_ids:
                                continue
                            if t_col and run[t_col] is not None:
                                ep = parse_db_epoch(run[t_col])
                                if ep is not None and not in_window(ep):
                                    continue
                            r_name, r_st = repo_map.get(str(run["repo_id"]), "unknown"), str(run["status"] or "unknown")
                            emitted, seen_steps = False, set()
                            if {"id", "run_id", "status"}.issubset(sr_c):
                                cols_q = ["id", "status"] + [c for c in (sr_step, sr_err, sr_cause, sr_dur) if c]
                                for sr in db.execute(f"SELECT {', '.join(cols_q)} FROM step_results WHERE run_id = ?", (rid,)):
                                    st = str(sr["status"] or "").lower()
                                    step = str(sr[sr_step] or "unknown") if sr_step else "unknown"
                                    err = (sr[sr_err] if sr_err else None) or (sr[sr_cause] if sr_cause else None)
                                    msg = str(err) if err else f"step {step} failed"
                                    if st not in ("completed", "passed", "ok", "success", "skipped", "pending", "running"):
                                        fmin = float(sr[sr_dur] or 0) / 60000.0 if sr_dur and sr[sr_dur] is not None else 0.0
                                        add_event(r_name, "no_mistakes_db", step, msg, occ=1, fmin=fmin, task_id=rid,
                                                  excerpt=f"run {rid} step={step} status={st or 'failed'}: {msg}")
                                        seen_steps.add(step)
                                        emitted = True
                                    if rnd_ok:
                                        cols_r = [c for c in (rnd_trig, rnd_num_c) if c]
                                        for rr in db.execute(f"SELECT {', '.join(cols_r)} FROM step_rounds WHERE step_result_id = ?", (sr["id"],)):
                                            trig = str(rr[rnd_trig] or "").lower() if rnd_trig else ""
                                            rnum = int(rr[rnd_num_c] or 1) if rnd_num_c and rr[rnd_num_c] is not None else 1
                                            if trig in ("approve", "approved"):
                                                add_event(r_name, "no_mistakes_db", step, msg, occ=0 if step in seen_steps else 1, app=1,
                                                          task_id=rid, excerpt=f"run {rid} step={step} round={rnum} approve: {msg}")
                                            elif (trig and trig != "initial") or rnum > 1:
                                                if step in seen_steps:
                                                    continue
                                                add_event(r_name, "no_mistakes_db", step, msg, occ=1, task_id=rid,
                                                          excerpt=f"run {rid} step={step} round={rnum} {trig or 'retry'}: {msg}")
                                            else:
                                                continue
                                            seen_steps.add(step)
                                            emitted = True
                            if not emitted and r_st.lower() not in ("completed", "passed", "ok", "success", "pending", "running"):
                                add_event(r_name, "no_mistakes_db", f"run:{r_st}", f"run status {r_st}", occ=1,
                                          task_id=rid, excerpt=f"run {rid} status={r_st}")
        except (OSError, sqlite3.Error, ValueError) as exc:
            sources_status["no_mistakes_db"] = f"unavailable: {exc}"

ledger_path = state_dir / "fleet-ledger.jsonl"
if src_ledger:
    if not ledger_path.is_file() or ledger_path.is_symlink():
        sources_status["fleet_ledger"] = "unavailable: missing"
    else:
        try:
            ledger_recs: list[dict] = []
            for raw_ln in ledger_path.read_text(encoding="utf-8", errors="replace").splitlines():
                if not raw_ln.strip():
                    continue
                try:
                    rec = json.loads(raw_ln)
                except json.JSONDecodeError:
                    continue
                if isinstance(rec, dict):
                    ledger_recs.append(rec)
                    if rec.get("event") == "task.dispatched" and rec.get("task") and rec.get("project"):
                        task_to_repo[str(rec["task"])] = repo_name(str(rec["project"]))
            ledger_seen: set[tuple[str, str, str]] = set()
            for rec in ledger_recs:
                if rec.get("event") != "task.status":
                    continue
                st = str(rec.get("state") or "").strip()
                if st not in ("blocked", "needs-decision"):
                    continue
                ts = parse_db_epoch(rec.get("ts"))
                if ts is None or not in_window(ts):
                    continue
                t_id = str(rec.get("task") or "").strip()
                if t_id in drive_task_ids and str(rec.get("key") or "").startswith("gate-"):
                    continue
                text = str(rec.get("text") or st).strip()
                dedup_key = (t_id, str(rec.get("ts")), text)
                if dedup_key in ledger_seen:
                    continue
                ledger_seen.add(dedup_key)
                repo = task_to_repo.get(t_id) or (repo_from_meta(t_id) if t_id else None) or "unknown"
                add_event(repo, "fleet_ledger", st, text, occ=1, task_id=t_id or None, excerpt=f"{st}: {text}")
        except OSError:
            sources_status["fleet_ledger"] = "unavailable: read error"

STOP_WORDS = {"<path>", "<sha>", "<ts>", "<uuid>", "<dur>", "error", "failed", "status", "unknown", "unspecified", "gate", "parked", "round", "retry"}
def sig_keywords(sig: str) -> list[str]:
    return list(dict.fromkeys(w for w in re.findall(r"[a-z0-9_/-]{4,}", sig.lower()) if w not in STOP_WORDS))[:6]

open_backlog: list[tuple[str, str]] = []
backlog_lines: list[str] = []
backlog_path = data_dir / "backlog.md"
if backlog_path.is_file() and not backlog_path.is_symlink():
    try:
        backlog_lines = backlog_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        pass
else:
    backend_file = config_dir / "backlog-backend"
    try:
        backend = "".join(backend_file.read_text(encoding="utf-8", errors="replace").split()) if backend_file.is_file() else ""
    except OSError:
        backend = ""
    if backend != "manual" and Path(os.environ.get("OPT_TASKS_AXI", "")).is_file():
        try:
            res = subprocess.run([os.environ["OPT_TASKS_AXI"], "list"], capture_output=True, text=True, timeout=5, check=False)
            toon_cols: list[str] = []
            for ln in (res.stdout.splitlines() if res.returncode == 0 else []):
                m_tasks = re.match(r"^\s*tasks\[\d+\]\{([^}]*)\}:", ln)
                if m_tasks:
                    toon_cols = [c.strip() for c in m_tasks.group(1).split(",")]
                    continue
                if not ln.startswith(" ") or not ln.strip():
                    toon_cols = []
                if not toon_cols:
                    continue
                row = dict(zip(toon_cols, next(csv.reader([ln.strip()]), [])))
                if row.get("id") and row.get("state") != "done":
                    open_backlog.append((row["id"], f"{row.get('title', '')} {row.get('repo', '')}".lower()))
        except (OSError, subprocess.SubprocessError):
            pass

cur_tid, cur_buf = None, []
for ln in backlog_lines:
    if ln.startswith("- [ ] "):
        if cur_tid:
            open_backlog.append((cur_tid, " ".join(cur_buf).lower()))
        rest = ln[6:].strip()
        cur_tid = rest.split(" ", 1)[0] if rest else None
        cur_buf = [rest]
    elif ln.startswith("- [") or ln.startswith("## "):
        if cur_tid:
            open_backlog.append((cur_tid, " ".join(cur_buf).lower()))
            cur_tid, cur_buf = None, []
    elif cur_tid and ln.strip():
        cur_buf.append(ln.strip())
if cur_tid:
    open_backlog.append((cur_tid, " ".join(cur_buf).lower()))

learnings_lines: list[str] = []
learnings_path = data_dir / "learnings.md"
if learnings_path.is_file() and not learnings_path.is_symlink():
    try:
        for ln in learnings_path.read_text(encoding="utf-8", errors="replace").splitlines():
            s = ln.strip()
            if s and not s.startswith("#") and not s.startswith("<!--"):
                learnings_lines.append(s)
    except OSError:
        pass

for c in clusters.values():
    kws = sig_keywords(c["signature"])
    repo_l, step_l = c["repo"].lower(), c["step"].lower()
    for tid, txt in open_backlog:
        cid_hit = c["cluster_id"].lower() in txt
        repo_hit = c["repo"] != "unknown" and repo_l in txt
        step_hit = c["step"] != "unknown" and len(step_l) >= 3 and step_l in txt
        kw_hits = sum(1 for k in kws if k in txt)
        if cid_hit or (repo_hit and (step_hit or (kws and kw_hits >= (1 if len(kws) <= 1 else 2)))):
            c["tracked"] = tid
            break
    for ln in learnings_lines:
        ln_l = ln.lower()
        repo_hit = c["repo"] != "unknown" and repo_l in ln_l
        step_hit = c["step"] != "unknown" and len(step_l) >= 4 and step_l in ln_l
        kw_hits = sum(1 for k in kws if k in ln_l)
        if (repo_hit and (step_hit or kw_hits >= 1)) or (step_hit and kw_hits >= 1) or kw_hits >= 2:
            c["workaround_in_learnings"] = re.sub(r"\s+", " ", scrub(re.sub(r"<!--.*?-->", "", ln))).strip()[:200]
            break

actionable, tracked = [], []
for c in clusters.values():
    c["failed_minutes"] = round(c["failed_minutes"], 2)
    c["score"] = round((c["manual_approvals"] * 3) + c["occurrences"] + (c["failed_minutes"] / 15.0), 2)
    if c["tracked"] is not None:
        tracked.append(c)
    elif c["occurrences"] >= min_occ or c["manual_approvals"] >= min_app or c["failed_minutes"] >= min_fail_min:
        actionable.append(c)

actionable.sort(key=lambda x: (-x["score"], -x["occurrences"], x["cluster_id"]))
tracked.sort(key=lambda x: (-x["score"], -x["occurrences"], x["cluster_id"]))
ignored_total = sum(c["ignored"] for c in clusters.values())
ignored_without_checkable = sum(c["ignored"] - c["ignored_checkable"] for c in clusters.values())
repeatedly_ignored = sorted(
    [c for c in clusters.values() if c["ignored"] >= min_occ],
    key=lambda x: (-x["ignored"], x["cluster_id"]),
)[:10]
top_score = actionable[0]["score"] if actionable else 0.0
status = "ACTIONABLE_CLUSTERS" if actionable else "NO_ACTIONABLE_CLUSTERS"
digest_json_path, digest_md_path = out_dir / f"{date_str}.json", out_dir / f"{date_str}.md"

payload = {
    "schema": "fm-optimizer-digest.v1",
    "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "date": date_str, "window_days": days,
    "thresholds": {"min_occurrences": min_occ, "min_manual_approvals": min_app,
                   "min_failed_minutes": min_fail_min, "max_proposals": max_prop},
    "sources_status": sources_status,
    "summary": {"actionable_count": len(actionable), "tracked_count": len(tracked),
                "total_clusters": len(clusters), "top_score": top_score,
                "ignored_total": ignored_total,
                "ignored_without_checkable_reason": ignored_without_checkable},
    "actionable_clusters": actionable[:15], "tracked_clusters": tracked[:15],
    "repeatedly_ignored_clusters": repeatedly_ignored,
}
md_lines = [
    f"# Optimizer Digest ({date_str})", "", f"- Status: `{status}`", f"- Window: `{days}` days",
    f"- Thresholds: occurrences>={min_occ}, manual_approvals>={min_app}, failed_minutes>={min_fail_min}",
    f"- Actionable clusters: {len(actionable)} (total: {len(clusters)})", "",
]
if actionable:
    md_lines += ["| Score | Repo | Step | Occ | Approvals | Failed Min | Signature |",
                 "| ---: | :--- | :--- | ---: | ---: | ---: | :--- |"]
    for c in actionable[:10]:
        sig_md = c["signature"].replace("|", "\\|")
        md_lines.append(f"| {c['score']} | {c['repo']} | {c['step']} | {c['occurrences']} | {c['manual_approvals']} | {c['failed_minutes']} | {sig_md} |")
    md_lines += ["", "## Sample Excerpts", ""]
    for c in actionable[:10]:
        if c["sample_excerpts"]:
            md_lines.append(f"- `{c['cluster_id']}` ({c['repo']} / {c['step']}): `{c['sample_excerpts'][0]}`")
        if c["workaround_in_learnings"]:
            md_lines.append(f"  - Workaround in learnings.md: `{c['workaround_in_learnings']}`")
else:
    md_lines.append("No actionable clusters met the configured thresholds.")
if tracked:
    md_lines += ["", "## Already Tracked", ""]
    md_lines += [f"- `{c['cluster_id']}` ({c['repo']} / {c['step']}, score={c['score']}) -> tracked by `{c['tracked']}`" for c in tracked[:10]]
if repeatedly_ignored:
    md_lines += ["", "## Repeatedly Ignored Findings", ""]
    for c in repeatedly_ignored:
        sig_md = c["signature"].replace("|", "\\|")
        reasons = "; ".join(c["sample_ignore_reasons"]) or "(none)"
        md_lines.append(f"- `{c['cluster_id']}` ({c['repo']} / {c['step']}, ignored={c['ignored']}, checkable={c['ignored_checkable']}): `{sig_md}` (reasons: {reasons})")

def atomic_write(path: Path, content: str) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(content)
            os.chmod(tmp_name, 0o644)
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError as exc:
        fail(f"cannot write {path}: {exc}")

if not dry_run:
    atomic_write(digest_json_path, json.dumps(payload, indent=2) + "\n")
    atomic_write(digest_md_path, "\n".join(md_lines) + "\n")

print(f"status={status} digest_md={digest_md_path} digest_json={digest_json_path} actionable={len(actionable)} total_clusters={len(clusters)} top_score={top_score}")
PY
