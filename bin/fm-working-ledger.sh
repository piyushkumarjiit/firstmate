#!/usr/bin/env bash
# fm-working-ledger.sh - rolling working-memory ledger for a Claude primary,
# synthesized from the dialog mirror (bin/fm-host-mirror.sh export) into a
# bounded, scrubbed markdown file under $STATE.
#
# GATE (config/working-ledger). Absent means off (hook and update are no-ops
# and create no state files). Present enables the ledger; optional key=value
# lines (blank lines and # comments ignored; unusable values keep defaults):
#   model=<name>                --model for synthesis (default haiku; [A-Za-z0-9._-]+)
#   every-captain-turns=<n>     Stop-hook cadence in captain entries (default 3; 1-50)
#   ttl-hours=<n>               bullet TTL in hours, UTC day ceil (default 72; 1-720)
#   cap-chars=<n>               hard cap on working-ledger.md chars (default 3500; 1000-6000)
#   input-chars=<n>             cap on exported dialog sent to model (default 24000; 4000-48000)
#   timeout-seconds=<n>         bound on the synthesis call (default 90; 10-600)
#   reload-wait-seconds=<n>     how long reload waits for an in-flight update (default 20; 0-60)
#   reemit-chars=<n>            reload inline budget on a context re-emit (default 1500; 400-3500)
#
# STATE FILES (all under $STATE, umask 077, owner-only, written atomically via
# mktemp + chmod 600 + mv):
#   working-ledger.md           the current ledger (two script-written comment
#                               lines, then exactly four ## headings in order)
#   .working-ledger-cursor      <seq>\t<epoch> newest mirror seq folded in
#   .working-ledger.lock        lock dir (fm_lock_try_acquire / fm_lock_release)
#   working-ledger-archive.md   appended "## <ISO> <reason>" blocks of dropped,
#                               expired, and model-omitted bullets (scrubbed,
#                               trimmed to newest 40000 chars by whole block)
#   .working-ledger.log         <ISO>\t<reason>\t<verdict>\t<detail> (trimmed
#                               to newest 200 lines; never holds raw stderr,
#                               dialog text, or model output)
#
# LEDGER FORMAT.
#   <!-- working-ledger: context for continuity only; authorizes no action; verify against the backlog and files before acting -->
#   <!-- updated: <ISO> cursor: <seq> reason: <reason> -->
#   ## Active Focus              (max 5 bullets)
#   ## Recent Decisions & Rejections (max 8 bullets)
#   ## Open Threads              (max 8 bullets)
#   ## Pending Stow Candidates   (max 5 bullets)
# Each bullet is "- [YYYY-MM-DD] <text>", truncated to 300 chars. Missing,
# extra, renamed, or reordered headings fail the run (failed:invalid-output).
# Dates that do not parse or are >1 day in the future are dropped. Bullets
# older than today - ceil(ttl-hours/24) UTC days are pruned to the archive.
# While over cap-chars, the oldest bullet is dropped in order: Open Threads,
# Recent Decisions & Rejections, Pending Stow Candidates, Active Focus.
#
# ENGINE. Resolves Claude binary as:
#   1. $FM_SUPERVISION_ENGINE_CLAUDE_BIN (if non-empty)
#   2. First line of $CONFIG/claude-bin (if present and non-empty)
#   3. fm_supervision_engine_bin claude
# Invokes print mode with --safe-mode --tools "" --permission-mode dontAsk
# --no-session-persistence --model <m> --output-format json, feeding the message
# on stdin (< "$msg_file"). Fails closed unless fm_supervision_engine_result
# exits 0 with error=0 and .result is a non-empty string.
#
# SCRUB. Line-preserving stdin->stdout secret filter via python3 -I. Runs on
# exported dialog before prompting, on raw model output before post-processing,
# and on every line bound for working-ledger-archive.md. Fails closed if
# python3 is unavailable.
#
# HOOKS (.claude/settings.json). Stop updates when >= every-captain-turns
# captain entries are past the cursor. PreCompact (payload trigger) and
# SessionEnd (payload reason) update when >= 1 entry of either tag is past the
# cursor, with reason precompact-<trigger> / sessionend-<reason>. Every event
# detaches the update, prints nothing, and exits 0, so it never blocks a turn,
# a compaction, or a /clear. The hook confirms the child holds the lock (<= 2s)
# before returning so an immediate SessionStart reload sees it.
#
# RELOAD. `reload` prints the bounded ledger for the session-start digest. It
# prints nothing when the gate or ledger is absent or no bullet survives the
# TTL filter, and a one-line stale pointer when `updated:` is missing,
# unparseable, or older than ttl-hours. Unless --no-wait it waits (read-only,
# never taking the lock) up to reload-wait-seconds for an in-flight update. The
# output is one framing line, optional still-updating note, bullets under their
# headings in section order (whole bullets only), and a pointer line for any
# left out; the pointer's length is reserved inside the budget. Budget is
# reemit-chars with --reemit, else cap-chars; --budget <chars> overrides.
# An Active Focus or Open Threads bullet naming a task id that is Done in
# data/backlog.md or data/done-archive.md, and naming no In Flight or Queued
# id, is printed with a trailing " [closed in backlog]"; the file is unchanged.
#
# Usage:
#   fm-working-ledger.sh hook claude
#   fm-working-ledger.sh reload [--reemit] [--budget <chars>] [--no-wait]
#   fm-working-ledger.sh update [--reason <r>]
#   fm-working-ledger.sh show
#   fm-working-ledger.sh scrub
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

CONFIG_FILE="$CONFIG/working-ledger"
LEDGER="$STATE/working-ledger.md"
CURSOR="$STATE/.working-ledger-cursor"
LOCK="$STATE/.working-ledger.lock"
ARCHIVE="$STATE/working-ledger-archive.md"
LOG="$STATE/.working-ledger.log"
MIRROR_BIN="$SCRIPT_DIR/fm-host-mirror.sh"

ARCHIVE_CAP=40000
LOG_KEEP=200

DEFAULT_MODEL='haiku'
DEFAULT_EVERY_CAPTAIN_TURNS=3
DEFAULT_TTL_HOURS=72
DEFAULT_CAP_CHARS=3500
DEFAULT_INPUT_CHARS=24000
DEFAULT_TIMEOUT_SECONDS=90
DEFAULT_RELOAD_WAIT_SECONDS=20
DEFAULT_REEMIT_CHARS=1500

