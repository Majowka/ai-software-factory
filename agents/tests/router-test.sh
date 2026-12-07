#!/usr/bin/env bash
# Router of agent-run.sh (router_remaining / router_pick): the score of an engine is remaining x speed x home bonus; the speed
# counts only for the critical-path tasks. The functions are cut out of the ConfigMap and run with stubs for pick,
# llm_block_until, curl and agy. Needs bash, jq, awk.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
awk '/^    router_remaining\(\) \{/ { on = 1 } on && /^    if \[ "\$\(pick ROUTER off\)" = on \]/ { exit } on { sub(/^    /, ""); print }' "$cm" > "$w/router.sh"
check "the guard: no label, no fixed engine (nofb, AGENT_ENGINE_FIXED), no factory.yaml engine" 'grep -q "pick ROUTER off)\" = on \] && \[ -z \"\${label:-}\" \] && \[ -z \"\$nofb\" \] && \[ -z \"\${AGENT_ENGINE_FIXED:-}\" \] && \[ -z \"\${fc_engine:-}\" \]" "$cm"'
check "router functions found" '[ -s "$w/router.sh" ] && grep -q "^router_pick()" "$w/router.sh"'
mkdir -p "$w/bin" "$w/home"
export HOME="$w/home" PATH="$w/bin:$PATH"
# agy stub: prints a /usage reading from $AGY_5H / $AGY_WEEK
cat > "$w/bin/agy" <<'AG'
#!/usr/bin/env bash
if [ -n "${AGY_HOME_LOG:-}" ]; then
  printf '%s|%s|%s\n' "$HOME" "$(stat -c %a "$HOME" 2>/dev/null || echo ?)" "$([ -f "$HOME/auth" ] && echo yes || echo no)" > "$AGY_HOME_LOG"
fi
[ -z "${AGY_FAIL:-}" ] || exit 1
printf '{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":%s},{"window":"5h","remaining_fraction":%s}]}]}}}' "${AGY_WEEK:-0.8}" "${AGY_5H:-0.9}"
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
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    task="$1"; engine="$2"; CB="$3"; OB="$4"; router_pick && echo "$engine_routed|$route_reason" )
}
sed -i 's/^pick()/pick()/' "$w/h.sh"
export ROUTER_SPEED_OPENCODE=1 ROUTER_SPEED_CLAUDE=1 ROUTER_SPEED_AGY=0.6 ROUTER_CLAUDE_SOFT=0.4 ROUTER_HOME_BONUS=1.1
r="$(run IMPLEMENT opencode none 0)"; check "implement, OpenCode 20% used (80% left counts as full): OpenCode (home engine)" '[[ "$r" == opencode\|* ]]'
r="$(OC_PCT=70 run IMPLEMENT opencode none 0)"; check "implement, OpenCode 70% used: Claude takes over" '[[ "$r" == claude\|* ]]'
r="$(run TRIAGE claude soft 0)"; check "triage, Claude above the mix threshold, OpenCode free: OpenCode (no Claude load)" '[[ "$r" == opencode\|* ]]'
r="$(run PLAN claude none 1)"; check "plan, OpenCode out, Claude fresh: Claude" '[[ "$r" == claude\|* ]]'
r="$(run PLAN claude soft 1)"; check "plan, OpenCode out, Claude above the mix threshold: agy (0.6 > 0.44)" '[[ "$r" == agy\|* ]]'
r="$(run TRIAGE opencode none 1)"; check "triage, OpenCode out: agy (no speed penalty, ties spare Claude), reason is logged" '[[ "$r" == agy\|*"(not-critical;"* ]]'
r="$(run PLAN claude hard 1)"; check "plan, Claude and OpenCode blocked: agy" '[[ "$r" == agy\|* ]]'
r="$(run IMPLEMENT opencode none 0)"; check "agy is not read when it cannot beat OpenCode (critical, 0.6 < 1.1)" '[[ "$r" == opencode\|* && "$r" != *agy=* ]]'
r="$(AGY_5H=0.05 run PLAN claude hard 1 || echo none)"; check "everything blocked or under the reserve: no pick" '[ "$r" = none ]'
echo "$r" > /dev/null
check "router_pick never unpacks AGY_AUTH into shared HOME" '[ ! -e "$w/home/auth" ]'
rem_agy() {
  ( source "$w/h.sh"; source "$w/router.sh"
    llm_block_until() { echo 0; }
    grep() { if [ "$1" = -qw ]; then return 0; fi; command grep "$@"; }
    router_remaining agy )
}
rm -f "$w/agy-home.log"
r="$(AGY_HOME_LOG="$w/agy-home.log" rem_agy)"
IFS='|' read -r agy_h agy_mode agy_has_auth < "$w/agy-home.log"
check "router_remaining agy runs agy in a private (0700) temp HOME with unpacked auth, not shared HOME" \
  '[ -n "$agy_h" ] && [ "$agy_h" != "$w/home" ] && [ "$agy_mode" = 700 ] && [ "$agy_has_auth" = yes ] && [ ! -e "$w/home/auth" ]'
