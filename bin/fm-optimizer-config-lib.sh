# shellcheck shell=bash
# Home-local recurring-failure optimizer configuration loader and validator.
# Usage: . bin/fm-optimizer-config-lib.sh
#
# Resolves $FM_CONFIG_OVERRIDE/optimizer.json (else $FM_HOME/config/optimizer.json),
# applies defaults when absent (default off), and fails closed on malformed JSON,
# unknown keys, or invalid field types/bounds.
#
# Public functions:
#   fm_optimizer_config_path [config_dir]
#   fm_optimizer_config_load [config_dir]
#   fm_optimizer_config_is_enabled
#   fm_optimizer_config_get <key>
#   fm_optimizer_config_digest_flags  # emits fm-optimizer-digest.sh's own CLI flags
#
# Populated variables after fm_optimizer_config_load:
#   FM_OPTIMIZER_CONFIG_PATH, FM_OPTIMIZER_CONFIG_PRESENT, FM_OPTIMIZER_CONFIG_ERROR,
#   FM_OPTIMIZER_ENABLED, FM_OPTIMIZER_CADENCE, FM_OPTIMIZER_CADENCE_SECONDS,
#   FM_OPTIMIZER_LOOKBACK_DAYS, FM_OPTIMIZER_MAX_PROPOSALS,
#   FM_OPTIMIZER_MIN_OCCURRENCES, FM_OPTIMIZER_MIN_MANUAL_APPROVALS,
#   FM_OPTIMIZER_MIN_FAILED_MINUTES, FM_OPTIMIZER_DISPATCH_HINT,
#   FM_OPTIMIZER_SRC_DRIVE_LOGS, FM_OPTIMIZER_SRC_PIPELINE_SPEND,
#   FM_OPTIMIZER_SRC_NO_MISTAKES_DB, FM_OPTIMIZER_SRC_FLEET_LEDGER,
#   FM_OPTIMIZER_DIGEST_FLAGS (array populated by fm_optimizer_config_digest_flags).

_fm_optimizer_config_reset() {
  FM_OPTIMIZER_CONFIG_PATH=""
  FM_OPTIMIZER_CONFIG_PRESENT="false"
  FM_OPTIMIZER_CONFIG_ERROR=""
  FM_OPTIMIZER_ENABLED="false"
  FM_OPTIMIZER_CADENCE="weekly"
  FM_OPTIMIZER_CADENCE_SECONDS="604800"
  FM_OPTIMIZER_LOOKBACK_DAYS="7"
  FM_OPTIMIZER_MAX_PROPOSALS="5"
  FM_OPTIMIZER_MIN_OCCURRENCES="3"
  FM_OPTIMIZER_MIN_MANUAL_APPROVALS="2"
  FM_OPTIMIZER_MIN_FAILED_MINUTES="60"
  FM_OPTIMIZER_DISPATCH_HINT=""
  FM_OPTIMIZER_SRC_DRIVE_LOGS="true"
  FM_OPTIMIZER_SRC_PIPELINE_SPEND="true"
  FM_OPTIMIZER_SRC_NO_MISTAKES_DB="true"
  FM_OPTIMIZER_SRC_FLEET_LEDGER="true"
  FM_OPTIMIZER_DIGEST_FLAGS=()
}
_fm_optimizer_config_reset

_fm_optimizer_config_fail() {
  FM_OPTIMIZER_CONFIG_ERROR="OPTIMIZER: invalid config/optimizer.json - $1"
  printf '%s\n' "$FM_OPTIMIZER_CONFIG_ERROR" >&2
  return 1
}

