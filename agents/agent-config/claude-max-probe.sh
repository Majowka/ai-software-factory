#!/usr/bin/env bash
# claude-max-probe (CronJob claude-max-probe, every 15 min): has the Claude Max limit come back before the reset date of its block?
# While Lease llm-block-claude or llm-block-claude-soft is active no task calls Claude, so nothing reads the usage and a limit that was
# renewed early (2026-12-23) stayed blocked. This job makes one minimal Messages API call (about 35 tokens, max_tokens 1) with the
# subscription token while a block is active and reads the unified rate-limit headers of the answer (5-hour window and week). The verdict against the factory's thresholds
# (routing.env: CLAUDE_MAX_5H_PCT / CLAUDE_MAX_7D_PCT hard, CLAUDE_MIX_5H_PCT / CLAUDE_MIX_7D_PCT soft, the temporary threshold included)
# goes to the run note of this pod: annotation ai-factory/claude-max-probe = "<epoch> hard=ok|over soft=ok|over h5=<n> d7=<n>".
# Reconcile (agents/reconcile/llm-unblock.sh, switch claude_unblock) lifts the block on `ok`. Fail-closed: no token, a failed or
# limited call, a missing window: nothing is reported and every block stays.
# No call while neither Lease is active. Environment: DRY_RUN (true: print only), PROBE_MODEL (claude-haiku-5-5), CONFIG_DIR (/config), CURL_BIN (curl).
set -uo pipefail
cfg="${CONFIG_DIR:-/config}"
[ -r "$cfg/run-note.sh" ] && source "$cfg/run-note.sh" || run_note() { :; }
[ -r "$cfg/llm-slot.sh" ] && source "$cfg/llm-slot.sh"
set -a; [ -r "$cfg/routing.env" ] && source "$cfg/routing.env"; set +a
export HOME="${HOME:-/tmp}"
now="$(date +%s)"
hard_until="$(llm_block_until claude 2>/dev/null || echo 0)"; soft_until="$(llm_block_until claude-soft 2>/dev/null || echo 0)"
[[ "$hard_until" =~ ^[0-9]+$ ]] || hard_until=0; [[ "$soft_until" =~ ^[0-9]+$ ]] || soft_until=0
if [ "$hard_until" -le "$now" ] && [ "$soft_until" -le "$now" ]; then echo "claude-max probe: no Claude block active, no call"; exit 0; fi
[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || { echo "claude-max probe: no CLAUDE_CODE_OAUTH_TOKEN, no call"; exit 0; }
raw="$(mktemp)"; hdr="$(mktemp)"; auth="$(mktemp)"; trap 'rm -f "$raw" "$hdr" "$auth"' EXIT
# One direct call of the Messages API, not `claude -p` (which carries Claude Code's whole default prompt and tools: Kamil 2026-12-23, a waste of
# subscription tokens). A one-line system prompt, "hi" and max_tokens 1 are about 35 input tokens (measured 2026-12-23: input_tokens 34). The answer's
# headers anthropic-ratelimit-unified-{5h,7d}-{utilization,reset} give both windows (a fraction of 1). The OAuth token of the subscription needs
# the oauth beta header and Claude Code's identity line as the system prompt. The token goes in a 0600 file (-H @file), never in argv.
( umask 077; printf 'authorization: Bearer %s\n' "$CLAUDE_CODE_OAUTH_TOKEN" > "$auth" )
code="$("${CURL_BIN:-curl}" -sS -o "$raw" -D "$hdr" -w '%{http_code}' --max-time "${PROBE_TIMEOUT:-60}" -H 'content-type: application/json' \
  -H 'anthropic-version: 2023-06-01' -H 'anthropic-beta: oauth-2025-04-20' -H "@$auth" \
  --data "$(jq -cn --arg m "${PROBE_MODEL:-claude-haiku-5-5}" '{model: $m, max_tokens: 1, system: "You are Claude Code, Anthropic'"'"'s official CLI for Claude.", messages: [{role: "user", content: "hi"}]}')" \
  "${CLAUDE_API_URL:-https://api.anthropic.com}/v1/messages" 2>/dev/null)" || code=000
rc=0; [ "$code" = 200 ] || rc="$code"
# A header's value (case-insensitive name), CR removed
hv() { grep -i "^anthropic-ratelimit-unified-$1:" "$hdr" | tail -n1 | cut -d: -f2- | tr -d ' \r'; }
h5=""; d7=""
for w in 5h 7d; do
  u="$(hv "$w-utilization")"; rs="$(hv "$w-reset")"
  [[ "$u" =~ ^[0-9]+([.][0-9]+)?$ ]] || continue
  # a window whose reset has passed is the old one's
  { [[ "$rs" =~ ^[0-9]{10}$ ]] && [ "$rs" -gt "$now" ]; } || continue
  u="$(awk -v u="$u" 'BEGIN { printf "%d", u * 100 + 0.5 }')"
  case "$w" in 5h) h5="$u" ;; 7d) d7="$u" ;; esac
done
echo "claude-max probe: HTTP ${code}, 5 h ${h5:-?}%, week ${d7:-?}%"
# A call that did not end cleanly (timeout, limit, crash) lifts nothing, whatever readings it printed before
if [ "$rc" != 0 ]; then echo "claude-max probe: the call failed (rc ${rc}): block stays"; exit 0; fi
if [ -z "$h5" ] || [ -z "$d7" ]; then echo "claude-max probe: a window has no reading (limited call, other stream): block stays"; exit 0; fi
# thresholds as claude_usage_apply: temporary threshold while CLAUDE_MAX_PCT_TEMP_UNTIL is in the future
max5="${CLAUDE_MAX_5H_PCT:-50}"; max7="${CLAUDE_MAX_7D_PCT:-70}"
if [[ "${CLAUDE_MAX_PCT_TEMP_UNTIL:-0}" =~ ^[0-9]+$ ]] && [ "${CLAUDE_MAX_PCT_TEMP_UNTIL:-0}" -gt "$now" ]; then
  [[ "${CLAUDE_MAX_5H_PCT_TEMP:-}" =~ ^[0-9]{1,3}$ ]] && max5="$CLAUDE_MAX_5H_PCT_TEMP"
  [[ "${CLAUDE_MAX_7D_PCT_TEMP:-}" =~ ^[0-9]{1,3}$ ]] && max7="$CLAUDE_MAX_7D_PCT_TEMP"
fi
soft5="${CLAUDE_MIX_5H_PCT:-35}"; soft7="${CLAUDE_MIX_7D_PCT:-50}"
hard=over; [ "$h5" -lt "$max5" ] && [ "$d7" -lt "$max7" ] && hard=ok
soft=over; [ "$h5" -lt "$soft5" ] && [ "$d7" -lt "$soft7" ] && soft=ok
# a hard threshold under the soft one would lift the soft block while the hard one holds
[ "$hard" = over ] && soft=over
echo "claude-max probe: hard ${hard} (thresholds ${max5}% / ${max7}%), soft ${soft} (${soft5}% / ${soft7}%)"
[ "${DRY_RUN:-false}" = true ] && { echo "DRY_RUN: nothing written"; exit 0; }
run_note claude-max-probe "${now} hard=${hard} soft=${soft} h5=${h5} d7=${d7}"
exit 0
