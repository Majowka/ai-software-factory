#!/usr/bin/env bash
# Router of agent-run.sh (router_pick / agy_remaining): the score of an engine is llm_engine_score (llm-slot.sh: blocks and pace), agy by its
# /usage reading x 0.6 on the critical path. The functions are cut out of the ConfigMap and run with stubs for pick, llm_block_until,
# llm_pace_score and agy. Needs bash, jq, awk.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/agent-config"
awk '/^agy_pool_re\(\) \{/ { on = 1 } on && /^if \[ "\$\(pick ROUTER off\)" = on \]/ { exit } on { print }' "$cm/agent-run.sh" > "$w/router.sh"
check "the guard: no label, no fixed engine (nofb, AGENT_ENGINE_FIXED), no factory.yaml engine" 'grep -q "pick ROUTER off)\" = on \] && \[ -z \"\${label:-}\" \] && \[ -z \"\$nofb\" \] && \[ -z \"\${AGENT_ENGINE_FIXED:-}\" \] && \[ -z \"\${fc_engine:-}\" \]" "$cm/agent-run.sh"'
check "router functions found" '[ -s "$w/router.sh" ] && grep -q "^router_pick()" "$w/router.sh"'
mkdir -p "$w/bin" "$w/home"
export HOME="$w/home" PATH="$w/bin:$PATH"
# agy stub: prints a /usage reading from $AGY_5H / $AGY_WEEK (or $AGY_USAGE_RAW); handles task calls too
cat > "$w/bin/agy" <<'AG'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = /usage ]; then
  if [ -n "${AGY_HOME_LOG:-}" ]; then
    printf '%s|%s|%s\n' "$HOME" "$(stat -c %a "$HOME" 2>/dev/null || echo ?)" "$([ -f "$HOME/auth" ] && echo yes || echo no)" > "$AGY_HOME_LOG"
  fi
  [ -z "${AGY_FAIL:-}" ] || exit 1
  if [ -n "${AGY_USAGE_COUNT:-}" ]; then
    n="$(cat "$AGY_USAGE_COUNT" 2>/dev/null || echo 0)"
    echo $(( n + 1 )) > "$AGY_USAGE_COUNT"
  fi
  if [ -n "${AGY_USAGE_RAW+x}" ]; then
    printf '%s' "$AGY_USAGE_RAW"
  else
    printf '{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":%s,"reset_time":"%s"},{"window":"5h","remaining_fraction":%s,"reset_time":"%s"}]}]}}}' \
      "${AGY_WEEK:-0.8}" "${AGY_WEEK_RESET:-}" "${AGY_5H:-0.9}" "${AGY_5H_RESET:-}"
  fi
  exit 0
fi
if [ "${1:-}" = -p ] && [ -n "${AGY_CAPTURED_PROMPT:-}" ]; then
  pf="$(sed -nE 's/.*in the file ([^ ]+)\. Read.*/\1/p' <<<"${2:-}")"
  [ -n "${AGY_CAPTURED_PATH:-}" ] && printf '%s' "$pf" > "$AGY_CAPTURED_PATH"
  [ -n "$pf" ] && [ -f "$pf" ] && cp "$pf" "$AGY_CAPTURED_PROMPT"
fi
[ -z "${AGY_CALL_LOG:-}" ] || printf '%s\n' "$*" | grep -oE -- '--model [^ ]+' >> "$AGY_CALL_LOG" || echo "--model default" >> "$AGY_CALL_LOG"
if [ -n "${AGY_FAIL_GEMINI:-}" ] && ! grep -q -- 'claude-' <<<"$*"; then
  printf '{"status":"ERROR","error":"You have exhausted your quota on this model","num_turns":0}\n'; exit 1
