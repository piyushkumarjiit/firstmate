#!/usr/bin/env python3
"""Read-only primary-context metrics for one firstmate home.

Owner: bin/fm-context-metrics.sh (its header documents usage and the metric
definitions). Run through that wrapper, which starts this file with `python3 -I`.

Reads, never writes: the primary Claude transcripts (*.jsonl directly inside the
home's project directory; sidechains are skipped), the supervision host log,
the watch-cycle exits log, and the per-task status and meta records. Prints a
text or JSON report.

The tool-output classifier is FROZEN. Changing a rule changes every number it
produces, so a rule change must bump CLASSIFIER_VERSION and re-baseline.
"""
import argparse
import glob
import json
import os
import re
import statistics
import sys
import time
from datetime import datetime, timezone

CLASSIFIER_VERSION = 1
METRICS_VERSION = 2  # 2: lost-run gaps read state/.watch-cycle-exits.log; decision_waits added
LOST_GAP_SECONDS = 1800
READ_TOOLS = r"(?:cat|sed|grep|egrep|rg|tail|head|find|awk|ls|wc|less|jq|stat|sort|ugrep)"

# Rule order is part of the frozen contract: first match wins.
FLEET_RE = re.compile(r"bin/fm-|(?:^|[\s/;&|(])fm-[\w.-]*\.sh|-axi\b|no-mistakes|\bherdr\b|\btmux\b")
READ_RE = re.compile(r"(?:^|[\s;&|(])" + READ_TOOLS + r"(?=\s)")
TRANSCRIPT_RE = re.compile(r"\.claude/projects|\.claude/jobs|tool-results/|\.jsonl\b")
PROJECTS_RE = re.compile(r"(?:^|[\s/\"'=])projects/")
DATA_RE = re.compile(r"(?:^|[\s/\"'=])data/")
STATE_CONFIG_RE = re.compile(r"(?:^|[\s/\"'=])(?:state|config)/")

CATEGORIES = [
    "script_output",
    "bash_data_read",
    "read_data",
    "bash_projects_read",
    "read_projects",
    "transcripts",
    "bash_state_config_read",
    "read_state_config",
    "other_bash",
    "other_read",
    "other_tool",
]


def classify_bash(command):
    if FLEET_RE.search(command):
        return "script_output"
    if READ_RE.search(command):
        if TRANSCRIPT_RE.search(command):
            return "transcripts"
        if PROJECTS_RE.search(command):
            return "bash_projects_read"
        if DATA_RE.search(command):
            return "bash_data_read"
        if STATE_CONFIG_RE.search(command):
            return "bash_state_config_read"
    return "other_bash"


def classify_read(path):
    if TRANSCRIPT_RE.search(path):
        return "transcripts"
    if PROJECTS_RE.search(path):
        return "read_projects"
    if DATA_RE.search(path):
        return "read_data"
    if STATE_CONFIG_RE.search(path):
        return "read_state_config"
    return "other_read"


def classify_tool(name, tool_input):
    if name == "Bash":
        return classify_bash(str(tool_input.get("command", "")))
    if name == "Read":
        return classify_read(str(tool_input.get("file_path", "")))
    return "other_tool"


def result_size(content):
    if isinstance(content, str):
        return len(content)
    if isinstance(content, list):
        return sum(len(b.get("text", "")) for b in content if isinstance(b, dict))
    return 0


def parse_ts(value):
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def transcript_slug(home):
    return re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(home))


def scan_transcripts(files, lo, hi):
    sizes = {c: 0 for c in CATEGORIES}
    counts = {c: 0 for c in CATEGORIES}
    compactions = []
    contexts = []
    for path in files:
        pending = {}
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(rec, dict) or rec.get("isSidechain"):
                    continue
                ts = parse_ts(rec.get("timestamp"))
                kind = rec.get("type")
                msg = rec.get("message") if isinstance(rec.get("message"), dict) else {}
                content = msg.get("content")
                if kind == "system" and rec.get("subtype") == "compact_boundary":
                    if ts is not None and lo <= ts <= hi:
                        meta = rec.get("compactMetadata") or {}
                        compactions.append(meta.get("preTokens"))
                    continue
                if kind == "assistant" and isinstance(content, list):
                    for block in content:
                        if isinstance(block, dict) and block.get("type") == "tool_use":
                            pending[block.get("id")] = classify_tool(
                                block.get("name"), block.get("input") or {})
                    usage = msg.get("usage") or {}
                    if ts is not None and lo <= ts <= hi and usage:
                        total = sum(int(usage.get(k) or 0) for k in (
                            "input_tokens", "cache_creation_input_tokens",
                            "cache_read_input_tokens"))
                        if total:
                            contexts.append(total)
                elif kind == "user" and isinstance(content, list):
                    for block in content:
                        if not (isinstance(block, dict) and block.get("type") == "tool_result"):
                            continue
                        cat = pending.get(block.get("tool_use_id"))
                        if cat is None or ts is None or not lo <= ts <= hi:
                            continue
                        sizes[cat] += result_size(block.get("content"))
                        counts[cat] += 1
    return sizes, counts, compactions, contexts


