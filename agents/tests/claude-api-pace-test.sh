#!/usr/bin/env bash
# The pace of the engines (plan R step 2; llm-slot.sh llm_pace_score / llm_pace_zero, review-gate.sh review_engine_route): the credit of claude-api is spread over the
# days to CLAUDE_API_PACE_END (engine_pace.py api: score 1 up to the daily pace, 0 from twice the pace); OpenCode Go reads the score that the dispatcher writes to
# Lease llm-block-pace-opencode. claude-api reviews in front of Max while its score is above 0; the reserve needs a score above 0 too.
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
awk '/^llm_pace_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" > "$w/fn.sh"
awk '/^llm_pace_zero\(\) \{/ { print }' "$cm/llm-slot.sh" >> "$w/fn.sh"
awk '/^curl_bearer\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/fn.sh"
awk '/^_llm_curl\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/fn.sh"
cp "$cm/engine_pace.py" "$w/cfg/engine_pace.py"
today="$(date -u +%F)"
lease() { # <limit> <spent> <today's spend>
  LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/limit-usd\":\"$1\",\"ai-factory/spent-usd\":\"$2\",\"ai-factory/day-${today}\":\"$3\"}}}"; export LEASE_JSON; }
export AGENT_CONFIG_DIR="$w/cfg"
pcfg() { printf 'ENGINE_PACE=%s\nCLAUDE_API_PACE_END=%s\n' "${1:-on}" "${2-$(date -u -d '+26 days' +%F)}" > "$w/cfg/routing.env"; }   # 27 days left, today included
score() { ( _llm_sa="$w/sa"; _llm_api=https://x; source "$w/fn.sh"; llm_pace_score "$@" ); }
zero() { ( _llm_sa="$w/sa"; _llm_api=https://x; source "$w/fn.sh"; llm_pace_zero "$@" ); }
pcfg
# credit left at the start of the day: 100 - (20 - 1) = 81 -> pace 81 / 27 = 3.0 per day; score 1 up to the pace, 0 from twice the pace
lease 100 20 1;     check "pace: 1.0 spent today of 3.0: score 1" '[ "$(score claude-api)" = 1.0000 ]'
lease 100 20 2.9;   check "pace: 2.9 of 3.0: score 1" '[ "$(score claude-api)" = 1.0000 ]'
lease 100 20 4.5;   check "pace: 4.5 against about 3.06 a day (burn 1.47): in between, not zero" '[ "$(score claude-api)" = 0.5273 ] && ! zero claude-api'
lease 100 20 6.5;   check "pace: 6.5 (over twice the pace): score 0, zero" '[ "$(score claude-api)" = 0.0000 ] && zero claude-api'
lease 100 100 0;    check "credit spent: 0" '[ "$(score claude-api)" = 0.0000 ]'
lease 0 0 0;        check "no limit in the Lease: 0 (not unknown)" '[ "$(score claude-api)" = 0.0000 ]'
lease 100 20 1; LEASE_CODE=500; export LEASE_CODE
check "Lease unreadable: 1 and unknown (exit 1), not zero" '[ "$(score claude-api)" = 1 ] && ! score claude-api >/dev/null && ! zero claude-api'
unset LEASE_CODE
pcfg on ""; check "no end date: unknown (exit 1)" '! score claude-api >/dev/null'
pcfg on 2020-01-01; check "end date passed (routing.env not moved on): unknown, not zero" '! score claude-api >/dev/null && ! zero claude-api'
pcfg on "$today"; check "the last day: the whole rest may be spent today" '[ "$(score claude-api)" = 1.0000 ]'
pcfg off; check "ENGINE_PACE=off: claude-api is still scored (its daily pace does not depend on the switch of Go)" '[ "$(score claude-api)" = 1.0000 ]'
pcfg
# Go: the score that the dispatcher wrote, fresh (15 min) or unknown
gl() { LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/pace\":\"$1\",\"ai-factory/pace-at\":\"$(( $(date +%s) - $2 ))\"}}}"; export LEASE_JSON; }
gl 0.0000 60; pcfg off; check "Go: ENGINE_PACE=off: unknown whatever the Lease says" '! score opencode >/dev/null'; pcfg
gl 0.0000 60;   check "Go: fresh score 0: zero" '[ "$(score opencode)" = 0.0000 ] && zero opencode'
gl 0.4000 60;   check "Go: fresh score 0.4: that score, not zero" '[ "$(score opencode)" = 0.4000 ] && ! zero opencode'
gl 0.0000 1000; check "Go: older than 15 min: unknown, not zero (fails open)" '! score opencode >/dev/null && ! zero opencode'
gl x 60;        check "Go: garbage in the annotation: unknown" '! score opencode >/dev/null'
LEASE_CODE=404; export LEASE_CODE; check "Go: no Lease: unknown" '! score opencode >/dev/null'; unset LEASE_CODE
# review route
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
cfg() { printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=on\nCLAUDE_API_PACE_END=%s\nROUTER_REVIEW_SPEED_AGY=0.8\n' "$1" > "$w/cfg/routing.env"; }
# stubs: OB = opencode blocked, CB = claude blocked, CS = claude soft, AB = agy blocked, APACE / GPACE = pace score of claude-api / Go ("unknown" = exit 1)
stub() { cat > "$w/cfg/llm-slot.sh" <<'S'
llm_block_until() { case "$1" in opencode) [ "${OB:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude) [ "${CB:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude-soft) [ "${CS:-}" = 1 ] && echo 9999999999 || echo 0 ;; agy) [ "${AB:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude-api) echo "${CAB:-0}" ;; *) echo 0 ;; esac; }
llm_spend_pct() { echo "${PCT:-0}"; }
claude_api_budget_spent() { [ "${SPENT:-}" = 1 ]; }
llm_pace_score() { local v; case "$1" in claude-api) v="${APACE:-1}" ;; opencode) v="${GPACE:-1}" ;; esac; [ "$v" = unknown ] && { echo 1; return 1; }; echo "$v"; }
llm_pace_zero() { local v; v="$(llm_pace_score "$1")" || return 1; awk -v v="$v" 'BEGIN{exit !(v + 0 == 0)}'; }
S
  awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/cfg/llm-slot.sh"
}
stub
rv() { ( source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
cfg 2027-01-25
check "route: one log line with the score of every candidate and the choice" '[ "$(OB=1 rv opencode claude 2>&1 >/dev/null | grep -c "^review-route impl=opencode default=claude scores: opencode=0.0000 claude-api=1.0000 claude=1.0000 agy=0.8000 -> claude-api (1.0000)$")" = 1 ]'
check "route: Go blocked, claude-api under the pace: claude-api reviews in front of Max" '[ "$(OB=1 rv opencode claude)" = claude-api ]'
check "route: Go free with room (score 1), claude-api under the pace: Go first (a tie goes to Go)" '[ "$(OB=0 rv claude opencode)" = opencode ]'
check "route: Go over its pace (0): not Go, claude-api reviews" '[ "$(OB=0 GPACE=0 rv agy opencode)" = claude-api ]'
check "route: Go score unknown (stale Lease, dispatcher down): 0.5, claude-api (1) reviews, not Go" '[ "$(OB=0 GPACE=unknown rv agy opencode)" = claude-api ]'
check "route: Go score unknown, claude-api over its pace, Max blocked, agy blocked: Go (0.5) is still the last name before the default" '[ "$(OB=0 GPACE=unknown APACE=0 CB=1 AB=1 rv claude opencode)" = opencode ]'
check "route: Go half over its pace (0.5), claude-api room (1): claude-api" '[ "$(OB=0 GPACE=0.5 rv agy opencode)" = claude-api ]'
check "route: Go over its pace, claude-api at 0.3: Go is out, claude-api (0.3) still ahead of agy (0.8 x 1)? no: agy" '[ "$(OB=0 GPACE=0 APACE=0.3 CB=1 rv claude opencode)" = agy ]'
check "route: Go blocked, claude-api over twice the pace (0): Max reviews" '[ "$(OB=1 APACE=0 rv opencode claude)" = claude ]'
check "route: Max low (soft), claude-api under the pace: claude-api relieves Max" '[ "$(OB=1 CS=1 rv opencode claude)" = claude-api ]'
check "route: Max soft (0.4), claude-api over the pace (0): agy (0.8) reviews" '[ "$(OB=1 CS=1 APACE=0 rv opencode claude)" = agy ]'
check "route: pace unknown (exit 1): claude-api scores 0 as a candidate, the old order, Max" '[ "$(OB=1 APACE=unknown rv opencode claude)" = claude ]'
check "route: budget spent: no claude-api" '[ "$(OB=1 SPENT=1 rv opencode claude)" = claude ]'
check "route: claude-api blocked by the provider: no claude-api" '[ "$(OB=1 CAB=9999999999 rv opencode claude)" = claude ]'
check "route: the implementation was claude-api (family claude): not the reviewer" '[ "$(OB=0 rv claude-api opencode)" = opencode ]'
cfg ""
check "route: no CLAUDE_API_PACE_END: claude-api has no pace, Max as before" '[ "$(OB=1 rv opencode claude)" = claude ]'
cfg 2027-01-25
# everything else used up: the reserve needs a score above 0 (under twice the pace), at 0 the review waits on the default (Max, rc75 and resume)
check "reserve: Go, Max, agy used up, under twice the pace: claude-api" '[ "$(OB=1 CB=1 AB=1 rv opencode claude)" = claude-api ]'
check "reserve: Go, Max, agy used up, over twice the pace: the default waits (credit stays for the next days)" '[ "$(OB=1 CB=1 AB=1 APACE=0 rv opencode claude)" = claude ]'
check "reserve: pace unknown: the reserve still works" '[ "$(OB=1 CB=1 AB=1 APACE=unknown rv opencode claude)" = claude-api ]'
cfg ""
check "reserve: no CLAUDE_API_PACE_END: no daily cap, as before" '[ "$(OB=1 CB=1 AB=1 APACE=0 rv opencode claude)" = claude-api ]'
cfg 2027-01-25
# 28.12: Go (a week and a month over the pace) took 293 of 296 reviews; every score is 0 or blocked: the empty list does not name Go
check "28.12: Go over its pace (0), Max blocked, agy blocked, claude-api at 0: the last resort is the default (Max), never Go" '[ "$(OB=0 GPACE=0 CB=1 AB=1 APACE=0 rv agy claude)" = claude ]'
check "28.12: implementation on Max, Go over its pace, agy blocked, claude-api over twice the pace: nobody else scores, Max (own family, less independent), never Go" '[ "$(OB=0 GPACE=0 AB=1 APACE=0 rv claude opencode)" = claude ]'
# empty list (30.12 19:03: impl=claude, Go 0, agy blocked returned opencode): the family of the implementation stands in, by its own pace
check "30.12: implementation on Max, Go 0, agy blocked, claude-api 1.0, Max soft (0.4): claude-api reviews" '[ "$(OB=0 GPACE=0 AB=1 CS=1 APACE=1 rv claude opencode)" = claude-api ]'
check "30.12: implementation on Max, Go 0, agy blocked, claude-api over its pace, Max free: Max reviews" '[ "$(OB=0 GPACE=0 AB=1 APACE=0 rv claude opencode)" = claude ]'
check "30.12: implementation on Max, Go 0, agy blocked, Max and claude-api closed: still not Go (the default becomes the Claude engine)" '[ "$(OB=0 GPACE=0 AB=1 CB=1 APACE=0 rv claude opencode)" = claude ]'
check "30.12: implementation on Max, Go BLOCKED with an unreadable pace, agy blocked, Max and claude-api closed: not Go (the block counts as 0 too)" '[ "$(OB=1 GPACE=unknown AB=1 CB=1 APACE=0 rv claude opencode)" = claude ]'
check "30.12: implementation on Max, Go with room (1): Go still reviews (another family first)" '[ "$(OB=0 GPACE=1 AB=1 APACE=1 rv claude opencode)" = opencode ]'
# review extra: until CLAUDE_API_REVIEW_UNTIL the score of a pace at 0 stays 0.05 while today's total is under CLAUDE_API_REVIEW_DAY_USD (31.12)
rex() { pcfg; printf 'CLAUDE_API_REVIEW_UNTIL="%s"\nCLAUDE_API_REVIEW_DAY_USD=%s\n' "$1" "$2" >> "$w/cfg/routing.env"; }
LEASE_CODE=200; export LEASE_CODE
rex "$(date -u -d '+1 day' +%FT%TZ)" 10.5; lease 100 20 6.5; check "review extra open: 6.5 USD today (pace 0) under 10.5: score 0.05, not zero" '[ "$(score claude-api)" = 0.05 ] && ! zero claude-api'
rex "$(date -u -d '+1 day' +%FT%TZ)" 10.5; lease 100 20 10.5; check "review extra at the ceiling: score 0, zero" '[ "$(score claude-api)" = 0.0000 ] && zero claude-api'
rex "$(date -u -d '-1 hour' +%FT%TZ)" 10.5; lease 100 20 6.5; check "review extra ended (UNTIL passed): pace as before, 0" '[ "$(score claude-api)" = 0.0000 ]'
rex "not-a-date" 10.5; lease 100 20 6.5; check "review extra with an unreadable end: shut" '[ "$(score claude-api)" = 0.0000 ]'
rex "$(date -u -d '+1 day' +%FT%TZ)" 10.5USD; lease 100 20 6.5; check "review extra with ceiling 10.5USD (not a number): shut" '[ "$(score claude-api)" = 0.0000 ]'
rex "$(date -u -d '+1 day' +%FT%TZ)" 10.5; lease 100 20 1; check "review extra does not touch a pace above 0" '[ "$(score claude-api)" = 1.0000 ]'
pcfg
check "review extra: run_claude takes Sonnet for an independent review at the lifted pace (score 0.05), not for the self-review" 'grep -qF "!= SELF ] && [ \"\$(llm_pace_score claude-api 2>/dev/null || true)\" = 0.05 ]; then model=sonnet" "$cm/agent-run.sh"'
check "work lane: the refusal in run_claude reads only the task allowlist (claude_api_task_listed), never the lane a second time" 'grep -qF "[ -z \"\${AGENT_ENGINE_FIXED:-}\" ] && ! claude_api_task_listed; then" "$cm/agent-run.sh"'
# llm_work_day_usd (work lane): the real function against the curl stub (the router test stubs it; 31.12 review: it once called a missing helper)
awk '/^llm_work_day_usd\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" > "$w/wfn.sh"
awk '/^curl_bearer\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/wfn.sh"
wday() { ( _llm_sa="$w/sa"; _llm_api=https://x; source "$w/wfn.sh"; llm_work_day_usd ); }
LEASE_CODE=200; export LEASE_CODE
now_iso="$(date -u +%FT%TZ)"; old_iso="$(date -u -d '-2 hours' +%FT%TZ)"
LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/updated\":\"$now_iso\",\"ai-factory/work-day-${today}\":\"1.25\"}}}"; export LEASE_JSON
check "work lane: counter of today is read through the real function" '[ "$(wday)" = 1.25 ]'
LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/updated\":\"$old_iso\",\"ai-factory/work-day-${today}\":\"1.25\"}}}"; export LEASE_JSON
check "work lane: counter not refreshed for 2 h (CronJob dead) = unreadable, not a ceiling that holds" '! wday >/dev/null'
LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/work-day-${today}\":\"1.25\"}}}"; export LEASE_JSON
check "work lane: counter without ai-factory/updated = unreadable" '! wday >/dev/null'
LEASE_JSON='{"metadata":{"annotations":{}}}'; export LEASE_JSON
check "work lane: missing annotation = unreadable (exit 1, nothing printed)" '! wday >/dev/null && [ -z "$(wday)" ]'
LEASE_JSON="{\"metadata\":{\"annotations\":{\"ai-factory/work-day-${today}\":\"1.25\"}}}"; LEASE_CODE=500; export LEASE_JSON LEASE_CODE
check "work lane: Lease HTTP 500 = unreadable" '! wday >/dev/null'
LEASE_CODE=200; export LEASE_CODE
[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "all ok"