_fm_optimizer_config_resolve_path() {
  local config_dir="${1:-}"
  if [ -n "$config_dir" ]; then
    FM_OPTIMIZER_CONFIG_PATH="${config_dir%/}/optimizer.json"
  elif [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    FM_OPTIMIZER_CONFIG_PATH="${FM_CONFIG_OVERRIDE%/}/optimizer.json"
  elif [ -n "${FM_HOME:-}" ]; then
    FM_OPTIMIZER_CONFIG_PATH="${FM_HOME%/}/config/optimizer.json"
  else
    _fm_optimizer_config_fail "FM_CONFIG_OVERRIDE or FM_HOME must be set"
  fi
}

fm_optimizer_config_path() {
  local FM_OPTIMIZER_CONFIG_PATH FM_OPTIMIZER_CONFIG_ERROR
  _fm_optimizer_config_resolve_path "${1:-}" || return 1
  printf '%s\n' "$FM_OPTIMIZER_CONFIG_PATH"
}

fm_optimizer_config_load() {
  local config_dir="${1:-}" path parsed rc
  _fm_optimizer_config_reset
  _fm_optimizer_config_resolve_path "$config_dir" || return 1
  path="$FM_OPTIMIZER_CONFIG_PATH"

  if [ -L "$path" ]; then _fm_optimizer_config_fail "file must not be a symlink"; return 1; fi
  [ -e "$path" ] || return 0
  if [ ! -f "$path" ]; then _fm_optimizer_config_fail "path is not a regular file"; return 1; fi
  if [ ! -r "$path" ]; then _fm_optimizer_config_fail "file is not readable"; return 1; fi

  FM_OPTIMIZER_CONFIG_PRESENT="true"
  parsed=$(python3 - "$path" 2>&1 <<'PY'
import json, math, sys

def fail(msg):
    sys.stdout.write(f"OPTIMIZER: invalid config/optimizer.json - {msg}\n")
    sys.exit(1)

def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)

try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    fail(f"malformed JSON ({exc})")

if not isinstance(data, dict):
    fail("top-level value must be a JSON object")
unknown_top = sorted(set(data.keys()) - {"enabled", "cadence", "lookback_days", "max_proposals", "thresholds", "dispatch_hint", "sources"})
if unknown_top:
    fail(f"unknown top-level key(s): {', '.join(unknown_top)}")

if "enabled" not in data:
    fail("missing required boolean field 'enabled'")
if not isinstance(data["enabled"], bool):
    fail("field 'enabled' must be a boolean")
enabled = data["enabled"]

cadence = data.get("cadence", "weekly")
if not isinstance(cadence, str) or cadence not in ("weekly", "monthly"):
    fail("field 'cadence' must be 'weekly' or 'monthly'")
cadence_seconds = 604800 if cadence == "weekly" else 2592000

lookback_days = data.get("lookback_days", 7 if cadence == "weekly" else 30)
if not is_int(lookback_days) or not (1 <= lookback_days <= 365):
    fail("field 'lookback_days' must be an integer between 1 and 365")

max_proposals = data.get("max_proposals", 5)
if not is_int(max_proposals) or not (1 <= max_proposals <= 5):
    fail("field 'max_proposals' must be an integer between 1 and 5")

thresholds = data.get("thresholds", {})
if not isinstance(thresholds, dict):
    fail("field 'thresholds' must be a JSON object")
unknown_thresh = sorted(set(thresholds.keys()) - {"min_occurrences", "min_manual_approvals", "min_failed_minutes"})
if unknown_thresh:
    fail(f"unknown thresholds key(s): {', '.join(unknown_thresh)}")

min_occ = thresholds.get("min_occurrences", 3)
if not is_int(min_occ) or min_occ < 1:
    fail("field 'thresholds.min_occurrences' must be an integer >= 1")
min_app = thresholds.get("min_manual_approvals", 2)
if not is_int(min_app) or min_app < 1:
    fail("field 'thresholds.min_manual_approvals' must be an integer >= 1")
min_mins = thresholds.get("min_failed_minutes", 60)
if isinstance(min_mins, bool) or not isinstance(min_mins, (int, float)) or not math.isfinite(min_mins) or min_mins < 1:
    fail("field 'thresholds.min_failed_minutes' must be a number >= 1")
if isinstance(min_mins, float) and min_mins.is_integer():
    min_mins = int(min_mins)

dispatch_hint = data.get("dispatch_hint", None)
if dispatch_hint is None:
    hint_out = ""
else:
    if not isinstance(dispatch_hint, str) or len(dispatch_hint.strip()) == 0 or len(dispatch_hint) > 200 or any(ord(c) < 32 for c in dispatch_hint):
        fail("field 'dispatch_hint' must be null or a single-line non-empty string <= 200 chars")
    hint_out = dispatch_hint

sources = data.get("sources", {})
if not isinstance(sources, dict):
    fail("field 'sources' must be a JSON object")
src_keys = ("drive_logs", "pipeline_spend", "no_mistakes_db", "fleet_ledger")
unknown_src = sorted(set(sources.keys()) - set(src_keys))
if unknown_src:
    fail(f"unknown sources key(s): {', '.join(unknown_src)}")
src_vals = {}
for k in src_keys:
    v = sources.get(k, True)
    if not isinstance(v, bool):
        fail(f"field 'sources.{k}' must be a boolean")
    src_vals[k] = "true" if v else "false"

for val in ("true" if enabled else "false", cadence, str(cadence_seconds), str(lookback_days), str(max_proposals),
            str(min_occ), str(min_app), str(min_mins),
            src_vals["drive_logs"], src_vals["pipeline_spend"], src_vals["no_mistakes_db"], src_vals["fleet_ledger"], hint_out):
    print(val)
PY
  )
  rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$parsed" in
      "OPTIMIZER: invalid config/optimizer.json - "*)
        FM_OPTIMIZER_CONFIG_ERROR="${parsed%%$'\n'*}"
        printf '%s\n' "$FM_OPTIMIZER_CONFIG_ERROR" >&2
        ;;
      *)
        _fm_optimizer_config_fail "${parsed%%$'\n'*}" || true
        ;;
    esac
    return 1
  fi

  {
    IFS= read -r FM_OPTIMIZER_ENABLED
    IFS= read -r FM_OPTIMIZER_CADENCE
    IFS= read -r FM_OPTIMIZER_CADENCE_SECONDS
    IFS= read -r FM_OPTIMIZER_LOOKBACK_DAYS
    IFS= read -r FM_OPTIMIZER_MAX_PROPOSALS
    IFS= read -r FM_OPTIMIZER_MIN_OCCURRENCES
    IFS= read -r FM_OPTIMIZER_MIN_MANUAL_APPROVALS
    IFS= read -r FM_OPTIMIZER_MIN_FAILED_MINUTES
    IFS= read -r FM_OPTIMIZER_SRC_DRIVE_LOGS
    IFS= read -r FM_OPTIMIZER_SRC_PIPELINE_SPEND
    IFS= read -r FM_OPTIMIZER_SRC_NO_MISTAKES_DB
    IFS= read -r FM_OPTIMIZER_SRC_FLEET_LEDGER
    IFS= read -r FM_OPTIMIZER_DISPATCH_HINT || true
  } <<<"$parsed"
}

