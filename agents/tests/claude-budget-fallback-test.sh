#!/usr/bin/env bash
# claude-api monthly budget used up: the subscription takes its place (llm-slot.sh claude_api_budget_spent, agent-run.sh,
# review-gate.sh). Needs bash, awk.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cm="$root/agents/agent-config"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
mkdir -p "$w/cfg"
export AGENT_CONFIG_DIR="$w/cfg"
awk '/^claude_api_budget_spent\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" > "$w/fn.sh"
spent() { ( P="$1"; llm_spend_pct() { echo "$P"; }; llm_block_until() { echo "${B:-0}"; }; source "$w/fn.sh"; claude_api_budget_spent ); }
echo 'CLAUDE_API_SPENT_ENGINE=claude' > "$w/cfg/routing.env"
check "97 %: claude-api stays" '! spent 97'
check "98 %: the subscription takes over (the Console cut claude-api off at 98.4 %)" 'spent 98'
check "no reading of the spend: claude-api stays" '! spent 0'
check "provider limit (llm-block-claude-api active) at 90 %: the subscription takes over" 'B=$(( $(date +%s) + 3600 )) spent 90'
check "block of claude-api already over: claude-api stays" 'B=$(( $(date +%s) - 60 )); export B; ! spent 90'
echo 'CLAUDE_API_SPENT_ENGINE=' > "$w/cfg/routing.env"
check "empty flag: off" '! spent 120'
awk '/^# Monthly claude-api budget used up:/ { on = 1 } on { print } on && /^fi$/ { exit }' "$cm/agent-run.sh" > "$w/run.sh"
# run <spent rc> <engine> [label] [token] -> "engine home fallback"
run() { ( engine="$2" label="${3:-}" CLAUDE_CODE_OAUTH_TOKEN="${4-x}" log="$w/log" ROUTER_CLAUDE_ENGINE=claude-api CLAUDE_API_FALLBACK=on rc="$1"
  claude_api_budget_spent() { return "$rc"; }; source "$w/run.sh" >/dev/null; echo "$engine $ROUTER_CLAUDE_ENGINE $CLAUDE_API_FALLBACK" ); }
