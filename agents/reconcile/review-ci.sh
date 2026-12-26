# Automatic reviews wait for a finished CI (switch REVIEW_WAIT_CI, on in the run-dispatcher Deployment; off = as before).
# 2026-12-22: 81% of the 279 automatic reviews (mode auto / observe) of 24 h started while the CI of their commit was still
# running, and 40% of the pull requests got a second or third review. A review of a commit whose CI is not finished is
# replaced by the next push or by the ci-fix; the reviewer's tokens are spent twice.
# review_ci_tick marks every waiting automatic review run with the annotation ai-factory/ci-state=ok once the CI of its head
# commit is finished and not red (or the repository has no CI); the dispatcher starts it only then, or after
# REVIEW_CI_WAIT_SECONDS (1800) at the latest, so a check that never ends cannot hold a review back for good. A required check that FAILED
# (35% of the CI runs of mesh-manager, 2026-12-22) marks the run ci-state=red (REVIEW_CI_RED_SKIP=on; counted by the log line "review-ci: ... is red"):
# the review is not started at the cap (the ci-fix pushes a new commit and the newer review supersedes), only after REVIEW_CI_RED_HOLD_SECONDS (21600);
# a re-run of the check on the same commit that turns green marks it ok and the review starts. The review waits only for REVIEW_WAIT_CHECKS of the
# repository (a quick subset, review.env), by default the required checks. `@ai review` of a
# person (mode comment) is never gated. The head commit is the last 12 characters of the run name (pr-review-agent-auto-<pr>-<sha>,
# pr-review-agent-obs-<id>-<pr>-<sha>). Only GitHub reads (the budget of gh-budget.sh counts writes); the state of a commit is cached for REVIEW_CI_CACHE_SECONDS (60) in $STATE/ci-cache, nothing is asked while the GitHub backoff runs. A
# repository the narrow token of reconcile does not reach (GH_APP_TOKEN_REPOSITORY_IDS, FACTORY_REPOS: gitops is left out on purpose) cannot be looked at: its runs are marked ok at once (logged).
# A resumed run (<name>-resume<n>) carries the same commit.
# Sourced by reconcile.sh; needs kapi, gapi_get, gh_token, backoff, STATE, ns.

REVIEW_CI_MAX_CHECKS="${REVIEW_CI_MAX_CHECKS:-30}"
REVIEW_CI_NONE_SECONDS="${REVIEW_CI_NONE_SECONDS:-180}"
REVIEW_CI_CACHE_SECONDS="${REVIEW_CI_CACHE_SECONDS:-60}"

