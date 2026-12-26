#!/usr/bin/env bash
# engine_decide: ONE function that says which engine takes new work while engines are used up (Lease llm-block-<engine>), written as the
# single place the routing order lives (design: ai-factory/engine-state-design-v2.1.md, stage S1). In S1 it only OBSERVES: the dispatcher
# runs it next to its own decision and logs `engine-state mismatch` when they differ (switch ENGINE_STATE in routing.env: off | observe).
# Nothing reads its answer to start or stop a run. Pure: it reads routing.env and the list of blocked engines, no cluster call.
#
#   engine_decide "<blocked engines, space separated>" <routing.env>
#     -> "default 99"          the default engine (OpenCode Go) is usable: every task goes the normal way
#        "<engine> <slots>"    the default is used up; this engine takes the tasks within its slots
#        "none"                no engine can take a task: runs wait (reason: engine_decide_why)
# Blocked names are the label values of Leases llm-block-<engine>; agy counts as used up when its own Lease is or BOTH pools are
# (llm-block-agy-gemini and llm-block-agy-claude), see es_blocked_list.
# Order after the default: LLM_QUOTA_FALLBACK, claude-api (CLAUDE_API_FALLBACK=on after claude), LLM_LAST_RESORT (agy), OpenCode free
# (LLM_FREE_LAST_RESORT != off and LLM_SLOTS_OPENCODE_FREE > 0; it takes only code-writing runs, the caller applies that).
# Known differences from other readers of the same Leases (the test lists them, they are the work of the next stage):
#   mirror_quota_until (mirror.sh) does not know agy or free; next_engine (pipeline-pr-review-agent) has its own order; the dispatcher also
#   leaves OpenCode free out when every egress IP is blocked (free_egress_select), which engine_decide does not see (it logs a mismatch then).

es_conf() { sed -n "s/^$2=[\"']\{0,1\}\([^\"']*\).*/\1/p" "$1" 2>/dev/null | tail -n1; }
es_in() { [[ " $1 " == *" $2 "* ]]; }

# es_blocked_list <llm-block Lease list JSON file>: the engines used up now (until in the future), agy folded as described above
es_blocked_list() {
  local b
  b="$(jq -r --argjson now "$(date +%s)" '[.items[]? | select((.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0) > $now)
    | .metadata.labels["ai-factory/llm-block"] // empty] | unique | join(" ")' "$1" 2>/dev/null)" || return 1
  if es_in "$b" agy-gemini && es_in "$b" agy-claude && ! es_in "$b" agy; then b="$b agy"; fi
  echo "$b"
}

# es_slots <routing.env> <SUFFIX>: LLM_SLOTS_<SUFFIX>; 3 when unset or not positive
es_slots() { local v; v="$(es_conf "$1" "LLM_SLOTS_$2")"; if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ]; then echo "$v"; else echo 3; fi; }

engine_decide() {
  local b="$1" r="$2" def fb last capi cand="" e
  es_in "$b" agy-gemini && es_in "$b" agy-claude && ! es_in "$b" agy && b="$b agy"
  def="$(es_conf "$r" AGENT_ENGINE_DEFAULT)"; def="${def:-opencode}"
  es_in "$b" "$def" || { echo "default 99"; return 0; }
  fb="$(es_conf "$r" LLM_QUOTA_FALLBACK)"; fb="${fb:-none}"
  last="$(es_conf "$r" LLM_LAST_RESORT)"; last="${last:-none}"
  capi="$(es_conf "$r" CLAUDE_API_FALLBACK)"
  # candidates in order, each only when configured
  [ "$fb" = none ] || [ "$fb" = "$def" ] || cand="$fb"
  [ "$fb" = claude ] && [ "$capi" = on ] && cand="$cand claude-api"
  [ "$last" = none ] || [ "$last" = "$def" ] || cand="$cand $last"
  if [ "$(es_conf "$r" LLM_FREE_LAST_RESORT)" != off ] && [ "$(es_conf "$r" LLM_SLOTS_OPENCODE_FREE)" -gt 0 ] 2>/dev/null; then cand="$cand opencode-free"; fi
  # The dispatcher takes the fallback; claude-api only when the fallback itself is used up (first usable candidate of the list wins,
  # except that a usable fallback ends the search before claude-api is looked at)
  for e in $cand; do
    es_in "$b" "$e" && continue
    if [ "$e" = agy ] && ! es_in "$b" agy-gemini && [ "$(es_conf "$r" LLM_SLOTS_AGY_WIDE)" -gt 0 ] 2>/dev/null; then
      echo "agy $(es_conf "$r" LLM_SLOTS_AGY_WIDE)"; return 0
    fi
    echo "$e $(es_slots "$r" "$(printf '%s' "$e" | tr '[:lower:]-' '[:upper:]_')")"; return 0
  done
  echo none
}

# engine_decide_why <decision>: one line for the log
engine_decide_why() { case "$1" in default*) echo "default engine usable" ;; none) echo "no engine can take a task" ;; *) echo "on ${1%% *}, ${1##* } slots" ;; esac; }
