#!/usr/bin/env bash
# Behavior tests for PR 0a: broker IPC, secret custody, and $FM_HOME ACL hardening.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$(uname -s)" = "Linux" ] || { echo "skip: requires Linux SO_PEERCRED"; exit 0; }
command -v setfacl >/dev/null 2>&1 || { echo "skip: setfacl not found (install acl)"; exit 0; }
command -v getfacl >/dev/null 2>&1 || { echo "skip: getfacl not found (install acl)"; exit 0; }

SANDBOX_PY="$ROOT/bin/fm-mail-intake-sandbox.py"
SANDBOX_SH="$ROOT/bin/fm-mail-intake-sandbox.sh"

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-mail-sandbox.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

wait_for_file() {
  local path=$1 i=0
  while [ ! -e "$path" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$path" ] || fail "timed out waiting for $path"
}

test_broker_closed_ops_and_sanitized_errors() {
  local sock="$TMP_ROOT/broker-ok.sock"
  local ready="$TMP_ROOT/broker-ok.ready"
  local uid
  uid=$(id -u)

  python3 "$SANDBOX_PY" serve \
    --socket "$sock" \
    --allowed-uid "$uid" \
    --max-requests 8 \
    --ready-file "$ready" &
  local srv_pid=$!
  wait_for_file "$ready"

  local out rc
  set +e
  out=$("$SANDBOX_SH" broker-call --socket "$sock" --op imap_poll_opaque 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "expected non-zero exit for unimplemented PR 0a op"
  assert_contains "$out" '"error":"ERR_NOT_IMPLEMENTED_YET"' "valid op should pass peercred/validation"

  set +e
  out=$("$SANDBOX_SH" broker-call --socket "$sock" --op read_secret 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "expected failure for unknown op"
  assert_contains "$out" '"error":"ERR_UNKNOWN_OP"' "unknown op must fail with ERR_UNKNOWN_OP"

  # Raw frame tests: extra key, malformed JSON, zero-length frame, oversized frame
  python3 - "$sock" <<'PY'
import json
import socket
import struct
import sys

sock_path = sys.argv[1]

def send_raw(frame: bytes) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(sock_path)
        s.sendall(frame)
        hdr = s.recv(4)
        (n,) = struct.unpack("!I", hdr)
        body = s.recv(n)
        return json.loads(body.decode("utf-8"))

def pack_json(obj) -> bytes:
    b = json.dumps(obj).encode("utf-8")
    return struct.pack("!I", len(b)) + b

r1 = send_raw(pack_json({"op": "imap_poll_opaque", "env": {"FM_MAIL_PASS": "x"}}))
assert r1 == {"ok": False, "error": "ERR_INVALID_REQUEST"}, r1

r2 = send_raw(struct.pack("!I", 4) + b"{bad")
assert r2 == {"ok": False, "error": "ERR_INVALID_REQUEST"}, r2

r3 = send_raw(struct.pack("!I", 0))
assert r3 == {"ok": False, "error": "ERR_INVALID_REQUEST"}, r3

huge_int = b'{"op":"imap_poll_opaque","args":{"n":' + b"1" * 5000 + b"}}"
r5 = send_raw(struct.pack("!I", len(huge_int)) + huge_int)
assert r5 == {"ok": False, "error": "ERR_INVALID_REQUEST"}, r5

deep = b"[" * 200000
r6 = send_raw(struct.pack("!I", len(deep)) + deep)
assert r6 == {"ok": False, "error": "ERR_INVALID_REQUEST"}, r6

r4 = send_raw(struct.pack("!I", 2 * 1024 * 1024))
assert r4 == {"ok": False, "error": "ERR_REQUEST_TOO_LARGE"}, r4
PY

  wait "$srv_pid" || fail "broker server exited non-zero"
  pass "broker validates closed ops, framing bounds, and sanitized static errors"
}

test_broker_peercred_uid_rejection() {
  local sock="$TMP_ROOT/broker-uid.sock"
  local ready="$TMP_ROOT/broker-uid.ready"
  local wrong_uid
  wrong_uid=$(( $(id -u) + 1 ))

  python3 "$SANDBOX_PY" serve \
    --socket "$sock" \
    --allowed-uid "$wrong_uid" \
    --max-requests 1 \
    --ready-file "$ready" &
  local srv_pid=$!
  wait_for_file "$ready"

  local out rc
  set +e
  out=$("$SANDBOX_SH" broker-call --socket "$sock" --op imap_poll_opaque 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "expected UID mismatch to fail"
  assert_contains "$out" '"error":"ERR_UNAUTHORIZED_UID"' "SO_PEERCRED mismatch must fail closed"

  wait "$srv_pid" || fail "broker server exited non-zero"
  pass "broker enforces SO_PEERCRED caller UID"
}

test_broker_call_keeps_server_error_after_early_close() {
  local sock="$TMP_ROOT/broker-epipe.sock"
  local ready="$TMP_ROOT/broker-epipe.ready"
  local wrong_uid
  wrong_uid=$(( $(id -u) + 1 ))

  python3 "$SANDBOX_PY" serve \
    --socket "$sock" \
    --allowed-uid "$wrong_uid" \
    --max-requests 1 \
    --ready-file "$ready" &
  local srv_pid=$!
  wait_for_file "$ready"

  python3 - "$SANDBOX_PY" "$sock" <<'PY' || fail "client lost server error after early close"
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("fm_mail_sandbox", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
resp = mod.broker_call("imap_poll_opaque", args={"pad": "x" * (900 * 1024)}, socket_path=sys.argv[2])
assert resp == {"ok": False, "error": "ERR_UNAUTHORIZED_UID"}, resp
PY

  wait "$srv_pid" || fail "broker server exited non-zero"
  pass "broker client reports server error even when its request write is cut short"
}

test_secret_paths_outside_fm_home() {
  local out
  out=$("$SANDBOX_SH" secret-paths)
  assert_contains "$out" '/etc/firstmate-mail-intake/mail.env' "mail.env path missing"
  assert_contains "$out" '/etc/firstmate-mail-intake/model.env' "model.env path missing"
  assert_contains "$out" '/var/lib/firstmate-mail-intake/keys' "keys dir missing"
  assert_contains "$out" '/run/firstmate-mail-intake/broker.sock' "broker.sock missing"

  local home="$TMP_ROOT/home-check"
  mkdir -p "$home"
  python3 "$SANDBOX_PY" check-home --fm-home "$home" \
    || fail "valid FM_HOME should pass check-home"

  local rc
  set +e
  python3 "$SANDBOX_PY" check-home --fm-home /etc/firstmate-mail-intake 2>/dev/null
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "secret root as FM_HOME must be refused"
  pass "external secret custody paths stay outside FM_HOME"
}

test_acl_hardening_and_verification() {
  local home="$TMP_ROOT/fm-home"
  mkdir -p "$home/state/mail-intake" "$home/config" "$home/data"
  chmod 0755 "$home" "$home/state"
  setfacl -m "u:$(id -un):rwx,o::r-x,d:o::r-x" "$home/state"
  printf 'cursor=1\n' > "$home/state/mail-intake/cursor"
  chmod 0644 "$home/state/mail-intake/cursor"
  setfacl -m "o::r--" "$home/state/mail-intake/cursor"

  "$SANDBOX_SH" harden-home "$home" \
    || fail "harden-home should succeed on temp FM_HOME"

  "$SANDBOX_SH" verify-home "$home" \
    || fail "verify-home should pass after harden-home"

  # Ensure harden-home did NOT strip ACLs from $home or $home/state themselves.
  local parent_acl
  parent_acl=$(getfacl -p "$home/state")
  assert_contains "$parent_acl" "default:other::r-x" "harden-home must not strip parent \$FM_HOME ACLs"

  # Inject a permissive mode and confirm verify-home fails.
  chmod 0644 "$home/state/mail-intake/cursor"
  if "$SANDBOX_SH" verify-home "$home" 2>/dev/null; then
    fail "verify-home must reject 0644 file inside mail-intake"
  fi
  chmod 0600 "$home/state/mail-intake/cursor"

  # Inject an extra ACL entry and confirm verify-home fails.
  setfacl -m "o::r--" "$home/state/mail-intake"
  if "$SANDBOX_SH" verify-home "$home" 2>/dev/null; then
    fail "verify-home must reject surviving other ACL entry"
  fi
  setfacl -b "$home/state/mail-intake"
  chmod 0700 "$home/state/mail-intake"

  # Inject a symlink and confirm verify-home fails.
  ln -s "$home/state" "$home/state/mail-intake/bad-link"
  if "$SANDBOX_SH" verify-home "$home" 2>/dev/null; then
    fail "verify-home must reject symlinks inside mail-intake"
  fi
  rm -f "$home/state/mail-intake/bad-link"

  "$SANDBOX_SH" verify-home "$home" \
    || fail "verify-home should pass again once violations are removed"
  pass "harden-home strips ACLs on mail-intake dirs only and verify-home fails closed"
}

test_harden_home_under_setgid_parents() {
  local home="$TMP_ROOT/fm-home-setgid"
  mkdir -p "$home/config" "$home/data" "$home/state/mail-intake/sub"
  chmod 2775 "$home" "$home/config" "$home/data" "$home/state"
  chmod 2775 "$home/state/mail-intake" "$home/state/mail-intake/sub"

  "$SANDBOX_SH" harden-home "$home" \
    || fail "harden-home should succeed when FM_HOME directories are setgid"

  local sub mode
  for sub in config/mail-intake data/mail-intake state/mail-intake state/mail-intake/sub; do
    mode=$(stat -c '%a' "$home/$sub")
    [ "$mode" = "700" ] || fail "expected mode 700 on $sub after harden-home, got $mode"
  done
  mode=$(stat -c '%a' "$home/state")
  [ "$mode" = "2775" ] || fail "harden-home must not change parent state/ mode, got $mode"
  pass "harden-home clears inherited setgid on mail-intake dirs under setgid parents"
}

test_broker_closed_ops_and_sanitized_errors
test_broker_peercred_uid_rejection
test_broker_call_keeps_server_error_after_early_close
test_secret_paths_outside_fm_home
test_acl_hardening_and_verification
test_harden_home_under_setgid_parents
