#!/usr/bin/env python3
# fm-mail-intake-sandbox.py - Unix-socket broker IPC and secret-custody contract
# for Firstmate's untrusted mail-intake pipeline.
#
# Subcommands:
#   serve        Run the SO_PEERCRED-authenticated Unix-socket broker server.
#   call         Send one bounded length-prefixed JSON request to the broker.
#   secret-paths Print the external secret custody path contract as JSON.
#   check-home   Verify external secret paths sit outside the given FM_HOME.

import argparse
import json
import os
import pwd
import socket
import struct
import sys
from typing import Any, Callable, Dict, Optional, Tuple

BROKER_SOCK_DEFAULT = "/run/firstmate-mail-intake/broker.sock"
SECRET_MAIL_ENV = "/etc/firstmate-mail-intake/mail.env"
SECRET_MODEL_ENV = "/etc/firstmate-mail-intake/model.env"
SECRET_KEYS_DIR = "/var/lib/firstmate-mail-intake/keys"
SECRET_ROOTS = (
    "/etc/firstmate-mail-intake",
    "/var/lib/firstmate-mail-intake",
    "/run/firstmate-mail-intake",
)
ALLOWED_CALLER_USER = "agentic"

MAX_REQUEST_BYTES = 1_048_576
MAX_RESPONSE_BYTES = 8_388_608
DEFAULT_TIMEOUT_SECONDS = 15.0

ALLOWED_OPS = frozenset(
    {
        "imap_poll_opaque",
        "imap_fetch_headers",
        "imap_fetch_bodystructure",
        "imap_fetch_part",
        "imap_find_sent",
        "smtp_send",
        "model_analyze",
        "repo_keygen",
        "repo_ls_remote",
        "repo_fetch",
        "repo_extract",
        "image_decode",
        "secret_cleanup",
    }
)

STATIC_ERROR_CODES = frozenset(
    {
        "ERR_UNAUTHORIZED_UID",
        "ERR_PEERCRED_FAILED",
        "ERR_INVALID_REQUEST",
        "ERR_REQUEST_TOO_LARGE",
        "ERR_RESPONSE_TOO_LARGE",
        "ERR_UNKNOWN_OP",
        "ERR_NOT_IMPLEMENTED_YET",
        "ERR_SOCKET_CONNECT",
        "ERR_SOCKET_TIMEOUT",
        "ERR_SOCKET_IO",
        "ERR_BAD_RESPONSE",
        "ERR_SECRET_PATH_DENIED",
        "ERR_INTERNAL",
    }
)


class FrameError(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = sanitize_error(code)


def sanitize_error(code: str) -> str:
    if code in STATIC_ERROR_CODES:
        return code
    return "ERR_INTERNAL"


def resolve_allowed_uid(override_uid: Optional[int] = None) -> int:
    if override_uid is not None:
        if override_uid < 0:
            raise ValueError("allowed uid must be non-negative")
        return override_uid
    env_uid = os.environ.get("FM_MAIL_BROKER_ALLOWED_UID", "").strip()
    if env_uid:
        uid = int(env_uid, 10)
        if uid < 0:
            raise ValueError("FM_MAIL_BROKER_ALLOWED_UID must be non-negative")
        return uid
    return pwd.getpwnam(ALLOWED_CALLER_USER).pw_uid


def get_peer_uid(conn: socket.socket) -> int:
    if not hasattr(socket, "SO_PEERCRED"):
        raise FrameError("ERR_PEERCRED_FAILED")
    cred_size = struct.calcsize("3i")
    try:
        cred = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, cred_size)
    except OSError as exc:
        raise FrameError("ERR_PEERCRED_FAILED") from exc
    if len(cred) != cred_size:
        raise FrameError("ERR_PEERCRED_FAILED")
    _pid, uid, _gid = struct.unpack("3i", cred)
    return uid


def recv_exact(conn: socket.socket, n: int) -> bytes:
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = conn.recv(remaining)
        if not chunk:
            raise EOFError("unexpected EOF")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_frame(conn: socket.socket, max_bytes: int, too_large_code: str) -> Dict[str, Any]:
    try:
        header = recv_exact(conn, 4)
    except TimeoutError as exc:
        raise FrameError("ERR_SOCKET_TIMEOUT") from exc
    except (EOFError, OSError) as exc:
        raise FrameError("ERR_INVALID_REQUEST") from exc

    (length,) = struct.unpack("!I", header)
    if length == 0:
        raise FrameError("ERR_INVALID_REQUEST")
    if length > max_bytes:
        raise FrameError(too_large_code)

    try:
        raw = recv_exact(conn, length)
    except TimeoutError as exc:
        raise FrameError("ERR_SOCKET_TIMEOUT") from exc
    except (EOFError, OSError) as exc:
        raise FrameError("ERR_INVALID_REQUEST") from exc

    try:
        obj = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError) as exc:
        raise FrameError("ERR_INVALID_REQUEST") from exc

    if not isinstance(obj, dict):
        raise FrameError("ERR_INVALID_REQUEST")
    return obj


