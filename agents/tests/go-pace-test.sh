#!/usr/bin/env bash
# OpenCode Go pace (llm-block.sh go_pace_worst; review-gate.sh review_engine_route with GO_PACE): the weekly and monthly windows are compared with the share
# of their time that has passed; over the pace Go is weighed like Claude above its mix threshold, never stopped. Needs bash, jq, awk.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cm="$root/agents/agent-config"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
awk '/^go_pace_worst\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$root/agents/reconcile/llm-block.sh" > "$w/fn.sh"
now=1798500000
iso() { date -u -d "@$1" +%FT%TZ; }
W=604800; M=2678400
usage() { # <weekly %> <weekly seconds to reset> <monthly %> <monthly seconds to reset>
  printf '{"usage":{"rolling":{"percent":9,"status":"ok","resetsAt":"%s"},"weekly":{"percent":%s,"status":"ok","resetsAt":"%s"},"monthly":{"percent":%s,"status":"ok","resetsAt":"%s"}}}' \
    "$(iso $((now + 3600)))" "$1" "$(iso $((now + $2)))" "$3" "$(iso $((now + $4)))" > "$w/u.json"; }
gp() { ( source "$w/fn.sh"; go_pace_worst "$w/u.json" "${1:-weekly:$W monthly:$M}" "$now" ); }
# the situation of 2026-12-29 09:35Z: weekly 49 % with 5.6 days to the reset (20 % of the week passed), monthly 90 % with 21 days left of 31
usage 49 $((W * 80 / 100)) 90 $((M * 68 / 100))
check "29.12: monthly 90 % at 32 % of its time = pace 281 (weekly 49 / 0.20 = 245 is the lesser)" '[ "$(gp)" = "monthly 281" ]'
usage 30 $((W * 50 / 100)) 40 $((M * 50 / 100))
check "even pace: weekly 30 % at 50 % (60), monthly 40 % at 50 % (80): worst 80" '[ "$(gp)" = "monthly 80" ]'
usage 10 $((W * 97 / 100)) 5 $((M * 97 / 100))
check "less than 5 % of the window passed: not judged" '[ -z "$(gp)" ]'
check "rolling window left out of the default list, judged when named" '[ -n "$(gp "rolling:18000")" ]'
check "no list entry matches: nothing" '[ -z "$(gp "yearly:100")" ]'
printf '{"usage":{"weekly":{"percent":50,"status":"ok"}}}' > "$w/u.json"
check "no resetsAt: nothing" '[ -z "$(gp)" ]'
printf 'not json' > "$w/u.json"
check "bad JSON: nothing, no error" '[ -z "$(gp)" ]'
# review route
awk '/^review_engine_route\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$cm/review-gate.sh" > "$w/rev.sh"
mkdir -p "$w/cfg"; export AGENT_CONFIG_DIR="$w/cfg"
cfg() { printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_ENGINE=claude\nCLAUDE_API_FALLBACK=on\nROUTER_REVIEW_SPEED_AGY=0.8\nROUTER_CLAUDE_SOFT=0.4\nGO_PACE=%s\nROUTER_GO_SOFT=0.3\n' "$1" > "$w/cfg/routing.env"; }
cat > "$w/cfg/llm-slot.sh" <<'S'
llm_block_until() { case "$1" in opencode) echo 0 ;; opencode-soft) [ "${GS:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude-soft) [ "${CS:-}" = 1 ] && echo 9999999999 || echo 0 ;; claude) [ "${CB:-}" = 1 ] && echo 9999999999 || echo 0 ;; agy) [ "${AB:-}" = 1 ] && echo 9999999999 || echo 0 ;; *) echo 0 ;; esac; }
llm_spend_pct() { echo 0; }
claude_api_budget_spent() { return 1; }
S
rv() { ( source "$w/rev.sh"; review_engine_route "$1" "$2" 2>/dev/null ); }
cfg enforce
check "enforce, Go soft (0.3), Claude free: Claude reviews an agy implementation" '[ "$(GS=1 rv agy opencode)" = claude ]'
check "enforce, Go soft (0.3), Claude soft (0.4), agy blocked: Claude (0.4 > 0.3)" '[ "$(GS=1 CS=1 AB=1 rv agy opencode)" = claude ]'
check "enforce, Go soft, Claude and agy blocked, implementation on agy: Go still reviews (never a stop)" '[ "$(GS=1 CB=1 AB=1 rv claude opencode)" = opencode ]'
check "enforce, Go not soft: Go keeps its weight 1 (first in the order)" '[ "$(GS=0 rv agy opencode)" = opencode ]'
cfg observe
check "observe: Go soft changes nothing (Go reviews as before)" '[ "$(GS=1 rv agy opencode)" = opencode ]'
cfg off
check "off: Go soft changes nothing" '[ "$(GS=1 rv agy opencode)" = opencode ]'
[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "all ok"