usage() {
  sed -n '/^# Usage:/,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

umask 077

read_config() {
  MODEL=$DEFAULT_MODEL
  EVERY_CAPTAIN_TURNS=$DEFAULT_EVERY_CAPTAIN_TURNS
  TTL_HOURS=$DEFAULT_TTL_HOURS
  CAP_CHARS=$DEFAULT_CAP_CHARS
  INPUT_CHARS=$DEFAULT_INPUT_CHARS
  TIMEOUT_SECONDS=$DEFAULT_TIMEOUT_SECONDS
  RELOAD_WAIT_SECONDS=$DEFAULT_RELOAD_WAIT_SECONDS
  REEMIT_CHARS=$DEFAULT_REEMIT_CHARS
  [ -f "$CONFIG_FILE" ] || return 1
  local line key value
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    case "$key" in
      model)
        [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] && MODEL=$value
        ;;
      every-captain-turns)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 1 ] && [ "$value" -le 50 ] && EVERY_CAPTAIN_TURNS=$value ;;
        esac
        ;;
      ttl-hours)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 1 ] && [ "$value" -le 720 ] && TTL_HOURS=$value ;;
        esac
        ;;
      cap-chars)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 1000 ] && [ "$value" -le 6000 ] && CAP_CHARS=$value ;;
        esac
        ;;
      input-chars)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 4000 ] && [ "$value" -le 48000 ] && INPUT_CHARS=$value ;;
        esac
        ;;
      timeout-seconds)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 10 ] && [ "$value" -le 600 ] && TIMEOUT_SECONDS=$value ;;
        esac
        ;;
      reload-wait-seconds)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -le 60 ] && RELOAD_WAIT_SECONDS=$value ;;
        esac
        ;;
      reemit-chars)
        case "$value" in ''|*[!0-9]*) ;; *)
          [ "$value" -ge 400 ] && [ "$value" -le 3500 ] && REEMIT_CHARS=$value ;;
        esac
        ;;
    esac
  done < "$CONFIG_FILE"
  return 0
}

scrub_stream() {  # [<count-file>]
  local count_file=${1:-} pyprog
  command -v python3 >/dev/null 2>&1 || return 1
  pyprog=$(cat <<'PYEOF'
import math
import re
import sys

count_file = sys.argv[1] if len(sys.argv) > 1 else ""
text = sys.stdin.read()
redactions = 0

def bump(n=1):
    global redactions
    redactions += n

# 1. Paired multi-line PEM blocks.
PEM_PAIRED = re.compile(
    r"-----BEGIN [A-Z0-9 ]*(?:PRIVATE KEY|CERTIFICATE|OPENSSH PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----"
    r".*?-----END [A-Z0-9 ]*-----",
    re.S,
)
text, n = PEM_PAIRED.subn("[REDACTED]", text)
bump(n)

# 2. Unclosed / truncated PEM blocks (mirror entries cap at 4000 chars).
PEM_HEADER = re.compile(
    r"^-----BEGIN [A-Z0-9 ]*(?:PRIVATE KEY|OPENSSH PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----\s*$"
)
PEM_BODY_LINE = re.compile(
    r"^(?:[A-Za-z0-9+/=]{16,}|[A-Za-z0-9-]+:\s*.*|\s*)$"
)
lines = text.splitlines(True)
out_lines = []
i = 0
while i < len(lines):
    line = lines[i]
    if PEM_HEADER.match(line.rstrip("\r\n")):
        bump(1)
        nl = "\n" if line.endswith("\n") else ""
        i += 1
        while i < len(lines):
            nxt = lines[i].rstrip("\r\n")
            if nxt == "" or PEM_BODY_LINE.match(nxt):
                if nxt == "":
                    # Keep consuming only if another PEM body line follows
                    if i + 1 < len(lines) and PEM_BODY_LINE.match(lines[i + 1].rstrip("\r\n")) and lines[i + 1].strip() != "":
                        i += 1
                        continue
                    break
                i += 1
                continue
            break
        out_lines.append("[REDACTED]" + nl)
        continue
    out_lines.append(line)
    i += 1
text = "".join(out_lines)

# 3. Known token prefixes.
TOKEN_PREFIXES = re.compile(
    r"\b(?:"
    r"gh[pousr]_[A-Za-z0-9]{20,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|glpat-[A-Za-z0-9_-]{20,}"
    r"|sk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}"
    r"|(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"
    r"|AIza[0-9A-Za-z_-]{30,}"
    r"|ya29\.[A-Za-z0-9._-]{20,}"
    r"|xai-[A-Za-z0-9_-]{20,}"
    r"|gsk_[A-Za-z0-9]{20,}"
    r"|sbp_[A-Za-z0-9]{20,}"
    r"|pypi-[A-Za-z0-9_-]{20,}"
    r"|AKIA[0-9A-Z]{16}"
    r"|ASIA[0-9A-Z]{16}"
    r"|xox[abprs]-[A-Za-z0-9-]{10,}"
    r"|tk_[A-Za-z0-9]{10,}"
    r"|npm_[A-Za-z0-9]{30,}"
    r"|hf_[A-Za-z0-9]{30,}"
    r")\b"
)
text, n = TOKEN_PREFIXES.subn("[REDACTED]", text)
bump(n)

# 4. Bearer / Basic auth headers.
AUTH_HDR = re.compile(
    r"(?i)\b(?:authorization\s*:\s*)?(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{12,}"
)
text, n = AUTH_HDR.subn("[REDACTED]", text)
bump(n)

# 5. JWT tokens.
JWT = re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b")
text, n = JWT.subn("[REDACTED]", text)
bump(n)

# 6. URL userinfo (scheme://user:pass@).
URL_USERINFO = re.compile(r"(?i)\b([a-z][a-z0-9+.-]*://)[^/@\s:]+:[^/@\s]+@")
text, n = URL_USERINFO.subn(r"\1[REDACTED]@", text)
bump(n)

# 7. SSH public/private key bodies.
SSH_KEY = re.compile(r"\b(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-nistp\d+)\s+[A-Za-z0-9+/=]{40,}")
text, n = SSH_KEY.subn("[REDACTED]", text)
bump(n)

# 8. key=value / key: value secrets, including JSON and quoted spaces.
KV_SECRET = re.compile(
    r"(?i)\b([A-Z0-9_]*(?:PASSWORD|PASSWD|SECRET|TOKEN|API[_-]?KEY|PRIVATE[_-]?KEY|CLIENT[_-]?SECRET|ACCESS[_-]?KEY)[A-Z0-9_]*)"
    r"([\"'`]?\s*[=:]\s*)"
    r"(?:\"[^\"\r\n]{4,}\"|'[^'\r\n]{4,}'|[^\s\"'`,;]{6,})"
)
def kv_sub(m):
    bump(1)
    return m.group(1) + m.group(2) + "[REDACTED]"
text = KV_SECRET.sub(kv_sub, text)

# 9. High-entropy fallback (40+ chars, upper+lower+digit, not 40/64-hex, entropy >= 4.5).
HEX_DIGEST = re.compile(r"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$")
HE_TOKEN = re.compile(r"[A-Za-z0-9+/_=-]{40,}")

def shannon_entropy(s):
    if not s:
        return 0.0
    freq = {}
    for ch in s:
        freq[ch] = freq.get(ch, 0) + 1
    length = len(s)
    return -sum((c / length) * math.log2(c / length) for c in freq.values())

def is_inside_http_url(src, start):
    prefix = src[max(0, start - 200):start]
    url_pos = max(prefix.rfind("https://"), prefix.rfind("http://"))
    if url_pos < 0:
        return False
    between = prefix[url_pos:]
    if any(ch.isspace() for ch in between):
        return False
    return between.endswith("://") or between.endswith(".") or ("/" in between and start - (max(0, start - 200) + url_pos) < 200)

def he_sub(m):
    tok = m.group(0)
    if tok.startswith("/"):
        return tok
    if HEX_DIGEST.match(tok):
        return tok
    if not (any(c.islower() for c in tok) and any(c.isupper() for c in tok) and any(c.isdigit() for c in tok)):
        return tok
    if tok.count("/") >= 2 and ("+" not in tok and not tok.endswith("=")):
        return tok
    if is_inside_http_url(m.string, m.start()):
        return tok
    if shannon_entropy(tok) < 4.5:
        return tok
    bump(1)
    return "[REDACTED]"

text = HE_TOKEN.sub(he_sub, text)

if count_file:
    with open(count_file, "w", encoding="utf-8") as f:
        f.write(str(redactions))

sys.stdout.write(text)
PYEOF
)
  python3 -I -c "$pyprog" "$count_file"
}