fi
printf '{"status":"SUCCESS","response":"ok","num_turns":1,"duration_seconds":1,"usage":{"input_tokens":1,"output_tokens":1}}\n'
AG
cat > "$w/bin/curl" <<'CU'
#!/usr/bin/env bash
printf '{"usage":{"rolling":{"status":"%s","percent":%s},"weekly":{"status":"ok","percent":10}}}' "${OC_STATUS:-ok}" "${OC_PCT:-20}"
CU
chmod +x "$w/bin/"*
printf 'x' | base64 > "$w/auth"; tar -czf "$w/a.tgz" -C "$w" auth 2>/dev/null; export AGY_AUTH="$(base64 -w0 "$w/a.tgz")"
export CLAUDE_CODE_OAUTH_TOKEN=t OPENCODE_API_KEY=k
cat > "$w/h.sh" <<'H'
pick() { local v="$1"; shift; printf '%s' "${!v:-${1:-}}"; }
H
run() { # <task> <engine> <claude block: none|soft|hard> <oc block 0/1> -> route_reason
  ( source "$w/h.sh"; source "$w/router.sh"
    llm_block_until() { case "$1:$CB:$OB" in claude:hard:*) echo 9999999999 ;; claude-soft:soft:*|claude-soft:hard:*) echo 9999999999 ;; opencode:*:1) echo 9999999999 ;; *) echo 0 ;; esac; }
    eval "$(awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh")"
    llm_pace_score() { [ "${GO_PACE:-}${CA_PACE:-}" = unread ] && return 1; case "$1" in opencode) [ "${GO_PACE:-1}" = unread ] && return 1; echo "${GO_PACE:-1}" ;; claude-api) [ "${CA_PACE:-1}" = unread ] && return 1; echo "${CA_PACE:-1}" ;; esac; }
    claude_api_budget_spent() { return 1; }
    claude_api_open() { return 1; }
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    task="$1"; engine="$2"; CB="$3"; OB="$4"; router_pick && echo "$engine_routed|$route_reason" )
}
sed -i 's/^pick()/pick()/' "$w/h.sh"
r="$(run IMPLEMENT opencode none 0)"; check "implement, Go with room (pace 1): OpenCode (a tie goes to the first)" '[[ "$r" == opencode\|* ]]'
r="$(GO_PACE=unread run IMPLEMENT opencode none 0)"; check "implement, Go pace unreadable (0.5): Max wins over Go" '[[ "$r" == claude\|* ]]'
r="$(GO_PACE=0 run IMPLEMENT opencode none 0)"; check "implement, Go over its pace (0): Claude takes over" '[[ "$r" == claude\|* ]]'
r="$(run TRIAGE claude soft 0)"; check "triage, Claude above the mix threshold, OpenCode free: OpenCode (no Claude load)" '[[ "$r" == opencode\|* ]]'
r="$(run PLAN claude none 1)"; check "plan, OpenCode out, Claude fresh: Claude" '[[ "$r" == claude\|* ]]'
r="$(run PLAN claude soft 1)"; check "plan, OpenCode out, Claude above the mix threshold: agy (0.6 > 0.4)" '[[ "$r" == agy\|* ]]'
r="$(run TRIAGE opencode none 1)"; check "triage, OpenCode out: Claude (a tie goes to Max before agy), reason is logged" '[[ "$r" == claude\|*"(not-critical;"* ]]'
r="$(run PLAN claude hard 1)"; check "plan, Claude and OpenCode blocked: agy" '[[ "$r" == agy\|* ]]'
r="$(run IMPLEMENT opencode none 0)"; check "agy is not read when it cannot beat OpenCode (critical, 0.6 < 1)" '[[ "$r" == opencode\|* && "$r" != *agy=* ]]'
r="$(AGY_5H=0.05 run PLAN claude hard 1 || echo none)"; check "everything blocked or under the reserve: no pick" '[ "$r" = none ]'
r="$(
  ( source "$w/h.sh"
    claude_api_ready() { [ -n "${ANTHROPIC_API_KEY:-}" ]; }
    claude_api_task_ok() { return 0; }
    claude_api_open() { claude_api_ready && claude_api_task_ok; }
    source "$w/router.sh"
    llm_block_until() { [ "$1" = opencode ] && echo 9999999999 || echo 0; }
    eval "$(awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh")"
    llm_pace_score() { echo 1; }; claude_api_budget_spent() { return 1; }
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    ROUTER_CLAUDE_ENGINE=claude-api ANTHROPIC_API_KEY=k task=PLAN engine=claude-api
    router_pick && echo "$engine_routed|$route_reason" )
)"
check "ROUTER_CLAUDE_ENGINE=claude-api picks claude-api over claude OAuth" '[[ "$r" == claude-api\|* ]]'
echo "$r" > /dev/null
# claude-api as the RESERVE (2026-12-26): ROUTER_CLAUDE_ENGINE=claude, CLAUDE_API_TASKS="REVIEW CI_FIX"
ca() { # <task> <claude block: none|hard> -> routed engine | claude_api_open rc
  ( source "$w/h.sh"
    claude_api_ready() { [ -n "${ANTHROPIC_API_KEY:-}" ]; }
    source "$w/router.sh"
    eval "$(awk '/^claude_api_task_ok\(\) \{/ { print } /^claude_api_open\(\) \{/ { print } /^claude_api_work_task\(\) \{/ { print } /^claude_api_work_(active|agy_first)\(\) \{/ { on = 1 } on { print } on && /^}$/ { on = 0 }' "$cm_agent_run")"
    llm_work_day_usd() { [ "${WORK_USD:-0}" = unread ] && return 1; echo "${WORK_USD:-0}"; }
    llm_block_until() { case "$1:$CB" in claude:hard|claude-soft:hard) echo 9999999999 ;; opencode:*) echo 9999999999 ;; agy-*) [ -n "${AGY_BLOCKED:-}" ] && echo 9999999999 || echo 0 ;; *) echo 0 ;; esac; }
    eval "$(awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh")"
    llm_pace_score() { [ "${CA_PACE:-1}" = unread ] && return 1; echo "${CA_PACE:-1}"; }; claude_api_budget_spent() { return 1; }
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    pick() { local v="$1"; shift; printf '%s' "${!v:-${1:-}}"; }
    CB="$2"; task="$1"; engine=claude; ROUTER_CLAUDE_ENGINE=claude CLAUDE_API_TASKS="REVIEW CI_FIX FIX" ANTHROPIC_API_KEY=k CLAUDE_CODE_OAUTH_TOKEN=t LLM_LAST_RESORT=agy
    export LLM_LAST_RESORT ROUTER_CLAUDE_ENGINE CLAUDE_API_TASKS ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
    r="$(router_pick && echo "$engine_routed" || echo none)"; claude_api_open && o=open || o=closed; echo "$r $o" )
}
cm_agent_run="$repo_root/agents/agent-config/agent-run.sh"
r="$(ca PLAN none)"; check "reserve: Max open, plan: Claude Max, never claude-api" '[[ "$r" == "claude "* ]]'
r="$(ca REVIEW none)"; check "pace: Max open, review, claude-api under its daily pace (score 1): claude-api first (a tie goes before Max)" '[[ "$r" == "claude-api "* ]]'
r="$(CA_PACE=unread ca REVIEW none)"; check "pace: claude-api pace unreadable (no CLAUDE_API_PACE_END): score 0, Claude Max" '[[ "$r" == "claude "* ]]'
r="$(CA_PACE=0 ca REVIEW none)"; check "pace: Max open, review, claude-api over its daily pace (0): Claude Max" '[[ "$r" == "claude "* ]]'
r="$(CLAUDE_MODEL=haiku ca CI_FIX none)"; check "pace: ci-fix (on Haiku) may run on claude-api (CLAUDE_API_TASKS) while under the pace" '[[ "$r" == "claude-api "* ]]'
r="$(CLAUDE_API_TASKS="" ca PLAN none)"; check "pace: CLAUDE_API_TASKS empty (every task may use claude-api): plan still not claude-api" '[[ "$r" != "claude-api "* ]]'
r="$(CLAUDE_API_TASKS="" ca IMPLEMENT none)"; check "pace: CLAUDE_API_TASKS empty: implement still not claude-api" '[[ "$r" != "claude-api "* ]]'
r="$(CLAUDE_API_TASKS="" ca TRIAGE none)"; check "pace: CLAUDE_API_TASKS empty: triage still not claude-api" '[[ "$r" != "claude-api "* ]]'
r="$(ca IMPLEMENT none)"; check "pace: implement never goes to claude-api even with the pace at 1 (0 steps)" '[[ "$r" == "claude "* ]]'
r="$(ca PLAN hard)"; check "pace: plan with Max blocked never goes to claude-api" '[[ "$r" != "claude-api "* ]]'
r="$(ca FIX none)"; check "pace: fix on Sonnet (CLAUDE_MODEL=sonnet): not claude-api, it would eat the share of the reviews" '[[ "$r" == "claude "* ]]'
r="$(CLAUDE_MODEL=haiku ca FIX none)"; check "pace: fix on Haiku: claude-api" '[[ "$r" == "claude-api "* ]]'
r="$(CLAUDE_MODEL=haiku ca CI_FIX none)"; check "pace: ci-fix on Haiku: claude-api" '[[ "$r" == "claude-api "* ]]'
r="$(CLAUDE_MODEL=sonnet ca CI_FIX none)"; check "pace: ci-fix on Sonnet: Claude Max" '[[ "$r" == "claude "* ]]'
r="$(CLAUDE_MODEL=sonnet CLAUDE_API_MODEL=haiku ca FIX none)"; check "pace: fix with CLAUDE_API_MODEL=haiku: claude-api" '[[ "$r" == "claude-api "* ]]'
r="$(ca REVIEW hard)"; check "reserve: Max blocked, OpenCode blocked: the review may fall back to claude-api (open)" '[[ "$r" == *" open" ]]'
r="$(ca CI_FIX hard)"; check "reserve: Max blocked: the ci-fix may fall back to claude-api (open)" '[[ "$r" == *" open" ]]'
r="$(ca IMPLEMENT hard)"; check "reserve: Max blocked: the implementation never falls back to claude-api (closed)" '[[ "$r" == *" closed" ]]'
r="$(ca PLAN hard)"; check "reserve: Max blocked: the plan never falls back to claude-api (closed)" '[[ "$r" == *" closed" ]]'
r="$(ca FIX hard)"; check "reserve: Max blocked: a fix round of verify-build may fall back to claude-api (open; the dispatcher starts no person's fix on it)" '[[ "$r" == *" open" ]]'
r="$(ca TRIAGE hard)"; check "reserve: Max blocked: triage never falls back to claude-api (closed)" '[[ "$r" == *" closed" ]]'
r="$(CLAUDE_MODEL=haiku ca CI_FIX hard)"; check "pace: ci-fix (Haiku), Max and OpenCode blocked, claude-api under its pace: claude-api (a tie goes before agy)" '[[ "$r" == "claude-api "* ]]'
r="$(CLAUDE_MODEL=haiku CA_PACE=0 ca CI_FIX hard)"; check "pace: ci-fix, Max and OpenCode blocked, claude-api over its pace: agy" '[[ "$r" == "agy "* ]]'
# The work lane (CLAUDE_API_WORK=on until CLAUDE_API_WORK_UNTIL): plan, implement and fix may use claude-api (Haiku forced in run_claude) only where the dispatcher's api_only
# round works: agy (the last resort) blocked, the day's counter readable and under 1.5 x the ceiling, UNTIL (+ 2 h of grace) ahead; triage never. Off / expired / unreadable = closed.
fut="$(date -u -d '+2 hours' +%FT%TZ)"; past="$(date -u -d '-3 hours' +%FT%TZ)"
lane() { CLAUDE_API_WORK=on CLAUDE_API_WORK_UNTIL="${LANE_UNTIL:-$fut}" AGY_BLOCKED="${AGY_BLOCKED-1}" ca "$@"; }
r="$(lane PLAN hard)"; check "work lane on, agy blocked: Max blocked, the plan may fall back to claude-api (open)" '[[ "$r" == *" open" ]]'
r="$(lane IMPLEMENT hard)"; check "work lane on, agy blocked: the implementation may fall back to claude-api (open)" '[[ "$r" == *" open" ]]'
r="$(lane TRIAGE hard)"; check "work lane on: triage still never on claude-api (closed)" '[[ "$r" == *" closed" ]]'
r="$(lane PLAN hard)"; check "work lane on, agy blocked: the plan is routed to claude-api (nothing else scores)" '[[ "$r" == "claude-api "* ]]'
r="$(lane FIX none)"; check "work lane on, Max open: fix on Sonnet goes to Max, not to claude-api (a tie never goes to the work lane)" '[[ "$r" == "claude "* ]]'
r="$(lane PLAN none)"; check "work lane on, Max open: the plan goes to Max, never to claude-api in a tie" '[[ "$r" == "claude "* ]]'
r="$(AGY_BLOCKED= lane PLAN hard)"; check "work lane on, agy NOT blocked (a usable pool): agy takes the plan first, claude-api closed (no bypass of the dispatcher's api_only round)" '[[ "$r" == *" closed" ]]'
r="$(WORK_USD=3.5 lane PLAN hard)"; check "work lane: today's work spend 3.5 (< 1.5 x 3): a started run may go on (open)" '[[ "$r" == *" open" ]]'
r="$(WORK_USD=4.6 lane PLAN hard)"; check "work lane: today's work spend 4.6 (>= 1.5 x 3): closed for the agent too" '[[ "$r" == *" closed" ]]'
r="$(WORK_USD=unread lane PLAN hard)"; check "work lane: the counter is unreadable: closed (fail closed)" '[[ "$r" == *" closed" ]]'
r="$(LANE_UNTIL="$past" lane PLAN hard)"; check "work lane on but UNTIL 3 h ago (2 h of grace over): the plan is closed again" '[[ "$r" == *" closed" ]]'
r="$(LANE_UNTIL="$(date -u -d '-1 hour' +%FT%TZ)" lane PLAN hard)"; check "work lane: a run that started before UNTIL may end within the 2 h of grace (open)" '[[ "$r" == *" open" ]]'
r="$(LANE_UNTIL="not-a-date" lane PLAN hard)"; check "work lane on with an unreadable end: closed" '[[ "$r" == *" closed" ]]'
r="$(CLAUDE_API_WORK=off CLAUDE_API_WORK_UNTIL="$fut" AGY_BLOCKED=1 ca PLAN hard)"; check "work lane off: the plan stays closed whatever UNTIL says" '[[ "$r" == *" closed" ]]'
r="$(lane REVIEW hard)"; check "work lane on: the review is unaffected (open)" '[[ "$r" == *" open" ]]'
r="$(AGY_BLOCKED= lane REVIEW hard)"; check "work lane on, agy usable: the review keeps its reserve (open)" '[[ "$r" == *" open" ]]'
check "router_pick never unpacks AGY_AUTH into shared HOME" '[ ! -e "$w/home/auth" ]'
rem_agy() {
  ( source "$w/h.sh"; source "$w/router.sh"
    llm_block_until() { echo 0; }
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    agy_remaining )
}
rm -f "$w/agy-home.log"
r="$(AGY_HOME_LOG="$w/agy-home.log" rem_agy)"
IFS='|' read -r agy_h agy_mode agy_has_auth < "$w/agy-home.log"
check "agy_remaining runs agy in a private (0700) temp HOME with unpacked auth, not shared HOME" \
  '[ -n "$agy_h" ] && [ "$agy_h" != "$w/home" ] && [ "$agy_mode" = 700 ] && [ "$agy_has_auth" = yes ] && [ ! -e "$w/home/auth" ]'
