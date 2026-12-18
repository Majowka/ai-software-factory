#!/usr/bin/env bash
# claude-api probe (CronJob claude-api-probe, every 30 min): one tiny real call to claude-api (Haiku, a few tokens), the same WIF login
# as the agents. It is the only direct signal of the provider's own state; the spend counter of claude-api-budget is an estimate from the
# run log (2026-12-17: the Console cut claude-api off at 98.4 % of it).
#   refused ("reached your specified API usage limits"): reports claude-api as used up until the date of the message ("regain access on
#     YYYY-MM-DD") or the first day of the next month, 00:00 UTC (run-note annotation ai-factory/quota-claude-api; reconcile writes
#     llm-block-claude-api within a minute and never shortens it)
#   ok / auth (401, 403, token exchange) / error: only the status, in annotation ai-factory/claude-api-probe of the run-note of this pod
# Environment: PROBE_FROM_PCT (90), DRY_RUN (true: print only), PROBE_MODEL (haiku), CLAUDE_BIN (claude), CONFIG_DIR (/config).
set -uo pipefail
cfg="${CONFIG_DIR:-/config}"
[ -r "$cfg/run-note.sh" ] && source "$cfg/run-note.sh" || run_note() { :; }
[ -r "$cfg/llm-slot.sh" ] && source "$cfg/llm-slot.sh"
export HOME="${HOME:-/tmp}"
# Costs nothing while the estimate is far from the limit: only from PROBE_FROM_PCT (90) of the monthly budget by our counter, or while
# the engine is blocked (to see when it works again), does it make the call
pct="$(llm_spend_pct 2>/dev/null || echo 0)"; [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
if [ "$pct" -lt "${PROBE_FROM_PCT:-90}" ]; then echo "claude-api probe: spend ${pct}% < ${PROBE_FROM_PCT:-90}%, no call"; exit 0; fi
probe_out="$(mktemp)"; trap 'rm -f "$probe_out"' EXIT
printf 'ok' | env -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY timeout 120 "${CLAUDE_BIN:-claude}" -p --model "${PROBE_MODEL:-haiku}" \
  --system-prompt "Reply with the single word ok." --tools "" --output-format json > "$probe_out" 2>&1
rc=$?
now="$(date +%s)"
if grep -qiE '(reached|hit) your specified API usage limits?' "$probe_out"; then
  status=refused
  d="$(grep -oiE 'regain access on [0-9]{4}-[0-9]{2}-[0-9]{2}' "$probe_out" | tail -n1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}')"
  until_ts=""; [ -n "$d" ] && until_ts="$(date -u -d "$d 00:00:00" +%s 2>/dev/null || true)"
  if ! [[ "$until_ts" =~ ^[0-9]+$ ]] || [ "$until_ts" -le "$now" ]; then until_ts="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"; fi
elif grep -qiE 'API Error: (401|403)|authentication_error|Token exchange failed|invalid (api key|bearer token)' "$probe_out"; then status=auth
elif [ "$rc" -eq 0 ] && grep -q '"is_error": *false' "$probe_out"; then status=ok
else status=error
fi
echo "claude-api probe: ${status} (rc ${rc})${until_ts:+, refused until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')}"
[ "$status" = ok ] || head -c 400 "$probe_out" | tr '\n' ' ' | sed 's/^/  /'; echo
[ "${DRY_RUN:-false}" = true ] && { echo "DRY_RUN: nothing written"; exit 0; }
run_note claude-api-probe "${status} $(date -u +%FT%TZ)"
[ "$status" = refused ] && run_note quota-claude-api "${until_ts} provider refused the probe (specified API usage limits)"
exit 0
