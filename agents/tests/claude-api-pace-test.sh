#!/usr/bin/env bash
# claude-api daily pace (llm-slot.sh llm_api_pace_ok, review-gate.sh review_engine_route with CLAUDE_API_PACE=on): the credit of the plan is spread over the
# days to CLAUDE_API_PACE_END; claude-api reviews in front of Max while today's spend is below the pace, the reserve may spend up to twice the pace.
# Needs bash, jq, awk, GNU date.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cm="$root/agents/agent-config"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
mkdir -p "$w/sa" "$w/bin" "$w/cfg"; echo tok > "$w/sa/token"; echo ns > "$w/sa/namespace"; : > "$w/sa/ca.crt"
# curl stub: writes $LEASE_JSON to the -o file and prints the HTTP code $LEASE_CODE
cat > "$w/bin/curl" <<'CU'
#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
[ -z "$out" ] || printf '%s' "${LEASE_JSON:-}" > "$out"
printf '%s' "${LEASE_CODE:-200}"
CU
chmod +x "$w/bin/curl"; export PATH="$w/bin:$PATH"
awk '/^llm_api_pace_ok\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" > "$w/fn.sh"
awk '/^curl_bearer\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/fn.sh"
today="$(date -u +%F)"
lease() { # <limit> <spent> <today's spend>
  LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/limit-usd\":\"$1\",\"ai-factory/spent-usd\":\"$2\",\"ai-factory/day-${today}\":\"$3\"}}}"; export LEASE_JSON; }