def pctl(values, q):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(q * len(ordered)))]


def read_status_intervals(state_dir, now):
    """Live intervals per task from status events: live from the first
    non-terminal line until the next done/failed line. A task with no terminal
    line stays live until now only while its meta record exists."""
    intervals = []
    for path in sorted(glob.glob(os.path.join(state_dir, "*.status"))):
        task = os.path.basename(path)[:-len(".status")]
        start = None
        last = None
        try:
            lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
        except OSError:
            continue
        for line in lines:
            m = re.match(r"\s*([a-z-]+)\b[^\[]*\[(?:[^\]]*\s)?at=(\d+)", line)
            if not m:
                continue
            state, at = m.group(1), int(m.group(2))
            last = at
            if state in ("done", "failed"):
                if start is not None:
                    intervals.append((start, at))
                start = None
            elif start is None:
                start = at
        if start is not None:
            end = now if os.path.exists(os.path.join(state_dir, task + ".meta")) else last
            if end is not None and end > start:
                intervals.append((start, end))
    return intervals


def merge(intervals):
    out = []
    for a, b in sorted(intervals):
        if out and a <= out[-1][1]:
            out[-1] = (out[-1][0], max(out[-1][1], b))
        else:
            out.append((a, b))
    return out


def overlap(a, b, merged):
    return sum(max(0, min(b, y) - max(a, x)) for x, y in merged)


def parse_host_log(path):
    rows = []
    if not os.path.isfile(path):
        return rows
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 2 and parts[0].isdigit():
                rows.append((int(parts[0]), parts[1], parts[2:]))
    return rows


def parse_watch_exits(path):
    """Return [started_at, ended_at] watcher intervals, or None if absent."""
    if not os.path.isfile(path):
        return None
    intervals = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            start = end = None
            for field in line.rstrip("\n").split("\t"):
                if field.startswith("started_at=") and field[11:].isdigit():
                    start = int(field[11:])
                elif field.startswith("ended_at=") and field[9:].isdigit():
                    end = int(field[9:])
            if start is not None and end is not None and end >= start:
                intervals.append((start, end))
    return intervals


def unwatched_spans(watch_intervals, lo, hi):
    """Return uncovered [a, b] spans in [lo, hi] from merged watcher intervals."""
    covered = merge([(max(lo, a), min(hi, b)) for a, b in watch_intervals if b > lo and a < hi])
    spans = []
    cur = lo
    for a, b in covered:
        if a > cur:
            spans.append((cur, a))
        cur = max(cur, b)
    if cur < hi:
        spans.append((cur, hi))
    return spans


def host_metrics(rows, intervals, lo, hi, watch_intervals=None):
    merged = merge(intervals)
    markers = sorted(t for t, ev, _ in rows if ev in ("start", "take-over"))
    inside = [t for t in markers if lo <= t <= hi]
    if watch_intervals is not None:
        spans = unwatched_spans(watch_intervals, lo, hi)
    else:
        before = [t for t in markers if t < lo]
        points = ([max(before[-1], lo)] if before else [lo]) + inside + [hi]
        spans = list(zip(points, points[1:]))
    lost = []
    for a, b in spans:
        if b - a > LOST_GAP_SECONDS:
            live = overlap(a, b, merged)
            if live > LOST_GAP_SECONDS:
                lost.append({"from": a, "to": b, "gap_s": b - a, "live_s": live,
                             "open": b == hi})
    # A stand-in window makes every actionable close a main-only pass-through
    # (docs/supervision-host.md "Attended" section). A close the host handled
    # itself under the stand-in posture is therefore a missed escalation.
    missed = []
    passthrough = 0
    for t, ev, rest in rows:
        if not lo <= t <= hi:
            continue
        if ev == "pass-through" and rest[:1] == ["standin"]:
            passthrough += 1
        if ev == "handled" and "posture=standin" in rest:
            missed.append({"at": t, "detail": " ".join(rest)[:160]})
    return lost, missed, passthrough, len(inside)


