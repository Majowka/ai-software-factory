#!/usr/bin/env bash
# Gate lanes of the mesh-manager verify script: the gates run in three lanes next to each other, the records of all come back in come back in
# the fixed order of the table, a lane that dies is a FAIL (not a pass), VERIFY_GATE_LANES=1 runs them one after the other.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
awk '$0 == "  verify--majowka--mesh-manager.sh: |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml" > "$w/script.sh"
awk '/^# The gates run in three lanes/ { on = 1 } /^# ---- summary/ { on = 0 } on { print }' "$w/script.sh" > "$w/lanes.sh"
check "lane block extracted" "grep -q '^lane_go_bridge()' $w/lanes.sh && grep -q 'dump_records' $w/lanes.sh"
cat > "$w/driver.sh" <<DRIVER
set -uo pipefail
GATE_LOGS="$w/logs"; mkdir -p "\$GATE_LOGS"
declare -a G_NAME G_STATUS G_SECS G_NOTE
record() { G_NAME+=("\$1"); G_STATUS+=("\$2"); G_SECS+=("\$3"); G_NOTE+=("\${4:-}"); }
want() { return 0; }
skip_gate() { record "\$1" skip 0 "\$2"; }
# fake gates: go is slow, backend fails; all start at once when the lanes overlap
run_gate() { local n="\$1"; date +%s%N > "$w/start-\$n"; sleep 1; if [ "\$n" = backend ]; then record "\$n" FAIL 1 "tab	and note"; else record "\$n" pass 1; fi; }
base_sync_seen=1; record base-sync pass 0
source "$w/lanes.sh"
for i in "\${!G_NAME[@]}"; do printf '%s:%s ' "\${G_NAME[\$i]}" "\${G_STATUS[\$i]}"; done; echo
DRIVER
t0=$SECONDS; out="$(bash "$w/driver.sh" 2>&1)"; dt=$((SECONDS - t0))
check "all five gates recorded in the table order, base-sync kept" "[ \"\$out\" = 'base-sync:pass guards:pass go:pass bridge:pass alembic:pass backend:FAIL ' ]"
# the first gate of each lane (go, guards) must have started before the other ended (1 s each): their start times are close
check "three lanes overlap (the first gates of all lanes start within 1 s)" "[ \$(( \$(cat $w/start-guards) - \$(cat $w/start-go) )) -lt 900000000 ] && [ \$(( \$(cat $w/start-go) - \$(cat $w/start-guards) )) -lt 900000000 ] && [ \$(( \$(cat $w/start-alembic) - \$(cat $w/start-go) )) -lt 900000000 ]"
out="$(VERIFY_GATE_LANES=2 bash "$w/driver.sh" 2>&1)"
check "lanes=2: guards and alembic share a lane (alembic starts after the guards ended)" "[ \$(( \$(cat $w/start-alembic) - \$(cat $w/start-guards) )) -ge 900000000 ] && [ \"\$out\" = 'base-sync:pass guards:pass go:pass bridge:pass alembic:pass backend:FAIL ' ]"
t0=$SECONDS; out="$(VERIFY_GATE_LANES=1 bash "$w/driver.sh" 2>&1)"; dt=$((SECONDS - t0))
check "lanes=1: one after the other" "[ $dt -ge 5 ]"
check "lanes=1: all gates recorded" "[ \$(grep -o ':' <<<\"\$out\" | wc -l) -eq 6 ]"
# a lane that dies before it writes its records
sed -i 's/^run_gate() {/run_gate() { if [ "\$1" = go ]; then exit 9; fi;/' "$w/driver.sh"
out="$(bash "$w/driver.sh" 2>&1)"
check "a dead lane: its gates are FAIL, not pass" "grep -q 'go:FAIL' <<<\"\$out\" && grep -q 'bridge:FAIL' <<<\"\$out\" && grep -q 'guards:pass' <<<\"\$out\""
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
