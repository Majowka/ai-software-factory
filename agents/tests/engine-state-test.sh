#!/usr/bin/env bash
# engine_decide (agents/agent-config/engine-state.sh, stage S1 of ai-factory/engine-state-design-v2.1.md) against the INDEPENDENT model of the
# routing order (agents/canary/engine-fallback-model.sh, ef_expect), for every combination of used-up engines (2^6 = 64, production routing.env),
# plus the helper that reads the Leases (agy folding) and the settings that change the order. The dispatcher is compared with the same model by
# engine-block-matrix-test.sh (which also checks that the observe hook logs no mismatch), so the three agree: dispatcher = model = engine_decide.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0; checks=0
ok() { checks=$((checks + 1)); [ -z "${VERBOSE:-}" ] || echo "ok   $*"; }
bad() { checks=$((checks + 1)); echo "FAIL $*"; fail=1; }
source "$repo_root/agents/agent-config/engine-state.sh"
source "$repo_root/agents/canary/engine-fallback-model.sh"
R="$repo_root/agents/agent-config/routing.env"
ENGINES=(opencode claude claude-api agy-gemini agy-claude opencode-free)

# 1. every combination, production routing
for mask in $(seq 0 $(( (1 << ${#ENGINES[@]}) - 1 ))); do
  b=""; for i in "${!ENGINES[@]}"; do [ $(( (mask >> i) & 1 )) = 1 ] && b="$b ${ENGINES[$i]}"; done
  want="$(ef_expect " ${b# } " "$R")"; got="$(engine_decide "${b# }" "$R")"
  [ "$got" = "$want" ] && ok "blocked [${b# }]: $got" || bad "blocked [${b# }]: engine_decide '$got', model '$want'"
done

# 2. settings that change the order (a copy of routing.env per case)
case_env() { # name, then KEY=VALUE lines to append; prints the path
  local f="$w/$1.env"; cp "$R" "$f"; shift; printf '%s\n' "$@" >> "$f"; echo "$f"
}
for spec in "no-fallback:LLM_QUOTA_FALLBACK=none" "no-capi:CLAUDE_API_FALLBACK=off" "no-last:LLM_LAST_RESORT=none" "no-free:LLM_FREE_LAST_RESORT=off" \
            "free-slots-0:LLM_SLOTS_OPENCODE_FREE=0" "agy-narrow:LLM_SLOTS_AGY_WIDE=0" "fb-claude-api:LLM_QUOTA_FALLBACK=claude-api"; do
  f="$(case_env "${spec%%:*}" "${spec#*:}")"
  for mask in $(seq 0 $(( (1 << ${#ENGINES[@]}) - 1 ))); do
    b=""; for i in "${!ENGINES[@]}"; do [ $(( (mask >> i) & 1 )) = 1 ] && b="$b ${ENGINES[$i]}"; done
    want="$(ef_expect " ${b# } " "$f")"; got="$(engine_decide "${b# }" "$f")"
    [ "$got" = "$want" ] || bad "${spec%%:*}, blocked [${b# }]: engine_decide '$got', model '$want'"
  done
  ok "setting ${spec%%:*}: 64 combinations agree with the model"
done

# 3. es_blocked_list: Lease list -> blocked engines (expired leases ignored, agy folded when both pools are used up)
now="$(date +%s)"
lease() { jq -cn --arg e "$1" --arg u "$(date -u -d "@$(( now + $2 ))" +%FT%TZ)" '{metadata: {name: ("llm-block-" + $e), labels: {"ai-factory/llm-block": $e}, annotations: {"ai-factory/until": $u}}}'; }
{ lease opencode 3600; lease claude -60; lease agy-gemini 600; lease agy-claude 600; lease claude-api 7200; } | jq -s '{items: .}' > "$w/leases.json"
[ "$(es_blocked_list "$w/leases.json")" = "agy-claude agy-gemini claude-api opencode agy" ] && ok "es_blocked_list: expired claude ignored, both agy pools fold into agy" \
  || bad "es_blocked_list gave '$(es_blocked_list "$w/leases.json")'"
{ lease agy-gemini 600; } | jq -s '{items: .}' > "$w/leases1.json"
[ "$(es_blocked_list "$w/leases1.json")" = "agy-gemini" ] && ok "es_blocked_list: one agy pool does not fold" || bad "es_blocked_list one pool: '$(es_blocked_list "$w/leases1.json")'"
printf 'not json' > "$w/bad.json"
es_blocked_list "$w/bad.json" >/dev/null 2>&1 && bad "es_blocked_list answered for broken JSON" || ok "es_blocked_list: broken JSON is an error, not an empty list"

# 4. the log line
[ "$(engine_decide_why none)" = "no engine can take a task" ] && ok "engine_decide_why none" || bad "engine_decide_why none"

[ "$fail" = 0 ] && echo "engine-state-test: ${checks} checks passed" || { echo "engine-state-test: FAILED"; exit 1; }
