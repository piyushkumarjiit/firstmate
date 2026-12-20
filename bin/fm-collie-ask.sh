#!/usr/bin/env bash
# fm-collie-ask.sh - post Collie program asks for explicit-choice captain holds.
# Usage: fm-collie-ask.sh post <task-id> [--fact <text>] [--recommend <id>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

fail() { printf 'fm-collie-ask: %s\n' "$*" >&2; exit 1; }
warn() { printf 'fm-collie-ask: warning: %s\n' "$*" >&2; }
usage() { sed -n '2,3p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

read_token() {
  local tf="$CONFIG/collie-token" perm tok
  [ -e "$tf" ] || [ -L "$tf" ] || return 2
  [ ! -L "$tf" ] && [ -f "$tf" ] || fail "config/collie-token must be a regular non-symlink file"
  perm=$(stat -c '%a' "$tf" 2>/dev/null || stat -f '%OLp' "$tf" 2>/dev/null || printf '')
  [ "$perm" = "600" ] || fail "config/collie-token must have mode 0600 (got ${perm:-unknown})"
  tok=$(tr -d ' \t\r\n' < "$tf"); [ -n "$tok" ] || fail "config/collie-token is empty"
  printf '%s' "$tok"
}

collie_curl() {  # <token> <curl-args...>
  local tok=$1; shift
  tok=${tok//\\/\\\\}; tok=${tok//\"/\\\"}
  printf 'header = "Authorization: Bearer %s"\n' "$tok" | curl --config - "$@"
}

read_url() {
  local uf="$CONFIG/collie-url" url="http://127.0.0.1:8787"
  if [ -e "$uf" ] || [ -L "$uf" ]; then
    [ ! -L "$uf" ] && [ -f "$uf" ] || fail "config/collie-url must be a regular non-symlink file"
    url=$(tr -d ' \t\r\n' < "$uf"); [ -n "$url" ] || url="http://127.0.0.1:8787"
  fi
  printf '%s' "${url%/}"
}

cmd_post() {
  local task_id=${1:-} fact='' recommend=''
  [ -n "$task_id" ] || usage
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in --fact) shift; fact=${1:-} ;; --recommend) shift; recommend=${1:-} ;; *) usage ;; esac
    shift
  done

  local tok rc=0 url show_out meta hold_epoch title choices_out choice_count
  tok=$(read_token) || rc=$?
  [ "$rc" -ne 2 ] || return 0; [ "$rc" -eq 0 ] || exit "$rc"
  url=$(read_url)
  show_out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" show "$task_id" --full 2>/dev/null) || return 0
  meta=$(printf '%s\n' "$show_out" | python3 -I -c '
import datetime, json, re, sys
txt = sys.stdin.read()
for line in txt.splitlines():
    s = line.lstrip()
    if s.startswith("body:") and s[5:].strip().startswith("\""):
        try: txt += "\n" + json.loads(s[5:].strip())
        except Exception: pass
        break
m = re.search(r"Captain hold set:\s*([0-9T:\-]+Z)", txt)
ep = str(int(datetime.datetime.fromisoformat(m.group(1).replace("Z", "+00:00")).timestamp())) if m else "0"
mt = re.search(r"^\s*title:\s*(.+)$", txt, re.M)
ttl = mt.group(1).strip() if mt else ""
print(f"{ep}\t{ttl}")
' 2>/dev/null || printf '0\t')
  IFS=$'\t' read -r hold_epoch title <<< "$meta"
  choices_out=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" choices "$task_id" 2>/dev/null || true)
  choice_count=$(printf '%s\n' "$choices_out" | awk 'NF { c++ } END { print c + 0 }')
  local eligible=0 choice_digest req_id
  [ "$choice_count" -lt 2 ] || [ "$choice_count" -gt 5 ] || eligible=1
  choice_digest=$(printf '%s' "$choices_out" | python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:12])') \
    || { warn "failed to digest choices for $task_id"; return 0; }
  req_id="fm-${task_id}-${hold_epoch}-${choice_digest}"

  local tsv="$STATE/procevent/collie-asks.tsv" lock="$STATE/procevent/collie-asks.lock" prev_line prev_req prev_aid tmp
  if [ -f "$tsv" ]; then
    prev_line=$(awk -F'\t' -v id="$task_id" '$2 == id { print; exit }' "$tsv")
    if [ -n "$prev_line" ]; then
      IFS=$'\t' read -r prev_req _ _ prev_aid <<< "$prev_line"
      [ "$eligible" = 0 ] || [ "$prev_req" != "$req_id" ] || return 0
      collie_curl "$tok" --silent --connect-timeout 3 --max-time 5 -o /dev/null -X DELETE \
        "$url/api/client/ask/${prev_aid:-$prev_req}" >/dev/null 2>&1 || true
      if fm_lock_acquire_wait "$lock"; then
        tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-collie-tsv.XXXXXX") && awk -F'\t' -v id="$prev_req" '$1 != id' "$tsv" > "$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$tsv" || true
        fm_lock_release "$lock" || true
      fi
    fi
  fi

  [ "$eligible" = 1 ] || return 0

  local payload resp_file http_code curl_rc=0 ask_id
  payload=$(printf '%s' "$choices_out" | python3 -I -c '
import json, sys
req_id, title, fact, rec = sys.argv[1:5]
q = (fact or title or f"Decision for {req_id}").replace("\n", " ").strip()
q = q[:90] if q.endswith("?") else q[:89].rstrip() + "?"
opts = [{"label": lb[:60], **({"does": f"Recommended ({cid})"} if rec == cid else {})}
        for cid, _, lb in (l.rstrip("\r\n").split("\t", 2) for l in sys.stdin if l.strip())]
body = {"question": q, "options": opts, "requestId": req_id}
if fact: body["details"] = fact.replace("\n", " ").strip()[:240]
print(json.dumps(body))
' "$req_id" "$title" "$fact" "$recommend") || { warn "failed to build ask payload for $task_id"; return 0; }

  resp_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-collie-resp.XXXXXX") || return 0
  http_code=$(collie_curl "$tok" --silent --show-error --connect-timeout 5 --max-time 10 -o "$resp_file" -w '%{http_code}' -X POST \
    -H "Content-Type: application/json" --data-binary "$payload" \
    "$url/api/client/ask" 2>/dev/null) || curl_rc=$?
  if [ "$curl_rc" -ne 0 ] || [ "${http_code:-0}" -lt 200 ] || [ "${http_code:-0}" -ge 300 ]; then
    warn "POST /api/client/ask failed for $task_id (curl=$curl_rc http=${http_code:-0})"
    rm -f -- "$resp_file"; return 0
  fi
  ask_id=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("id") or d.get("askId") or sys.argv[2])' "$resp_file" "$req_id" 2>/dev/null || printf '%s' "$req_id")
  rm -f -- "$resp_file"
  mkdir -p "$STATE/procevent"
  fm_lock_acquire_wait "$lock" || { warn "cannot lock collie-asks.tsv for $task_id"; return 0; }
  printf '%s\t%s\t%s\t%s\n' "$req_id" "$task_id" "$hold_epoch" "$ask_id" >> "$tsv"
  chmod 0600 "$tsv"
  fm_lock_release "$lock" || true
}

case "${1:-}" in post) shift; cmd_post "$@" ;; -h|--help|help|'') usage ;; *) usage ;; esac
