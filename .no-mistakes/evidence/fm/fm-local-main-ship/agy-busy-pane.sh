#!/usr/bin/env bash
# Render agy-style screens in real tmux panes on a private socket, then classify
# them through the product's pane-capture path (fm_busy_classify fed the real
# tmux capture-pane text of each pane) and the delivery guard on the captured
# pane text (fm_busy_lines_match agy).
set -u
BIN=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-agybusy.XXXXXX"); mkdir -p "$LAB/tmux" "$LAB/state" "$LAB/s"
export TMUX_TMPDIR="$LAB/tmux"; unset TMUX
T() { tmux -L fm-lab "$@"; }
rule=$(printf '─%.0s' $(seq 1 76))
printf '>\n%s\n  ● [22:20:14] ( cd /path/arch-indexer && .venv/bin/pytest -q -n 4 ) running\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium · 1 task(s) · /tasks\n' "$rule" "$rule" > "$LAB/s/bg-running"
printf '>\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium · 2 task(s) · /tasks\n' "$rule" > "$LAB/s/footer-only"
printf '  ● [22:20:14] pytest running\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium\n' "$rule" > "$LAB/s/row-only"
printf '>\n%s\n? for shortcuts                                    Gemini 4 Hydrogen · high\n' "$rule" > "$LAB/s/idle"
printf '>\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium · 0 task(s) · /tasks\n' "$rule" > "$LAB/s/zero-tasks"
printf '  ● [22:20:14] pytest completed\n  ● [22:20:15] pytest failed\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium\n' "$rule" > "$LAB/s/finished"
printf 'worker said: the tests are running now\n%s\n? for shortcuts      Gemini 4 Hydrogen · medium\n' "$rule" > "$LAB/s/echo-running-word"
printf '>\n%s\nesc to cancel                                    Gemini 4 Hydrogen · high\n' "$rule" > "$LAB/s/turn-running"
T new-session -d -s lab -n init -x 120 -y 40 'sleep 600'
for f in "$LAB"/s/*; do n=${f##*/}; T new-window -d -t lab -n "$n" "cat '$f'; sleep 600"; done
sleep 1
# shellcheck source=/dev/null
. "$BIN/fm-backend.sh" 2>/dev/null; . "$BIN/fm-composer-lib.sh"; . "$BIN/fm-busy-lib.sh"
printf '%-20s %-24s %s\n' SCREEN CLASSIFY DELIVERY-GUARD
for f in "$LAB"/s/*; do n=${f##*/}
  cap=$(T capture-pane -p -t "lab:$n")
  cls=$(fm_busy_classify tmux "lab:$n" agy "agy-$n" "$LAB/state" "$cap")
  printf '%s' "$cap" | fm_busy_lines_match agy && g=busy || g=not-busy
  printf '%-20s %-24s %s\n' "$n" "$cls" "$g"
done
echo "--- harness scoping on the bg-running pane:"
for h in grok kimi; do printf '%s' "$(T capture-pane -p -t lab:bg-running)" | fm_busy_lines_match $h && echo "$h: busy (WRONG)" || echo "$h: not-busy"; done
T kill-server; rm -rf "$LAB"
