# Engine that wrote the code: the last `implement`, `ci-fix` or `fix` task of the run (after a fallback, the engine that actually ran;
# a pull request comment run (`@ai fix`) has ci-fix, not implement: mm #6520 said "opencode" for a run that used Claude)
review_impl_engine() {
  local e
  e="$(awk '$1 == "implement" || $1 == "ci-fix" || $1 == "fix" { e = $2 } END { print e }' "${1:-${REVIEW_GATE_OUT:-/workspace/out}/engines.txt}" 2>/dev/null || true)"
  printf '%s' "${e:-opencode}"
}
# review_engine_effective <engine>: the engine that will really review. OpenCode with a used-up usage limit
# (Lease llm-block-opencode) falls back to Claude Code unless LLM_QUOTA_FALLBACK_REVIEW / LLM_QUOTA_FALLBACK is none (best effort: the token of Claude Code is not visible here, and an unreadable Lease counts as no limit); every other engine is itself.
review_engine_effective() {
  local e="$1" until=0 fb=claude cfg="${AGENT_CONFIG_DIR:-/config}"
  if [ "$e" = opencode ]; then
    # The task's own value (LLM_QUOTA_FALLBACK_REVIEW) before the global one, as pick() does in agent-run.sh
    local k
    for k in LLM_QUOTA_FALLBACK_REVIEW LLM_QUOTA_FALLBACK; do
      [ -f "$cfg/routing.env" ] && fb="$(sed -n 's/^[[:space:]]*'"$k"'=["'"'"']\{0,1\}\([a-z-]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)"
      [ -n "$fb" ] && break
    done
    [ -n "$fb" ] || fb=claude
    if [ -f "$cfg/llm-slot.sh" ]; then until="$( . "$cfg/llm-slot.sh" >/dev/null 2>&1; llm_block_until opencode 2>/dev/null )" || until=0; fi
    if [[ "$until" =~ ^[0-9]+$ ]] && [ "$until" -gt "$(date +%s)" ] && [ "$fb" != none ]; then e="$fb"; fi
  fi
  if [ "$e" = claude ] && [ -f "$cfg/routing.env" ]; then
    local ce; ce="$(sed -n 's/^[[:space:]]*ROUTER_CLAUDE_ENGINE=["'"'"']\{0,1\}\([a-z-]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)"
    [ "$ce" = claude-api ] && ! ( . "$cfg/llm-slot.sh" >/dev/null 2>&1; claude_api_budget_spent ) 2>/dev/null && e="claude-api"
  fi
  printf '%s' "$e"
}
# review_engine_route <implementation engine> <default reviewer>: prints the reviewer. Scores: OpenCode 0 while llm-block-opencode,
# agy 0 while llm-block-agy, else 1; Claude 0 above the hard threshold, ROUTER_CLAUDE_SOFT (0.4) above the mix threshold, else 1;
# each score times ROUTER_REVIEW_SPEED_<ENGINE> (agy 0.8: agy reviews only when the others are short of limit; 1.2 = agy reviews while its window is free).
# Never the implementing engine. Off (ROUTER_REVIEW not on), no Lease reading or no candidate: the default reviewer.
review_engine_route() {
  local impl="$1" def="$2" cfg="${AGENT_CONFIG_DIR:-/config}" e fam efam best="" bs=-1 sbest="" sbs=-1 sc now soft sp ce pace
  [ -f "$cfg/routing.env" ] && ce="$(sed -n 's/^[[:space:]]*ROUTER_CLAUDE_ENGINE=["'"'"']\{0,1\}\([a-z-]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)" || ce=""
  ce="${ce:-claude}"
  # claude-api budget used up: the subscription stands in its place (claude_api_budget_spent). No token check as in agent-run.sh: this
  # container does not see the token; every agent pod of the factory mounts it, so the two agree
  if [ "$ce" = claude-api ] && ( . "$cfg/llm-slot.sh" >/dev/null 2>&1; claude_api_budget_spent ) 2>/dev/null; then
    ce=claude; [ "$def" != claude-api ] || def=claude
  fi
  [ "$def" = claude ] && [ "$ce" = claude-api ] && def="claude-api"
  [ -f "$cfg/routing.env" ] && [ -f "$cfg/llm-slot.sh" ] || { printf '%s' "$def"; return; }
  [ "$(sed -n 's/^[[:space:]]*ROUTER=["'"'"']\{0,1\}\([a-z]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)" = on ] \
    && [ "$(sed -n 's/^[[:space:]]*ROUTER_REVIEW=["'"'"']\{0,1\}\([a-z]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)" = on ] || { printf '%s' "$def"; return; }
  soft="$(sed -n 's/^[[:space:]]*ROUTER_CLAUDE_SOFT=["'"'"']\{0,1\}\([0-9.]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)"; soft="${soft:-0.4}"
  now="$(date +%s)"
  fam="$impl"; case "$fam" in opencode-free) fam=opencode ;; claude-api) fam=claude ;; esac
  # The pace of the engines (ENGINE_PACE=on, engine_pace.py via llm_pace_score): OpenCode Go reviews only with room in its weekly and monthly windows; with
  # ROUTER_CLAUDE_ENGINE=claude and CLAUDE_API_PACE_END set, claude-api is a candidate of its own in front of Max while today's spend is below the daily pace
  # (credit left / days to the end of the cycle: it expires unused, so it is spread over the days, and Max keeps its room for plans and implementations).
  pace=""; [ "$ce" = claude ] && [ -n "$(sed -n 's/^[[:space:]]*CLAUDE_API_PACE_END=["'"'"']\{0,1\}\([0-9-]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)" ] && pace=1
  for e in opencode ${pace:+claude-api-pace} "$ce" agy; do
    efam="$e"; case "$efam" in claude-api|claude-api-pace) efam=claude ;; esac
    sc="$( . "$cfg/llm-slot.sh" >/dev/null 2>&1
      if [ "$e" = claude-api-pace ]; then
        b="$(llm_block_until claude-api 2>/dev/null || true)"; case "$b" in ''|*[!0-9]*) b=0 ;; esac
        if [ "$b" -gt "$now" ] || claude_api_budget_spent 2>/dev/null; then echo 0
        else v="$(llm_pace_score claude-api 2>/dev/null)" && echo "$v" || echo 0; fi
        exit 0
      fi
      b="$(llm_block_until "$e" 2>/dev/null || true)"; case "$b" in ''|*[!0-9]*) b=0 ;; esac
      if [ "$b" -gt "$now" ]; then echo 0
      elif [ "$e" = claude ] && [ "$(llm_block_until claude-soft 2>/dev/null || echo 0)" -gt "$now" ]; then echo "$soft"
      # Go without a score (the Lease is stale or missing, ENGINE_PACE not on) is not proven to have room: 0.5, so it reviews only when Max and claude-api
      # have none (it burned 294 reviews a day when nothing held it back)
      elif [ "$e" = opencode ]; then v="$(llm_pace_score opencode 2>/dev/null)" && echo "$v" || echo 0.5
      else echo 1; fi )" || sc=1
    # weight of the review (ROUTER_REVIEW_SPEED_<ENGINE>, default 1): below 1 an engine wins only when the others are short of limit
    [ "$e" != claude-api-pace ] || e=claude-api
    sp="$(sed -n "s/^[[:space:]]*ROUTER_REVIEW_SPEED_$(printf '%s' "$e" | tr '[:lower:]-' '[:upper:]_')=[\"']\{0,1\}\([0-9.]*\).*/\1/p" "$cfg/routing.env" | tail -n 1)"
    sc="$(awk -v a="$sc" -v b="${sp:-1}" 'BEGIN{printf "%.4f", a * b}')"
    scores="${scores:+$scores }$e=$sc"
    # the family of the implementation is a candidate only when no other family scores (the review is then less independent)
    if [ "$efam" = "$fam" ]; then
      [ "$fam" != claude ] || if awk -v x="$sc" -v y="$sbs" 'BEGIN{exit !(x > y)}'; then sbest="$e"; sbs="$sc"; fi
      continue
    fi
    if awk -v x="$sc" -v y="$bs" 'BEGIN{exit !(x > y)}'; then best="$e"; bs="$sc"; fi
  done
  [ -n "$best" ] && awk -v x="$bs" 'BEGIN{exit !(x > 0)}' || { best="$sbest"; bs="$sbs"; }
  # one line for the reading of a route (engine-pace B6): the score of every candidate and the choice
  echo "review-route impl=$impl default=$def scores: ${scores:-none} -> ${best:-none} (${bs})" >&2
  if [ -n "$best" ] && awk -v x="$bs" 'BEGIN{exit !(x > 0)}'; then printf '%s' "$best"; return; fi
  # Nobody scores (OpenCode, Max and agy used up) and claude-api is the RESERVE (ROUTER_CLAUDE_ENGINE=claude, CLAUDE_API_FALLBACK on, not blocked, a
  # reviewer other than claude-api itself): it reviews at once, not after a start of the fixed Claude that ends rc75 (2026-12-26). With CLAUDE_API_PACE_END set and the score above 0 (llm_pace_zero) not
  # beyond twice the daily pace (the credit must not be gone before the end of the cycle); an unreadable Lease does not stop it.
  if [ "$ce" = claude ] && [ "$def" = claude ] && [ "$fam" != claude ] \
    && [ "$(sed -n 's/^[[:space:]]*CLAUDE_API_FALLBACK=["'"'"']\{0,1\}\([a-z]*\).*/\1/p' "$cfg/routing.env" | tail -n 1)" != off ] \
    && [ "$( . "$cfg/llm-slot.sh" >/dev/null 2>&1; b="$(llm_block_until claude-api 2>/dev/null || echo 0)"; case "$b" in ''|*[!0-9]*) b=0 ;; esac; [ "$b" -gt "$now" ] && echo 1 || echo 0 )" = 0 ] \
    && ! ( . "$cfg/llm-slot.sh" >/dev/null 2>&1; claude_api_budget_spent ) 2>/dev/null \
    && ! { [ -n "$pace" ] && ( . "$cfg/llm-slot.sh" >/dev/null 2>&1; llm_pace_zero claude-api ); }; then
    printf '%s' claude-api; return
  fi
  # Go with a known score of 0 is never the answer, not even as the default: the Claude family stands in (less independent), claude-api or Max by their own blocks
  if [ "$def" = opencode ] && ( . "$cfg/llm-slot.sh" >/dev/null 2>&1; llm_pace_zero opencode ); then def="$ce"; fi
  printf '%s' "$def"
}
# review_pr_is_draft <PR URL>: exit 0 when the pull request is a draft (pr-review-agent in mode auto skips drafts)
review_pr_is_draft() { [ "$(gh pr view "$1" --json isDraft -q .isDraft 2>/dev/null || true)" = true ]; }
# review_request <PR number> <head sha> [person-fix]: sends the event factory_review (pr-review-agent, mode auto) for that head
# commit, with the reviewer on the other engine than the implementation. Sets rev and impl for the caller (dynamic
# scope); needs AUTO_REVIEW_ENGINE_FOR_* from review.env and REPO_FULL_NAME. Exit 0 = the listener took the event.
# person-fix (field review_for, annotation ai-factory/review-for of the run): the review of a push that a person's
# `@ai fix` asked for; the dispatcher counts it like `@ai review` and never drops it at REVIEW_MAX_PER_DAY (mm PR 6982:
# the fourth review of the day, after a person's fix, was dropped silently while the reply said it was requested).
review_request() {
  local number="$1" head="$2" rfor="${3:-}" var payload
  [ "$rfor" = person-fix ] || rfor=""
  impl="$(review_impl_engine)"
  var="AUTO_REVIEW_ENGINE_FOR_$(printf '%s' "$impl" | tr '[:lower:]-' '[:upper:]_')"
  rev="${!var:-}"
  [ -n "$rev" ] || rev="$([ "$impl" = claude ] || [ "$impl" = claude-api ] && echo opencode || echo claude)"
  # Router (ROUTER=on and ROUTER_REVIEW=on in routing.env): the reviewer is the best engine other than the implementing one, by
  # what is left of each engine's limit (Leases only: the login of agy is not visible here); ties go to OpenCode, then Claude, then agy (agy has ROUTER_REVIEW_SPEED_AGY 0.8 and so loses a tie)
  rev="$(review_engine_route "$impl" "$rev")"
  payload="$(jq -cn --arg repo "$REPO_FULL_NAME" --arg n "$number" --arg head "$head" --arg impl "$impl" --arg rev "$rev" --arg rfor "$rfor" \
    '{repository: {full_name: $repo, clone_url: "https://github.com/\($repo).git"},
      pull_request: {number: ($n | tonumber), head_sha: $head, head_short: $head[0:12]},
      implement_engine: $impl, review_engine: $rev, review_for: $rfor}')"
  # shellcheck disable=SC1091
  [ -n "$head" ] && [ -n "$payload" ] && . "${AGENT_CONFIG_DIR:-/config}/factory-event.sh" && factory_event factory_review "$payload"
}
# rereview_after_push <PR URL> <pushed head sha>: pr-comment-agent (and its ci-fix and fix rounds) pushed to an existing
# pull request, so the earlier review is for an old commit. Asks for the independent review of the NEW head (the same
# event as auto_merge_gate; the dispatcher keeps one run per PR and commit, the review limits and the Lease). Whether
# auto-merge turns on is decided by that review, as for a new pull request. Skips: AUTO_REVIEW=0, and a pull request
# whose factory configuration holds auto-merge off (the publish step already said so). Appends a line to summary.md.
# Never fails. Needs GH_TOKEN, REPO_FULL_NAME and FACTORY_WEBHOOK_SECRET. REVIEW_FOR=person-fix: the push came from a
# person's `@ai fix` (review_request).
rereview_after_push() {
  local pr_url="$1" head="$2" number note rev impl
  local AUTO_REVIEW=1 AUTO_REVIEW_ENGINE_FOR_OPENCODE=claude AUTO_REVIEW_ENGINE_FOR_CLAUDE=opencode AUTO_REVIEW_ENGINE_FOR_CLAUDE_API=opencode
  # shellcheck disable=SC1091
  [ -f "${AGENT_CONFIG_DIR:-/config}/review.env" ] && . "${AGENT_CONFIG_DIR:-/config}/review.env"
  number="${pr_url##*/}"
  [ "$AUTO_REVIEW" = 1 ] || { echo "no independent review of the new head: AUTO_REVIEW is not 1"; return 0; }
  local fp_rc=0
  ( . "${AGENT_CONFIG_DIR:-/config}/factory-protected.sh" && factory_hold "$REPO_FULL_NAME" "$number" ) >/dev/null 2>&1 || fp_rc=$?
  if [ "$fp_rc" != 1 ]; then echo "no independent review of the new head (factory configuration holds, rc ${fp_rc})"; return 0; fi
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || head="$(gh pr view "$pr_url" --json headRefOid -q .headRefOid 2>/dev/null || true)"
  if review_pr_is_draft "$pr_url"; then
    echo "the pull request is a draft: no independent review of the new head requested"
    return 0
  fi
  if review_request "$number" "$head" "${REVIEW_FOR:-}"; then
    rev="$(review_engine_effective "$rev")"
    echo "independent review of the new head ${head:0:12} requested (reviewer ${rev}, implementation ${impl})"
    note="**Independent review** of the new head \`${head:0:7}\` is requested from **${rev}**; the earlier review was for an older commit."
  else
    echo "the independent review of the new head could not be requested"
    note="**No independent review of the new head** \`${head:0:7}\`: it could not be started. Comment \`@ai review\` on the pull request."
  fi
  [ -d "${REVIEW_GATE_OUT:-/workspace/out}" ] && printf '\n%s\n' "$note" >> "${REVIEW_GATE_OUT:-/workspace/out}/summary.md" 2>/dev/null || true
  return 0
}
# auto_merge_gate <PR URL> [review-only]: review-only (partial change, remarks left): the independent review always
# runs, but auto-merge is never turned on directly (AUTO_REVIEW=0 path) and the review itself keeps it off
auto_merge_gate() {
  local pr_url="$1" only="${2:-}" number head impl rev note
  local AUTO_REVIEW=1 AUTO_REVIEW_ENGINE_FOR_OPENCODE=claude AUTO_REVIEW_ENGINE_FOR_CLAUDE=opencode AUTO_REVIEW_ENGINE_FOR_CLAUDE_API=opencode
  # shellcheck disable=SC1091
  [ -f "${AGENT_CONFIG_DIR:-/config}/review.env" ] && . "${AGENT_CONFIG_DIR:-/config}/review.env"
  number="${pr_url##*/}"
  # Factory configuration (.factory/): never auto-merged, not even after a review; fail-closed on an unreadable file
  # list. In mode enforce also the repository's own rules (.factory/factory.yaml: auto_merge false, protected_paths).
  local fp_rc=0 fp_files
  fp_files="$(. "${AGENT_CONFIG_DIR:-/config}/factory-protected.sh" && factory_hold "$REPO_FULL_NAME" "$number")" || fp_rc=$?
  if [ "$fp_rc" != 1 ]; then
    echo "auto-merge stays off (rc ${fp_rc}: ${fp_files//$'\n'/; }): no independent review, no auto-merge"
    if [ "$fp_rc" != 0 ] || grep -q '^factory configuration: ' <<<"$fp_files"; then
      note="**Auto-merge is off:** this pull request changes the factory configuration (\`.factory/\`), which the factory reads from the default branch. A person reviews and merges it."
    else
      note="**Auto-merge is off:** the repository's factory configuration (\`.factory/factory.yaml\`) keeps it off for this pull request ($(printf '%s' "$fp_files" | tr '\n' ';' | sed 's/;$//; s/;/; /g')). A person reviews and merges it."
    fi
    gh pr comment "$pr_url" --body "$note" >/dev/null 2>&1 || true
    [ -d "${REVIEW_GATE_OUT:-/workspace/out}" ] && printf '\n%s\n' "$note" >> "${REVIEW_GATE_OUT:-/workspace/out}/summary.md" 2>/dev/null || true
    return 0
  fi
  if [ "$AUTO_REVIEW" != 1 ] && [ -n "$only" ]; then
    echo "auto-merge not enabled (partial change or remarks left) and AUTO_REVIEW is not 1: no independent review; merge manually"
    return 0
  fi
  if [ "$AUTO_REVIEW" != 1 ]; then
    # Auto-merge is an explicit opt-in per repository (AUTO_MERGE_REPOS in review.env); absent = never
    if ! printf ' %s ' ${AUTO_MERGE_REPOS:-} | grep -qiF " ${REPO_FULL_NAME} "; then
      echo "auto-merge stays off: ${REPO_FULL_NAME} is not in AUTO_MERGE_REPOS; a person merges"
      return 0
    fi
    # No class gate on this path: not for repositories whose auto-merge the class gate governs
    if printf ' %s ' ${REVIEW_AUTOMERGE_REPOS:-} | grep -qiF " ${REPO_FULL_NAME} "; then
      echo "auto-merge stays off: ${REPO_FULL_NAME} is in REVIEW_AUTOMERGE_REPOS and AUTO_REVIEW is not 1 (no class gate); merge manually"
      return 0
    fi
    if gh pr merge "$pr_url" --auto --merge; then echo "auto-merge enabled (merges once the required review and checks pass)"
    else echo "auto-merge could not be enabled; merge manually"; fi
    return 0
  fi
  if review_pr_is_draft "$pr_url"; then
    echo "the pull request is a draft: no independent review requested, auto-merge not enabled"
    note="**Auto-merge is off while this pull request is a draft:** no independent review is started for a draft. Mark it ready for review, then comment \`@ai review\`."
    gh pr comment "$pr_url" --body "$note" >/dev/null 2>&1 || true
    [ -d "${REVIEW_GATE_OUT:-/workspace/out}" ] && printf '\n%s\n' "$note" >> "${REVIEW_GATE_OUT:-/workspace/out}/summary.md" 2>/dev/null || true
    return 0
  fi
  head="$(gh pr view "$pr_url" --json headRefOid -q .headRefOid 2>/dev/null || true)"
  if review_request "$number" "$head"; then
    rev="$(review_engine_effective "$rev")"
    if [ -n "$only" ]; then
      echo "independent review requested (reviewer ${rev}, implementation ${impl}); auto-merge stays off (partial change or remarks left)"
      note="**Independent review** of this pull request by **${rev}** (the code was written by ${impl}) is requested. Auto-merge stays off: this is a partial change, or the build verification or self-review left remarks, so a person merges."
    else
    echo "auto-merge waits for the independent review (reviewer ${rev}, implementation ${impl})"
    note="**Auto-merge** waits for an independent review of the pull request by **${rev}** (the code was written by ${impl}). It is turned on only when that review finds no blocker."
    fi
  else
    echo "the independent review could not be requested; auto-merge not enabled, merge manually"
    note="**Auto-merge is off:** the independent review could not be started. Comment \`@ai review\` on the pull request for a review, then merge it by hand."
  fi
  [ -d "${REVIEW_GATE_OUT:-/workspace/out}" ] && printf '\n%s\n' "$note" >> "${REVIEW_GATE_OUT:-/workspace/out}/summary.md" 2>/dev/null || true
  return 0
}
