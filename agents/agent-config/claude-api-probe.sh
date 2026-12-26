#!/usr/bin/env bash
# claude-api probe (CronJob claude-api-probe, every 30 min): POST /v1/messages/count_tokens (no tokens billed; checked 2026-12-18: it
# refuses at the usage limit like a real call, GET /v1/models does not), the same WIF login as the agents (one token exchange per run: jti replay
# protection is on). It is the only direct signal of the provider's own state; the spend counter of claude-api-budget is an estimate from the
# run log (2026-12-17: the Console cut claude-api off at 98.4 % of it).
#   refused ("reached your specified API usage limits"): reports claude-api as used up until the date of the message ("regain access on
#     YYYY-MM-DD") or the first day of the next month, 00:00 UTC (run-note annotation ai-factory/quota-claude-api; reconcile writes
#     llm-block-claude-api within a minute and never shortens it)
#   refused ("credit balance is too low", HTTP 400: the plan's API credit of the billing cycle and bought credit used up): reported for
#     CREDIT_BLOCK_SECONDS (3600), since a top-up ends it at any moment; the next probe reports again or finds ok
#   ok / auth (401, 403, token exchange) / error: only the status, in annotation ai-factory/claude-api-probe of the run-note of this pod
# The run-note of this pod is deleted by run-status after about 15 min, so the status annotation lasts that long (the job log has it too).
# To lift a block early (the provider restored access): suspend the CronJob, wait until its run-notes are gone, then delete Lease
# llm-block-claude-api (and the report of claude-api-budget first, see tekton/cronjob-claude-api-budget.yaml).
# Environment: PROBE_FROM_PCT (90), DRY_RUN (true: print only), PROBE_MODEL (claude-haiku-5-5), CURL_BIN (curl), CONFIG_DIR (/config).
set -uo pipefail
cfg="${CONFIG_DIR:-/config}"
[ -r "$cfg/run-note.sh" ] && source "$cfg/run-note.sh" || run_note() { :; }
[ -r "$cfg/llm-slot.sh" ] && source "$cfg/llm-slot.sh"
export HOME="${HOME:-/tmp}"
# No call while the estimate is far from the limit: only from PROBE_FROM_PCT (90) of the budget by our counter, OR while Lease
# llm-block-claude-api is active whatever the counter says (a budget window moved or reset the counter on 2026-12-26: without this the
# probe stopped and a block written from its own refusal could never be lifted by an ok answer, claude_api_unblock_tick)
pct="$(llm_spend_pct 2>/dev/null || echo 0)"; [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
blk="$(llm_block_until claude-api 2>/dev/null || echo 0)"; [[ "$blk" =~ ^[0-9]+$ ]] || blk=0
if [ "$pct" -lt "${PROBE_FROM_PCT:-90}" ] && [ "$blk" -le "$(date +%s)" ]; then echo "claude-api probe: spend ${pct}% < ${PROBE_FROM_PCT:-90}% and no block, no call"; exit 0; fi
credit_secs() { local v="${!1:-3600}"; [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo 3600; }  # seconds of a credit-balance block: a number, else an hour
probe_out="$(mktemp)"; hdr="$(mktemp)"; trap 'rm -f "$probe_out" "$hdr"' EXIT
api="https://api.anthropic.com"
# post <path> <header args...>: body from stdin, answer to $probe_out, prints the HTTP code. No credential in argv.
post() { local path="$1"; shift; "${CURL_BIN:-curl}" -sS -o "$probe_out" -w '%{http_code}' --max-time 60 -H 'content-type: application/json' "$@" --data-binary @- "${api}${path}" 2>/dev/null || true; }
token=""
code="$(jq -n --rawfile a "${ANTHROPIC_IDENTITY_TOKEN_FILE:-/dev/null}" \
  '{grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: ($a | rtrimstr("\n")), federation_rule_id: env.ANTHROPIC_FEDERATION_RULE_ID,
    organization_id: env.ANTHROPIC_ORGANIZATION_ID, service_account_id: env.ANTHROPIC_SERVICE_ACCOUNT_ID}
   + (if (env.ANTHROPIC_WORKSPACE_ID // "") == "" then {} else {workspace_id: env.ANTHROPIC_WORKSPACE_ID} end)' 2>/dev/null | post /v1/oauth/token)"
[ "$code" = 200 ] && token="$(jq -r '.access_token // empty' "$probe_out" 2>/dev/null)"
if [ -n "$token" ]; then
  printf 'authorization: Bearer %s\n' "$token" > "$hdr"; : > "$probe_out"
  code="$(jq -n --arg m "${PROBE_MODEL:-claude-haiku-5-5}" '{model: $m, messages: [{role: "user", content: "hi"}]}' \
    | post /v1/messages/count_tokens -H 'anthropic-version: 2023-06-01' -H "@$hdr")"
  call=count_tokens
else
  call="token exchange"
fi
now="$(date +%s)"
if grep -qiE '(reached|hit) your specified API usage limits?' "$probe_out"; then
  status=refused
  d="$(grep -oiE 'regain access on [0-9]{4}-[0-9]{2}-[0-9]{2}' "$probe_out" | tail -n1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}')"
  until_ts=""; [ -n "$d" ] && until_ts="$(date -u -d "$d 00:00:00" +%s 2>/dev/null || true)"
  if ! [[ "$until_ts" =~ ^[0-9]+$ ]] || [ "$until_ts" -le "$now" ]; then until_ts="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"; fi
elif grep -qiE 'credit balance (is )?too low' "$probe_out"; then
  # No credit (the plan's API credit of the billing cycle and bought credit used up): HTTP 400. A top-up ends it at any moment, so only an hour
  status=refused; refusal="credit balance too low"; until_ts=$(( now + $(credit_secs CREDIT_BLOCK_SECONDS) ))
elif [ -z "$token" ] || [ "$code" = 401 ] || [ "$code" = 403 ]; then status=auth
elif [ "$code" = 200 ]; then status=ok
else status=error
fi
echo "claude-api probe: ${status} (${call} HTTP ${code:-none})${until_ts:+, refused until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')}"
[ "$status" = ok ] || [ "$call $code" = "token exchange 200" ] || head -c 400 "$probe_out" | tr '\n' ' ' | sed 's/^/  /'; echo
[ "${DRY_RUN:-false}" = true ] && { echo "DRY_RUN: nothing written"; exit 0; }
# The report first: it matters more than the status
[ "$status" = refused ] && run_note quota-claude-api "${until_ts} provider refused the probe (${refusal:-specified API usage limits})"
run_note claude-api-probe "${status} $(date -u +%FT%TZ)"
exit 0