# review_ci_list VAR REPO: the check names of the repository in the list VAR ("repo:name ...", URL-encoded), one per line;
# read from the environment or from review.env in /config
review_ci_list() {
  local var="$1" all f="${AGENT_CONFIG_DIR:-/config}/review.env" item
  all="${!var:-}"
  [ -n "$all" ] || all="$(sed -n "s/^${var}=[\"']\{0,1\}\([^\"']*\).*/\1/p" "$f" 2>/dev/null | tail -n1)"
  for item in $all; do
    [ "${item%%:*}" = "$2" ] || continue
    printf '%b\n' "$(printf '%s' "${item#*:}" | sed 's/%/\\x/g')"
  done
}
# The required checks (REVIEW_REQUIRED_CHECKS, shared with the approve gate): a red one makes the CI red. The checks the review waits for
# (REVIEW_WAIT_CHECKS, a quick subset, e.g. without the long test matrix): when the repository has no such list, the required ones.
review_ci_required() { review_ci_list REVIEW_REQUIRED_CHECKS "$1"; }
review_ci_wait_list() { review_ci_list REVIEW_WAIT_CHECKS "$1"; }

# review_ci_state REPO SHA: "ok" (the checks the review waits for are finished and green, or there is no CI), "none"
# (GitHub knows no check or status of the commit yet), "red:<check>" (a required check failed: the ci-fix pushes a new commit, or a re-run turns green),
# "wait" (running; also a failed check of a repository without a required list: the ordinary cap) or "unknown" (GitHub not readable)
review_ci_fetch() {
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
  req="$(review_ci_required "$repo" | jq -R . | jq -sc .)"
  wreq="$(review_ci_wait_list "$repo" | jq -R . | jq -sc .)"
  [ "$wreq" != "[]" ] || wreq="$req"
  # The combined status only counts when the repository has no list of required checks (one request less)
  echo '{"statuses":[]}' > "$STATE/rs.json"
  if [ "$req" = "[]" ]; then
    code="$(gapi_get "repos/${repo}/commits/${sha}/status" "" "$STATE/rs.json" "$STATE/rs.headers")"
    case "$code" in
      200) ;;
      403|429) backoff "$STATE/rs.headers" "$STATE/rs.json" || true; echo unknown; return 0 ;;
      *) echo unknown; return 0 ;;
    esac
  fi
  jq -rn --argjson runs "$all" --slurpfile st "$STATE/rs.json" --argjson req "$req" --argjson wreq "$wreq" '
    ($runs | group_by(.name) | map(max_by([(.status != "completed"), .at]))) as $latest
    | ($st[0].statuses // []) as $statuses
    | def good: (.status == "completed" and (.conclusion | IN("success", "neutral", "skipped")));
      def bad: (.status == "completed" and (.conclusion | IN("failure", "timed_out", "action_required")));
      (if ($req | length) > 0 then [$req[] | . as $n | ($latest | map(select(.name == $n)) | first) | select(. != null)] else [] end) as $watched
    | ([$watched[] | select(bad) | .name] | first) as $red
    | if $red != null then "red:\($red)"
      elif ($wreq | length) > 0 then
        ([$wreq[] | . as $n | ($latest | map(select(.name == $n)) | first)] ) as $mine
        | if any($mine[]; . == null) then (if ($latest | length) == 0 and ($statuses | length) == 0 then "none" else "wait" end)
          elif all($mine[]; good) then "ok" else "wait" end
      elif ($latest | length) == 0 and ($statuses | length) == 0 then "none"
      elif all($latest[]; good) and all($statuses[]; .state == "success") then "ok"
      else "wait" end'
}

# review_ci_state REPO SHA: review_ci_fetch with a cache per commit (REVIEW_CI_CACHE_SECONDS); "unknown" is never kept
review_ci_state() {
  local f st
  f="$STATE/ci-cache/$(printf '%s' "$1_$2" | tr '/ ' '__')"
  mkdir -p "$STATE/ci-cache"
  if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) )) -lt "$REVIEW_CI_CACHE_SECONDS" ]; then cat "$f"; return 0; fi
  st="$(review_ci_fetch "$1" "$2")"
  [ "$st" = unknown ] || printf '%s' "$st" > "$f"
  printf '%s' "$st"
}

# review_ci_unmark RUN WHY: remove the ci-state annotation of a waiting run (back to the ordinary cap), logged
review_ci_unmark() {
  local code
  code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/$1" "$STATE/rci-patch.json" \
    -H 'Content-Type: application/merge-patch+json' --data '{"metadata":{"annotations":{"ai-factory/ci-state":null}}}')"
  if [ "$code" = 200 ]; then echo "$(date -u +%FT%TZ) review-ci: $1: the red mark is removed ($2)"
  else echo "review-ci: could not remove the mark of $1 (HTTP ${code})" >&2; fi
}

