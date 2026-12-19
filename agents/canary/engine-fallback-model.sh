#!/usr/bin/env bash
# Model of the run-dispatcher's engine routing while engines are used up (Lease llm-block-<engine>), written independently of the dispatcher's
# code so a test can compare the two. Order: OpenCode Go (default) -> Claude Max -> claude-api (CLAUDE_API_FALLBACK=on) -> agy (usable while one of
# its two pools, agy-gemini / agy-claude, is not used up) -> OpenCode free (only code-writing runs of FREE_DEFAULT_REPOS).
# Sourced by agents/tests/engine-block-matrix-test.sh (stubbed cluster) and agents/canary/engine-fallback-canary.sh (live cluster, isolated namespace).

# ef_has "<space separated list>" word
ef_has() { [[ " $1 " == *" $2 "* ]]; }
# ef_slots <routing.env> <ENGINE_SUFFIX>: LLM_SLOTS_<SUFFIX>
ef_slots() { sed -n "s/^LLM_SLOTS_$2=//p" "$1" | tail -n1; }
# ef_expect "<blocked engines>" <routing.env> -> "default 99" | "<engine> <slots>" | "none"
ef_expect() {
  local b="$1" r="$2"
  ef_has "$b" opencode || { echo "default 99"; return; }
  ef_has "$b" claude || { echo "claude $(ef_slots "$r" CLAUDE)"; return; }
  { ef_has "$b" claude-api || ! grep -q '^CLAUDE_API_FALLBACK=on' "$r"; } || { echo "claude-api $(ef_slots "$r" CLAUDE_API)"; return; }
  { ef_has "$b" agy-gemini && ef_has "$b" agy-claude; } || { echo "agy $(ef_slots "$r" AGY)"; return; }
  ef_has "$b" opencode-free || { echo "opencode-free $(ef_slots "$r" OPENCODE_FREE)"; return; }
  echo none
}
# ef_starts <slots> <MAX_ACTIVE> <REVIEW_LANE>: runs that start in one round out of three waiting non-review runs and one review run, on an engine with
# <slots> slots (99 = no cap, the default engine): the non-review runs take min(slots, MAX_ACTIVE, 3); the review runs in its own lane (REVIEW_LANE > 0)
# on top of that, as the dispatcher does (the lane is not counted against the engine's slots here; the agent step takes the engine slot).
ef_starts() { local n=$1; [ "$n" -le "$2" ] || n=$2; [ "$n" -le 3 ] || n=3; [ "${3:-0}" -gt 0 ] && n=$((n + 1)); echo "$n"; }