def read_episodes(src):
    fh = sys.stdin if src == "-" else open(src, encoding="utf-8", errors="replace")
    rows = []
    try:
        for raw in fh:
            parts = raw.rstrip("\r\n").split("\t")
            if len(parts) != 5:
                continue
            task, key, verb, opened_s, closed_s = parts
            if not opened_s.isdigit():
                continue
            opened = int(opened_s)
            if closed_s == "open":
                closed = None
            elif closed_s == "unknown":
                closed = opened
            elif closed_s.isdigit():
                closed = int(closed_s)
            else:
                continue
            rows.append((task, key, verb, opened, closed))
    finally:
        if fh is not sys.stdin:
            fh.close()
    return rows


def decision_waits(episodes, lo, now, threshold):
    count = 0
    open_now = 0
    over_threshold = 0
    max_wait_s = 0
    max_task = None
    max_key = None
    total_wait_s = 0
    over_rows = []
    for task, key, verb, opened, closed in episodes:
        if key.startswith("captain-hold-"):
            continue
        if opened > now or (closed is not None and closed < lo):
            continue
        open_at_now = closed is None or closed > now
        end = now if open_at_now else closed
        wait = max(0, end - opened)
        clipped = max(0, end - max(opened, lo))
        count += 1
        if open_at_now:
            open_now += 1
        total_wait_s += clipped
        if wait > max_wait_s or (wait == max_wait_s and max_task is None):
            max_wait_s = wait
            max_task = task
            max_key = key
        if wait > threshold:
            over_threshold += 1
            over_rows.append({
                "task": task,
                "key": key,
                "verb": verb,
                "opened": opened,
                "closed": None if open_at_now else closed,
                "wait_s": wait,
            })
    over_rows.sort(key=lambda r: (-r["wait_s"], r["task"], r["key"]))
    return {
        "count": count,
        "open_now": open_now,
        "over_threshold": over_threshold,
        "threshold_s": threshold,
        "max_wait_s": max_wait_s,
        "max_task": max_task,
        "max_key": max_key,
        "total_wait_s": total_wait_s,
        "rows": over_rows[:10],
    }


def build_report(args):
    now = args.now if args.now is not None else int(time.time())
    lo = now - int(args.hours * 3600)
    files = sorted(glob.glob(os.path.join(args.transcripts, "*.jsonl")))
    sizes, counts, compactions, contexts = scan_transcripts(files, lo, now)
    total = sum(sizes.values())
    intervals = read_status_intervals(args.state, now)
    rows = parse_host_log(args.host_log)
    watch_intervals = parse_watch_exits(args.watch_log)
    lost, missed, passthrough, markers = host_metrics(rows, intervals, lo, now, watch_intervals)
    waits = (decision_waits(read_episodes(args.decision_episodes), lo, now, args.decision_wait_threshold)
             if args.decision_episodes is not None else None)
    per_day = 24.0 / args.hours
    pre = [c for c in compactions if isinstance(c, int)]
    return {
        "classifier_version": CLASSIFIER_VERSION,
        "metrics_version": METRICS_VERSION,
        "window": {"from": lo, "to": now, "hours": args.hours},
        "transcripts": {"dir": args.transcripts, "files": len(files)},
        "tool_output": {
            "total_chars": total,
            "categories": {c: {"chars": sizes[c], "results": counts[c],
                               "share": round(sizes[c] / total, 4) if total else 0.0}
                           for c in CATEGORIES},
        },
        "context_tokens": {"samples": len(contexts),
                           "median": int(statistics.median(contexts)) if contexts else None,
                           "p90": pctl(contexts, 0.9)},
        "compactions": {"count": len(compactions),
                        "per_24h": round(len(compactions) * per_day, 2),
                        "median_pre_tokens": int(statistics.median(pre)) if pre else None},
        "lost_overnight_runs": {"count": len(lost),
                                "lost_s": sum(g["gap_s"] for g in lost),
                                "start_or_takeover_events": markers,
                                "gaps": lost},
        "missed_escalations": {"count": len(missed),
                               "standin_pass_throughs": passthrough,
                               "rows": missed},
        "decision_waits": waits,
    }