check "agy_remaining removes the private temp HOME after success" '[ ! -e "$agy_h" ]'
rm -f "$w/agy-home.log"
r="$(AGY_FAIL=1 AGY_HOME_LOG="$w/agy-home.log" rem_agy)"
IFS='|' read -r agy_h_fail _ _ < "$w/agy-home.log"
check "agy_remaining removes the private temp HOME when agy fails" \
  '[ "$r" = 1 ] && [ -n "$agy_h_fail" ] && [ "$agy_h_fail" != "$w/home" ] && [ ! -e "$agy_h_fail" ]'
mkdir -p "$w/agy-tmp"
r="$(TMPDIR="$w/agy-tmp" AGY_AUTH=not-valid-base64 rem_agy)"
check "agy_remaining removes the private temp HOME when AGY_AUTH fails to unpack" \
  '[ "$r" = 0 ] && [ -z "$(ls -A "$w/agy-tmp")" ]'

# --- review_engine_route (review-gate.sh): the reviewer is the best engine other than the implementing one -------------------------
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
check "review_engine_route found" '[ -s "$w/rev.sh" ] && grep -q "^review_engine_route()" "$w/rev.sh"'
mkdir -p "$w/cfg"
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_REVIEW_SPEED_AGY=1.2\n' > "$w/cfg/routing.env"
cat > "$w/cfg/llm-slot.sh" <<'LS'
llm_block_until() { case "$1" in opencode) [ "${B_OC:-0}" = 1 ] && echo 9999999999 || echo 0 ;; agy) [ "${B_AGY:-0}" = 1 ] && echo 9999999999 || echo 0 ;; claude) [ "${B_CL:-0}" = 1 ] && echo 9999999999 || echo 0 ;; claude-soft) [ "${B_CLS:-0}" = 1 ] && echo 9999999999 || echo 0 ;; esac; }
llm_spend_pct() { echo "${SPEND:-0}"; }
llm_pace_score() { echo "${GO_PACE:-1}"; }
claude_api_budget_spent() { return 1; }
LS
awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/cfg/llm-slot.sh"
rv() { ( AGENT_CONFIG_DIR="$w/cfg"; source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
check "review: implemented by Claude, OpenCode blocked: agy reviews" '[ "$(B_OC=1 rv claude opencode)" = agy ]'
check "review: implemented by OpenCode, Claude fresh: agy (1.2 > 1, spares Claude)" '[ "$(rv opencode claude)" = agy ]'
check "review: implemented by OpenCode, Claude above the mix threshold (0.4): agy (0.8 > 0.4)" '[ "$(B_CLS=1 rv opencode claude)" = agy ]'
check "review: implemented by Claude, OpenCode and agy both free: agy" '[ "$(rv claude opencode)" = agy ]'
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_REVIEW_SPEED_AGY=0.8\n' > "$w/cfg/routing.env"
check "review: ROUTER_REVIEW_SPEED_AGY=0.8 (the switch back): Claude fresh wins over agy" '[ "$(rv opencode claude)" = claude ]'
check "review: ROUTER_REVIEW_SPEED_AGY=0.8, Claude above the mix threshold: agy" '[ "$(B_CLS=1 rv opencode claude)" = agy ]'
check "review: implemented by agy, OpenCode blocked: Claude" '[ "$(B_OC=1 rv agy claude)" = claude ]'
check "review: implemented by OpenCode, agy blocked: Claude" '[ "$(B_AGY=1 rv opencode claude)" = claude ]'
check "review: implemented by Claude, OpenCode and agy blocked: the Claude family stands in (less independent)" '[ "$(B_OC=1 B_AGY=1 rv claude opencode)" = claude ]'
check "review: implemented by opencode-free, agy blocked: Claude (never opencode)" '[ "$(B_AGY=1 rv opencode-free claude)" = claude ]'
check "review: implemented by opencode-free (default opencode), agy blocked: Claude (never opencode)" '[ "$(B_AGY=1 rv opencode-free opencode)" = claude ]'
check "review: implemented by opencode-free, Claude soft-blocked: agy (never opencode)" '[ "$(B_CLS=1 rv opencode-free claude)" = agy ]'
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_REVIEW_SPEED_AGY=0.8\nROUTER_CLAUDE_ENGINE=claude-api\n' > "$w/cfg/routing.env"
check "review: ROUTER_CLAUDE_ENGINE=claude-api reviews opencode via claude-api" '[ "$(rv opencode claude-api)" = claude-api ]'
check "review: ROUTER_CLAUDE_ENGINE=claude-api never reviews claude via claude-api" '[ "$(B_OC=1 rv claude opencode)" = agy ]'
check "review: claude-api at 49% of the monthly budget: still claude-api" '[ "$(SPEND=49 rv opencode claude-api)" = claude-api ]'
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_REVIEW_SPEED_AGY=0.8\nROUTER_CLAUDE_ENGINE=claude-api\n' > "$w/cfg/routing.env"
check "review: ROUTER_CLAUDE_ENGINE=claude-api never reviews claude-api via claude-api" '[ "$(B_OC=1 rv claude-api opencode)" = agy ]'
printf 'ROUTER=on\nROUTER_REVIEW=off\n' > "$w/cfg/routing.env"
check "review: ROUTER_REVIEW off: the default reviewer" '[ "$(B_OC=1 rv claude opencode)" = opencode ]'

# --- agy bug regressions (issue #426): empty /usage, cached /usage, stall_guard raw/err + prune, agy policy prompt, isolated prompt copy ---
awk '/^agy_quota_re=/ { on = 1 } on && /^# Router / { exit } on { print }' "$cm/agent-run.sh" > "$w/run_agy.sh"
awk '/^stall_guard_start\(\) \{/ { on = 1 } on && /^# classify_failure / { exit } on { print }' "$cm/agent-run.sh" > "$w/stall.sh"
cp "$cm/agent-policy.sh" "$w/policy.sh"
check "agy helpers extracted" '[ -s "$w/run_agy.sh" ] && [ -s "$w/stall.sh" ] && [ -s "$w/policy.sh" ]'

cat > "$w/agy_env.sh" <<'AE'
llm_block_until() { echo 0; }
llm_block_set() { printf '%s %s %s\n' "$1" "$2" "$3" >> "$BLOCK_LOG"; }
llm_slot_acquire() { :; }
llm_slot_release() { :; }
out_of_time() { return 1; }
run_note() { :; }
engine_cleanup() { :; }
stall_guard_start() { :; }
stall_guard_stop() { :; }
usage_add() { :; }
classify_failure() { transient=""; }
run_seconds() { echo 10; }
grep() { if [ "$1" = -qw ] && [ "${2:-}" = pclmulqdq ]; then return 0; fi; command grep "$@"; }
engine_session=()
ran=()
rc=0; transient=""; retry_after=0; used=""; bug=""; t_note="t"; calls=1
AE

# 1. empty /usage fraction does not block agy (missing buckets and non-numeric fractions)
check "empty /usage fraction does not block agy" '(
  export HOME="$w/home-empty" BLOCK_LOG="$w/block-empty.log"
  mkdir -p "$HOME"; rm -f "$BLOCK_LOG"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/run_agy.sh"
  task=IMPLEMENT; engine=agy; log="$w/empty.log"; prompt_file="$w/empty-prompt.txt"
  printf "task prompt" > "$prompt_file"
  AGY_USAGE_RAW='\''{"command":{"data":{"groups":[{"name":"Gemini Models"}]}}}'\'' run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 0 ] && [ ! -s "$BLOCK_LOG" ] || exit 1
  AGY_USAGE_RAW='\''{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":"?"},{"window":"weekly","remaining_fraction":null}]}]}}}'\'' run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 0 ] && [ ! -s "$BLOCK_LOG" ]
)'

# 2. usage read once (agy_remaining caches /usage for run_agy; below-reserve blocks agy directly)
check "usage read once" '(
  export HOME="$w/home-once" BLOCK_LOG="$w/block-once.log" AGY_USAGE_COUNT="$w/usage-count"
  mkdir -p "$HOME"; rm -f "$BLOCK_LOG" "$AGY_USAGE_COUNT"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/router.sh"; source "$w/run_agy.sh"
  llm_block_until() { case "$1" in claude|claude-soft|opencode) echo 9999999999 ;; *) echo 0 ;; esac; }
  task=PLAN; engine=claude; log="$w/once.log"; prompt_file="$w/once-prompt.txt"
  printf "plan prompt" > "$prompt_file"
  router_pick && [ "$engine_routed" = agy ] || exit 1
  engine="$engine_routed"; run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 0 ] && [ "$(cat "$AGY_USAGE_COUNT" 2>/dev/null)" = 1 ] || exit 1
  # below reserve in agy_remaining blocks agy directly with reset time
  rm -f "$BLOCK_LOG"
  rem="$(AGY_5H=0.05 AGY_5H_RESET=2099-12-08T00:00:00Z agy_remaining)"
  want_ts="$(date -d "2099-12-08T00:00:00Z" +%s)"
  [ "$rem" = 0 ] && grep -q "^agy-gemini ${want_ts} " "$BLOCK_LOG"
)'

