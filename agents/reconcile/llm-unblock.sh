#!/usr/bin/env bash
# Early end of a used-up Claude Max limit. Until now Lease llm-block-claude (hard, 50 % of the 5 h window / 70 % of the week) and
# llm-block-claude-soft (mix threshold) ran to the reset date taken from the last reading of a running task; once blocked no task calls
# Claude, so nothing read the usage again and a limit renewed early (2026-12-23) stayed blocked.
# The CronJob claude-max-probe (agents/agent-config/claude-max-probe.sh) measures both windows with one minimal Haiku call while a block
# is active and reports the verdict on its run note: annotation ai-factory/claude-max-probe = "<epoch> hard=ok|over soft=ok|over h5=<n> d7=<n>".
# claude_unblock_tick lifts the block (llm_block_clear) when the verdict is ok. Fail-closed: no or stale report, an unreadable verdict, a block
# written after the reading: nothing changes. Switch `claude_unblock` (mode.sh): off | observe (default: logs, writes nothing) | enforce.
# Needs kapi/api, NAMESPACE (ns), mode, llm_block_clear (llm-block.sh) and the run notes in $STATE/notes.json (quota_tick lists them just before).
CLAUDE_UNBLOCK_MAX_AGE="${CLAUDE_UNBLOCK_MAX_AGE:-5400}"

# claude_unblock_verdict <notes.json> <now>: only from a run note of a claude-max-probe pod (annotation ai-factory/pod, set by run_note from HOSTNAME);
# any other pod of the same ServiceAccount cannot lift a block with a hand-written report. "<epoch> <hard> <soft> <h5> <d7>" of the newest fresh report, nothing when there is none
claude_unblock_verdict() {
  jq -r --argjson now "$2" --argjson max "$CLAUDE_UNBLOCK_MAX_AGE" '[.items[]? | select((.metadata.annotations["ai-factory/pod"] // "") | startswith("claude-max-probe-"))
      | .metadata.annotations["ai-factory/claude-max-probe"] // empty
      | capture("^(?<t>[0-9]{9,11}) hard=(?<hard>ok|over) soft=(?<soft>ok|over) h5=(?<h5>[0-9]{1,3}) d7=(?<d7>[0-9]{1,3})$")?
      | select((.t | tonumber) <= $now + 60 and (.t | tonumber) >= $now - $max)]
    | sort_by(.t | tonumber) | last // empty | "\(.t) \(.hard) \(.soft) \(.h5) \(.d7)"' "$1" 2>/dev/null
}