def write_frame(
    conn: socket.socket, payload: Dict[str, Any], max_bytes: int, too_large_code: str
) -> None:
    encoded = json.dumps(payload, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
    if len(encoded) > max_bytes:
        raise FrameError(too_large_code)
    frame = struct.pack("!I", len(encoded)) + encoded
    conn.sendall(frame)


def validate_request(obj: Dict[str, Any]) -> Tuple[str, Dict[str, Any]]:
    keys = set(obj.keys())
    if not keys <= {"op", "args"} or "op" not in obj:
        raise FrameError("ERR_INVALID_REQUEST")
    op = obj["op"]
    if not isinstance(op, str) or not op:
        raise FrameError("ERR_INVALID_REQUEST")
    if op not in ALLOWED_OPS:
        raise FrameError("ERR_UNKNOWN_OP")
    args = obj.get("args")
    if args is None:
        args = {}
    if not isinstance(args, dict):
        raise FrameError("ERR_INVALID_REQUEST")
    return op, args


HandlerFn = Callable[[Dict[str, Any]], Dict[str, Any]]


class BrokerServer:
    def __init__(
        self,
        socket_path: str = BROKER_SOCK_DEFAULT,
        allowed_uid: Optional[int] = None,
        handlers: Optional[Dict[str, HandlerFn]] = None,
        socket_mode: int = 0o660,
        timeout: float = DEFAULT_TIMEOUT_SECONDS,
    ) -> None:
        self.socket_path = socket_path
        self.allowed_uid = resolve_allowed_uid(allowed_uid)
        self.handlers = dict(handlers or {})
        self.socket_mode = socket_mode
        self.timeout = timeout

    def handle_connection(self, conn: socket.socket) -> None:
        conn.settimeout(self.timeout)
        try:
            try:
                peer_uid = get_peer_uid(conn)
            except FrameError as exc:
                self._send_error(conn, exc.code)
                return

            if peer_uid != self.allowed_uid:
                self._send_error(conn, "ERR_UNAUTHORIZED_UID")
                return

            try:
                req = read_frame(conn, MAX_REQUEST_BYTES, "ERR_REQUEST_TOO_LARGE")
                op, args = validate_request(req)
            except FrameError as exc:
                self._send_error(conn, exc.code)
                return

            handler = self.handlers.get(op)
            if handler is None:
                self._send_error(conn, "ERR_NOT_IMPLEMENTED_YET")
                return

            try:
                result = handler(args)
                if not isinstance(result, dict):
                    self._send_error(conn, "ERR_INTERNAL")
                    return
                write_frame(
                    conn, {"ok": True, "result": result}, MAX_RESPONSE_BYTES, "ERR_RESPONSE_TOO_LARGE"
                )
            except FrameError as exc:
                self._send_error(conn, exc.code)
            except Exception:
                self._send_error(conn, "ERR_INTERNAL")
        except Exception:
            self._send_error(conn, "ERR_INTERNAL")
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def _send_error(self, conn: socket.socket, code: str) -> None:
        try:
            write_frame(
                conn, {"ok": False, "error": sanitize_error(code)}, MAX_RESPONSE_BYTES, "ERR_RESPONSE_TOO_LARGE"
            )
        except OSError:
            pass

    def serve(self, max_requests: Optional[int] = None, ready_file: Optional[str] = None) -> None:
        sock_dir = os.path.dirname(os.path.abspath(self.socket_path))
        os.makedirs(sock_dir, mode=0o750, exist_ok=True)
        if os.path.exists(self.socket_path):
            os.unlink(self.socket_path)

        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            srv.bind(self.socket_path)
            os.chmod(self.socket_path, self.socket_mode)
            srv.listen(16)
            if ready_file:
                with open(ready_file, "w", encoding="utf-8") as fh:
                    fh.write("ready\n")
            handled = 0
            while max_requests is None or handled < max_requests:
                conn, _ = srv.accept()
                self.handle_connection(conn)
                handled += 1
        finally:
            srv.close()
            if os.path.exists(self.socket_path):
                try:
                    os.unlink(self.socket_path)
                except OSError:
                    pass


def broker_call(
    op: str,
    args: Optional[Dict[str, Any]] = None,
    socket_path: str = BROKER_SOCK_DEFAULT,
    timeout: float = DEFAULT_TIMEOUT_SECONDS,
) -> Dict[str, Any]:
    if not isinstance(op, str) or not op:
        return {"ok": False, "error": "ERR_INVALID_REQUEST"}
    payload: Dict[str, Any] = {"op": op, "args": args if args is not None else {}}
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.settimeout(timeout)
    try:
        try:
            conn.connect(socket_path)
        except TimeoutError:
            return {"ok": False, "error": "ERR_SOCKET_TIMEOUT"}
        except OSError:
            return {"ok": False, "error": "ERR_SOCKET_CONNECT"}

        write_failed = False
        try:
            try:
                write_frame(conn, payload, MAX_REQUEST_BYTES, "ERR_REQUEST_TOO_LARGE")
            except (BrokenPipeError, ConnectionResetError):
                write_failed = True
            resp = read_frame(conn, MAX_RESPONSE_BYTES, "ERR_RESPONSE_TOO_LARGE")
        except FrameError as exc:
            if write_failed and exc.code == "ERR_INVALID_REQUEST":
                return {"ok": False, "error": "ERR_SOCKET_IO"}
            if exc.code in ("ERR_REQUEST_TOO_LARGE", "ERR_RESPONSE_TOO_LARGE"):
                return {"ok": False, "error": exc.code}
            if exc.code == "ERR_SOCKET_TIMEOUT":
                return {"ok": False, "error": "ERR_SOCKET_TIMEOUT"}
            return {"ok": False, "error": "ERR_BAD_RESPONSE"}
        except TimeoutError:
            return {"ok": False, "error": "ERR_SOCKET_TIMEOUT"}
        except OSError:
            return {"ok": False, "error": "ERR_SOCKET_IO"}
    finally:
        conn.close()

    if not isinstance(resp, dict) or not isinstance(resp.get("ok"), bool):
        return {"ok": False, "error": "ERR_BAD_RESPONSE"}
    if resp["ok"]:
        result = resp.get("result")
        if not isinstance(result, dict):
            return {"ok": False, "error": "ERR_BAD_RESPONSE"}
        return {"ok": True, "result": result}
    err = resp.get("error")
    if not isinstance(err, str):
        return {"ok": False, "error": "ERR_BAD_RESPONSE"}
    return {"ok": False, "error": sanitize_error(err)}


def check_secret_paths_outside_home(fm_home: str) -> bool:
    home_real = os.path.realpath(fm_home)
    for root in SECRET_ROOTS:
        root_real = os.path.realpath(root)
        if os.path.commonpath([home_real, root_real]) in (home_real, root_real):
            return False
    return True


def secret_paths_contract() -> Dict[str, Any]:
    return {
        "mail_env": SECRET_MAIL_ENV,
        "model_env": SECRET_MODEL_ENV,
        "keys_dir": SECRET_KEYS_DIR,
        "broker_sock": BROKER_SOCK_DEFAULT,
        "allowed_caller_user": ALLOWED_CALLER_USER,
        "allowed_ops": sorted(ALLOWED_OPS),
    }


def parse_args(argv: Optional[list] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Firstmate mail-intake broker IPC and secret-custody helper."
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_serve = sub.add_parser("serve", help="Run the Unix-socket broker server.")
    p_serve.add_argument("--socket", default=BROKER_SOCK_DEFAULT)
    p_serve.add_argument("--allowed-uid", type=int, default=None)
    p_serve.add_argument("--mode", default="0660")
    p_serve.add_argument("--max-requests", type=int, default=None)
    p_serve.add_argument("--ready-file", default=None)
    p_serve.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SECONDS)

    p_call = sub.add_parser("call", help="Send one bounded JSON request to the broker.")
    p_call.add_argument("--socket", default=BROKER_SOCK_DEFAULT)
    p_call.add_argument("--op", required=True)
    p_call.add_argument("--args-json", default="{}")
    p_call.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SECONDS)

    sub.add_parser("secret-paths", help="Print the external secret custody contract as JSON.")

    p_check = sub.add_parser("check-home", help="Verify external secret paths sit outside FM_HOME.")
    p_check.add_argument("--fm-home", required=True)

    return parser.parse_args(argv)


