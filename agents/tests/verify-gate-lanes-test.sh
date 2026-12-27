#!/usr/bin/env bash
# Gate lanes of the mesh-manager verify script: the gates run in three lanes next to each other, the records of all come back in come back in
# the fixed order of the table, a lane that dies is a FAIL (not a pass), VERIFY_GATE_LANES=1 runs them one after the other.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cp "$repo_root/agents/agent-config/verify--majowka--mesh-manager.sh" "$w/script.sh"
awk '/^# The gates run in three lanes/ { on = 1 } /^# ---- summary/ { on = 0 } on { print }' "$w/script.sh" > "$w/lanes.sh"
check "lane block extracted" "grep -q '^lane_go_bridge()' $w/lanes.sh && grep -q 'dump_records' $w/lanes.sh"
awk '/^# Fail fast: a cheap gate/ { on = 1 } on { print } on && /^fail_fast_skip\(\)/ { last = 1 } last && /^}/ { exit }' "$w/script.sh" > "$w/failfast.sh"
check "fail-fast block extracted" "grep -q '^fail_fast_trip()' $w/failfast.sh && grep -q '^fail_fast_skip()' $w/failfast.sh"
cat > "$w/driver.sh" <<DRIVER
set -uo pipefail
GATE_LOGS="$w/logs"; mkdir -p "\$GATE_LOGS"
declare -a G_NAME G_STATUS G_SECS G_NOTE
record() { G_NAME+=("\$1"); G_STATUS+=("\$2"); G_SECS+=("\$3"); G_NOTE+=("\${4:-}"); }
want() { return 0; }
touches() { return 1; }
skip_gate() { record "\$1" skip 0 "\$2"; }
source "$w/failfast.sh"
# fake gates: go is slow, backend fails; all start at once when the lanes overlap
run_gate() { local n="\$1"; date +%s%N > "$w/start-\$n"; sleep 1; if [ "\$n" = "\${RED:-backend}" ]; then record "\$n" FAIL 1 "tab	and note"; else record "\$n" pass 1; fi; }
base_sync_seen=1; record base-sync pass 0
source "$w/lanes.sh"
for i in "\${!G_NAME[@]}"; do printf '%s:%s ' "\${G_NAME[\$i]}" "\${G_STATUS[\$i]}"; done; echo
DRIVER
t0=$SECONDS; out="$(bash "$w/driver.sh" 2>&1)"; dt=$((SECONDS - t0))
check "all five gates recorded in the table order, base-sync kept" "[ \"\$out\" = 'base-sync:pass guards:pass frontend:pass go:pass bridge:pass alembic:pass backend:FAIL ' ]"
# the first gate of each lane (go, guards) must have started before the other ended (1 s each): their start times are close
check "three lanes overlap (the first gates of all lanes start within 1 s)" "[ \$(( \$(cat $w/start-guards) - \$(cat $w/start-go) )) -lt 900000000 ] && [ \$(( \$(cat $w/start-go) - \$(cat $w/start-guards) )) -lt 900000000 ] && [ \$(( \$(cat $w/start-alembic) - \$(cat $w/start-go) )) -lt 900000000 ]"
out="$(VERIFY_GATE_LANES=2 bash "$w/driver.sh" 2>&1)"
check "lanes=2: guards and alembic share a lane (alembic starts after the guards ended)" "[ \$(( \$(cat $w/start-alembic) - \$(cat $w/start-guards) )) -ge 900000000 ] && [ \"\$out\" = 'base-sync:pass guards:pass frontend:pass go:pass bridge:pass alembic:pass backend:FAIL ' ]"
t0=$SECONDS; out="$(VERIFY_GATE_LANES=1 bash "$w/driver.sh" 2>&1)"; dt=$((SECONDS - t0))
check "lanes=1: one after the other" "[ $dt -ge 5 ]"
check "lanes=1: all gates recorded" "[ \$(grep -o ':' <<<\"\$out\" | wc -l) -eq 7 ]"
# fail fast: the guards fail, the backend lane does not run its gates (lanes=1: never starts them)
rm -f "$w"/start-*; out="$(RED=guards VERIFY_GATE_LANES=1 bash "$w/driver.sh" 2>&1)"
check "lanes=1: a red guards gate skips alembic and backend" "[ \"\$out\" = 'base-sync:pass guards:FAIL frontend:pass alembic:skip backend:skip go:pass bridge:pass ' ] && [ ! -e $w/start-backend ]"
rm -f "$w"/start-*; out="$(VERIFY_FAIL_FAST=0 RED=guards VERIFY_GATE_LANES=1 bash "$w/driver.sh" 2>&1)"
check "VERIFY_FAIL_FAST=0: backend runs after red guards" "grep -q 'backend:pass' <<<\"\$out\""
# a lane that dies before it writes its records
sed -i 's/^run_gate() {/run_gate() { if [ "\$1" = go ]; then exit 9; fi;/' "$w/driver.sh"
out="$(bash "$w/driver.sh" 2>&1)"
check "a dead lane: its gates are FAIL, not pass" "grep -q 'go:FAIL' <<<\"\$out\" && grep -q 'bridge:FAIL' <<<\"\$out\" && grep -q 'guards:pass' <<<\"\$out\""
# Backend shards on a fix round: the shards that failed last time run first; one that fails again stops the rest
awk '/^  shard_paths\(\) \{/ { on = 1 } on { print } on && /still fails|failed again/ && /^  \[ -n "\$still" \]/ { exit }' "$w/script.sh" > "$w/shards.sh"
check "shard block extracted" "grep -q 'shard_paths()' $w/shards.sh && grep -q 'failed again' $w/shards.sh"
cat > "$w/shard-driver.sh" <<DRIVER
set -uo pipefail
exec 3>>"$w/fd3"
GATE_LOGS="$w/sh"; mkdir -p "\$GATE_LOGS"
shard() { echo "\$1" >> "$w/shard-order"; ! grep -qw -- "\$1" <<<"\${RED_SHARDS:-}"; }
ROOT="$w"; base_ref=HEAD; git() { echo basehash; }
backend_manifest() { echo manifest; }
backend_delta_files() { echo backend/tests/unit/api/test_y.py; }
backend_delta_select() { cat "$w/delta-select" 2>/dev/null || return 1; }
f() { local rc=0 deselect=()
$(cat "$w/shards.sh")
return "\$rc"; }
f > /dev/null; echo "rc=\$?"
DRIVER
order() { tr '\n' ' ' < "$w/shard-order"; }
rm -f "$w/shard-order"; out="$(RED_SHARDS=unit-services bash "$w/shard-driver.sh")"
check "shards: first attempt in the fixed order, all run" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ] && [ \"\$out\" = rc=1 ]"
rm -f "$w/shard-order"; out="$(RED_SHARDS=unit-services bash "$w/shard-driver.sh")"
check "shards: the shard that failed runs first and, still red, stops the rest" "[ \"\$(order)\" = 'unit-services ' ] && [ \"\$out\" = rc=1 ]"
rm -f "$w/shard-order"; out="$(bash "$w/shard-driver.sh")"
check "shards: after the fix it runs first, then all others" "[ \"\$(order)\" = 'unit-services unit-core unit-api unit-bridge ' ] && [ \"\$out\" = rc=0 ]"
rm -f "$w/shard-order"; out="$(RED_SHARDS=unit-services bash "$w/shard-driver.sh")"; rm -f "$w/shard-order"; out="$(VERIFY_FAIL_FAST=0 RED_SHARDS=unit-services bash "$w/shard-driver.sh")"
check "shards: VERIFY_FAIL_FAST=0 runs all in the fixed order" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ]"
# Delta mode: after a passing full run (manifest + env on file) only the shards of the selected tests run, with those files only
rm -f "$w/delta-select"; mkdir -p "$w/sh"
env_sum="$( { sha256sum "$w/shard-driver.sh" 2>/dev/null; echo basehash; } | sha256sum | cut -d' ' -f1)"
echo manifest > "$w/sh/backend.passed-manifest"; echo "$env_sum" > "$w/sh/backend.passed-env"
printf 'tests/unit/services/test_x.py\ntests/unit/api/test_y.py\n' > "$w/delta-select"
rm -f "$w/shard-order"; out="$(bash "$w/shard-driver.sh")"
check "delta: only the shards that hold a selected test run" "[ \"\$(order)\" = 'unit-api unit-services ' ] && [ \"\$out\" = rc=0 ]"
check "delta: the passed manifest is kept and a note is written" "[ -s $w/sh/backend.passed-manifest ] && grep -q '^delta:' $w/sh/backend.note"
rm -f "$w/sh/backend.failed-shards" "$w/shard-order"; out="$(VERIFY_DELTA=0 bash "$w/shard-driver.sh")"
check "delta: VERIFY_DELTA=0 runs the full gate" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ]"
echo manifest > "$w/sh/backend.passed-manifest"; echo "$env_sum" > "$w/sh/backend.passed-env"; rm -f "$w/delta-select" "$w/shard-order"
out="$(bash "$w/shard-driver.sh")"
check "delta: a fix the selector refuses (shared file) runs the full gate" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ]"
rm -f "$w"/sh/backend.shard-*; echo manifest > "$w/sh/backend.passed-manifest"; echo wrong > "$w/sh/backend.passed-env"; printf 'tests/unit/api/test_y.py\n' > "$w/delta-select"; rm -f "$w/shard-order"
out="$(bash "$w/shard-driver.sh")"
check "delta: a changed script or base branch runs the full gate" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ]"
echo manifest > "$w/sh/backend.passed-manifest"; echo "$env_sum" > "$w/sh/backend.passed-env"; rm -f "$w/shard-order"
out="$(RED_SHARDS=unit-api bash "$w/shard-driver.sh")"
check "delta: a red delta test fails the gate and keeps the manifest" "[ \"\$out\" = rc=1 ] && [ -s $w/sh/backend.passed-manifest ]"
echo manifest > "$w/sh/backend.passed-manifest"; echo "$env_sum" > "$w/sh/backend.passed-env"; rm -f "$w/shard-order"; rm -f "$w/sh/backend.failed-shards"
rm -f "$w"/sh/backend.shard-*; printf 'tests/integration/test_z.py\n' > "$w/delta-select"
out="$(bash "$w/shard-driver.sh")"
check "delta: selected tests outside every shard: full gate, not an empty pass" "[ \"\$(order)\" = 'unit-core unit-api unit-services unit-bridge ' ]"
# Per-shard memory: the shards that passed in an attempt with a red shard are not run in full again after the fix
reset() { rm -f "$w"/sh/backend.* "$w/shard-order" "$w/delta-select"; }
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
check "per-shard: a red shard leaves manifests for the shards that passed only" "[ -s $w/sh/backend.shard-unit-core.passed-manifest ] && [ -s $w/sh/backend.shard-unit-api.passed-env ] && [ ! -e $w/sh/backend.shard-unit-services.passed-manifest ] && [ ! -e $w/sh/backend.passed-manifest ]"
rm -f "$w/shard-order"; printf 'tests/unit/services/test_x.py\n' > "$w/delta-select"; out="$(bash "$w/shard-driver.sh")"
check "per-shard: after the fix only the shard that failed runs, the others have nothing to rerun" "[ \"\$(order)\" = 'unit-services ' ] && [ \"\$out\" = rc=0 ] && grep -q 'unit-core: unchanged' $w/sh/backend.note"
check "per-shard: a fully run green shard is not written as a whole-gate pass" "[ ! -e $w/sh/backend.passed-manifest ]"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
printf 'tests/unit/api/test_y.py\n' > "$w/delta-select"; rm -f "$w/shard-order"; out="$(RED_SHARDS=unit-api bash "$w/shard-driver.sh")"
check "per-shard: the fix breaks a shard that was green: its delta test runs and the gate is red" "[ \"\$(order)\" = 'unit-services unit-api ' ] && [ \"\$out\" = rc=1 ] && [ -s $w/sh/backend.shard-unit-api.passed-manifest ] && grep -qw unit-api $w/sh/backend.failed-shards"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
rm -f "$w/shard-order"; out="$(bash "$w/shard-driver.sh")"
check "per-shard: a change the selector refuses (shared file) runs every shard in full" "[ \"\$(order)\" = 'unit-services unit-core unit-api unit-bridge ' ] && [ \"\$out\" = rc=0 ]"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
printf 'tests/unit/services/test_x.py\n' > "$w/delta-select"; rm -f "$w/shard-order"; out="$(VERIFY_DELTA=0 bash "$w/shard-driver.sh")"
check "per-shard: VERIFY_DELTA=0 runs every shard in full" "[ \"\$(order)\" = 'unit-services unit-core unit-api unit-bridge ' ]"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
echo "$(cat "$w/sh/backend.shard-unit-core.passed-env")x" > "$w/sh/backend.shard-unit-core.passed-env"
printf 'tests/unit/services/test_x.py\n' > "$w/delta-select"; rm -f "$w/shard-order"; out="$(bash "$w/shard-driver.sh")"
check "per-shard: a changed script or base branch runs that shard in full" "[ \"\$(order)\" = 'unit-services unit-core ' ]"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
printf 'tests/integration/test_z.py\n' > "$w/delta-select"; rm -f "$w/shard-order"; out="$(bash "$w/shard-driver.sh")"
check "per-shard: selected tests that no shard covers do not make an empty pass (shards run in full)" "[ \"\$(order)\" = 'unit-services unit-core unit-api unit-bridge ' ] && [ \"\$out\" = rc=0 ]"
# The step log says why a shard ran in full and which shards were reused (the share of reuse is measurable from it)
reset; rm -f "$w/fd3"; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null
check "log: first attempt names why each shard runs in full" "grep -q 'backend shard unit-core: full run, it has no earlier pass' $w/fd3"
printf 'tests/unit/services/test_x.py\n' > "$w/delta-select"; rm -f "$w/fd3"; bash "$w/shard-driver.sh" >/dev/null
check "log: a reused shard is named in the step log" "grep -q 'backend shard unit-core: not run, nothing it covers changed' $w/fd3"
reset; RED_SHARDS=unit-services bash "$w/shard-driver.sh" >/dev/null; rm -f "$w/fd3"; bash "$w/shard-driver.sh" >/dev/null
check "log: a selector refusal names the changed files" "grep -q 'unit-core: full run, the selector refused 1 changed file(s): backend/tests/unit/api/test_y.py' $w/fd3"
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