write_atomic() {  # <dest> (reads content from stdin)
  local dest=$1 tmp
  tmp=$(mktemp "${dest}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! cat > "$tmp" 2>/dev/null || ! chmod 600 "$tmp" 2>/dev/null || ! mv -f "$tmp" "$dest" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  return 0
}

read_cursor() {
  local c=0
  if [ -f "$CURSOR" ]; then
    IFS="$(printf '\t')" read -r c _ < "$CURSOR" || true
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
  fi
  printf '%s\n' "$c"
}

append_log() {  # <reason> <verdict> <detail>
  local reason=$1 verdict=$2 detail=$3 ts tmp
  ts=$(date -u '+%Y-%m-%dT%H:%MZ')
  # Sanitize tabs/newlines so log lines stay strictly one line per run.
  reason=$(printf '%s' "$reason" | tr '\t\r\n' '   ')
  verdict=$(printf '%s' "$verdict" | tr '\t\r\n' '   ')
  detail=$(printf '%s' "$detail" | tr '\t\r\n' '   ')
  tmp=$(mktemp "${LOG}.tmp.XXXXXX" 2>/dev/null) || return 0
  {
    [ -f "$LOG" ] && tail -n $((LOG_KEEP - 1)) "$LOG" 2>/dev/null || true
    printf '%s\t%s\t%s\t%s\n' "$ts" "$reason" "$verdict" "$detail"
  } > "$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$LOG" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
}

append_archive_block() {  # <heading-line> <bullets-file>
  local heading=$1 bullets_file=$2 scrubbed_file tmp_in
  [ -s "$bullets_file" ] || return 0
  scrubbed_file=$(mktemp "$STATE/.working-ledger-arch-scrub.XXXXXX" 2>/dev/null) || return 1
  if ! scrub_stream < "$bullets_file" > "$scrubbed_file" 2>/dev/null; then
    rm -f "$scrubbed_file" 2>/dev/null || true
    return 1
  fi
  tmp_in=$(mktemp "$STATE/.working-ledger-arch-in.XXXXXX" 2>/dev/null) || { rm -f "$scrubbed_file" 2>/dev/null || true; return 1; }
  {
    [ -f "$ARCHIVE" ] && cat "$ARCHIVE" 2>/dev/null || true
    printf '%s\n' "$heading"
    cat "$scrubbed_file"
    printf '\n'
  } > "$tmp_in" 2>/dev/null || { rm -f "$scrubbed_file" "$tmp_in" 2>/dev/null || true; return 1; }
  rm -f "$scrubbed_file" 2>/dev/null || true
  if ! python3 -I - "$tmp_in" "$ARCHIVE_CAP" <<'PYEOF' | write_atomic "$ARCHIVE"; then
import sys
path, cap = sys.argv[1], int(sys.argv[2])
with open(path, "r", encoding="utf-8", errors="replace") as f:
    raw = f.read()
if len(raw) <= cap:
    sys.stdout.write(raw)
else:
    # Split into whole "## " blocks and keep the newest that fit within cap.
    parts = []
    cur = []
    for line in raw.splitlines(True):
        if line.startswith("## ") and cur:
            parts.append("".join(cur))
            cur = [line]
        else:
            cur.append(line)
    if cur:
        parts.append("".join(cur))
    kept = []
    used = 0
    for block in reversed(parts):
        if used + len(block) <= cap or not kept:
            kept.append(block)
            used += len(block)
        else:
            break
    sys.stdout.write("".join(reversed(kept)))
PYEOF
    rm -f "$tmp_in" 2>/dev/null || true
    return 1
  fi
  rm -f "$tmp_in" 2>/dev/null || true
  return 0
}

resolve_claude_bin() {
  local bin line
  if [ -n "${FM_SUPERVISION_ENGINE_CLAUDE_BIN:-}" ]; then
    bin=$FM_SUPERVISION_ENGINE_CLAUDE_BIN
  elif [ -f "$CONFIG/claude-bin" ]; then
    IFS= read -r line < "$CONFIG/claude-bin" || true
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [ -n "$line" ]; then
      bin=$line
    fi
  fi
  if [ -z "${bin:-}" ]; then
    bin=$(fm_supervision_engine_bin claude 2>/dev/null) || return 1
  fi
  [ -n "$bin" ] && [ -x "$bin" ] || return 1
  printf '%s\n' "$bin"
}

run_hook_claude() {
  # Home gate checked before sourcing anything else.
  read_config || exit 0
  command -v jq >/dev/null 2>&1 && [ -d "$STATE" ] || exit 0
  local payload event cursor count_out captain_count main_count pid monitor_was_on=0 i reason sub
  payload=$(cat 2>/dev/null || true)
  [ -n "$payload" ] || exit 0
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$SCRIPT_DIR/fm-hook-host-lib.sh"
  fm_hook_payload_is_foreign_host "$payload" && exit 0
  event=$(printf '%s' "$payload" | jq -r 'if type == "object" then (.hook_event_name // "") | tostring else "" end' 2>/dev/null || true)
  case "$event" in Stop|PreCompact|SessionEnd) ;; *) exit 0 ;; esac
  # shellcheck source=bin/fm-primary-scope-lib.sh
  . "$SCRIPT_DIR/fm-primary-scope-lib.sh"
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fm_primary_scope_matches "$FM_ROOT" "$STATE" && fm_session_lock_owned_by_self "$STATE" || exit 0

  cursor=$(read_cursor)
  count_out=$("$MIRROR_BIN" export --after "$cursor" --count 2>/dev/null) || exit 0
  captain_count=$(printf '%s\n' "$count_out" | sed -n 's/.*captain=\([0-9][0-9]*\).*/\1/p' | tail -n 1)
  main_count=$(printf '%s\n' "$count_out" | sed -n 's/.*main=\([0-9][0-9]*\).*/\1/p' | tail -n 1)
  case "$captain_count" in ''|*[!0-9]*) exit 0 ;; esac
  case "$main_count" in ''|*[!0-9]*) main_count=0 ;; esac
  case "$event" in
    Stop)
      [ "$captain_count" -ge "$EVERY_CAPTAIN_TURNS" ] || exit 0
      reason=stop
      ;;
    *)
      [ $((captain_count + main_count)) -ge 1 ] || exit 0
      if [ "$event" = PreCompact ]; then
        sub=$(printf '%s' "$payload" | jq -r 'if type == "object" then (.trigger // "") | tostring else "" end' 2>/dev/null || true)
        reason=precompact
      else
        sub=$(printf '%s' "$payload" | jq -r 'if type == "object" then (.reason // "") | tostring else "" end' 2>/dev/null || true)
        reason=sessionend
      fi
      sub=$(printf '%s' "$sub" | tr -cd 'A-Za-z0-9._-')
      [ -n "$sub" ] && reason="$reason-$sub"
      ;;
  esac

  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    nohup "${BASH_SOURCE[0]}" update --reason "$reason" >/dev/null 2>&1 </dev/null &
  pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true

  # Wait up to 2s (0.05s poll) for the detached child to acquire the lock or exit,
  # closing the race before an immediate SessionStart reload.
  i=0
  while [ "$i" -lt 40 ]; do
    if [ -e "$LOCK" ] || [ -L "$LOCK" ] || ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  exit 0
}