# 2b. two independent pools: Gemini below the reserve -> the Claude pool of agy takes the task (its own model), blocks per pool
USAGE_BOTH='{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0,"reset_time":"2099-12-08T00:00:00Z"},{"window":"5h","remaining_fraction":1,"disabled":true}]},{"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":0.5,"reset_time":"2099-12-25T00:00:00Z"},{"window":"5h","remaining_fraction":1}]}]}}}'
check "agy: Gemini pool empty, Claude pool free: the task runs on the Claude pool, only Gemini is blocked" '(
  export HOME="$w/home-pools" BLOCK_LOG="$w/block-pools.log" AGY_CALL_LOG="$w/calls-pools.log"
  mkdir -p "$HOME"; rm -f "$BLOCK_LOG" "$AGY_CALL_LOG"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/run_agy.sh"
  llm_block_until() { echo 0; }
  claude_auth_refused="";   task=IMPLEMENT; engine=agy; log="$w/pools.log"; prompt_file="$w/pools-prompt.txt"; printf "x" > "$prompt_file"
  AGY_USAGE_RAW="$USAGE_BOTH" run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 0 ] && grep -q "claude-sonnet-5-5-medium" "$AGY_CALL_LOG" && grep -q "^agy-gemini " "$BLOCK_LOG" && ! grep -q "^agy-claude " "$BLOCK_LOG"
)'
check "agy: both pools closed: rc 75, quota" '(
  export HOME="$w/home-pools2" BLOCK_LOG="$w/block-pools2.log" AGY_CALL_LOG="$w/calls-pools2.log"
  mkdir -p "$HOME"; rm -f "$BLOCK_LOG" "$AGY_CALL_LOG"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/run_agy.sh"
  llm_block_until() { case "$1" in agy-claude) echo 9999999999 ;; *) echo 0 ;; esac; }
  claude_auth_refused="";   task=IMPLEMENT; engine=agy; log="$w/pools2.log"; prompt_file="$w/pools2-prompt.txt"; printf "x" > "$prompt_file"
  AGY_USAGE_RAW="$USAGE_BOTH" run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 75 ] && [ "$transient" = quota ] && [ ! -s "$AGY_CALL_LOG" ]
)'
check "agy: Gemini refuses on the call (quota), the Claude pool takes it in the same run" '(
  export HOME="$w/home-pools3" BLOCK_LOG="$w/block-pools3.log" AGY_CALL_LOG="$w/calls-pools3.log" AGY_FAIL_GEMINI=1
  mkdir -p "$HOME"; rm -f "$BLOCK_LOG" "$AGY_CALL_LOG"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/run_agy.sh"
  llm_block_until() { echo 0; }
  claude_auth_refused="";   task=IMPLEMENT; engine=agy; log="$w/pools3.log"; prompt_file="$w/pools3-prompt.txt"; printf "x" > "$prompt_file"
  AGY_USAGE_RAW="{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini Models\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":0.9},{\"window\":\"5h\",\"remaining_fraction\":0.9}]},{\"name\":\"Claude and GPT models\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":0.5},{\"window\":\"5h\",\"remaining_fraction\":1}]}]}}}" run_agy "" >/dev/null 2>&1
  [ "$rc" -eq 0 ] && grep -q "^agy-gemini " "$BLOCK_LOG" && grep -q "claude-sonnet-5-5-medium" "$AGY_CALL_LOG"
)'
check "agy: Claude pool has its own, larger reserve (weekly 35% < 40%: closed; Gemini keeps 10%)" '(
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/run_agy.sh"
  task=IMPLEMENT
  u="{\"command\":{\"data\":{\"groups\":[{\"name\":\"Gemini Models\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":0.35},{\"window\":\"5h\",\"remaining_fraction\":0.9}]},{\"name\":\"Claude and GPT models\",\"buckets\":[{\"window\":\"weekly\",\"remaining_fraction\":0.35},{\"window\":\"5h\",\"remaining_fraction\":0.9}]}]}}}"
  AGY_MIN_WEEKLY_PCT_CLAUDE=40
  read -r g _ _ <<<"$(agy_pool_gate "$u" gemini)"; read -r c _ _ <<<"$(agy_pool_gate "$u" claude)"
  [ "$g" = 0 ] && [ "$c" -gt "$(date +%s)" ]
)'
check "llm_block_until agy: closed only when both pools are" '(
  src="$(awk "/^llm_block_until\\(\\) \\{/ { on = 1 } on && /^# llm_spend_pct/ { exit } on { print }" "$cm/llm-slot.sh")"
  _llm_sa=/nonexistent
  eval "$src"
  t="$w/lbtmp"; mkdir -p "$t"; export TMPDIR="$t"
  now=$(date +%s)
  echo $((now+100)) > "$t/llm-block-agy-gemini"
  [ "$(llm_block_until agy)" = 0 ] || exit 1
  echo $((now+500)) > "$t/llm-block-agy-claude"
  [ "$(llm_block_until agy)" = $((now+100)) ] && [ "$(llm_block_until agy-claude)" = $((now+500)) ]
)'

