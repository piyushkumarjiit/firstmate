#!/usr/bin/env bash
# Live driver: real bin/fm-deliver.sh, real sudo -n -u <pool user>, real GNU make,
# disposable git worktrees under a mktemp dir. no-mistakes and the builder steer
# command are recorder stubs (downstream boundaries of the gate).
set -u
REPO="$1"; POOL_USER="$2"
DELIVER="$REPO/bin/fm-deliver.sh"
ROOT=$(mktemp -d /tmp/fmgate-live.XXXXXX); chmod 755 "$ROOT"
echo "lab root: $ROOT  pool user: $POOL_USER  operator: $(id -un)"

mk_task() {  # <task> <builder> [record-user]
  local t="$1" b="$2" rec="${3-yes}" d="$ROOT/$1"
  mkdir -p "$d/state" "$d/data/$t" "$d/config" "$d/agy-state" "$d/bin"
  chmod 755 "$d"
  git -C "$d" init -q -b "fm/$t" wt 2>/dev/null || { mkdir -p "$d/wt"; git -C "$d/wt" init -q -b "fm/$t"; }
  git -C "$d/wt" config user.email t@example.com; git -C "$d/wt" config user.name T
  chmod 755 "$d/wt"
  printf 'endpoint_task_id=%s\nworktree=%s\nproject=%s\nbranch=fm/%s\nmode=local-only\nbuilder=%s\n' "$t" "$d/wt" "$d/wt" "$t" "$b" > "$d/state/$t.meta"
  printf '# Task\n## Captain'"'"'s intent\nlive gate check\n## Firstmate spec\nx\n' > "$d/data/$t/brief.md"
  printf '%s\n' "$POOL_USER" > "$d/pool.conf"
  [[ "$rec" == yes ]] && printf '%s\n' "$POOL_USER" > "$d/agy-state/task-$t.user"
  cat > "$d/bin/no-mistakes" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$d/nm-calls.log"
if [[ "\$1 \$2" == "axi run" ]]; then sha=\$(git -C "$d/wt" rev-parse HEAD); printf 'run:\n  id: "live"\n  outcome: passed\n  head_sha: "%s"\n' "\$sha"; fi
exit 0
EOF
  cat > "$d/bin/send" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$d/send-calls.log"
EOF
  chmod +x "$d/bin/no-mistakes" "$d/bin/send"
}
commit() { local d="$ROOT/$1"; git -C "$d/wt" add -A; git -C "$d/wt" commit -q -m "$2"; local s; s=$(git -C "$d/wt" rev-parse HEAD); echo "done [at=$(date +%s)]: committed $s" >> "$d/state/$1.status"; echo "$s"; }
deliver() {  # <task> <subcmd> [extra env...]
  local t="$1" sub="$2" d="$ROOT/$1"; shift 2
  env PATH="$d/bin:$PATH" FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/data" \
    FM_CONFIG_OVERRIDE="$d/config" POOL_CONF="$d/pool.conf" FM_AGY_STATE_DIR="$d/agy-state" \
    FM_MAIN_USER="$(id -un)" FM_DELIVER_FOREGROUND=1 FM_DELIVER_AUTOSTART=off \
    FM_DELIVER_SEND="$d/bin/send" FM_DELIVER_CONTROL=/nonexistent "$@" "$DELIVER" "$t" "$sub"
}
show() { echo "--- $1"; cat "$2" 2>/dev/null || echo "(absent)"; }

# Project with both check-format and lint targets, mirroring arch-indexer's rules:
# check-format: no trailing whitespace; lint: no line over 100 chars. whoami.log proves identity.
write_makefile() { mkdir -p "$ROOT/$1/who"; chmod 777 "$ROOT/$1/who"; cat > "$ROOT/$1/wt/Makefile" <<'EOF'
.PHONY: check-format lint
check-format:
	@id -un > ../who/whoami.log 2>/dev/null || true
	@if grep -nE '[[:space:]]+$$' src.py; then echo "check-format: trailing whitespace"; exit 1; fi
lint:
	@if awk 'length > 100 {printf "src.py:%d: E501 line too long (%d > 100)\n", NR, length; bad=1} END {exit bad}' src.py; then :; else exit 1; fi
EOF
}