run_update() {
  local reason='manual'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason)
        [ "$#" -ge 2 ] || usage
        reason=$2
        shift 2
        ;;
      *) usage ;;
    esac
  done
  reason=$(printf '%s' "$reason" | tr -cd 'A-Za-z0-9._-')
  [ -n "$reason" ] || reason='manual'

  if ! read_config; then
    printf 'skipped:off\n'
    return 0
  fi
  [ -d "$STATE" ] || { printf 'skipped:no-state\n'; return 0; }
  command -v jq >/dev/null 2>&1 || { printf 'skipped:no-jq\n'; return 0; }

  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-supervision-engine-lib.sh
  . "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"

  if ! fm_lock_try_acquire "$LOCK"; then
    printf 'skipped:busy\n'
    return 0
  fi

  _LEDGER_TMPDIR=''
  _LEDGER_LOCK_HELD=1
  cleanup() {
    if [ -n "${_LEDGER_TMPDIR:-}" ]; then
      rm -rf "$_LEDGER_TMPDIR" 2>/dev/null || true
    fi
    if [ "${_LEDGER_LOCK_HELD:-0}" -eq 1 ]; then
      fm_lock_release "$LOCK" 2>/dev/null || true
      _LEDGER_LOCK_HELD=0
    fi
  }
  trap cleanup EXIT

  local tmpdir
  tmpdir=$(mktemp -d "$STATE/.working-ledger-run.XXXXXX" 2>/dev/null) || {
    printf 'failed:write\n'
    return 0
  }
  _LEDGER_TMPDIR="$tmpdir"

  local cursor export_file last_seq oldest_seq gap=0 dialog_file
  cursor=$(read_cursor)
  export_file="$tmpdir/export.txt"
  if ! "$MIRROR_BIN" export --after "$cursor" --cap "$INPUT_CHARS" > "$export_file" 2>/dev/null; then
    append_log "$reason" "skipped:no-mirror" "cursor=$cursor"
    printf 'skipped:no-mirror\n'
    return 0
  fi

  last_seq=$(sed -n '1s/^last-seq=\([0-9][0-9]*\)$/\1/p' "$export_file")
  oldest_seq=$(sed -n '2s/^oldest-seq=\([0-9][0-9]*\)$/\1/p' "$export_file")
  case "$last_seq" in ''|*[!0-9]*) last_seq=0 ;; esac
  case "$oldest_seq" in ''|*[!0-9]*) oldest_seq=0 ;; esac

  if [ "$cursor" -gt "$last_seq" ]; then
    cursor=0
    if ! "$MIRROR_BIN" export --after 0 --cap "$INPUT_CHARS" > "$export_file" 2>/dev/null; then
      append_log "$reason" "skipped:no-mirror" "cursor=reset"
      printf 'skipped:no-mirror\n'
      return 0
    fi
    last_seq=$(sed -n '1s/^last-seq=\([0-9][0-9]*\)$/\1/p' "$export_file")
    oldest_seq=$(sed -n '2s/^oldest-seq=\([0-9][0-9]*\)$/\1/p' "$export_file")
    case "$last_seq" in ''|*[!0-9]*) last_seq=0 ;; esac
    case "$oldest_seq" in ''|*[!0-9]*) oldest_seq=0 ;; esac
  fi

  if [ "$cursor" -gt 0 ] && [ "$oldest_seq" -gt 0 ] && [ "$cursor" -lt $((oldest_seq - 1)) ]; then
    gap=1
  fi

  dialog_file="$tmpdir/dialog.txt"
  {
    if [ "$gap" -eq 1 ]; then
      printf '(earlier dialog was trimmed before it reached the ledger)\n'
    fi
    sed '1,2d' "$export_file"
  } > "$dialog_file"

  local has_new=0
  if [ -n "$(sed '1,2d' "$export_file")" ]; then
    has_new=1
  fi

  local today_utc now_iso now_epoch
  today_utc=$(date -u '+%Y-%m-%d')
  now_iso=$(date -u '+%Y-%m-%dT%H:%MZ')
  now_epoch=$(date +%s)

  # Pre-prune existing ledger deterministically before either returning
  # pruned/unchanged or building the prompt (prevents stale-bullet resurrection).
  local pre_body="$tmpdir/pre-body.md"
  local pre_bullets="$tmpdir/pre-bullets.txt"
  local pre_dropped="$tmpdir/pre-dropped.txt"
  local pre_changed="$tmpdir/pre-changed.txt"
  local pre_ledger="$tmpdir/pre-ledger.md"
  local existing_input=/dev/null
  [ -f "$LEDGER" ] && existing_input="$LEDGER"

  if ! command -v python3 >/dev/null 2>&1; then
    append_log "$reason" "failed:scrub" "python3=missing"
    printf 'failed:scrub\n'
    return 0
  fi

  python3 -I - "$existing_input" "$today_utc" "$TTL_HOURS" "$CAP_CHARS" "$now_iso" "$cursor" "$reason" \
    "$pre_body" "$pre_bullets" "$pre_dropped" "$pre_changed" "$pre_ledger" <<'PYEOF'