# review_ci_tick: the waiting automatic review runs without the annotation: look at the CI of the head commit, mark the runs that may start
review_ci_tick() {
  [ "${REVIEW_WAIT_CI:-off}" = on ] || return 0
  local now cont="" code checked=0 name repo sha created st
  now="$(date +%s)"
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$now" ] && return 0
  : > "$STATE/rci.part"
  while :; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?limit=50${cont:+&continue=$cont}" "$STATE/rci-page.json")"
    [ "$code" = 200 ] || { echo "review-ci: could not list PipelineRuns (HTTP ${code})" >&2; return 0; }
    jq -r '.items[] | select(.spec.pipelineRef.name == "pr-review-agent" and .spec.status == "PipelineRunPending" and ((.metadata.annotations["ai-factory/ci-state"] // "") | IN("", "red", "ok")))
      | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
      | select(($p.mode // "comment") == "auto" or ($p.mode // "comment") == "observe")
      | select(.metadata.name | test("-[0-9a-f]{12}(-resume[0-9]+)?$"))
      | "\(if (.metadata.annotations["ai-factory/ci-state"] // "") == "red" then 1 elif (.metadata.annotations["ai-factory/ci-state"] // "") == "ok" then 2 else 0 end) \(.metadata.name) \($p["repo-full-name"]) \(.metadata.creationTimestamp)"' "$STATE/rci-page.json" >> "$STATE/rci.part"
    cont="$(jq -r '.metadata.continue // "" | @uri' "$STATE/rci-page.json")"
    [ -n "$cont" ] || break
  done
  gh_token || return 0
  # Runs not looked at yet first, then the red ones (looked at again to see a re-run turn green), then the ones marked ok that still wait for a
  # slot (a required check may fail meanwhile). was = 0 not marked, 1 red, 2 ok.
  sort -s -n -k1,1 "$STATE/rci.part" > "$STATE/rci.sorted"
  while read -r was name repo created; do
    [ -n "$name" ] || continue
    # Red skipping switched off: the red mark goes (the dispatcher would hold the run for REVIEW_CI_RED_HOLD_SECONDS), the ordinary cap applies again
    if [ "$was" = 1 ] && [ "${REVIEW_CI_RED_SKIP:-off}" != on ]; then
      review_ci_unmark "$name" "REVIEW_CI_RED_SKIP is off"; continue
    fi
    # Marked ok and outside the token of reconcile (gitops): nothing to look at
    if [ "$was" = 2 ] && [ -n "${FACTORY_REPOS:-}" ] && ! printf ' %s ' $FACTORY_REPOS | grep -qiF " ${repo} "; then continue; fi
    [ "$checked" -lt "$REVIEW_CI_MAX_CHECKS" ] || break
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && break
    sha="$(printf '%s' "$name" | sed -n 's/.*-\([0-9a-f]\{12\}\)\(-resume[0-9]*\)\{0,1\}$/\1/p')"
    [ -n "$sha" ] || continue
    checked=$((checked + 1))
    # A repository outside the narrow token of this container (gitops): not visible here, released at once
    if [ -n "${FACTORY_REPOS:-}" ] && ! printf ' %s ' $FACTORY_REPOS | grep -qiF " ${repo} "; then
      st=ok; echo "$(date -u +%FT%TZ) review-ci: ${name}: ${repo} is outside the token of reconcile, its CI cannot be read, the review may start"
    else
      st="$(review_ci_state "$repo" "$sha")"
    fi
    case "$st" in
      ok) [ "$was" != 2 ] || continue ;;
      red:*)
        # A required check failed: the review is skipped (the run stays Pending: a re-run that turns green marks it ok, a newer push supersedes it,
        # REVIEW_CI_RED_HOLD_SECONDS at the latest it starts anyway). Switch REVIEW_CI_RED_SKIP=off: red = wait, as before.
        if [ "${REVIEW_CI_RED_SKIP:-off}" = on ] && [ "$was" != 1 ]; then
          code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/rci-patch.json" \
            -H 'Content-Type: application/merge-patch+json' --data '{"metadata":{"annotations":{"ai-factory/ci-state":"red"}}}')"
          if [ "$code" = 200 ]; then echo "$(date -u +%FT%TZ) review-ci: ${name}: CI of ${sha} is red (${st#red:}), the review is skipped until a re-run is green, a newer push replaces it, or the red hold of the dispatcher (REVIEW_CI_RED_HOLD_SECONDS) has passed"
          else echo "review-ci: could not mark ${name} red (HTTP ${code})" >&2; fi
        fi
        continue ;;
      wait)
        # A red run whose failed check is re-run (queued / running): no longer red, the ordinary cap applies
        [ "$was" != 1 ] || review_ci_unmark "$name" "the failed check of ${sha} is re-run"
        continue ;;
      none) [ "$was" = 0 ] && [ $(( now - $(date -u -d "$created" +%s 2>/dev/null || echo "$now") )) -ge "$REVIEW_CI_NONE_SECONDS" ] || continue ;;
      *) continue ;;
    esac
    code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/rci-patch.json" \
      -H 'Content-Type: application/merge-patch+json' --data '{"metadata":{"annotations":{"ai-factory/ci-state":"ok"}}}')"
    if [ "$code" = 200 ]; then echo "$(date -u +%FT%TZ) review-ci: ${name}: CI of ${sha} is finished (${st}), the review may start"
    else echo "review-ci: could not mark ${name} (HTTP ${code})" >&2; fi
  done < "$STATE/rci.sorted"
}