check "router_remaining agy removes the private temp HOME after success" '[ ! -e "$agy_h" ]'
rm -f "$w/agy-home.log"
r="$(AGY_FAIL=1 AGY_HOME_LOG="$w/agy-home.log" rem_agy)"
IFS='|' read -r agy_h_fail _ _ < "$w/agy-home.log"
check "router_remaining agy removes the private temp HOME when agy fails" \
  '[ "$r" = 1 ] && [ -n "$agy_h_fail" ] && [ "$agy_h_fail" != "$w/home" ] && [ ! -e "$agy_h_fail" ]'
mkdir -p "$w/agy-tmp"
r="$(TMPDIR="$w/agy-tmp" AGY_AUTH=not-valid-base64 rem_agy)"
check "router_remaining agy removes the private temp HOME when AGY_AUTH fails to unpack" \
  '[ "$r" = 0 ] && [ -z "$(ls -A "$w/agy-tmp")" ]'

# --- review_engine_route (review-gate.sh): the reviewer is the best engine other than the implementing one -------------------------
awk '/^    review_engine_route\(\) \{/ { on = 1 } on { sub(/^    /, ""); print } on && /^}$/ { exit }' "$cm" > "$w/rev.sh"
check "review_engine_route found" '[ -s "$w/rev.sh" ] && grep -q "^review_engine_route()" "$w/rev.sh"'
mkdir -p "$w/cfg"
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_SOFT=0.4\nROUTER_REVIEW_SPEED_AGY=1.2\n' > "$w/cfg/routing.env"
cat > "$w/cfg/llm-slot.sh" <<'LS'
llm_block_until() { case "$1" in opencode) [ "${B_OC:-0}" = 1 ] && echo 9999999999 || echo 0 ;; agy) [ "${B_AGY:-0}" = 1 ] && echo 9999999999 || echo 0 ;; claude) [ "${B_CL:-0}" = 1 ] && echo 9999999999 || echo 0 ;; claude-soft) [ "${B_CLS:-0}" = 1 ] && echo 9999999999 || echo 0 ;; esac; }
LS
rv() { ( AGENT_CONFIG_DIR="$w/cfg"; source "$w/rev.sh"; review_engine_route "$1" "$2" ); }
check "review: implemented by Claude, OpenCode blocked: agy reviews" '[ "$(B_OC=1 rv claude opencode)" = agy ]'
check "review: implemented by OpenCode, Claude fresh: agy (1.2 > 1, spares Claude)" '[ "$(rv opencode claude)" = agy ]'
check "review: implemented by OpenCode, Claude above the mix threshold (0.4): agy (0.8 > 0.4)" '[ "$(B_CLS=1 rv opencode claude)" = agy ]'
check "review: implemented by Claude, OpenCode and agy both free: agy" '[ "$(rv claude opencode)" = agy ]'
printf 'ROUTER=on\nROUTER_REVIEW=on\nROUTER_CLAUDE_SOFT=0.4\nROUTER_REVIEW_SPEED_AGY=0.8\n' > "$w/cfg/routing.env"
check "review: ROUTER_REVIEW_SPEED_AGY=0.8 (the switch back): Claude fresh wins over agy" '[ "$(rv opencode claude)" = claude ]'
check "review: ROUTER_REVIEW_SPEED_AGY=0.8, Claude above the mix threshold: agy" '[ "$(B_CLS=1 rv opencode claude)" = agy ]'
check "review: implemented by agy, OpenCode blocked: Claude" '[ "$(B_OC=1 rv agy claude)" = claude ]'
check "review: implemented by OpenCode, agy blocked: Claude" '[ "$(B_AGY=1 rv opencode claude)" = claude ]'
check "review: implemented by Claude, OpenCode and agy blocked: the default reviewer" '[ "$(B_OC=1 B_AGY=1 rv claude opencode)" = opencode ]'
printf 'ROUTER=on\nROUTER_REVIEW=off\n' > "$w/cfg/routing.env"
check "review: ROUTER_REVIEW off: the default reviewer" '[ "$(B_OC=1 rv claude opencode)" = opencode ]'
[ "$fails" -eq 0 ] && echo "all tests passed" || { echo "$fails failed"; exit 1; }
