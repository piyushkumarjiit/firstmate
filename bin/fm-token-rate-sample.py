#!/usr/bin/env python3
"""Sample live-task token usage, progress, and command/error repetition.

Appends one JSON object per live task to <state-dir>/token-rate.jsonl.
Read-only with respect to task worktrees and transcripts; never wakes,
escalates, interrupts, or terminates any process.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

MAX_INITIAL_BYTES = 4 * 1024 * 1024
MAX_READ_BYTES = 2 * 1024 * 1024
MAX_REPETITION_HISTORY = 256
MAX_LOG_BYTES = 32 * 1024 * 1024
DEFAULT_WINDOW_SECONDS = 600
DEFAULT_REPEAT_WINDOW_SECONDS = 900
DEFAULT_REPEAT_LIMIT = 5


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Sample token rate, progress, and repetition for live tasks."
    )
    parser.add_argument("--state-dir", required=True, help="Firstmate state directory")
    parser.add_argument("--config-dir", required=True, help="Firstmate config directory")
    parser.add_argument("--now", type=int, default=None, help="Override epoch seconds")
    return parser.parse_args(argv)


def load_config(config_dir: Path) -> dict[str, Any]:
    defaults: dict[str, Any] = {
        "logging": True,
        "sample_interval_seconds": 300,
        "window_seconds": DEFAULT_WINDOW_SECONDS,
        "repetition": {
            "window_seconds": DEFAULT_REPEAT_WINDOW_SECONDS,
            "repeat_limit": DEFAULT_REPEAT_LIMIT,
        },
        "litellm_spend_log": None,
        "litellm_spend_url": None,
    }
    cfg_path = config_dir / "token-rate.json"
    if not cfg_path.is_file():
        return defaults
    try:
        raw = json.loads(cfg_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        print(f"fm-token-rate: ignoring invalid {cfg_path}: {exc}", file=sys.stderr)
        return defaults
    if not isinstance(raw, dict):
        print(f"fm-token-rate: ignoring non-object {cfg_path}", file=sys.stderr)
        return defaults

    cfg = dict(defaults)
    if isinstance(raw.get("logging"), bool):
        cfg["logging"] = raw["logging"]
    if isinstance(raw.get("window_seconds"), int) and 60 <= raw["window_seconds"] <= 86400:
        cfg["window_seconds"] = raw["window_seconds"]
    if isinstance(raw.get("sample_interval_seconds"), int) and 10 <= raw["sample_interval_seconds"] <= 86400:
        cfg["sample_interval_seconds"] = raw["sample_interval_seconds"]

    rep = raw.get("repetition")
    if isinstance(rep, dict):
        merged_rep = dict(defaults["repetition"])
        if isinstance(rep.get("window_seconds"), int) and 60 <= rep["window_seconds"] <= 86400:
            merged_rep["window_seconds"] = rep["window_seconds"]
        if isinstance(rep.get("repeat_limit"), int) and 2 <= rep["repeat_limit"] <= 100:
            merged_rep["repeat_limit"] = rep["repeat_limit"]
        cfg["repetition"] = merged_rep

    for key in ("litellm_spend_log", "litellm_spend_url"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            cfg[key] = val.strip()
    return cfg


def parse_meta(meta_path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    try:
        for line in meta_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                data[k.strip()] = v.strip()
    except OSError:
        return {}
    return data


def parse_timestamp(value: Any, fallback_epoch: int) -> int:
    if isinstance(value, (int, float)):
        ts = int(value)
        if ts > 10_000_000_000:
            ts //= 1000
        return ts
    if isinstance(value, str) and value.strip():
        s = value.strip()
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        try:
            return int(datetime.fromisoformat(s).timestamp())
        except ValueError:
            pass
    return fallback_epoch


def slug_candidates_claude(worktree: str) -> list[str]:
    stripped = worktree.rstrip("/")
    return [
        stripped.replace("/", "-"),
        stripped.replace("/", "-").replace(".", "-"),
        "--" + stripped.lstrip("/").replace("/", "-") + "--",
    ]


def slug_candidates_pi(worktree: str) -> list[str]:
    stripped = worktree.strip("/")
    return [
        "--" + stripped.replace("/", "-") + "--",
        stripped.replace("/", "-"),
    ]


def newest_jsonl(directory: Path) -> Path | None:
    if not directory.is_dir():
        return None
    best: tuple[float, Path] | None = None
    try:
        for entry in directory.iterdir():
            if entry.is_file() and entry.name.endswith(".jsonl"):
                mtime = entry.stat().st_mtime
                if best is None or mtime > best[0]:
                    best = (mtime, entry)
    except OSError:
        return None
    return best[1] if best else None


def find_claude_transcript(meta: dict[str, str]) -> Path | None:
    env_root = os.environ.get("FM_CLAUDE_TRANSCRIPT_ROOT", "").strip()
    if env_root:
        projects_root = Path(env_root)
    else:
        cfg_dir = meta.get("claude_config_dir") or os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
        if not cfg_dir:
            acct = meta.get("account", "")
            if acct.startswith("/"):
                cfg_dir = acct
        if cfg_dir:
            projects_root = Path(cfg_dir) / "projects"
        else:
            projects_root = Path.home() / ".claude" / "projects"

    if not projects_root.is_dir():
        return None

    session_id = meta.get("session_id", "").strip()
    worktree = meta.get("worktree", "").strip()
    if worktree:
        for slug in slug_candidates_claude(worktree):
            pdir = projects_root / slug
            if session_id:
                cand = pdir / f"{session_id}.jsonl"
                if cand.is_file():
                    return cand
            found = newest_jsonl(pdir)
            if found is not None:
                return found

    if session_id:
        try:
            for pdir in projects_root.iterdir():
                cand = pdir / f"{session_id}.jsonl"
                if cand.is_file():
                    return cand
        except OSError:
            pass
    return None


def find_pi_session(meta: dict[str, str]) -> Path | None:
    env_root = os.environ.get("FM_PI_SESSION_ROOT", "").strip()
    sessions_root = Path(env_root) if env_root else (Path.home() / ".pi" / "agent" / "sessions")
    if not sessions_root.is_dir():
        return None
    worktree = meta.get("worktree", "").strip()
    if not worktree:
        return None
    for slug in slug_candidates_pi(worktree):
        found = newest_jsonl(sessions_root / slug)
        if found is not None:
            return found
    return None


def sha256_short(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8", errors="replace")).hexdigest()[:16]


def extract_error_preview(content: Any) -> str:
    if isinstance(content, str):
        return " ".join(content.split())[:160]
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str):
                parts.append(item["text"])
        return " ".join(" ".join(parts).split())[:160]
    return ""


def read_bounded_lines(path: Path, state: dict[str, Any]) -> tuple[list[str], int, int]:
    st = path.stat()
    file_str = str(path)
    same_file = (
        state.get("file_path") == file_str
        and state.get("file_ino") == st.st_ino
        and st.st_size >= int(state.get("file_offset", 0))
    )
    if same_file:
        offset = int(state.get("file_offset", 0))
        truncated_start = False
    else:
        offset = max(0, st.st_size - MAX_INITIAL_BYTES)
        truncated_start = offset > 0

    lines: list[str] = []
    new_offset = offset
    with path.open("rb") as fh:
        fh.seek(offset)
        if truncated_start:
            skipped = fh.readline()
            new_offset += len(skipped)
        chunk = fh.read(MAX_READ_BYTES)
        last_nl = chunk.rfind(b"\n")
        if last_nl < 0 and len(chunk) == MAX_READ_BYTES:
            new_offset += len(chunk)
            while True:
                piece = fh.read(MAX_READ_BYTES)
                if not piece:
                    return [], new_offset, st.st_ino
                nl = piece.find(b"\n")
                if nl >= 0:
                    new_offset += nl + 1
                    break
                new_offset += len(piece)
            fh.seek(new_offset)
            chunk = fh.read(MAX_READ_BYTES)
            last_nl = chunk.rfind(b"\n")
        if last_nl >= 0:
            complete = chunk[: last_nl + 1]
            new_offset += len(complete)
            lines = complete.decode("utf-8", errors="replace").splitlines()
    return lines, new_offset, st.st_ino


CLAUDE_USAGE_FIELDS = (
    ("input_tokens", "input_tokens"),
    ("output_tokens", "output_tokens"),
    ("cache_read_tokens", "cache_read_input_tokens"),
    ("cache_creation_tokens", "cache_creation_input_tokens"),
)


def add_claude_usage(state: dict[str, Any], message_id: str, usage: dict[str, Any]) -> None:
    prev = state.get("last_claude_usage")
    same_message = bool(message_id) and isinstance(prev, dict) and prev.get("id") == message_id
    if same_message:
        for state_key, usage_key in CLAUDE_USAGE_FIELDS:
            new_value = int(usage.get(usage_key) or 0)
            old_value = int(prev.get(state_key) or 0)
            if new_value > old_value:
                state[state_key] = int(state.get(state_key) or 0) + (new_value - old_value)
                prev[state_key] = new_value
        return
    for state_key, usage_key in CLAUDE_USAGE_FIELDS:
        state[state_key] = int(state.get(state_key) or 0) + int(usage.get(usage_key) or 0)
    if message_id:
        state["last_claude_usage"] = {
            "id": message_id,
            **{
                state_key: int(usage.get(usage_key) or 0)
                for state_key, usage_key in CLAUDE_USAGE_FIELDS
            },
        }
    else:
        state.pop("last_claude_usage", None)


def fold_transcript_lines(
    lines: list[str],
    harness_family: str,
    state: dict[str, Any],
    now: int,
) -> None:
    pending_tools: dict[str, tuple[str, str]] = state.setdefault("pending_tools", {})
    commands: list[dict[str, Any]] = state.setdefault("recent_commands", [])
    errors: list[dict[str, Any]] = state.setdefault("recent_errors", [])

    for raw_line in lines:
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        try:
            obj = json.loads(raw_line)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue

        ev_ts = parse_timestamp(obj.get("timestamp"), now)
        msg = obj.get("message")
        if not isinstance(msg, dict):
            continue

        if harness_family == "claude":
            ev_type = obj.get("type")
            if ev_type == "assistant":
                usage = msg.get("usage")
                if isinstance(usage, dict):
                    add_claude_usage(state, str(msg.get("id") or ""), usage)
                content = msg.get("content")
                if isinstance(content, list):
                    for item in content:
                        if not isinstance(item, dict) or item.get("type") != "tool_use":
                            continue
                        tname = str(item.get("name") or "")
                        tid = str(item.get("id") or "")
                        inp = item.get("input")
                        if tname.lower() == "bash" and isinstance(inp, dict):
                            cmd = inp.get("command")
                            if isinstance(cmd, str) and cmd.strip():
                                norm_cmd = cmd.strip()
                                commands.append({
                                    "ts": ev_ts,
                                    "hash": sha256_short(norm_cmd),
                                    "preview": " ".join(norm_cmd.split())[:120],
                                })
                                if tid:
                                    pending_tools[tid] = (tname, " ".join(norm_cmd.split())[:120])
                        elif tid:
                            pending_tools[tid] = (tname, "")
            elif ev_type == "user":
                content = msg.get("content")
                if isinstance(content, list):
                    for item in content:
                        if not isinstance(item, dict) or item.get("type") != "tool_result":
                            continue
                        if item.get("is_error") is True:
                            tid = str(item.get("tool_use_id") or "")
                            tool_name, cmd_prev = pending_tools.pop(tid, ("tool", ""))
                            err_prev = extract_error_preview(item.get("content"))
                            key_basis = f"{tool_name}:{cmd_prev}:{err_prev}" if cmd_prev else f"{tool_name}:{err_prev}"
                            preview = f"{cmd_prev} -> {err_prev}".strip(" ->") if cmd_prev else err_prev
                            errors.append({
                                "ts": ev_ts,
                                "hash": sha256_short(key_basis),
                                "tool": tool_name,
                                "preview": preview[:160],
                            })

        elif harness_family == "pi":
            if obj.get("type") != "message":
                continue
            role = msg.get("role")
            if role == "assistant":
                usage = msg.get("usage")
                if isinstance(usage, dict):
                    state["input_tokens"] = int(state.get("input_tokens") or 0) + int(usage.get("input") or 0)
                    state["output_tokens"] = int(state.get("output_tokens") or 0) + int(usage.get("output") or 0)
                    state["cache_read_tokens"] = int(state.get("cache_read_tokens") or 0) + int(usage.get("cacheRead") or 0)
                    state["cache_creation_tokens"] = int(state.get("cache_creation_tokens") or 0) + int(usage.get("cacheWrite") or 0)
                    cost = usage.get("cost")
                    if isinstance(cost, dict) and cost.get("total") is not None:
                        try:
                            state["cost_usd"] = round(float(state.get("cost_usd") or 0.0) + float(cost["total"]), 6)
                        except (TypeError, ValueError):
                            pass
                content = msg.get("content")
                if isinstance(content, list):
                    for item in content:
                        if not isinstance(item, dict) or item.get("type") != "toolCall":
                            continue
                        tname = str(item.get("name") or "")
                        tid = str(item.get("id") or "")
                        args = item.get("arguments")
                        if tname.lower() == "bash" and isinstance(args, dict):
                            cmd = args.get("command")
                            if isinstance(cmd, str) and cmd.strip():
                                norm_cmd = cmd.strip()
                                commands.append({
                                    "ts": ev_ts,
                                    "hash": sha256_short(norm_cmd),
                                    "preview": " ".join(norm_cmd.split())[:120],
                                })
                                if tid:
                                    pending_tools[tid] = (tname, " ".join(norm_cmd.split())[:120])
                        elif tid:
                            pending_tools[tid] = (tname, "")
            elif role == "toolResult" and msg.get("isError") is True:
                tid = str(msg.get("toolCallId") or "")
                tool_name = str(msg.get("toolName") or "tool")
                _, cmd_prev = pending_tools.pop(tid, (tool_name, ""))
                err_prev = extract_error_preview(msg.get("content"))
                key_basis = f"{tool_name}:{cmd_prev}:{err_prev}" if cmd_prev else f"{tool_name}:{err_prev}"
                preview = f"{cmd_prev} -> {err_prev}".strip(" ->") if cmd_prev else err_prev
                errors.append({
                    "ts": ev_ts,
                    "hash": sha256_short(key_basis),
                    "tool": tool_name,
                    "preview": preview[:160],
                })

    if len(pending_tools) > 256:
        for old_k in list(pending_tools.keys())[:-128]:
            pending_tools.pop(old_k, None)


def litellm_match_task(entry: dict[str, Any], task: str, spawn_gen: str) -> bool:
    for field in ("task", "task_id", "user", "end_user"):
        if entry.get(field) == task:
            return True
    meta = entry.get("metadata")
    if isinstance(meta, dict):
        for field in ("task", "task_id", "user_api_key_alias"):
            if meta.get(field) == task:
                return True
        if spawn_gen and meta.get("spawn_gen") == spawn_gen:
            return True
    return False


def sample_litellm(
    cfg: dict[str, Any],
    task: str,
    spawn_gen: str,
    state: dict[str, Any],
) -> tuple[bool, bool]:
    log_path_str = os.environ.get("FM_LITELLM_SPEND_LOG", "").strip() or (cfg.get("litellm_spend_log") or "")
    url_str = os.environ.get("FM_LITELLM_SPEND_URL", "").strip() or (cfg.get("litellm_spend_url") or "")

    entries: list[dict[str, Any]] = []
    if log_path_str:
        log_path = Path(log_path_str)
        if not log_path.is_file():
            return False, False
        try:
            lines, new_off, ino = read_bounded_lines(log_path, state)
        except OSError:
            return False, False
        changed = state.get("file_path") != str(log_path) or state.get("file_ino") != ino
        state["file_path"] = str(log_path)
        state["file_ino"] = ino
        state["file_offset"] = new_off
        for line in lines:
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if isinstance(obj, dict) and litellm_match_task(obj, task, spawn_gen):
                entries.append(obj)
        if not entries and not state.get("litellm_matched"):
            return False, changed
        if entries:
            state["litellm_matched"] = True
        for obj in entries:
            state["input_tokens"] = int(state.get("input_tokens") or 0) + int(
                obj.get("prompt_tokens") or obj.get("input_tokens") or 0
            )
            state["output_tokens"] = int(state.get("output_tokens") or 0) + int(
                obj.get("completion_tokens") or obj.get("output_tokens") or 0
            )
            if obj.get("spend") is not None or obj.get("cost") is not None:
                try:
                    val = obj.get("spend") if obj.get("spend") is not None else obj.get("cost")
                    state["cost_usd"] = round(float(state.get("cost_usd") or 0.0) + float(val), 6)
                except (TypeError, ValueError):
                    pass
        return True, changed

    if url_str:
        req = urllib.request.Request(url_str)
        api_key = os.environ.get("LITELLM_API_KEY") or os.environ.get("LITELLM_MASTER_KEY") or ""
        if api_key:
            req.add_header("Authorization", f"Bearer {api_key}")
        try:
            with urllib.request.urlopen(req, timeout=2) as resp:
                body = resp.read(MAX_READ_BYTES).decode("utf-8", errors="replace")
        except (urllib.error.URLError, TimeoutError, OSError):
            return False, False
        matched_in = 0
        matched_out = 0
        matched_cost = 0.0
        found_any = False
        try:
            parsed = json.loads(body)
            rows = parsed if isinstance(parsed, list) else parsed.get("data", []) if isinstance(parsed, dict) else []
        except ValueError:
            rows = []
            for line in body.splitlines():
                try:
                    rows.append(json.loads(line))
                except ValueError:
                    continue
        for obj in rows:
            if isinstance(obj, dict) and litellm_match_task(obj, task, spawn_gen):
                found_any = True
                matched_in += int(obj.get("prompt_tokens") or obj.get("input_tokens") or 0)
                matched_out += int(obj.get("completion_tokens") or obj.get("output_tokens") or 0)
                val = obj.get("spend") if obj.get("spend") is not None else obj.get("cost")
                if val is not None:
                    try:
                        matched_cost += float(val)
                    except (TypeError, ValueError):
                        pass
        if not found_any:
            return False, False
        state["input_tokens"] = matched_in
        state["output_tokens"] = matched_out
        state["cache_read_tokens"] = 0
        state["cache_creation_tokens"] = 0
        state["cost_usd"] = round(matched_cost, 6)
        return True, False

    return False, False


def collect_progress(
    state_dir: Path,
    task: str,
    meta: dict[str, str],
    prev_state: dict[str, Any],
    baseline: bool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    worktree = meta.get("worktree", "").strip()
    head_sha: str | None = None
    new_commits = 0
    if worktree and Path(worktree).is_dir():
        try:
            res = subprocess.run(
                ["git", "-C", worktree, "rev-parse", "HEAD"],
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )
            if res.returncode == 0:
                head_sha = res.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            head_sha = None

    prev_head = prev_state.get("last_head_sha")
    if head_sha and prev_head and head_sha != prev_head and worktree:
        try:
            res = subprocess.run(
                ["git", "-C", worktree, "rev-list", "--count", f"{prev_head}..{head_sha}"],
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )
            if res.returncode == 0 and res.stdout.strip().isdigit():
                new_commits = int(res.stdout.strip())
            else:
                new_commits = 1
        except (OSError, subprocess.SubprocessError):
            new_commits = 1

    status_path = state_dir / f"{task}.status"
    status_lines = 0
    last_status_line = ""
    if status_path.is_file():
        try:
            all_lines = status_path.read_text(encoding="utf-8", errors="replace").splitlines()
            status_lines = len(all_lines)
            for line in reversed(all_lines):
                if line.strip():
                    last_status_line = line.strip()
                    break
        except OSError:
            pass
    prev_status_lines = int(prev_state.get("last_status_lines") or 0)
    status_delta = max(0, status_lines - prev_status_lines)

    test_result: str | None = prev_state.get("last_test_result")
    blocker_path = state_dir / f"{task}.nm-blocker"
    if blocker_path.is_file():
        test_result = "blocked"
    elif last_status_line:
        lower = last_status_line.lower()
        if any(tok in lower for tok in ("done ", "done:", "passed", "tests pass", "check pass")):
            test_result = "passed"
        elif any(tok in lower for tok in ("failed", "test fail", "tests fail", "lint fail")):
            test_result = "failed"
    test_changed = test_result is not None and test_result != prev_state.get("last_test_result")

    if baseline:
        progress = {
            "head_sha": head_sha,
            "new_commits": None,
            "status_lines": status_lines,
            "status_delta_lines": None,
            "test_result": test_result,
            "test_changed": None,
            "made_progress": None,
        }
    else:
        made_progress = bool(new_commits > 0 or status_delta > 0 or test_changed)
        progress = {
            "head_sha": head_sha,
            "new_commits": new_commits,
            "status_lines": status_lines,
            "status_delta_lines": status_delta,
            "test_result": test_result,
            "test_changed": test_changed,
            "made_progress": made_progress,
        }
    updates = {
        "last_head_sha": head_sha,
        "last_status_lines": status_lines,
        "last_test_result": test_result,
    }
    return progress, updates


def summarize_repetition(
    state: dict[str, Any],
    now: int,
    rep_window_seconds: int,
    rep_limit: int,
) -> dict[str, Any]:
    cutoff = now - rep_window_seconds
    cmds = [c for c in state.get("recent_commands", []) if int(c.get("ts", 0)) >= cutoff][-MAX_REPETITION_HISTORY:]
    errs = [e for e in state.get("recent_errors", []) if int(e.get("ts", 0)) >= cutoff][-MAX_REPETITION_HISTORY:]
    state["recent_commands"] = cmds
    state["recent_errors"] = errs

    cmd_counts: dict[str, dict[str, Any]] = {}
    for c in cmds:
        h = c["hash"]
        slot = cmd_counts.setdefault(h, {"command_hash": h, "command_preview": c.get("preview", ""), "count": 0})
        slot["count"] += 1
    repeated_commands = [v for v in cmd_counts.values() if v["count"] >= rep_limit]

    err_counts: dict[str, dict[str, Any]] = {}
    for e in errs:
        h = e["hash"]
        slot = err_counts.setdefault(
            h, {"error_hash": h, "tool": e.get("tool", "tool"), "preview": e.get("preview", ""), "count": 0}
        )
        slot["count"] += 1
    repeated_errors = [v for v in err_counts.values() if v["count"] >= rep_limit]

    return {
        "window_seconds": rep_window_seconds,
        "repeat_limit": rep_limit,
        "repeated_commands": repeated_commands,
        "repeated_errors": repeated_errors,
        "has_repetition": bool(repeated_commands or repeated_errors),
    }


def load_task_state(state_path: Path, spawn_gen: str) -> dict[str, Any]:
    if state_path.is_file():
        try:
            data = json.loads(state_path.read_text(encoding="utf-8"))
            if isinstance(data, dict) and data.get("spawn_gen") == spawn_gen:
                return data
        except (OSError, ValueError):
            pass
    return {"spawn_gen": spawn_gen}


def save_task_state(state_path: Path, data: dict[str, Any]) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{state_path.name}.", dir=str(state_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, separators=(",", ":"))
        os.replace(tmp_name, state_path)
    except OSError:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass


def sample_task(state_dir: Path, cfg: dict[str, Any], meta_path: Path, now: int) -> dict[str, Any] | None:
    meta = parse_meta(meta_path)
    if not meta or meta.get("kind") == "secondmate":
        return None
    task = meta_path.stem
    harness = meta.get("harness", "")
    model = meta.get("model") or None
    spawn_gen = meta.get("spawn_gen", "")

    cursor_path = state_dir / f".token-rate-{task}.json"
    tstate = load_task_state(cursor_path, spawn_gen)
    prev_ts = tstate.get("last_ts")
    prev_in = tstate.get("last_input_tokens")
    prev_out = tstate.get("last_output_tokens")
    prev_cr = tstate.get("last_cache_read_tokens")
    prev_cc = tstate.get("last_cache_creation_tokens")

    source_kind = "none"
    measured = False
    source_changed = False

    if harness == "claude":
        transcript = find_claude_transcript(meta)
        if transcript is not None:
            try:
                lines, new_off, ino = read_bounded_lines(transcript, tstate)
                if tstate.get("file_path") != str(transcript) or tstate.get("file_ino") != ino:
                    source_changed = True
                    tstate.pop("last_claude_usage", None)
                tstate["file_path"] = str(transcript)
                tstate["file_ino"] = ino
                tstate["file_offset"] = new_off
                fold_transcript_lines(lines, "claude", tstate, now)
                source_kind = "claude-transcript"
                measured = True
            except OSError:
                measured = False
    elif harness in ("pi", "pi-signed"):
        session = find_pi_session(meta)
        if session is not None:
            try:
                lines, new_off, ino = read_bounded_lines(session, tstate)
                if tstate.get("file_path") != str(session) or tstate.get("file_ino") != ino:
                    source_changed = True
                tstate["file_path"] = str(session)
                tstate["file_ino"] = ino
                tstate["file_offset"] = new_off
                fold_transcript_lines(lines, "pi", tstate, now)
                source_kind = "pi-session"
                measured = True
            except OSError:
                measured = False

    if not measured:
        litellm_matched, litellm_changed = sample_litellm(cfg, task, spawn_gen, tstate)
        if litellm_matched:
            source_kind = "litellm-spend-log"
            measured = True
            source_changed = litellm_changed

    baseline = prev_ts is None or source_changed
    window_seconds = int(cfg["window_seconds"])
    if measured:
        cur_in = int(tstate.get("input_tokens") or 0)
        cur_out = int(tstate.get("output_tokens") or 0)
        cur_cr = int(tstate.get("cache_read_tokens") or 0)
        cur_cc = int(tstate.get("cache_creation_tokens") or 0)
        cur_tot = cur_in + cur_out
        cur_tot_incl = cur_in + cur_out + cur_cr + cur_cc
        cost_usd = tstate.get("cost_usd")
        usage_obj: dict[str, Any] = {
            "status": "measured",
            "source": source_kind,
            "input_tokens": cur_in,
            "output_tokens": cur_out,
            "cache_read_tokens": cur_cr,
            "cache_creation_tokens": cur_cc,
            "total_tokens": cur_tot,
            "total_tokens_including_cache": cur_tot_incl,
            "cost_usd": cost_usd,
        }
        if (
            not baseline
            and isinstance(prev_ts, int)
            and now > prev_ts
            and isinstance(prev_in, int)
            and isinstance(prev_out, int)
            and isinstance(prev_cr, int)
            and isinstance(prev_cc, int)
        ):
            dt = now - prev_ts
            d_in = max(0, cur_in - prev_in)
            d_out = max(0, cur_out - prev_out)
            d_cr = max(0, cur_cr - prev_cr)
            d_cc = max(0, cur_cc - prev_cc)
            d_tot = d_in + d_out
            d_tot_incl = d_in + d_out + d_cr + d_cc
            rate_obj: dict[str, Any] = {
                "window_seconds": window_seconds,
                "input_per_window": round(d_in * window_seconds / dt, 2),
                "output_per_window": round(d_out * window_seconds / dt, 2),
                "cache_read_per_window": round(d_cr * window_seconds / dt, 2),
                "cache_creation_per_window": round(d_cc * window_seconds / dt, 2),
                "total_per_window": round(d_tot * window_seconds / dt, 2),
                "total_including_cache_per_window": round(d_tot_incl * window_seconds / dt, 2),
                "delta_seconds": dt,
                "delta_input": d_in,
                "delta_output": d_out,
                "delta_cache_read": d_cr,
                "delta_cache_creation": d_cc,
                "delta_total_including_cache": d_tot_incl,
            }
        else:
            rate_obj = {
                "window_seconds": window_seconds,
                "input_per_window": None,
                "output_per_window": None,
                "cache_read_per_window": None,
                "cache_creation_per_window": None,
                "total_per_window": None,
                "total_including_cache_per_window": None,
                "delta_seconds": None,
                "delta_input": None,
                "delta_output": None,
                "delta_cache_read": None,
                "delta_cache_creation": None,
                "delta_total_including_cache": None,
            }
        tstate["last_input_tokens"] = cur_in
        tstate["last_output_tokens"] = cur_out
        tstate["last_cache_read_tokens"] = cur_cr
        tstate["last_cache_creation_tokens"] = cur_cc
    else:
        usage_obj = {
            "status": "unmeasured",
            "source": "none",
            "input_tokens": None,
            "output_tokens": None,
            "cache_read_tokens": None,
            "cache_creation_tokens": None,
            "total_tokens": None,
            "total_tokens_including_cache": None,
            "cost_usd": None,
        }
        rate_obj = {
            "window_seconds": window_seconds,
            "input_per_window": None,
            "output_per_window": None,
            "cache_read_per_window": None,
            "cache_creation_per_window": None,
            "total_per_window": None,
            "total_including_cache_per_window": None,
            "delta_seconds": None,
            "delta_input": None,
            "delta_output": None,
            "delta_cache_read": None,
            "delta_cache_creation": None,
            "delta_total_including_cache": None,
        }

    progress_obj, progress_updates = collect_progress(state_dir, task, meta, tstate, baseline)
    tstate.update(progress_updates)
    tstate["last_ts"] = now

    rep_cfg = cfg["repetition"]
    rep_obj = summarize_repetition(tstate, now, int(rep_cfg["window_seconds"]), int(rep_cfg["repeat_limit"]))

    save_task_state(cursor_path, tstate)

    ts_iso = datetime.fromtimestamp(now, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {
        "ts": now,
        "ts_iso": ts_iso,
        "task": task,
        "harness": harness or None,
        "model": model,
        "spawn_gen": spawn_gen or None,
        "usage": usage_obj,
        "rate": rate_obj,
        "progress": progress_obj,
        "repetition": rep_obj,
    }


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    state_dir = Path(args.state_dir)
    config_dir = Path(args.config_dir)
    if not state_dir.is_dir():
        return 0
    cfg = load_config(config_dir)
    if not cfg.get("logging", True):
        return 0

    now = args.now if args.now is not None else int(time.time())
    records: list[str] = []
    for meta_path in sorted(state_dir.glob("*.meta")):
        rec = sample_task(state_dir, cfg, meta_path, now)
        if rec is not None:
            records.append(json.dumps(rec, separators=(",", ":")))

    if records:
        log_path = state_dir / "token-rate.jsonl"
        try:
            if log_path.stat().st_size >= MAX_LOG_BYTES:
                os.replace(log_path, log_path.with_name(log_path.name + ".1"))
        except OSError:
            pass
        with log_path.open("a", encoding="utf-8") as fh:
            for line in records:
                fh.write(line + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