claude_unblock_tick() {
  local m v t hard soft h5 d7 engine verdict rc now
  m="$(mode claude_unblock)"; [ "$m" != off ] || return 0
  [ -s "$STATE/notes.json" ] || return 0
  now="$(date +%s)"
  v="$(claude_unblock_verdict "$STATE/notes.json" "$now")"; [ -n "$v" ] || return 0
  read -r t hard soft h5 d7 <<<"$v"
  for engine in claude claude-soft; do
    verdict="$hard"; [ "$engine" = claude-soft ] && verdict="$soft"
    [ "$verdict" = ok ] || continue
    # a block that this reading may lift: still running, written before the reading
    if [ "$m" = observe ]; then
      code="$(api GET "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases/llm-block-${engine}" "$LB_DIR/probe-lease.json")"
      [ "$code" = 200 ] || continue
      jq -e --argjson now "$now" --argjson t "$t" '(.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0) > $now
        and ((.metadata.annotations["ai-factory/set-at"] // "0" | tonumber? // 0) <= $t)' "$LB_DIR/probe-lease.json" >/dev/null 2>&1 \
        && echo "$(date -u +%FT%TZ) ${engine} block would be lifted (observe): 5 h ${h5}%, week ${d7}% (reading $(date -u -d "@${t}" +%FT%TZ))"
      continue
    fi
    llm_block_clear "$engine" "Claude: odczyt sondy ${h5}% okna 5 h, ${d7}% tygodnia, poniżej progu (blokada zdjęta przed resetem)" \
      "reconcile (claude-max-probe)" "$t"; rc=$?
    [ "$rc" != 0 ] || echo "$(date -u +%FT%TZ) ${engine} block lifted: 5 h ${h5}%, week ${d7}% (reading $(date -u -d "@${t}" +%FT%TZ))"
  done
  return 0
}

# claude-api: early end of a block that the provider's refusal caused. The CronJob claude-api-probe (agents/agent-config/claude-api-probe.sh)
# reports "refused" (quota-claude-api, the date of the message or the first of the next month) and, on every later run, "ok <ISO time>" on its
# run note (annotation ai-factory/claude-api-probe) when count_tokens answers 200. Before this, nothing lifted the block on "ok": the Lease ran to the
# date of the refusal (2026-12-17 -> 2027-01-01) although the provider took calls again on 2026-12-25.
# Lifted only when ALL hold: the report is from a claude-api-probe pod and fresh; the block is running and was written by a claude-api-probe report
# before the reading; no report of quota-claude-api by any pod other than the probe (the budget job, a refused agent) is on the run notes - the 100 USD month budget is not touched by this, and
# claude_api_budget_spent (the counter, 98 %) keeps working whatever the Lease says. Same switch as above (claude_unblock).
# claude_api_probe_ok <notes.json> <now>: epoch of the newest fresh "ok" report of a claude-api-probe pod, nothing when there is none
claude_api_probe_ok() {
  jq -r --argjson now "$2" --argjson max "$CLAUDE_UNBLOCK_MAX_AGE" '[.items[]? | select((.metadata.annotations["ai-factory/pod"] // "") | startswith("claude-api-probe-"))
      | .metadata.annotations["ai-factory/claude-api-probe"] // empty
      | capture("^ok (?<t>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$")? | (.t | fromdateiso8601? // empty)
      | select(. <= $now + 60 and . >= $now - $max)] | max // empty' "$1" 2>/dev/null
}

claude_api_unblock_tick() {
  local m t now code by rc
  m="$(mode claude_unblock)"; [ "$m" != off ] || return 0
  [ -s "$STATE/notes.json" ] || return 0
  now="$(date +%s)"
  t="$(claude_api_probe_ok "$STATE/notes.json" "$now")"; [ -n "$t" ] || return 0
  # a report of quota-claude-api from any pod other than the probe (the budget job writes the persistent note run-note-claude-api-budget with pod
  # "claude-api-budget"; an agent that was refused reports too): the budget or another reason may hold the block, the probe's HTTP 200 does not lift it
  jq -e '[.items[]? | select((.metadata.annotations["ai-factory/pod"] // "") | startswith("claude-api-probe-") | not)
      | select(.metadata.annotations["ai-factory/quota-claude-api"] != null)] | length > 0' "$STATE/notes.json" >/dev/null 2>&1 && return 0
  code="$(api GET "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases/llm-block-claude-api" "$LB_DIR/probe-lease.json")"
  [ "$code" = 200 ] || return 0
  by="$(jq -r '.metadata.annotations["ai-factory/set-by"] // ""' "$LB_DIR/probe-lease.json" 2>/dev/null)"
  case "$by" in "reconcile (reported by claude-api-probe-"*) ;; *) return 0 ;; esac
  if [ "$m" = observe ]; then
    jq -e --argjson now "$now" --argjson t "$t" '(.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0) > $now
      and ((.metadata.annotations["ai-factory/set-at"] // "0" | tonumber? // 0) <= $t)' "$LB_DIR/probe-lease.json" >/dev/null 2>&1 \
      && echo "$(date -u +%FT%TZ) claude-api block would be lifted (observe): the probe got HTTP 200 at $(date -u -d "@${t}" +%FT%TZ)"
    return 0
  fi
  llm_block_clear claude-api "claude-api: sonda count_tokens HTTP 200, dostawca przyjmuje wywołania (blokada po odmowie zdjęta przed datą)" \
    "reconcile (claude-api-probe ok)" "$t" "$by"; rc=$?
  [ "$rc" != 0 ] || echo "$(date -u +%FT%TZ) claude-api block lifted: the probe got HTTP 200 at $(date -u -d "@${t}" +%FT%TZ); the month budget counter still applies"
  return 0
}
