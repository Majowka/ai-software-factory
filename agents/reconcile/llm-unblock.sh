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