echo; echo "===== S1/S2/S3: unformatted + over-100-char commit -> gate fails, builder steered, done refused; fix -> proceeds"
T=s1; mk_task $T pool; write_makefile $T
printf 'x = 1   \ny = "%s"\n' "$(printf 'a%.0s' $(seq 1 120))" > "$ROOT/$T/wt/src.py"
SHA1=$(commit $T "bad code"); echo "bad head $SHA1"
deliver $T run; echo "run rc=$?"
show "nm-calls.log (must be absent)" "$ROOT/$T/nm-calls.log"
show "send-calls.log (builder steer)" "$ROOT/$T/send-calls.log"
echo "--- last status:"; tail -n 1 "$ROOT/$T/state/$T.status"
show "format-gate-failed marker" "$ROOT/$T/data/$T/format-gate-failed"
echo "--- check ran as:"; cat "$ROOT/$T/who/whoami.log" 2>/dev/null
echo "--- drive.log gate lines:"; grep -n 'format/lint\|E501\|trailing' "$ROOT/$T/data/$T/drive.log"
echo "S2: builder re-reports done on same head"
echo "done [at=$(date +%s)]: committed $SHA1" >> "$ROOT/$T/state/$T.status"
deliver $T ready; echo "ready rc=$? (expect 1)"
deliver $T run; echo "run rc=$? (expect 1, refusal)"
deliver $T run FM_DELIVER_RETRY=1 >/dev/null 2>&1; echo "RETRY=1 run rc=$? (expect 1: re-ran, still fails)"
echo "send-calls after retry: $(wc -l < "$ROOT/$T/send-calls.log")  (expect 2: re-steered)"
[ -e "$ROOT/$T/nm-calls.log" ] && echo "UNEXPECTED: no-mistakes started" || echo "no-mistakes still not started"
echo "S3: builder fixes and recommits"
printf 'x = 1\ny = "short"\n' > "$ROOT/$T/wt/src.py"
SHA2=$(commit $T "fix fmt"); echo "fixed head $SHA2"
deliver $T ready; echo "ready rc=$? (expect 0)"
deliver $T run; echo "run rc=$? (expect 0)"
show "nm-calls.log (must contain axi run)" "$ROOT/$T/nm-calls.log"
echo "--- drive.log gate lines:"; grep -n 'format/lint gate' "$ROOT/$T/data/$T/drive.log"

echo; echo "===== S4: check that passes but autofixes (dirties tree) is a gate failure"
T=s4; mk_task $T pool; chmod 777 "$ROOT/$T/wt"
cat > "$ROOT/$T/wt/Makefile" <<'EOF'
.PHONY: lint
lint:
	@echo "lint --fix: rewrote src.py"; echo fixed > autofix.out
EOF
echo 'x=1' > "$ROOT/$T/wt/src.py"; SHA=$(commit $T "autofixing lint")
deliver $T run; echo "run rc=$? (expect 1)"
show "nm-calls.log (must be absent)" "$ROOT/$T/nm-calls.log"
echo "--- autofix.out owner:"; stat -c '%U %n' "$ROOT/$T/wt/autofix.out"
echo "--- last status:"; tail -n 1 "$ROOT/$T/state/$T.status"
show "send-calls.log" "$ROOT/$T/send-calls.log"

echo; echo "===== S5: no pool-user record -> skip, nothing runs as operator, proceeds"
T=s5; mk_task $T pool no; write_makefile $T
printf 'x = 1   \n' > "$ROOT/$T/wt/src.py"; SHA=$(commit $T "bad")
deliver $T run; echo "run rc=$? (expect 0)"
[ -e "$ROOT/$T/who/whoami.log" ] && echo "UNEXPECTED: check ran" || echo "check did not run"
grep -n 'format/lint gate' "$ROOT/$T/data/$T/drive.log"
show "nm-calls.log" "$ROOT/$T/nm-calls.log"

echo; echo "===== S6: non-pool builder -> no gate"
T=s6; mk_task $T claude; write_makefile $T
printf 'x = 1   \n' > "$ROOT/$T/wt/src.py"; SHA=$(commit $T "bad")
deliver $T run; echo "run rc=$? (expect 0)"
[ -e "$ROOT/$T/who/whoami.log" ] && echo "UNEXPECTED: check ran" || echo "check did not run"
grep -c 'format/lint gate' "$ROOT/$T/data/$T/drive.log" || true
show "nm-calls.log" "$ROOT/$T/nm-calls.log"

echo; echo "===== S7: forged record naming the operator -> refused, nothing runs as operator"
T=s7; mk_task $T pool; write_makefile $T; id -un > "$ROOT/$T/agy-state/task-$T.user"; id -un >> "$ROOT/$T/pool.conf"
printf 'x = 1   \n' > "$ROOT/$T/wt/src.py"; SHA=$(commit $T "bad")
deliver $T run; echo "run rc=$?"
[ -e "$ROOT/$T/who/whoami.log" ] && { echo "UNEXPECTED: check ran as $(cat "$ROOT/$T/who/whoami.log")"; } || echo "check did not run"
grep -n 'format/lint gate' "$ROOT/$T/data/$T/drive.log"

rm -rf "$ROOT"
echo; echo "lab removed: $( [ -e "$ROOT" ] && echo NO || echo yes)"
