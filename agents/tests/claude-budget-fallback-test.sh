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
# review-gate.sh: the reviewer follows the same switch
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude-api\n' > "$w/cfg/routing.env"
printf 'llm_block_until() { case "$1" in opencode|agy) echo 9999999999 ;; *) echo 0 ;; esac; }\nllm_spend_pct() { echo 0; }\nclaude_api_budget_spent() { [ "${SPENT:-}" = 1 ]; }\n' > "$w/cfg/llm-slot.sh"
rv() { ( source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
check "review: below the budget claude-api reviews" '[ "$(SPENT=0 rv opencode claude-api)" = claude-api ]'
check "review: used up: the subscription reviews" '[ "$(SPENT=1 rv opencode claude-api)" = claude ]'
[ "$failed" = 0 ] || { echo "$failed failed"; exit 1; }