# 3. stall guard watches agy raw/err and ignores .git and node_modules
check "stall guard watches agy raw/err" '(
  export HOME="$w/home-sg" AGENT_STALL_MINUTES=1 AGENT_STALL_SECONDS=2 AGENT_STALL_CHECK_SECONDS=1 AGENT_RATE_QUIET_SECONDS=999
  mkdir -p "$HOME" "$w/sg1" "$w/sg2/.git" "$w/sg2/node_modules"
  source "$w/stall.sh"
  quota_re="^$"; rate_re="^$"; log="$w/sg.log"; engine_sid_file="$w/sg-sid"; : > "$engine_sid_file"
  # 3a: updates to $raw and $err keep stall_guard from firing
  (
    cd "$w/sg1"
    stall_flag="$w/sg1-flag"; out="$w/sg1-out"; raw="$w/sg1-raw"; err="$w/sg1-err"
    : > "$out"; : > "$raw"; : > "$err"; rm -f "$stall_flag"
    stall_guard_start
    sleep 0.6; echo a >> "$raw"
    sleep 1.0; echo b >> "$err"
    sleep 1.0; echo c >> "$raw"
    sleep 0.7
    stall_guard_stop
    [ ! -f "$stall_flag" ]
  ) || exit 1
  # 3b: updates only under .git and node_modules are ignored (stall_guard fires)
  (
    cd "$w/sg2"
    stall_flag="$w/sg2-flag"; out="$w/sg2-out"; raw="$w/sg2-raw"; err="$w/sg2-err"
    : > "$out"; : > "$raw"; : > "$err"; rm -f "$stall_flag"
    stall_guard_start
    for _ in 1 2 3 4 5 6 7; do
      sleep 0.5
      echo x >> .git/index
      echo y >> node_modules/pkg
      [ -f "$stall_flag" ] && break
    done
    stall_guard_stop
    [ -f "$stall_flag" ] && [ "$(cat "$stall_flag")" = stalled ]
  )
)'

