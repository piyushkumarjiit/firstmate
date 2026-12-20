#!/usr/bin/env bash
# fm-procevent-collie.sh - process-event adapter for Collie program asks.
# Usage: fm-procevent-collie.sh <source-id|arm|retire|poll|relisten|classify|terminal|silent|answers|reconciles|read> [args...]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
SOURCE_ID="collie-asks"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

die() { printf 'fm-procevent-collie: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,3p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

read_token() {
  local tf="$CONFIG/collie-token" perm tok
  [ -e "$tf" ] && [ ! -L "$tf" ] && [ -f "$tf" ] || die "config/collie-token must be a regular non-symlink file"
  perm=$(stat -c '%a' "$tf" 2>/dev/null || stat -f '%OLp' "$tf" 2>/dev/null || printf '')
  [ "$perm" = "600" ] || die "config/collie-token must have mode 0600 (got ${perm:-unknown})"
  tok=$(tr -d ' \t\r\n' < "$tf"); [ -n "$tok" ] || die "config/collie-token is empty"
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
    [ ! -L "$uf" ] && [ -f "$uf" ] || die "config/collie-url must be a regular non-symlink file"
    url=$(tr -d ' \t\r\n' < "$uf"); [ -n "$url" ] || url="http://127.0.0.1:8787"
  fi
  printf '%s' "${url%/}"
}

tsv_has_request() {
  local tsv="$STATE/procevent/collie-asks.tsv"
  [ -f "$tsv" ] && awk -F'\t' -v id="$1" '$1 == id { found = 1 } END { exit !found }' "$tsv"
}

tsv_remove_request() {
  local req_id=$1 tsv="$STATE/procevent/collie-asks.tsv" lock="$STATE/procevent/collie-asks.lock" tmp rc=0
  [ -f "$tsv" ] || return 0
  fm_lock_acquire_wait "$lock" || return 1
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-collie-tsv.XXXXXX") \
    && awk -F'\t' -v id="$req_id" '$1 != id' "$tsv" > "$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$tsv" || rc=1
  fm_lock_release "$lock" || true
  return "$rc"
}

cmd_arm() {
  local listening=0
  [ "$#" -eq 0 ] || usage
  read_token >/dev/null
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" binding "$SOURCE_ID" >/dev/null 2>&1 \
    || die "source $SOURCE_ID is not bound; run bin/fm-captain-hold.sh bind $SOURCE_ID first"
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" register collie "$SOURCE_ID" -- "$SCRIPT_DIR/fm-procevent-collie.sh" poll || exit 1
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$SOURCE_ID" || listening=$?
  [ "$listening" -eq 3 ] && { printf 'still-listening: %s\n' "$SOURCE_ID"; return 0; }
  [ "$listening" -eq 0 ] || { FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" retire "$SOURCE_ID" >/dev/null 2>&1 || true; exit 1; }
  printf 'armed: %s\n' "$SOURCE_ID"
}

cmd_retire() {
  local task_id=${1:-} tsv="$STATE/procevent/collie-asks.tsv" row req_id _tid _ep ask_id tok url
  [ -n "$task_id" ] || { FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" retire "$SOURCE_ID"; return; }
  if [ -f "$tsv" ]; then
    row=$(awk -F'\t' -v id="$task_id" '$2 == id { print; exit }' "$tsv")
    if [ -n "$row" ]; then
      IFS=$'\t' read -r req_id _tid _ep ask_id <<< "$row"
      tok=$(read_token 2>/dev/null || true); url=$(read_url 2>/dev/null || printf 'http://127.0.0.1:8787')
      [ -z "$tok" ] || collie_curl "$tok" --silent --connect-timeout 3 --max-time 5 -o /dev/null -X DELETE \
        "$url/api/client/ask/${ask_id:-$req_id}" >/dev/null 2>&1 || true
      tsv_remove_request "$req_id" || true
    fi
  fi
}

cmd_poll() {
  local tok url wait_sec=${FM_COLLIE_POLL_WAIT:-25} idle_sleep=${FM_COLLIE_IDLE_SLEEP:-5} tsv="$STATE/procevent/collie-asks.tsv" resp_file
  tok=$(read_token); url=$(read_url)
  resp_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-collie-poll.XXXXXX") || die "cannot stage poll response"
  # shellcheck disable=SC2064
  trap "rm -f -- '$resp_file'" EXIT
  while :; do
    [ -s "$tsv" ] || { sleep "$idle_sleep"; continue; }
    while IFS=$'\t' read -r req_id task_id _ep ask_id; do
      [ -n "$req_id" ] && [ -n "$task_id" ] || continue
      local target_id=${ask_id:-$req_id} http_code=0 curl_rc=0 state_val choices_tsv
      http_code=$(collie_curl "$tok" --silent --show-error --connect-timeout 5 --max-time "$((wait_sec + 5))" \
        -o "$resp_file" -w '%{http_code}' "$url/api/client/ask/$target_id?wait=$wait_sec" 2>/dev/null) || curl_rc=$?
      if [ "$curl_rc" -eq 0 ] && { [ "$http_code" = 404 ] || [ "$http_code" = 410 ]; }; then
        printf 'fm-procevent-collie: warning: ask %s for %s returned HTTP %s; no longer tracking it\n' "$target_id" "$task_id" "$http_code" >&2
        tsv_remove_request "$req_id" || true
        continue
      fi
      [ "$curl_rc" -eq 0 ] && [ "${http_code:-0}" -ge 200 ] && [ "${http_code:-0}" -lt 300 ] || continue
      state_val=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("state","unknown"))' "$resp_file" 2>/dev/null || printf 'unknown')
      if [ "$state_val" != "open" ] && [ "$state_val" != "unknown" ]; then
        tsv_has_request "$req_id" || continue
        choices_tsv=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" choices "$task_id" 2>/dev/null || true)
        printf '%s' "$choices_tsv" | python3 -I -c '
import json, sys
resp = json.load(open(sys.argv[1]))
choices = [{"id": c, "mode": m, "label": l} for c, m, l in (ln.rstrip("\n").split("\t", 2) for ln in sys.stdin if ln.strip())]
print(json.dumps({"requestId": sys.argv[2], "taskId": sys.argv[3], "askId": sys.argv[4],
                  "state": resp.get("state", "unknown"), "answer": resp.get("answer"), "choices": choices}))
' "$resp_file" "$req_id" "$task_id" "$target_id"
        return 0
      fi
    done < "$tsv"
    sleep 1
  done
}

cmd_classify() {
  local file=${1-}
  [ -n "$file" ] && [ -f "$file" ] || die "result file does not exist: $file"
  python3 -I -c 'import json,sys
try: st=json.load(open(sys.argv[1])).get("state","unknown"); print(st if st in ("answered","dismissed","withdrawn","expired","open") else "unknown")
except Exception: print("unknown")' "$file"
}

cmd_silent() {
  local file=${1-} cls; [ -n "$file" ] && [ -f "$file" ] || die "result file does not exist: $file"
  cls=$(cmd_classify "$file"); [ "$cls" = open ] || [ "$cls" = unknown ]
}

emit_choice_rows() {
  local kind=$1 file=${2-} req_id state_val
  [ -n "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  req_id=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("requestId",""))' "$file" 2>/dev/null || true)
  state_val=$(cmd_classify "$file")
  case "$state_val" in answered|dismissed|withdrawn|expired) [ -z "$req_id" ] || tsv_remove_request "$req_id" || true ;; esac
  python3 -I -c '
import json, re, sys
kind, path = sys.argv[1:3]
d = json.load(open(path))
if d.get("state") != "answered": sys.exit(0)
tid, ans, choices = d.get("taskId", ""), d.get("answer") or {}, d.get("choices") or []
ct = ans.get("choice", "")
clean = lambda s: re.sub(r"[\x00-\x1f\x7f\t]+", " ", str(s or "")).strip()[:512]
if kind == "reconciles":
    if ct == "more-context":
        note = clean(ans.get("text") or ans.get("words") or "")
        print(f"{tid}\t{note}" if note else tid)
    sys.exit(0)
if ct == "option":
    idx = ans.get("option")
    if isinstance(idx, int) and 1 <= idx <= len(choices):
        c = choices[idx - 1]; cid = clean(c.get("id", ""))
        lbl = clean(c.get("label", ""))
        md = clean(c.get("mode", "done")) or "done"
        if cid: print(f"{tid}\t{cid}\t{lbl}\t{md}")
' "$kind" "$file"
}

cmd_read() {
  local file=${1-}; [ -n "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] || die "result file does not exist: $file"
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1]))
print(f"task: {d.get(\"taskId\",\"\")}\nrequest_id: {d.get(\"requestId\",\"\")}\nstate: {d.get(\"state\",\"unknown\")}")
if d.get("answer") is not None: print(f"answer: {json.dumps(d[\"answer\"])}")' "$file"
}

case "${1:-}" in
  source-id) printf '%s\n' "$SOURCE_ID" ;;
  arm)       shift; cmd_arm "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  relisten)  exit 0 ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  [ -f "${2-}" ] || die "result file does not exist: ${2-}"; exit 1 ;;
  silent)    shift; cmd_silent "$@" ;;
  answers)   shift; emit_choice_rows answers "$@" ;;
  reconciles) shift; emit_choice_rows reconciles "$@" ;;
  read)      shift; cmd_read "$@" ;;
  -h|--help|help|'') usage ;;
  *) die "unknown command: $1" ;;
esac
