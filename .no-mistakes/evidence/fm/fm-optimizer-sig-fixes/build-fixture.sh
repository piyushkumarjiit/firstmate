#!/usr/bin/env bash
# Builds a disposable FM_HOME resembling the 2026-12-10 report: mool parks with SC002 diff-cap (ask-user)
# + FG008 doc-coverage info row (no-op), approved by firstmate; plus 8m0s wait-elapsed returns and one real error.
set -eu
h=$1; mkdir -p "$h/data" "$h/state" "$h/config"
i=0
for size in 669 1204 712 845; do
  i=$((i+1)); t=mool$i; mkdir -p "$h/data/$t"
  printf 'project=/tmp/repos/mool\n' > "$h/state/$t.meta"
  cat > "$h/data/$t/drive.log" <<LOG
[fm-deliver] Running run in /tmp/wt$t: no-mistakes axi run
error: wait of 8m0s elapsed while driving the run
[fm-deliver] Run still in progress; reattaching (1/15)
error: wait of 8m0s elapsed while driving the run
  findings[2]{id,severity,file,action,description}:
    SC002-cap,warning,"",ask-user,"Diff size of $size lines exceeds cap of 600 lines. Top files by changed lines: src/f$i.py ($((size-100))), tests/t$i.py (100)."
    FG008-doc-coverage,info,"",no-op,Gate 'doc-coverage' not configured at base (section absent)
[fm-deliver] Parked at gate 'lint', appended needs-decision to state/$t.status
[fm-deliver] Running respond in /tmp/wt$t: no-mistakes axi respond --step lint --action approve
[fm-deliver] Resolved gate 'gate-lint': firstmate responded approve
LOG
done
# adversarial: genuine errors must still be counted (incl. a non-matching 'wait' error)
for j in 1 2 3; do t=arch$j; mkdir -p "$h/data/$t"; printf 'project=/tmp/repos/arch-indexer\n' > "$h/state/$t.meta"
cat > "$h/data/$t/drive.log" <<LOG
error: wait of 45s elapsed while driving the run
error: wait failed: connection refused
error: daemon exited with exit code $j
LOG
done