# 4. agy prompt without LSP (other engines keep LSP wording)
check "agy prompt without LSP" '(
  source "$w/policy.sh"
  p_agy="$(engine=agy agent_policy_prompt IMPLEMENT)"
  p_agy2="$(agent_policy_prompt IMPLEMENT agy)"
  p_claude="$(engine=claude agent_policy_prompt IMPLEMENT)"
  p_oc="$(engine=opencode agent_policy_prompt IMPLEMENT)"
  ! grep -qiE "LSP|refuses the first edit|documentSymbol|findReferences" <<<"$p_agy" \
    && ! grep -qiE "LSP|refuses the first edit|documentSymbol|findReferences" <<<"$p_agy2" \
    && grep -q "targeted tests" <<<"$p_agy" \
    && grep -q "refuses the first edit" <<<"$p_claude" \
    && grep -q "LSP tool" <<<"$p_claude" \
    && grep -q "refuses the first edit" <<<"$p_oc"
)'

# 5. fallback prompt has no duplicate skill (run_agy leaves $prompt_file unchanged)
check "fallback prompt has no duplicate skill" '(
  export HOME="$w/home-fb" BLOCK_LOG="$w/block-fb.log" AGY_CAPTURED_PROMPT="$w/fb-agy-prompt.txt" AGY_CAPTURED_PATH="$w/fb-agy-path.txt"
  mkdir -p "$HOME/.claude/skills/code-review"; rm -f "$BLOCK_LOG" "$AGY_CAPTURED_PROMPT" "$AGY_CAPTURED_PATH"
  printf "Review skill body\n" > "$HOME/.claude/skills/code-review/SKILL.md"
  source "$w/h.sh"; source "$w/agy_env.sh"; source "$w/policy.sh"; source "$w/run_agy.sh"
  task=REVIEW; engine=agy; log="$w/fb.log"; prompt_file="$w/fb-prompt.txt"
  base_prompt="Base review prompt"
  printf "%s%s" "$base_prompt" "$(agent_policy_prompt "$task")" > "$prompt_file"
  orig="$(cat "$prompt_file")"
  run_agy "" >/dev/null 2>&1
  agy_path="$(cat "$AGY_CAPTURED_PATH")"
  [ "$rc" -eq 0 ] \
    && [ "$(cat "$prompt_file")" = "$orig" ] \
    && ! grep -q "Review skill (inlined)" "$prompt_file" \
    && grep -q "Review skill (inlined)" "$AGY_CAPTURED_PROMPT" \
    && grep -q "Review skill body" "$AGY_CAPTURED_PROMPT" \
    && ! grep -qiE "LSP tool|refuses the first edit" "$AGY_CAPTURED_PROMPT" \
    && [ "$agy_path" != "$prompt_file" ] \
    && [ ! -e "$agy_path" ]
)'

[ "$fails" -eq 0 ] && echo "all tests passed" || { echo "$fails failed"; exit 1; }