def main(argv: Optional[list] = None) -> int:
    ns = parse_args(argv)
    if ns.cmd == "secret-paths":
        print(json.dumps(secret_paths_contract(), indent=2, sort_keys=True))
        return 0
    if ns.cmd == "check-home":
        if not check_secret_paths_outside_home(ns.fm_home):
            print("ERR_SECRET_PATH_DENIED", file=sys.stderr)
            return 1
        return 0
    if ns.cmd == "serve":
        mode = int(ns.mode, 8)
        srv = BrokerServer(
            socket_path=ns.socket,
            allowed_uid=ns.allowed_uid,
            socket_mode=mode,
            timeout=ns.timeout,
        )
        srv.serve(max_requests=ns.max_requests, ready_file=ns.ready_file)
        return 0
    if ns.cmd == "call":
        try:
            args = json.loads(ns.args_json)
        except json.JSONDecodeError:
            print(json.dumps({"ok": False, "error": "ERR_INVALID_REQUEST"}))
            return 1
        if not isinstance(args, dict):
            print(json.dumps({"ok": False, "error": "ERR_INVALID_REQUEST"}))
            return 1
        resp = broker_call(ns.op, args=args, socket_path=ns.socket, timeout=ns.timeout)
        print(json.dumps(resp, separators=(",", ":")))
        return 0 if resp.get("ok") else 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