check "agent-run: below the budget nothing changes" '[ "$(run 1 claude-api)" = "claude-api claude-api on" ]'
check "agent-run: used up: claude-api becomes claude, no fallback to claude-api" '[ "$(run 0 claude-api)" = "claude claude off" ]'
check "agent-run: another engine stays" '[ "$(run 0 opencode-free)" = "opencode-free claude off" ]'
check "agent-run: an engine:claude-api label stays" '[ "$(run 0 claude-api engine:claude-api)" = "claude-api claude off" ]'
check "agent-run: without the subscription token nothing changes" '[ "$(run 0 claude-api "" "")" = "claude-api claude-api on" ]'
# claude_api_open: a FALLBACK to claude-api needs credentials AND no active block (mm ci-fix 2026-12-21 00:40Z: fallback -> "usage threshold" -> agy)
awk '/^claude_api_task_(ok|listed)\(\) \{/ { print } /^claude_api_open\(\) \{/ { print }' "$cm/agent-run.sh" > "$w/open.sh"
check "claude_api_open is defined" '[ -s "$w/open.sh" ]'
open() { ( claude_api_ready() { [ "${READY:-1}" = 1 ]; }; llm_block_until() { echo "${B:-0}"; }; pick() { local v="$1"; shift; printf '%s' "${!v:-${1:-}}"; }; source "$w/open.sh"; claude_api_open ); }
check "claude_api_open: credentials, no block: open" 'open'
check "claude_api_open: block active (budget / provider refusal / unreadable Lease): closed" '! B=$(( $(date +%s) + 600 )) open'
check "claude_api_open: block over: open" 'B=$(( $(date +%s) - 5 )) open'
check "claude_api_open: no credentials: closed" '! READY=0 open'
# CLAUDE_API_TASKS: the reserve of the review and the automatic ci-fix (2026-12-26); empty = every task
check "claude_api_open: CLAUDE_API_TASKS lists the task: open" 'task=REVIEW CLAUDE_API_TASKS="REVIEW CI_FIX" open && task=CI_FIX CLAUDE_API_TASKS="REVIEW CI_FIX" open && task=CI_FIX CLAUDE_API_TASKS="REVIEW,CI_FIX" open'
check "claude_api_open: FIX is listed (fix rounds of verify-build after a ci-fix)" 'task=FIX CLAUDE_API_TASKS="REVIEW CI_FIX FIX" open && ! task=FIX CLAUDE_API_TASKS="REVIEW CI_FIX" open'
check "claude_api_open: CLAUDE_API_TASKS does not list the task (plan, implement, fix, triage): closed" '! task=IMPLEMENT CLAUDE_API_TASKS="REVIEW CI_FIX" open && ! task=PLAN CLAUDE_API_TASKS="REVIEW CI_FIX" open && ! task=TRIAGE CLAUDE_API_TASKS="REVIEW CI_FIX" open'
check "claude_api_open: CLAUDE_API_TASKS empty: every task" 'task=IMPLEMENT CLAUDE_API_TASKS="" open && task=PLAN open'
check "claude_api_open: a task name that only contains a listed one (CI_FIX_X) is closed" '! task=CI_FIX_X CLAUDE_API_TASKS="REVIEW CI_FIX" open'
# every entry to claude-api outside the claude-api case itself and the router's own read goes through claude_api_open
left="$(grep -n 'claude_api_ready' "$cm/agent-run.sh" | grep -v '^[0-9]*:claude_api_ready()' | grep -v 'claude_api_ready || { echo "-"' | grep -v '! claude_api_ready' | grep -v 'claude_api_open()' | grep -v ':# ')"
check "agent-run: no fallback to claude-api checks only the credentials (claude_api_ready left in: ${left:-none})" '[ -z "$left" ]'
check "agent-run: engine=claude-api by ROUTER_CLAUDE_ENGINE needs claude_api_open" 'grep -q "ROUTER_CLAUDE_ENGINE claude)\" = claude-api \] && claude_api_open; then" "$cm/agent-run.sh"'
# review-gate.sh: the reviewer follows the same switch
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude-api\n' > "$w/cfg/routing.env"
printf 'llm_block_until() { case "$1" in opencode|agy) echo 9999999999 ;; *) echo 0 ;; esac; }\nllm_spend_pct() { echo 0; }\nclaude_api_budget_spent() { [ "${SPENT:-}" = 1 ]; }\n' > "$w/cfg/llm-slot.sh"
awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/cfg/llm-slot.sh"; printf 'llm_pace_score() { echo 1; return 1; }\n' >> "$w/cfg/llm-slot.sh"
rv() { ( source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
check "review: below the budget claude-api reviews" '[ "$(SPENT=0 rv opencode claude-api)" = claude-api ]'
check "review: used up: the subscription reviews" '[ "$(SPENT=1 rv opencode claude-api)" = claude ]'
# claude-api as the RESERVE (ROUTER_CLAUDE_ENGINE=claude): with OpenCode, Max and agy used up the review goes to claude-api at once (not a start of the fixed Claude that ends rc75)
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=on\n' > "$w/cfg/routing.env"
printf 'llm_block_until() { case "$1" in opencode|agy|claude) echo 9999999999 ;; claude-api) echo "${CAB:-0}" ;; *) echo 0 ;; esac; }\nllm_spend_pct() { echo 0; }\nclaude_api_budget_spent() { [ "${SPENT:-}" = 1 ]; }\n' > "$w/cfg/llm-slot.sh"
awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/cfg/llm-slot.sh"; printf 'llm_pace_score() { echo 1; return 1; }\n' >> "$w/cfg/llm-slot.sh"
check "review reserve: OpenCode, Max, agy blocked: claude-api reviews" '[ "$(rv opencode claude)" = claude-api ]'
check "review reserve: claude-api blocked too: the default reviewer stays (waits)" '[ "$(CAB=9999999999 rv opencode claude)" = claude ]'
check "review reserve: the budget used up (subscription stands in): no claude-api" '[ "$(SPENT=1 rv opencode claude)" = claude ]'
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=off\n' > "$w/cfg/routing.env"
check "review reserve: CLAUDE_API_FALLBACK=off: no claude-api" '[ "$(rv opencode claude)" = claude ]'
# agy before claude-api (CLAUDE_API_TASKS reserve): with OpenCode and Max used up but agy usable the review goes to agy, claude-api keeps its credit
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=on\nROUTER_REVIEW_SPEED_AGY=0.8\n' > "$w/cfg/routing.env"
printf 'llm_block_until() { case "$1" in opencode|claude) echo 9999999999 ;; *) echo 0 ;; esac; }\nllm_spend_pct() { echo 0; }\nclaude_api_budget_spent() { return 1; }\n' > "$w/cfg/llm-slot.sh"
awk '/^llm_engine_score\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/llm-slot.sh" >> "$w/cfg/llm-slot.sh"; printf 'llm_pace_score() { echo 1; return 1; }\n' >> "$w/cfg/llm-slot.sh"
check "review reserve: OpenCode and Max used up, agy usable: agy reviews, not claude-api" '[ "$(rv opencode claude)" = agy ]'
[ "$failed" = 0 ] || { echo "$failed failed"; exit 1; }