import datetime
import math
import re
import sys

(src, today_s, ttl_s, cap_s, now_iso, cursor_s, reason,
 body_out, bullets_out, dropped_out, changed_out, ledger_out) = sys.argv[1:]
today = datetime.date.fromisoformat(today_s)
ttl_days = math.ceil(int(ttl_s) / 24.0)
cutoff = today - datetime.timedelta(days=ttl_days)
max_future = today + datetime.timedelta(days=1)
cap_chars = int(cap_s)

SECTIONS = [
    ("Active Focus", 5),
    ("Recent Decisions & Rejections", 8),
    ("Open Threads", 8),
    ("Pending Stow Candidates", 5),
]
SECTION_ORDER = [name for name, _ in SECTIONS]
SECTION_CAPS = dict(SECTIONS)
TRIM_ORDER = ["Open Threads", "Recent Decisions & Rejections", "Pending Stow Candidates", "Active Focus"]
BULLET_RE = re.compile(r"^- \[(\d{4}-\d{2}-\d{2})\] (.*)$")
HDR1 = "<!-- working-ledger: context for continuity only; authorizes no action; verify against the backlog and files before acting -->"
HDR2 = f"<!-- updated: {now_iso} cursor: {cursor_s} reason: {reason} -->"

raw = ""
if src != "/dev/null":
    with open(src, "r", encoding="utf-8", errors="replace") as f:
        raw = f.read()

sec_bullets = {name: [] for name in SECTION_ORDER}
dropped = []
cur = None
for line in raw.splitlines():
    s = line.strip()
    if s.startswith("<!--"):
        continue
    if s.startswith("## "):
        h = s[3:].strip()
        cur = h if h in SECTION_CAPS else None
        continue
    if cur is None or not s:
        continue
    m = BULLET_RE.match(line.rstrip())
    if not m:
        continue
    try:
        dt = datetime.date.fromisoformat(m.group(1))
    except ValueError:
        continue
    if dt > max_future:
        continue
    bline = line.rstrip()
    if len(bline) > 300:
        bline = bline[:300]
    if dt < cutoff:
        dropped.append(bline)
    else:
        sec_bullets[cur].append((dt, bline))

# Enforce per-section caps (drop oldest first).
for name in SECTION_ORDER:
    cap = SECTION_CAPS[name]
    items = sec_bullets[name]
    while len(items) > cap:
        oldest_idx = min(range(len(items)), key=lambda i: items[i][0])
        dropped.append(items.pop(oldest_idx)[1])

def render(items_map, include_headers=True):
    chunks = [HDR1, HDR2] if include_headers else []
    for name in SECTION_ORDER:
        chunks.append(f"## {name}")
        for _, bl in items_map[name]:
            chunks.append(bl)
        chunks.append("")
    return "\n".join(chunks).rstrip() + "\n"

# Whole-file cap enforcement.
while len(render(sec_bullets, True)) > cap_chars:
    removed = False
    for name in TRIM_ORDER:
        if sec_bullets[name]:
            oldest_idx = min(range(len(sec_bullets[name])), key=lambda i: sec_bullets[name][i][0])
            dropped.append(sec_bullets[name].pop(oldest_idx)[1])
            removed = True
            break
    if not removed:
        break

body_text = render(sec_bullets, False)
ledger_text = render(sec_bullets, True)
with open(body_out, "w", encoding="utf-8") as f:
    f.write(body_text)
with open(ledger_out, "w", encoding="utf-8") as f:
    f.write(ledger_text)
with open(bullets_out, "w", encoding="utf-8") as f:
    for name in SECTION_ORDER:
        for _, bl in sec_bullets[name]:
            f.write(bl + "\n")
