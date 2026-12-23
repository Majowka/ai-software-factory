#!/usr/bin/env bash
# claude-max-probe (CronJob claude-max-probe, every 15 min): has the Claude Max limit come back before the reset date of its block?
# While Lease llm-block-claude or llm-block-claude-soft is active no task calls Claude, so nothing reads the usage and a limit that was
# renewed early (2026-12-23) stayed blocked. This job makes one minimal Haiku call ("Reply with ok", one turn, no tools) with the
# subscription token while a block is active; Claude Code's stream-json carries `rate_limit_event`s with the utilization of the 5-hour
# window and the week (the same events agent-run.sh claude_stream_split reads). The verdict against the factory's thresholds
# (routing.env: CLAUDE_MAX_5H_PCT / CLAUDE_MAX_7D_PCT hard, CLAUDE_MIX_5H_PCT / CLAUDE_MIX_7D_PCT soft, the temporary threshold included)
# goes to the run note of this pod: annotation ai-factory/claude-max-probe = "<epoch> hard=ok|over soft=ok|over h5=<n> d7=<n>".
# Reconcile (agents/reconcile/llm-unblock.sh, switch claude_unblock) lifts the block on `ok`. Fail-closed: no token, a failed or
# limited call, a missing window: nothing is reported and every block stays.
# No call while neither Lease is active. Environment: DRY_RUN (true: print only), PROBE_MODEL (haiku), CONFIG_DIR (/config), CLAUDE_BIN (claude).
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
raw="$(mktemp)"; trap 'rm -f "$raw"' EXIT
printf 'Reply with: ok' | timeout "${PROBE_TIMEOUT:-120}" env CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 \
  "${CLAUDE_BIN:-claude}" -p --model "${PROBE_MODEL:-haiku}" --max-turns 1 --output-format stream-json --verbose \
  --setting-sources user --strict-mcp-config > "$raw" 2>/dev/null
rc=$?
# The last reading of each window (a utilization of at most 1 is a fraction); a reading whose window has reset by now is the old one's
rd="$(jq -Rr 'fromjson? | select(type == "object" and .type == "rate_limit_event") | (.rate_limit_info // .) | select(type == "object")
  | ((.unifiedWindows // {}) | select(type == "object") | to_entries[] | select(.value.utilization? != null) | "\(.key) \(.value.utilization) \(.value.resetsAt // "")"),
    (select(.rateLimitType != null and .utilization != null) | "\(.rateLimitType) \(.utilization) \(.resetsAt // "")")' "$raw" 2>/dev/null \
  | awk '{ v[$1] = $2; r[$1] = $3 } END { for (k in v) print k, v[k], r[k] }')" || rd=""
h5=""; d7=""
while read -r t u rs; do
  [[ "$u" =~ ^[0-9]+([.][0-9]+)?$ ]] || continue
  [[ "$rs" =~ ^[0-9]{10,13}$ ]] && { rs="${rs:0:10}"; [ "$rs" -gt "$now" ] || continue; }
  u="$(awk -v u="$u" 'BEGIN { if (u <= 1) u = u * 100; printf "%d", u + 0.5 }')"
  case "$t" in five_hour) h5="$u" ;; seven_day) d7="$u" ;; esac
done <<<"$rd"
echo "claude-max probe: call rc=${rc}, 5 h ${h5:-?}%, week ${d7:-?}%"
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
