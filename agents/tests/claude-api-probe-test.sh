#!/usr/bin/env bash
# claude-api-probe.sh: status from the answers of the API (curl stubbed) and what goes to the run note. Needs bash, date, jq.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
mkdir -p "$w/cfg"
cat > "$w/cfg/run-note.sh" <<'N'
run_note() { echo "$*" >> "$NOTES"; }
N
# stub of curl: token exchange answers $XC (code) / $XB (body), count_tokens $STUB_CODE / $STUB_BODY; logs url, args and body
cat > "$w/curl" <<'C'
#!/usr/bin/env bash
out=""; url=""; args="$*"
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; @/*) cat "${1#@}" >> "$CALLS" ;; esac; shift; done
printf '%s\nARGS %s\nBODY %s\n' "$url" "$args" "$(cat)" >> "$CALLS"
case "$url" in
  */v1/oauth/token) printf '%s' "${XB:-{\"access_token\":\"tok-secret\"\}}" > "$out"; printf '%s' "${XC:-200}" ;;
  *) printf '%s' "$STUB_BODY" > "$out"; printf '%s' "$STUB_CODE" ;;
esac
C
chmod +x "$w/curl"; printf 'jwt-secret\n' > "$w/jwt"
printf 'llm_spend_pct() { echo "${SPEND:-95}"; }\nllm_block_until() { echo "${BLOCK:-0}"; }\n' > "$w/cfg/llm-slot.sh"
run() { # <count_tokens code> <body> [DRY_RUN]
  NOTES="$w/notes"; CALLS="$w/calls"; : > "$NOTES"; : > "$CALLS"; export NOTES CALLS
  CONFIG_DIR="$w/cfg" CURL_BIN="$w/curl" STUB_CODE="$1" STUB_BODY="$2" DRY_RUN="${3:-false}" ANTHROPIC_IDENTITY_TOKEN_FILE="$w/jwt" \
    ANTHROPIC_FEDERATION_RULE_ID=fdrl ANTHROPIC_ORGANIZATION_ID=org ANTHROPIC_SERVICE_ACCOUNT_ID=svac ANTHROPIC_WORKSPACE_ID=wrk \
    bash "$root/agents/agent-config/claude-api-probe.sh" > "$w/out" 2>&1; }
limit='{"type":"error","error":{"type":"invalid_request_error","message":"You have reached your specified API usage limits.'
run 200 '{"input_tokens":8}'
check "ok: only the status" 'grep -q "^claude-api-probe ok " "$w/notes" && ! grep -q quota "$w/notes"'
check "only the exchange and count_tokens are called, once each" '[ "$(grep "^https" "$w/calls" | tr "\n" " ")" = "https://api.anthropic.com/v1/oauth/token https://api.anthropic.com/v1/messages/count_tokens " ]'
check "exchange body: the projected token and the rule" 'grep -q "\"assertion\": \"jwt-secret\"" "$w/calls" && grep -q "\"workspace_id\": \"wrk\"" "$w/calls"'
check "bearer and version headers sent, no credential in argv or output" 'grep -q "^authorization: Bearer tok-secret" "$w/calls" && grep -q "anthropic-version: 2023-06-01" "$w/calls" && ! grep "^ARGS" "$w/calls" | grep -q secret && ! grep -q secret "$w/out"'
run 401 '{"type":"error","error":{"type":"authentication_error"}}'
check "401: status auth, no block" 'grep -q "^claude-api-probe auth " "$w/notes" && ! grep -q quota "$w/notes"'
XC=400 XB='{"error":"invalid_grant"}' run 200 '{}'
check "exchange refused: auth, count_tokens not called" 'grep -q "^claude-api-probe auth " "$w/notes" && ! grep -q count_tokens "$w/calls"'
run 529 '{"type":"error","error":{"type":"overloaded_error"}}'
check "other answer: status error, no block" 'grep -q "^claude-api-probe error " "$w/notes" && ! grep -q quota "$w/notes"'
run 400 "$limit"' You will regain access on 2999-01-01 at 00:00 UTC."}}'
check "refused with a date: blocked until that date" 'grep -q "^quota-claude-api 32472144000 " "$w/notes" && grep -q "^claude-api-probe refused " "$w/notes"'
nm="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"
run 400 "$limit"'"}}'
check "refused without a date: next month" 'grep -q "^quota-claude-api $nm " "$w/notes"'
run 400 '{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing."}}'
check "credit balance too low: reported for about an hour, with the reason" 'u="$(sed -n "s/^quota-claude-api \([0-9]*\) .*credit balance too low.*/\1/p" "$w/notes")"; [ -n "$u" ] && [ "$u" -gt "$(( $(date +%s) + 3000 ))" ] && [ "$u" -le "$(( $(date +%s) + 3700 ))" ] && grep -q "^claude-api-probe refused " "$w/notes"'
run 400 "$limit"' You will regain access on 2001-01-01."}}'
check "refused with a past date: next month" 'grep -q "^quota-claude-api $nm " "$w/notes"'
run 400 "$limit"'"}}' true
check "DRY_RUN writes nothing" '[ ! -s "$w/notes" ]'
SPEND=50 run 400 "$limit"'"}}'
check "below 90 %: no call, nothing written" '[ ! -s "$w/notes" ] && [ ! -s "$w/calls" ] && grep -q "no call" "$w/out"'
SPEND=2 BLOCK="$(( $(date +%s) + 86400 ))" run 200 '{"input_tokens":8}'
check "below 90 % but llm-block-claude-api active (a budget window reset the counter): the probe still calls and reports ok" 'grep -q "^claude-api-probe ok " "$w/notes" && grep -q count_tokens "$w/calls"'
SPEND=2 BLOCK="$(( $(date +%s) - 60 ))" run 200 '{"input_tokens":8}'
check "below 90 % and the block has ended: no call" '[ ! -s "$w/calls" ] && grep -q "no call" "$w/out"'
[ "$failed" = 0 ] || { echo "failed"; exit 1; }