with open(dropped_out, "w", encoding="utf-8") as f:
    for bl in dropped:
        f.write(bl + "\n")

# Changed if dropped something during deterministic prune on an existing file.
changed = "1" if (src != "/dev/null" and len(dropped) > 0) else "0"
with open(changed_out, "w", encoding="utf-8") as f:
    f.write(changed)
PYEOF

  if [ "$has_new" -eq 0 ]; then
    if [ "$(cat "$pre_changed" 2>/dev/null || echo 0)" = "1" ]; then
      local pre_scrub_cnt="$tmpdir/pre-scrub.cnt" pre_final="$tmpdir/pre-final.md"
      if ! scrub_stream "$pre_scrub_cnt" < "$pre_ledger" > "$pre_final" 2>/dev/null; then
        append_log "$reason" "failed:scrub" "phase=prune"
        printf 'failed:scrub\n'
        return 0
      fi
      if ! write_atomic "$LEDGER" < "$pre_final"; then
        append_log "$reason" "failed:write" "phase=prune"
        printf 'failed:write\n'
        return 0
      fi
      append_archive_block "## $now_iso $reason (ttl-prune)" "$pre_dropped" || true
      append_log "$reason" "pruned" "dropped=$(wc -l < "$pre_dropped" | tr -d ' ')"
      printf 'pruned\n'
      return 0
    fi
    append_log "$reason" "unchanged" "cursor=$cursor"
    printf 'unchanged\n'
    return 0
  fi

  # Scrub dialog before sending to model.
  local scrub_dialog_cnt="$tmpdir/scrub-dialog.cnt" scrubbed_dialog="$tmpdir/dialog.scrubbed.txt"
  if ! scrub_stream "$scrub_dialog_cnt" < "$dialog_file" > "$scrubbed_dialog" 2>/dev/null; then
    append_log "$reason" "failed:scrub" "phase=dialog"
    printf 'failed:scrub\n'
    return 0
  fi
  local redacted_in
  redacted_in=$(cat "$scrub_dialog_cnt" 2>/dev/null || echo 0)

  local msg_file="$tmpdir/msg.txt" prompt_file="$tmpdir/system.txt" out_file="$tmpdir/out.json"
  {
    printf 'TODAY_UTC: %s\n\n' "$today_utc"
    printf 'CURRENT LEDGER:\n'
    cat "$pre_body"
    printf '\nNEW DIALOG (oldest first):\n'
    cat "$scrubbed_dialog"
    printf '\n'
  } > "$msg_file"

  cat > "$prompt_file" <<'PROMPT_EOF'
You maintain a compact working-memory ledger for an autonomous engineering supervisor.
Rewrite the whole ledger using ONLY the four exact markdown headings below, in this exact order (keep each heading even when empty):

## Active Focus
## Recent Decisions & Rejections
## Open Threads
## Pending Stow Candidates

Rules:
- Every bullet must be a single line formatted as: - [YYYY-MM-DD] <text>
- Preserve the original [YYYY-MM-DD] date of every carried-forward bullet unchanged.
- Update a bullet's date only when NEW DIALOG directly discusses or confirms it.
- Assign TODAY_UTC only to brand-new bullets; resolve relative words ("today", "tomorrow") against TODAY_UTC.
- Carry forward still-relevant bullets from CURRENT LEDGER and fold in durable working context from NEW DIALOG.
- A decision or rejection must state its reason briefly.
- Active Focus: current workstreams (max 5 bullets).
- Recent Decisions & Rejections: choices made or rejected with reason (max 8 bullets).
- Open Threads: only threads not already filed as a backlog task; name a task id instead of copying its plan (max 8 bullets).
- Pending Stow Candidates: candidate durable facts tagged with (captain.md) or (learnings.md) (max 5 bullets).
- Never record credentials, tokens, passwords, key material, or paths to key files.
- Never record wake/status machinery, tool noise, or routine polling.
- When unsure, omit.
- Output only the markdown ledger starting with "## Active Focus", with no preamble, no code fences, and no HTML comments.
PROMPT_EOF

  local claude_bin
  if ! claude_bin=$(resolve_claude_bin); then
    append_log "$reason" "failed:engine" "binary=missing"
    printf 'failed:engine\n'
    return 0
  fi

  local rc=0
  ( cd "$FM_ROOT" && fm_run_timed "$TIMEOUT_SECONDS" \
      "$claude_bin" -p \
      --safe-mode \
      --system-prompt-file "$prompt_file" \
      --tools "" \
      --permission-mode dontAsk \
      --no-session-persistence \
      --model "$MODEL" \
      --output-format json \
      < "$msg_file" > "$out_file" 2>/dev/null ) || rc=$?

  if [ "$rc" -ne 0 ]; then
    append_log "$reason" "failed:engine" "rc=$rc"
    printf 'failed:engine\n'
    return 0
  fi

  local res_line raw_result="$tmpdir/result.raw.txt"
  if ! res_line=$(fm_supervision_engine_result claude "$out_file" 0 2>/dev/null); then
    append_log "$reason" "failed:engine" "parse=error"
    printf 'failed:engine\n'
    return 0
  fi
  case "$res_line" in
    error=0|error=0' '*) ;;
    *)
      append_log "$reason" "failed:engine" "result=error"
      printf 'failed:engine\n'
      return 0
      ;;
  esac

  if ! jq -er 'if (.result | type) == "string" and (.result | length) > 0 then .result else empty end' \
      "$out_file" > "$raw_result" 2>/dev/null; then
    append_log "$reason" "failed:engine" "result=empty"
    printf 'failed:engine\n'
    return 0
  fi

  # Scrub raw model output BEFORE post-processing so neither the ledger nor
  # the archive ever sees unscrubbed model output.
  local scrub_out_cnt="$tmpdir/scrub-out.cnt" scrubbed_result="$tmpdir/result.scrubbed.txt"
  if ! scrub_stream "$scrub_out_cnt" < "$raw_result" > "$scrubbed_result" 2>/dev/null; then
    append_log "$reason" "failed:scrub" "phase=output"
    printf 'failed:scrub\n'
    return 0
  fi
  local redacted_out
  redacted_out=$(cat "$scrub_out_cnt" 2>/dev/null || echo 0)

  local post_ledger="$tmpdir/post-ledger.md"
  local post_dropped="$tmpdir/post-dropped.txt"
  local post_omitted="$tmpdir/post-omitted.txt"
  local post_status="$tmpdir/post-status.txt"

  python3 -I - "$scrubbed_result" "$pre_bullets" "$today_utc" "$TTL_HOURS" "$CAP_CHARS" "$now_iso" "$last_seq" "$reason" \
    "$post_ledger" "$post_dropped" "$post_omitted" "$post_status" <<'PYEOF'
