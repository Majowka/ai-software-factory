#!/usr/bin/env bash
# Model of the run-dispatcher's engine routing while engines are used up (Lease llm-block-<engine>), written independently of the dispatcher's
# code so a test can compare the two. It reads the same settings of routing.env as the dispatcher (AGENT_ENGINE_DEFAULT, LLM_QUOTA_FALLBACK,
# CLAUDE_API_FALLBACK, LLM_LAST_RESORT, LLM_FREE_LAST_RESORT, LLM_SLOTS_*). Production order: OpenCode Go (default) -> Claude Max (fallback) ->
# claude-api (CLAUDE_API_FALLBACK=on) -> agy (last resort; usable while one of its two pools, agy-gemini / agy-claude, is not used up) -> OpenCode free
# (only fix and ci-fix runs on pull requests of FREE_DEFAULT_REPOS).
# Sourced by agents/tests/engine-block-matrix-test.sh (stubbed cluster) and agents/canary/engine-fallback-canary.sh (live cluster, isolated namespace).

# ef_has "<space separated list>" word
ef_has() { [[ " $1 " == *" $2 "* ]]; }
# ef_conf <routing.env> KEY: the last value of KEY (quotes stripped)
ef_conf() { sed -n "s/^$2=[\"']\{0,1\}\([^\"']*\).*/\1/p" "$1" | tail -n1; }
# ef_slots <routing.env> <ENGINE_SUFFIX>: LLM_SLOTS_<SUFFIX>, 3 when unset or not positive (as the dispatcher)
ef_slots() { local v; v="$(ef_conf "$1" "LLM_SLOTS_$2")"; [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ] && echo "$v" || echo 3; }
# ef_expect "<blocked engines>" <routing.env> -> "default 99" | "<engine> <slots>" | "none"
ef_expect() {
  local b="$1" r="$2" def fb last use=""
  ef_has "$b" agy-gemini && ef_has "$b" agy-claude && b="$b agy"   # agy counts as used up only when both pools are
  def="$(ef_conf "$r" AGENT_ENGINE_DEFAULT)"; def="${def:-opencode}"
  fb="$(ef_conf "$r" LLM_QUOTA_FALLBACK)"; fb="${fb:-none}"
  last="$(ef_conf "$r" LLM_LAST_RESORT)"; last="${last:-none}"
  ef_has "$b" "$def" || { echo "default 99"; return; }
  if [ "$fb" != none ] && [ "$fb" != "$def" ] && ! ef_has "$b" "$fb"; then use="$fb"
  elif [ "$fb" = claude ] && [ "$(ef_conf "$r" CLAUDE_API_FALLBACK)" = on ] && ! ef_has "$b" claude-api; then use=claude-api
  elif [ "$last" != none ] && [ "$last" != "$def" ] && ! ef_has "$b" "$last"; then use="$last"
  elif [ "$(ef_conf "$r" LLM_FREE_LAST_RESORT)" != off ] && ! ef_has "$b" opencode-free && [ "$(ef_conf "$r" LLM_SLOTS_OPENCODE_FREE)" -gt 0 ] 2>/dev/null; then use=opencode-free
  fi
  [ -n "$use" ] || { echo none; return; }
  # agy with its Gemini pool open: LLM_SLOTS_AGY_WIDE (the dispatcher's cap while OpenCode and Claude are used up; the agent narrows it by usage)
  if [ "$use" = agy ] && ! ef_has "$b" agy-gemini && [ "$(ef_conf "$r" LLM_SLOTS_AGY_WIDE)" -gt 0 ] 2>/dev/null; then
    echo "agy $(ef_conf "$r" LLM_SLOTS_AGY_WIDE)"; return
  fi
  echo "$use $(ef_slots "$r" "$(printf '%s' "$use" | tr '[:lower:]-' '[:upper:]_')")"
}
# ef_starts <slots> <MAX_ACTIVE> <REVIEW_LANE>: runs that start in one round out of three waiting non-review runs and one review run (named
# pr-review-agent-*, as in production), on an engine with <slots> slots (99 = no cap, the default engine): the non-review runs take
# min(slots, MAX_ACTIVE, 3); the review runs in its own lane (REVIEW_LANE > 0) on top of that, as the dispatcher does.
ef_starts() { local n=$1; [ "$n" -le "$2" ] || n=$2; [ "$n" -le 3 ] || n=3; [ "${3:-0}" -gt 0 ] && n=$((n + 1)); echo "$n"; }
# ef_api_only "<blocked engines>" <routing.env>: true when the round is the claude-api RESERVE of the dispatcher (api_only): claude-api is the engine
# chosen (see ef_expect), CLAUDE_API_TASKS is not empty and agy, the last resort, is used up too (or none). Then only the review (and the automatic
# ci-fix) runs start; the plan, implement and fix runs wait (2026-12-26). With agy usable the agent routes them to agy and nothing is held back.
ef_api_only() {
  local b="$1" r="$2" last tasks
  ef_has "$b" agy-gemini && ef_has "$b" agy-claude && b="$b agy"
  [ "$(ef_expect "$b" "$r" | cut -d' ' -f1)" = claude-api ] || return 1
  tasks="$(ef_conf "$r" CLAUDE_API_TASKS)"; [ -n "${tasks// /}" ] || return 1
  last="$(ef_conf "$r" LLM_LAST_RESORT)"; last="${last:-none}"
  [ "$last" = none ] || ef_has "$b" "$last"
}
# ef_api_only_starts <REVIEW_LANE>: runs that start in an api_only round out of the three non-review runs and one review run: only the review
ef_api_only_starts() { [ "${1:-0}" -gt 0 ] && echo 1 || echo 0; }