fm_optimizer_config_is_enabled() {
  [ "${FM_OPTIMIZER_ENABLED:-false}" = "true" ]
}

fm_optimizer_config_get() {
  case "${1:-}" in
    config_path) printf '%s\n' "$FM_OPTIMIZER_CONFIG_PATH" ;;
    config_present) printf '%s\n' "$FM_OPTIMIZER_CONFIG_PRESENT" ;;
    enabled) printf '%s\n' "$FM_OPTIMIZER_ENABLED" ;;
    cadence) printf '%s\n' "$FM_OPTIMIZER_CADENCE" ;;
    cadence_seconds) printf '%s\n' "$FM_OPTIMIZER_CADENCE_SECONDS" ;;
    lookback_days) printf '%s\n' "$FM_OPTIMIZER_LOOKBACK_DAYS" ;;
    max_proposals) printf '%s\n' "$FM_OPTIMIZER_MAX_PROPOSALS" ;;
    min_occurrences) printf '%s\n' "$FM_OPTIMIZER_MIN_OCCURRENCES" ;;
    min_manual_approvals) printf '%s\n' "$FM_OPTIMIZER_MIN_MANUAL_APPROVALS" ;;
    min_failed_minutes) printf '%s\n' "$FM_OPTIMIZER_MIN_FAILED_MINUTES" ;;
    dispatch_hint) printf '%s\n' "$FM_OPTIMIZER_DISPATCH_HINT" ;;
    sources.drive_logs) printf '%s\n' "$FM_OPTIMIZER_SRC_DRIVE_LOGS" ;;
    sources.pipeline_spend) printf '%s\n' "$FM_OPTIMIZER_SRC_PIPELINE_SPEND" ;;
    sources.no_mistakes_db) printf '%s\n' "$FM_OPTIMIZER_SRC_NO_MISTAKES_DB" ;;
    sources.fleet_ledger) printf '%s\n' "$FM_OPTIMIZER_SRC_FLEET_LEDGER" ;;
    *) return 1 ;;
  esac
}

fm_optimizer_config_digest_flags() {
  FM_OPTIMIZER_DIGEST_FLAGS=(
    --days "$FM_OPTIMIZER_LOOKBACK_DAYS"
    --max-proposals "$FM_OPTIMIZER_MAX_PROPOSALS"
    --min-occurrences "$FM_OPTIMIZER_MIN_OCCURRENCES"
    --min-manual-approvals "$FM_OPTIMIZER_MIN_MANUAL_APPROVALS"
    --min-failed-minutes "$FM_OPTIMIZER_MIN_FAILED_MINUTES"
  )
  [ "$FM_OPTIMIZER_SRC_DRIVE_LOGS" = "true" ] && FM_OPTIMIZER_DIGEST_FLAGS+=(--drive-logs) || FM_OPTIMIZER_DIGEST_FLAGS+=(--no-drive-logs)
  [ "$FM_OPTIMIZER_SRC_PIPELINE_SPEND" = "true" ] && FM_OPTIMIZER_DIGEST_FLAGS+=(--pipeline-spend) || FM_OPTIMIZER_DIGEST_FLAGS+=(--no-pipeline-spend)
  [ "$FM_OPTIMIZER_SRC_NO_MISTAKES_DB" = "true" ] && FM_OPTIMIZER_DIGEST_FLAGS+=(--no-mistakes-db) || FM_OPTIMIZER_DIGEST_FLAGS+=(--no-no-mistakes-db)
  [ "$FM_OPTIMIZER_SRC_FLEET_LEDGER" = "true" ] && FM_OPTIMIZER_DIGEST_FLAGS+=(--fleet-ledger) || FM_OPTIMIZER_DIGEST_FLAGS+=(--no-fleet-ledger)
  printf '%s\n' "${FM_OPTIMIZER_DIGEST_FLAGS[@]}"
}
