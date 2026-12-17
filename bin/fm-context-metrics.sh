#!/usr/bin/env bash
# fm-context-metrics.sh - read-only primary-context metrics for one home.
#
# Usage: fm-context-metrics.sh [--home DIR] [--hours N] [--json]
#                              [--transcripts DIR] [--state DIR] [--host-log FILE]
#                              [--watch-log FILE] [--now EPOCH]
#                              [--decision-wait-threshold SECS]
#
# Never writes anything: it reads the home's primary Claude transcripts
# (~/.claude/projects/<home slug>/*.jsonl, sidechains skipped), state/*.status,
# state/*.meta, state/.supervision-host.log, and state/.watch-cycle-exits.log,
# and prints a report. --home
# defaults to $FM_HOME, else the repository this script lives in. --hours is the
# measurement window (default 72, the baseline length); --now pins the clock.
#
# Reported metrics (the tool-output classifier's rules are frozen under
# classifier_version; any other metric-definition change bumps metrics_version;
# both are printed in the report header):
#   - tool-output share by category: every tool_result is attributed to the
#     tool_use that produced it. Bash commands match first-hit rules, in order:
#     fleet script (bin/fm-, fm-*.sh, -axi, no-mistakes, herdr, tmux) is
#     script_output, even inside a compound command; otherwise a read tool
#     (cat sed grep rg tail head find awk ls wc less jq) aimed at a transcript
#     path, projects/, data/ or state/config/ is bash_{transcripts,projects,data,
#     state_config}_read; anything else is other_bash. The Read tool is split the
#     same way (read_*). All other tools are other_tool.
#   - context tokens per assistant turn (median, p90) from message usage.
#   - compactions per 24h: compact_boundary events in the window, scaled.
#   - lost overnight run: an unwatched stretch longer than 30 minutes (from
#     merged [started_at, ended_at] intervals in state/.watch-cycle-exits.log
#     when present, else host-log start/take-over events) that overlaps live
#     task time by more than 30 minutes. A task is live from its first status
#     line to its done/failed line (or until now while its meta record exists).
#   - missed escalation: a host-log `handled` close under posture=standin. While
#     state/.standin exists every actionable close must be a main-only
#     `pass-through standin` line (docs/supervision-host.md), so a host-handled
#     close in that posture means an escalation the host kept instead of main.
#   - decision waits: episodes come from status_decision_episodes (the shared
#     fold); captain-hold-* keys are excluded; a wait over
#     --decision-wait-threshold seconds (default 1800) is listed.
set -euo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
ARGS=("$@")
HOME_DIR=${FM_HOME:-$(cd "$SELF_DIR/.." && pwd -P)}
STATE_DIR=""
i=0
while [ "$i" -lt "${#ARGS[@]}" ]; do
  case "${ARGS[$i]}" in
    -h|--help) sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
    --home) HOME_DIR=${ARGS[$((i + 1))]:-}; unset 'ARGS[i]' 'ARGS[i+1]'; i=$((i + 2)) ;;
    --state) STATE_DIR=${ARGS[$((i + 1))]:-}; i=$((i + 2)) ;;
    *) i=$((i + 1)) ;;
  esac
done
STATE_DIR=${STATE_DIR:-$HOME_DIR/state}
[ -n "$HOME_DIR" ] || { echo "fm-context-metrics: --home needs a directory" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "fm-context-metrics: python3 is required" >&2; exit 2; }

emit_episodes() {
  ( set +eu
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SELF_DIR/fm-classify-lib.sh" || exit 0
    exclude=$(status_scan_parent_channel_exclude "$STATE_DIR")
    for f in "$STATE_DIR"/*.status; do
      [ -e "$f" ] || continue
      [ "$f" = "$exclude" ] && continue
      task=${f##*/}; task=${task%.status}
      status_decision_episodes "$f" | while IFS= read -r row || [ -n "$row" ]; do
        [ -n "$row" ] && printf '%s\t%s\n' "$task" "$row"
      done
    done ) || true
}
if [ -r "$SELF_DIR/fm-classify-lib.sh" ]; then
  emit_episodes | python3 -I "$SELF_DIR/fm-context-metrics.py" --home "$HOME_DIR" \
    --decision-episodes - ${ARGS[@]+"${ARGS[@]}"}
  exit $?
fi
exec python3 -I "$SELF_DIR/fm-context-metrics.py" --home "$HOME_DIR" ${ARGS[@]+"${ARGS[@]}"}
