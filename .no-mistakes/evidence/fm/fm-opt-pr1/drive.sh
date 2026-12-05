#!/usr/bin/env bash
# Live driver: sources the real lib from the worktree against a disposable lab FM_HOME.
set -u
REPO="$1"; LAB="$2"
. "$REPO/bin/fm-optimizer-config-lib.sh"
show(){ echo "  rc=$1 present=$FM_OPTIMIZER_CONFIG_PRESENT enabled=$FM_OPTIMIZER_ENABLED cadence=$FM_OPTIMIZER_CADENCE secs=$FM_OPTIMIZER_CADENCE_SECONDS lookback=$FM_OPTIMIZER_LOOKBACK_DAYS max=$FM_OPTIMIZER_MAX_PROPOSALS occ=$FM_OPTIMIZER_MIN_OCCURRENCES appr=$FM_OPTIMIZER_MIN_MANUAL_APPROVALS mins=$FM_OPTIMIZER_MIN_FAILED_MINUTES hint='$FM_OPTIMIZER_DISPATCH_HINT' src=$FM_OPTIMIZER_SRC_DRIVE_LOGS/$FM_OPTIMIZER_SRC_PIPELINE_SPEND/$FM_OPTIMIZER_SRC_NO_MISTAKES_DB/$FM_OPTIMIZER_SRC_FLEET_LEDGER err='$FM_OPTIMIZER_CONFIG_ERROR'"; }
export FM_HOME="$LAB"; unset FM_CONFIG_OVERRIDE
CFG="$LAB/config/optimizer.json"; rm -f "$CFG"
echo "== S1 absent config -> default off"; fm_optimizer_config_load; show $?
echo "== S2 copy docs example verbatim -> loads, still off"; cp "$REPO/docs/examples/optimizer.json" "$CFG"; fm_optimizer_config_load; show $?
echo "== S3 opt in: example with enabled=true"; python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));d["enabled"]=True;json.dump(d,open(sys.argv[1],"w"))' "$CFG"; fm_optimizer_config_load; r=$?; show $r; fm_optimizer_config_is_enabled && echo "  is_enabled: yes"
echo "  digest flags:"; fm_optimizer_config_digest_flags | paste -sd' '
echo "  get cadence_seconds=$(fm_optimizer_config_get cadence_seconds) get sources.fleet_ledger=$(fm_optimizer_config_get sources.fleet_ledger)"; fm_optimizer_config_get bogus; echo "  get bogus rc=$?"
echo "== S4 minimal monthly config -> lookback defaults to 30, 2592000s"; echo '{"enabled":true,"cadence":"monthly"}' > "$CFG"; fm_optimizer_config_load; show $?
echo "== S5 FM_CONFIG_OVERRIDE precedence over FM_HOME"; OV="$LAB/override"; mkdir -p "$OV"; echo '{"enabled":true,"cadence":"weekly","max_proposals":2}' > "$OV/optimizer.json"
FM_CONFIG_OVERRIDE="$OV" fm_optimizer_config_load; show $?; echo "  path=$FM_OPTIMIZER_CONFIG_PATH"; echo "  fm_optimizer_config_path=$(FM_CONFIG_OVERRIDE=$OV fm_optimizer_config_path)"
echo "== S6 adversarial inputs (each must fail closed, enabled=false)"
bad(){ printf '%s' "$2" > "$CFG"; fm_optimizer_config_load 2>/tmp/.optstderr.$$; r=$?; echo "  [$1] rc=$r enabled=$FM_OPTIMIZER_ENABLED stderr=$(cat /tmp/.optstderr.$$)"; }
bad malformed '{"enabled": true,'
bad toplevel-array '[]'
bad missing-enabled '{"cadence":"weekly"}'
bad enabled-string '{"enabled":"true"}'
bad unknown-top-key '{"enabled":true,"typo":1}'
bad model-pin-key '{"enabled":true,"model":"claude-opus-5-5"}'
bad harness-pin-key '{"enabled":true,"harness":"claude"}'
bad cadence-daily '{"enabled":true,"cadence":"daily"}'
bad lookback-0 '{"enabled":true,"lookback_days":0}'
bad lookback-366 '{"enabled":true,"lookback_days":366}'
bad lookback-bool '{"enabled":true,"lookback_days":true}'
bad lookback-float '{"enabled":true,"lookback_days":7.0}'
bad max-proposals-6 '{"enabled":true,"max_proposals":6}'
bad thresholds-unknown '{"enabled":true,"thresholds":{"min_occurrence":3}}'
bad min-occ-0 '{"enabled":true,"thresholds":{"min_occurrences":0}}'
bad min-mins-nan '{"enabled":true,"thresholds":{"min_failed_minutes":NaN}}'
bad min-mins-0.5 '{"enabled":true,"thresholds":{"min_failed_minutes":0.5}}'
bad hint-newline '{"enabled":true,"dispatch_hint":"a\nb"}'
bad hint-blank '{"enabled":true,"dispatch_hint":"   "}'
bad hint-201 "{\"enabled\":true,\"dispatch_hint\":\"$(printf 'x%.0s' $(seq 201))\"}"
bad sources-unknown '{"enabled":true,"sources":{"slack":true}}'
bad sources-string '{"enabled":true,"sources":{"drive_logs":"yes"}}'
rm -f "$CFG"; echo '{"enabled":true}' > "$LAB/real.json"; ln -s "$LAB/real.json" "$CFG"; fm_optimizer_config_load 2>/dev/null; echo "  [symlink] rc=$? enabled=$FM_OPTIMIZER_ENABLED err=$FM_OPTIMIZER_CONFIG_ERROR"; rm -f "$CFG"
mkdir "$CFG"; fm_optimizer_config_load 2>/dev/null; echo "  [directory] rc=$? enabled=$FM_OPTIMIZER_ENABLED err=$FM_OPTIMIZER_CONFIG_ERROR"; rmdir "$CFG"
echo "== S7 accepted edge values"
printf '%s' '{"enabled":true,"thresholds":{"min_failed_minutes":2.5},"dispatch_hint":null,"sources":{"no_mistakes_db":false}}' > "$CFG"; fm_optimizer_config_load; show $?
echo "== S8 reload after failure resets state (stale enable cannot leak)"
echo '{"enabled":true}' > "$CFG"; fm_optimizer_config_load; echo "  first enabled=$FM_OPTIMIZER_ENABLED"; echo '{"enabled":true,"x":1}' > "$CFG"; fm_optimizer_config_load 2>/dev/null; echo "  after bad reload rc=$? enabled=$FM_OPTIMIZER_ENABLED"
echo "== S9 no FM_HOME / FM_CONFIG_OVERRIDE -> error in caller shell"
( unset FM_HOME FM_CONFIG_OVERRIDE; fm_optimizer_config_load 2>/dev/null; echo "  load rc=$? err=$FM_OPTIMIZER_CONFIG_ERROR"; p=$(fm_optimizer_config_path 2>&1); echo "  path rc=$? out=$p" )
rm -f /tmp/.optstderr.$$