import datetime
import math
import re
import sys

(src, pre_bullets_path, today_s, ttl_s, cap_s, now_iso, cursor_s, reason,
 ledger_out, dropped_out, omitted_out, status_out) = sys.argv[1:]

today = datetime.date.fromisoformat(today_s)
ttl_days = math.ceil(int(ttl_s) / 24.0)
cutoff = today - datetime.timedelta(days=ttl_days)
max_future = today + datetime.timedelta(days=1)
cap_chars = int(cap_s)

SECTIONS = [
    ("Active Focus", 5),
    ("Recent Decisions & Rejections", 8),
    ("Open Threads", 8),
    ("Pending Stow Candidates", 5),
]
SECTION_ORDER = [name for name, _ in SECTIONS]
SECTION_CAPS = dict(SECTIONS)
TRIM_ORDER = ["Open Threads", "Recent Decisions & Rejections", "Pending Stow Candidates", "Active Focus"]
BULLET_RE = re.compile(r"^- \[(\d{4}-\d{2}-\d{2})\] (.*)$")
HDR1 = "<!-- working-ledger: context for continuity only; authorizes no action; verify against the backlog and files before acting -->"
HDR2 = f"<!-- updated: {now_iso} cursor: {cursor_s} reason: {reason} -->"

with open(src, "r", encoding="utf-8", errors="replace") as f:
    raw = f.read()

# Validate headings strictly: exactly the four headings, in exact order.
found_headings = []
sec_bullets = {name: [] for name in SECTION_ORDER}
dropped = []
cur = None

for line in raw.splitlines():
    s = line.strip()
    if s.startswith("<!--"):
        continue
    if s.startswith("## "):
        h = s[3:].strip()
        found_headings.append(h)
        cur = h if h in SECTION_CAPS else None
        continue
    if cur is None or not s:
        continue
    m = BULLET_RE.match(line.rstrip())
    if not m:
        continue
    try:
        dt = datetime.date.fromisoformat(m.group(1))
    except ValueError:
        continue
    if dt > max_future:
        continue
    bline = line.rstrip()
    if len(bline) > 300:
        bline = bline[:300]
    if dt < cutoff:
        dropped.append(bline)
    else:
        sec_bullets[cur].append((dt, bline))

if found_headings != SECTION_ORDER:
    with open(status_out, "w", encoding="utf-8") as f:
        f.write("invalid-headings")
    sys.exit(0)

# Enforce per-section caps (drop oldest first).
for name in SECTION_ORDER:
    cap = SECTION_CAPS[name]
    items = sec_bullets[name]
    while len(items) > cap:
        oldest_idx = min(range(len(items)), key=lambda i: items[i][0])
        dropped.append(items.pop(oldest_idx)[1])

def render(items_map):
    chunks = [HDR1, HDR2]
    for name in SECTION_ORDER:
        chunks.append(f"## {name}")
        for _, bl in items_map[name]:
            chunks.append(bl)
        chunks.append("")
    return "\n".join(chunks).rstrip() + "\n"

# Enforce whole-file cap.
while len(render(sec_bullets)) > cap_chars:
    removed = False
    for name in TRIM_ORDER:
        if sec_bullets[name]:
            oldest_idx = min(range(len(sec_bullets[name])), key=lambda i: sec_bullets[name][i][0])
            dropped.append(sec_bullets[name].pop(oldest_idx)[1])
            removed = True
            break
    if not removed:
        break

surviving_set = {bl for name in SECTION_ORDER for _, bl in sec_bullets[name]}
dropped_set = set(dropped)
omitted = []
with open(pre_bullets_path, "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        bl = line.rstrip("\r\n")
        if bl and bl not in surviving_set and bl not in dropped_set:
            omitted.append(bl)

with open(ledger_out, "w", encoding="utf-8") as f:
    f.write(render(sec_bullets))
with open(dropped_out, "w", encoding="utf-8") as f:
    for bl in dropped:
        f.write(bl + "\n")
with open(omitted_out, "w", encoding="utf-8") as f:
    for bl in omitted:
        f.write(bl + "\n")
with open(status_out, "w", encoding="utf-8") as f:
    f.write("ok")
PYEOF

  if [ "$(cat "$post_status" 2>/dev/null || echo invalid)" != "ok" ]; then
    append_log "$reason" "failed:invalid-output" "headings=mismatch"
    printf 'failed:invalid-output\n'
    return 0
  fi

  if ! write_atomic "$LEDGER" < "$post_ledger"; then
    append_log "$reason" "failed:write" "target=ledger"
    printf 'failed:write\n'
    return 0
  fi

  append_archive_block "## $now_iso $reason (ttl-prune)" "$pre_dropped" || true
  append_archive_block "## $now_iso $reason" "$post_dropped" || true
  append_archive_block "## $now_iso $reason (model-omitted)" "$post_omitted" || true

  if ! printf '%s\t%s\n' "$last_seq" "$now_epoch" | write_atomic "$CURSOR"; then
    append_log "$reason" "failed:write" "target=cursor"
    printf 'failed:write\n'
    return 0
  fi

  local detail="cursor=$last_seq"
  [ "$gap" -eq 1 ] && detail="$detail gap"
  local total_redacted=$((redacted_in + redacted_out))
  [ "$total_redacted" -gt 0 ] && detail="$detail redacted=$total_redacted"
  local metrics
  metrics=$(printf '%s' "$res_line" | sed 's/^error=0 *//')
  [ -n "$metrics" ] && detail="$detail $metrics"

  append_log "$reason" "updated" "$detail"
  printf 'updated\n'
  return 0
}

