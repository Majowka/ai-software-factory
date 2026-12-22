# Automatic reviews wait for a finished CI (switch REVIEW_WAIT_CI, on in the run-dispatcher Deployment; off = as before).
# 2026-12-22: 81% of the 279 automatic reviews (mode auto / observe) of 24 h started while the CI of their commit was still
# running, and 40% of the pull requests got a second or third review. A review of a commit whose CI is not finished is
# replaced by the next push or by the ci-fix; the reviewer's tokens are spent twice.
# review_ci_tick marks every waiting automatic review run with the annotation ai-factory/ci-state=ok once the CI of its head
# commit is finished and not red (or the repository has no CI); the dispatcher starts it only then, or after
# REVIEW_CI_WAIT_SECONDS (1800) at the latest, so a check that never ends cannot hold a review back for good. `@ai review` of a
# person (mode comment) is never gated. The head commit is the last 12 characters of the run name (pr-review-agent-auto-<pr>-<sha>,
# pr-review-agent-obs-<id>-<pr>-<sha>). Only GitHub reads (the budget of gh-budget.sh counts writes); the answer is kept for 60 s per commit.
# Sourced by reconcile.sh; needs kapi, gapi_get, gh_token, backoff, STATE, ns.

REVIEW_CI_MAX_CHECKS="${REVIEW_CI_MAX_CHECKS:-30}"
REVIEW_CI_NONE_SECONDS="${REVIEW_CI_NONE_SECONDS:-180}"

# review_ci_required REPO: the required check names of the repository (REVIEW_REQUIRED_CHECKS "repo:name ...", URL-encoded), one per line;
# read from the environment or from review.env in /config
review_ci_required() {
  local all="${REVIEW_REQUIRED_CHECKS:-}" f="${AGENT_CONFIG_DIR:-/config}/review.env" item
  [ -n "$all" ] || all="$(sed -n 's/^REVIEW_REQUIRED_CHECKS=["'"'"']\{0,1\}\([^"'"'"']*\).*/\1/p' "$f" 2>/dev/null | tail -n1)"
  for item in $all; do
    [ "${item%%:*}" = "$1" ] || continue
    printf '%b\n' "$(printf '%s' "${item#*:}" | sed 's/%/\\x/g')"
  done
}

# review_ci_state REPO SHA: "ok" (the CI of the commit is finished and none of the checks that count failed, or there is none), "none"
# (GitHub knows no check or status of the commit yet), "wait" (running, or a failed one: the ci-fix pushes a new commit) or "unknown" (GitHub not readable)
review_ci_state() {
  local repo="$1" sha="$2" code page=1 all="[]" req n
  [ -n "$sha" ] || { echo unknown; return 0; }
  while [ "$page" -le 10 ]; do
    code="$(gapi_get "repos/${repo}/commits/${sha}/check-runs?per_page=100&page=${page}" "" "$STATE/rc.json" "$STATE/rc.headers")"
    case "$code" in
      200) ;;
      403|429) backoff "$STATE/rc.headers" "$STATE/rc.json" || true; echo unknown; return 0 ;;
      *) echo unknown; return 0 ;;
    esac
    all="$(jq -c --slurpfile n "$STATE/rc.json" '. + [$n[0].check_runs[]? | {name, status, conclusion, at: (.started_at // "")}]' <<<"$all" 2>/dev/null)" || { echo unknown; return 0; }
    n="$(jq '.check_runs | length' "$STATE/rc.json" 2>/dev/null || echo 0)"
    [ "$n" -ge 100 ] || break
    page=$((page + 1))
  done
  code="$(gapi_get "repos/${repo}/commits/${sha}/status" "" "$STATE/rs.json" "$STATE/rs.headers")"
  case "$code" in
    200) ;;
    403|429) backoff "$STATE/rs.headers" "$STATE/rs.json" || true; echo unknown; return 0 ;;
    *) echo unknown; return 0 ;;
  esac
  req="$(review_ci_required "$repo" | jq -R . | jq -sc .)"
  jq -rn --argjson runs "$all" --slurpfile st "$STATE/rs.json" --argjson req "$req" '
    ($runs | group_by(.name) | map(max_by(.at))) as $latest
    | ($st[0].statuses // []) as $statuses
    | def good: (.status == "completed" and (.conclusion | IN("success", "neutral", "skipped")));
      if ($req | length) > 0 then
        ([$req[] | . as $n | ($latest | map(select(.name == $n)) | first)] ) as $mine
        | if any($mine[]; . == null) then (if ($latest | length) == 0 and ($statuses | length) == 0 then "none" else "wait" end)
          elif all($mine[]; good) then "ok" else "wait" end
      elif ($latest | length) == 0 and ($statuses | length) == 0 then "none"
      elif all($latest[]; good) and all($statuses[]; .state == "success") then "ok"
      else "wait" end'
}

# review_ci_tick: the waiting automatic review runs without the annotation: look at the CI of the head commit, mark the runs that may start
review_ci_tick() {
  [ "${REVIEW_WAIT_CI:-off}" = on ] || return 0
  local now cont="" code checked=0 name repo sha created st
  now="$(date +%s)"
  : > "$STATE/rci.part"
  while :; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?limit=50${cont:+&continue=$cont}" "$STATE/rci-page.json")"
    [ "$code" = 200 ] || { echo "review-ci: could not list PipelineRuns (HTTP ${code})" >&2; return 0; }
    jq -r '.items[] | select(.spec.pipelineRef.name == "pr-review-agent" and .spec.status == "PipelineRunPending" and (.metadata.annotations["ai-factory/ci-state"] // "") == "")
      | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
      | select(($p.mode // "comment") == "auto" or ($p.mode // "comment") == "observe")
      | select(.metadata.name | test("-[0-9a-f]{12}$"))
      | "\(.metadata.name) \($p["repo-full-name"]) \(.metadata.creationTimestamp)"' "$STATE/rci-page.json" >> "$STATE/rci.part"
    cont="$(jq -r '.metadata.continue // "" | @uri' "$STATE/rci-page.json")"
    [ -n "$cont" ] || break
  done
  gh_token || return 0
  while read -r name repo created; do
    [ -n "$name" ] || continue
    [ "$checked" -lt "$REVIEW_CI_MAX_CHECKS" ] || break
    checked=$((checked + 1))
    sha="${name##*-}"
    st="$(review_ci_state "$repo" "$sha")"
    case "$st" in
      ok) ;;
      none) [ $(( now - $(date -u -d "$created" +%s 2>/dev/null || echo "$now") )) -ge "$REVIEW_CI_NONE_SECONDS" ] || continue ;;
      *) continue ;;
    esac
    code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/rci-patch.json" \
      -H 'Content-Type: application/merge-patch+json' --data '{"metadata":{"annotations":{"ai-factory/ci-state":"ok"}}}')"
    if [ "$code" = 200 ]; then echo "$(date -u +%FT%TZ) review-ci: ${name}: CI of ${sha} is finished (${st}), the review may start"
    else echo "review-ci: could not mark ${name} (HTTP ${code})" >&2; fi
  done < "$STATE/rci.part"
}