def render_text(rep):
    w = rep["window"]
    stamp = lambda t: datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%MZ")
    out = [f"fm-context-metrics classifier=v{rep['classifier_version']} metrics=v{rep['metrics_version']} "
           f"window={stamp(w['from'])}..{stamp(w['to'])} ({w['hours']}h) "
           f"transcript_files={rep['transcripts']['files']}",
           "", f"tool output by category (total {rep['tool_output']['total_chars']} chars):"]
    for c, v in rep["tool_output"]["categories"].items():
        out.append(f"  {c:<24} {v['chars']:>10} chars {v['share'] * 100:6.1f}%  results={v['results']}")
    ctx = rep["context_tokens"]
    out += ["", f"context tokens per assistant turn: median={ctx['median']} p90={ctx['p90']} "
                f"samples={ctx['samples']}"]
    cp = rep["compactions"]
    out.append(f"compactions: {cp['count']} in window = {cp['per_24h']} per 24h "
               f"(median pre-compact tokens {cp['median_pre_tokens']})")
    lo_ = rep["lost_overnight_runs"]
    out.append(f"lost overnight runs: {lo_['count']} (lost {lo_['lost_s']}s; "
               f"{lo_['start_or_takeover_events']} start/take-over events in window)")
    for g in lo_["gaps"]:
        out.append(f"  gap {stamp(g['from'])}..{stamp(g['to'])} {g['gap_s']}s, "
                   f"live {g['live_s']}s{' (still open)' if g['open'] else ''}")
    me = rep["missed_escalations"]
    out.append(f"missed escalations: {me['count']} (stand-in pass-throughs seen: "
               f"{me['standin_pass_throughs']})")
    for r in me["rows"]:
        out.append(f"  {stamp(r['at'])} {r['detail']}")
    dw = rep.get("decision_waits")
    if dw is None:
        out.append("decision waits: unavailable (status fold library not readable)")
    elif dw["count"] == 0:
        out.append(f"decision waits: 0 (over {dw['threshold_s']}s: 0, open now: 0, total 0s)")
    else:
        out.append(
            f"decision waits: {dw['count']} (over {dw['threshold_s']}s: {dw['over_threshold']}, "
            f"open now: {dw['open_now']}, max {dw['max_wait_s']}s {dw['max_task']} key={dw['max_key']}, "
            f"total {dw['total_wait_s']}s)"
        )
        for r in dw["rows"]:
            end_s = stamp(r["closed"]) if r["closed"] is not None else "open"
            out.append(f"  {stamp(r['opened'])}..{end_s} {r['task']} key={r['key']} {r['verb']} {r['wait_s']}s")
    return "\n".join(out) + "\n"


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--home", required=True)
    ap.add_argument("--transcripts")
    ap.add_argument("--state")
    ap.add_argument("--host-log")
    ap.add_argument("--watch-log")
    ap.add_argument("--hours", type=float, default=72.0)
    ap.add_argument("--now", type=int)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--decision-episodes")
    ap.add_argument("--decision-wait-threshold", type=int, default=1800)
    args = ap.parse_args(argv)
    if args.hours <= 0:
        ap.error("--hours must be positive")
    if args.decision_wait_threshold < 0:
        ap.error("--decision-wait-threshold must be >= 0")
    args.state = args.state or os.path.join(args.home, "state")
    args.host_log = args.host_log or os.path.join(args.state, ".supervision-host.log")
    args.watch_log = args.watch_log or os.path.join(args.state, ".watch-cycle-exits.log")
    args.transcripts = args.transcripts or os.path.join(
        os.path.expanduser("~"), ".claude", "projects", transcript_slug(args.home))
    if not os.path.isdir(args.transcripts):
        print(f"fm-context-metrics: no transcript directory: {args.transcripts}", file=sys.stderr)
        return 2
    rep = build_report(args)
    sys.stdout.write(json.dumps(rep, indent=2) + "\n" if args.json else render_text(rep))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