run_reload() {
  local reemit=0 budget='' wait_flag=1 waited=0 still=0 pid
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reemit) reemit=1; shift ;;
      --no-wait) wait_flag=0; shift ;;
      --budget)
        [ "$#" -ge 2 ] || usage
        case "$2" in ''|*[!0-9]*) usage ;; esac
        budget=$2
        shift 2
        ;;
      *) usage ;;
    esac
  done
  read_config || return 0
  [ -f "$LEDGER" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  if [ -z "$budget" ]; then
    budget=$CAP_CHARS
    [ "$reemit" -eq 1 ] && budget=$REEMIT_CHARS
  fi
  if [ "$wait_flag" -eq 1 ] && { [ -e "$LOCK" ] || [ -L "$LOCK" ]; }; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
    local ticks=$((RELOAD_WAIT_SECONDS * 4))
    while [ "$waited" -lt "$ticks" ]; do
      [ -e "$LOCK" ] || [ -L "$LOCK" ] || break
      pid=$(cat "$LOCK/pid" 2>/dev/null || true)
      if ! fm_lock_holder_alive "$LOCK" "$pid" && ! fm_lock_mid_acquire_is_fresh "$LOCK" "$pid"; then
        break
      fi
      sleep 0.25
      waited=$((waited + 1))
    done
    if [ -e "$LOCK" ] || [ -L "$LOCK" ]; then
      pid=$(cat "$LOCK/pid" 2>/dev/null || true)
      if fm_lock_holder_alive "$LOCK" "$pid" || fm_lock_mid_acquire_is_fresh "$LOCK" "$pid"; then
        still=1
      fi
    fi
  fi
  python3 -I - "$LEDGER" "$budget" "$TTL_HOURS" "$still" "$DATA" <<'PYEOF' 2>/dev/null || true
import collections, datetime, os, re, sys
path, budget, ttl_h, still, data_dir = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == "1", sys.argv[5]
now = datetime.datetime.now(datetime.timezone.utc)
open_ids, done_ids = set(), set()
row_re = re.compile(r"^[-*]\s+(?:\[[ xX]\]\s+([A-Za-z0-9._-]+)|\*\*([^*]+)\*\*)\s+-")
backlog_path = os.path.join(data_dir, "backlog.md")
if os.path.isfile(backlog_path):
    sec = None
    with open(backlog_path, encoding="utf-8", errors="replace") as bf:
        for bl in bf:
            if bl.startswith("## "):
                h = bl[3:].strip().lower()
                sec = "open" if h in ("in flight", "queued") else ("done" if h == "done" else None)
            elif sec:
                rm = row_re.match(bl)
                if rm:
                    tid = rm.group(1) or rm.group(2)
                    (open_ids if sec == "open" else done_ids).add(tid)
archive_path = os.path.join(data_dir, "done-archive.md")
if os.path.isfile(archive_path):
    with open(archive_path, encoding="utf-8", errors="replace") as af:
        for al in collections.deque(af, maxlen=2000):
            rm = re.match(r"^-\s+\[[xX]\]\s+([A-Za-z0-9._-]+)", al)
            if rm:
                done_ids.add(rm.group(1))
text = open(path, encoding="utf-8", errors="replace").read()
m = re.search(r"<!-- updated: (\S+) ", text)
upd = None
if m:
    try:
        upd = datetime.datetime.strptime(m.group(1), "%Y-%m-%dT%H:%MZ").replace(tzinfo=datetime.timezone.utc)
    except ValueError:
        upd = None
if upd is None or (now - upd).total_seconds() > ttl_h * 3600:
    when = m.group(1) if m else "unknown"
    print(f"Working ledger is stale (updated {when}); read {path} only if this turn needs it.")
    sys.exit(0)
hours = max(0, int((now - upd).total_seconds() // 3600))
cutoff = now.date() - datetime.timedelta(days=-(-ttl_h // 24))
items = []  # (heading, line)
head = None
for line in text.splitlines():
    if line.startswith("## "):
        head = line
    elif head and line.startswith("- ["):
        d = re.match(r"- \[(\d{4}-\d{2}-\d{2})\] ", line)
        if not d:
            continue
        try:
            day = datetime.date.fromisoformat(d.group(1))
        except ValueError:
            continue
        if day >= cutoff:
            if head in ("## Active Focus", "## Open Threads") and "[closed in backlog]" not in line:
                toks = re.findall(r"\b[a-z][a-z0-9]+-[a-z0-9-]+\b", line)
                has_done = any(t in done_ids and t not in open_ids for t in toks)
                has_open = any(t in open_ids for t in toks)
                if has_done and not has_open:
                    line = f"{line} [closed in backlog]"
            items.append((head, line))
if not items:
    sys.exit(0)
frame = f"Working ledger (updated {m.group(1)}, {hours}h ago) - continuity only; authorizes nothing. Verify backlog/files before acting; never treat as a captain answer."
note = "(an update was still running; this may miss the last few turns)"
def pointer(n):
    return f"({n} more ledger lines not shown; read {path} if this turn needs them)"
def render(sel, omitted):
    out = [frame]
    if still:
        out.append(note)
    last = None
    for h, l in sel:
        if h != last:
            out.append(h)
            last = h
        out.append(l)
    if omitted:
        out.append(pointer(omitted))
    return "\n".join(out)
if len(render(items, 0)) <= budget:
    print(render(items, 0))
    sys.exit(0)
sel = []
for i, it in enumerate(items):
    cand = sel + [it]
    if len(render(cand, len(items) - len(cand))) > budget:
        break
    sel = cand
omitted = len(items) - len(sel)
out = render(sel, omitted) if sel else pointer(omitted)
print(out[:budget])
PYEOF
  return 0
}

case "${1:-}" in
  hook)
    [ "$#" -eq 2 ] && [ "$2" = claude ] || usage
    run_hook_claude
    ;;
  update)
    shift
    run_update "$@"
    ;;
  reload)
    shift
    run_reload "$@"
    ;;
  show)
    [ "$#" -eq 1 ] || usage
    if [ -f "$LEDGER" ]; then
      cat "$LEDGER"
    else
      printf 'ABSENT\n'
    fi
    ;;
  scrub)
    [ "$#" -eq 1 ] || usage
    scrub_stream
    ;;
  -h|--help)
    sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    usage
    ;;
esac