pace() { ( _llm_sa="$w/sa"; _llm_api=https://x; source "$w/fn.sh"; llm_api_pace_ok "$@" ); }
export CLAUDE_API_PACE_END="$(date -u -d '+26 days' +%F)"   # 27 days left, today included
# credit left at the start of the day: 100 - (20 - 1) = 81 -> pace 81 / 27 = 3.0 per day
lease 100 20 1;     check "pace: 1.0 spent today of 3.0: ok" 'pace 1'
lease 100 20 2.9;   check "pace: 2.9 of 3.0: ok" 'pace 1'
lease 100 20 3.1;   check "pace: 3.1 of 3.0: over (exit 2)" '! pace 1; [ "$(pace 1; echo $?)" = 2 ]'
lease 100 20 5.9;   check "pace x2: 5.9 of 6.0: ok (reserve)" 'pace 2'
lease 100 20 7;     check "pace x2: 7 of 6.4: over" '[ "$(pace 2; echo $?)" = 2 ]'
lease 100 100 0;    check "credit spent: over" '[ "$(pace 1; echo $?)" = 2 ]'
lease 0 0 0;        check "no limit in the Lease: over (not unknown)" '[ "$(pace 1; echo $?)" = 2 ]'
lease 100 20 1; LEASE_CODE=500; export LEASE_CODE
check "Lease unreadable: unknown (exit 1)" '[ "$(pace 1; echo $?)" = 1 ]'
unset LEASE_CODE
check "no end date: unknown (exit 1)" '[ "$(CLAUDE_API_PACE_END= pace 1; echo $?)" = 1 ]'
check "end date passed: unknown (exit 1)" '[ "$(CLAUDE_API_PACE_END=2020-01-01 pace 1; echo $?)" = 1 ]'
check "the last day: the whole rest may be spent today" 'CLAUDE_API_PACE_END="$today" pace 1'
# review route
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
export AGENT_CONFIG_DIR="$w/cfg"
cfg() { printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=on\nCLAUDE_API_PACE=%s\nCLAUDE_API_PACE_END=2027-01-25\nROUTER_REVIEW_SPEED_AGY=0.8\n' "$1" > "$w/cfg/routing.env"; }
# stubs: OB = opencode blocked, CB = claude blocked, CS = claude soft, AB = agy blocked, PACE = rc of llm_api_pace_ok 1 (and 2 as PACE2)
stub() { cat > "$w/cfg/llm-slot.sh" <<'S'
llm_block_until() { case "$1" in opencode) [ "${OB:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude) [ "${CB:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude-soft) [ "${CS:-}" = 1 ] && echo 9999999999 || echo 0 ;; agy) [ "${AB:-}" = 1 ] && echo 9999999999 || echo 0 ;; *) echo "${CAB:-0}" ;; esac; }
llm_spend_pct() { echo "${PCT:-0}"; }
claude_api_budget_spent() { [ "${SPENT:-}" = 1 ]; }
llm_api_pace_ok() { if [ "${1:-1}" = 2 ]; then return "${PACE2:-0}"; fi; return "${PACE:-0}"; }
S
}
stub
rv() { ( source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
cfg on
check "route: Go blocked, pace ok: claude-api reviews in front of Max" '[ "$(OB=1 PACE=0 rv opencode claude)" = claude-api ]'
check "route: Go free, pace ok: Go keeps the review (no pace for Go in this step)" '[ "$(OB=0 PACE=0 rv claude opencode)" = opencode ]'
check "route: Go blocked, over the pace: Max reviews" '[ "$(OB=1 PACE=2 rv opencode claude)" = claude ]'
check "route: Max low (soft), pace ok: claude-api relieves Max" '[ "$(OB=1 CS=1 PACE=0 rv opencode claude)" = claude-api ]'
check "route: Max soft (0.4), over the pace: agy (0.8) reviews, the old order" '[ "$(OB=1 CS=1 PACE=2 rv opencode claude)" = agy ]'
check "route: pace unreadable (rc 1): the old order, Max" '[ "$(OB=1 PACE=1 rv opencode claude)" = claude ]'
check "route: budget spent: no claude-api" '[ "$(OB=1 SPENT=1 PACE=0 rv opencode claude)" = claude ]'
check "route: claude-api blocked by the provider: no claude-api" '[ "$(OB=1 CAB=9999999999 PACE=0 rv opencode claude)" = claude ]'
check "route: the implementation was claude-api (family claude): not the reviewer" '[ "$(OB=0 PACE=0 rv claude-api opencode)" = opencode ]'
cfg off
check "route: CLAUDE_API_PACE=off: Max as before" '[ "$(OB=1 PACE=0 rv opencode claude)" = claude ]'
cfg on
# everything else used up: the reserve spends up to twice the pace, over it the review waits on the default (Max, rc75 and resume)
check "reserve: Go, Max, agy used up, under 2x pace: claude-api" '[ "$(OB=1 CB=1 AB=1 PACE=2 PACE2=0 rv opencode claude)" = claude-api ]'
check "reserve: Go, Max, agy used up, over 2x pace: the default waits (credit stays for the next days)" '[ "$(OB=1 CB=1 AB=1 PACE=2 PACE2=2 rv opencode claude)" = claude ]'
check "reserve: Lease unreadable (rc 1): the reserve still works" '[ "$(OB=1 CB=1 AB=1 PACE=1 PACE2=1 rv opencode claude)" = claude-api ]'
cfg off
check "reserve: CLAUDE_API_PACE=off: no daily cap, as before" '[ "$(OB=1 CB=1 AB=1 PACE2=2 rv opencode claude)" = claude-api ]'
# Go keeps its rest: ROUTER_REVIEW_SPEED_OPENCODE=0 takes the reviews off OpenCode Go
cfg on; echo 'ROUTER_REVIEW_SPEED_OPENCODE=0' >> "$w/cfg/routing.env"
check "Go speed 0: implementation on Go, reviewer claude-api (pace) not Go" '[ "$(OB=0 PACE=0 rv opencode claude)" = claude-api ]'
check "Go speed 0: Go free, implementation on agy: claude-api (pace) reviews, not Go" '[ "$(OB=0 PACE=0 rv agy opencode)" = claude-api ]'
check "Go speed 0: over the pace, Max free: Max reviews, not Go" '[ "$(OB=0 PACE=2 rv agy opencode)" = claude ]'
check "Go speed 0: Max, claude-api and agy used up and the implementation on claude: last resort Go (default reviewer)" '[ "$(OB=0 CB=1 AB=1 PACE=2 PACE2=2 rv claude opencode)" = opencode ]'
[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "all ok"
