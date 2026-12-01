#!/usr/bin/env bash
# fm-token-rate-lib.sh - token-rate, progress, and repetition logging helper.
#
# Provides low-cost, log-only sampling for live tasks without wakes,
# escalations, interrupts, or process termination.

FM_TOKEN_RATE_PID=

fm_token_rate_interval() {  # <config-dir>
  local cfg_dir=$1 val=''
  if [ -n "${FM_TOKEN_RATE_INTERVAL:-}" ]; then
    case "$FM_TOKEN_RATE_INTERVAL" in
      ''|*[!0-9]*|0) ;;
      *) printf '%s\n' "$FM_TOKEN_RATE_INTERVAL"; return 0 ;;
    esac
  fi
  if [ -f "$cfg_dir/token-rate.json" ] && command -v jq >/dev/null 2>&1; then
    val=$(jq -r '.sample_interval_seconds // empty' "$cfg_dir/token-rate.json" 2>/dev/null || true)
    case "$val" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$val" -ge 10 ] 2>/dev/null && [ "$val" -le 86400 ] 2>/dev/null; then
          printf '%s\n' "$val"
          return 0
        fi
        ;;
    esac
  fi
  printf '%s\n' 300
}

fm_token_rate_tick() {  # <state-dir> <config-dir> [<script-dir>] [<timeout-seconds>]
  local state_dir=$1 cfg_dir=$2
  local sdir=${3:-${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}}
  local limit=${4:-15}
  local sampler="$sdir/fm-token-rate-sample.py"
  [ -f "$sampler" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  if command -v timeout >/dev/null 2>&1; then
    timeout "$limit" python3 "$sampler" --state-dir "$state_dir" --config-dir "$cfg_dir" >/dev/null 2>&1 || true
  else
    python3 "$sampler" --state-dir "$state_dir" --config-dir "$cfg_dir" >/dev/null 2>&1 || true
  fi
}

fm_token_rate_tick_detached() {  # <state-dir> <config-dir> [<script-dir>]
  local state_dir=$1 cfg_dir=$2
  local sdir=${3:-${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}}
  if [ -n "$FM_TOKEN_RATE_PID" ]; then
    if kill -0 "$FM_TOKEN_RATE_PID" 2>/dev/null; then
      return 0
    fi
    wait "$FM_TOKEN_RATE_PID" 2>/dev/null || true
    FM_TOKEN_RATE_PID=
  fi
  fm_token_rate_tick "$state_dir" "$cfg_dir" "$sdir" 300 </dev/null >/dev/null 2>&1 &
  FM_TOKEN_RATE_PID=$!
}
