# A review the dispatcher dropped at the daily limit (REVIEW_MAX_PER_DAY automatic reviews per pull request in
# REVIEW_WINDOW_SECONDS) is said on the pull request, so a skipped review is never silent (mm PR 6982: the reply said a
# review was requested and none came). The dispatcher has no GitHub token: it notes the drop on the Lease of the pull
# request (annotation ai-factory/review-dropped, "<epoch>:<run>:limit", task_review_note); review_drop_tick posts one
# comment for the newest such drop and remembers it in annotation ai-factory/review-drop-noted (its epoch). Drops older
# than REVIEW_DROP_NOTE_MAX_AGE (1 h) are only remembered, never posted (no burst of old notes after a deploy), and at
# most one note per pull request in REVIEW_DROP_NOTE_EVERY (1 h). A failed post is tried again next tick, except 403 (no permission, not a rate limit)/404/410/422: remembered, not retried.
# REVIEW_DROP_NOTE=0 turns it off. Sourced by reconcile.sh; needs kapi, gapi_post, gh_token, budget_take, tl_write, STATE, ns.

REVIEW_DROP_NOTE_MAX_AGE="${REVIEW_DROP_NOTE_MAX_AGE:-3600}"
REVIEW_DROP_NOTE_EVERY="${REVIEW_DROP_NOTE_EVERY:-3600}"

# review_drop_pending LEASES_JSON NOW: one line "<key> <newest limit epoch> <run> <noted epoch>" per pull request
# Lease whose newest limit drop is newer than the one noted
review_drop_pending() {
  jq -r --argjson now "$2" '.items[]? | (.metadata.annotations // {}) as $a
    | ($a["ai-factory/task"] // "") as $k | select($k | test("^[^#/ ]+/[^# ]+#[0-9]+$"))
    | (($a["ai-factory/review-drop-noted"] // "0") | tonumber? // 0) as $noted
    | [($a["ai-factory/review-dropped"] // "") | split(" ")[] | split(":") | select(length >= 3 and .[2] == "limit")
        | {t: (.[0] | tonumber? // 0), run: .[1]}] | max_by(.t) // empty
    | select(.t > $noted) | "\($k) \(.t) \(.run) \($noted)"' "$1" 2>/dev/null
}

# review_drop_body RUN: the comment (marker with the run, the head commit when the run name holds it)
review_drop_body() {
  local run="$1" head=""
  [[ "$run" =~ -auto-[0-9]+-([0-9a-f]{7,12})$ ]] && head="${BASH_REMATCH[1]}"
  jq -cn --arg run "$run" --arg h "$head" --arg max "${REVIEW_MAX_PER_DAY:-3}" --arg win "$(( ${REVIEW_WINDOW_SECONDS:-86400} / 3600 ))" '{body: (
    "<!-- ai-factory:review-dropped \($run) -->\n:information_source: **The automatic review"
    + (if $h != "" then " of `\($h[0:7])`" else "" end)
    + " was skipped:** this pull request already had \($max) automatic reviews in the last \($win) h (the factory'"'"'s daily limit). "
    + "Comment `@ai review` to run one anyway; a review asked for by a person is never skipped.")}'
}

review_drop_tick() {
  [ "${REVIEW_DROP_NOTE:-1}" = 1 ] || return 0
  local now key t run noted code n repo
  now="$(date +%s)"
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/rd.json")"
  [ "$code" = 200 ] || { echo "review-drop: could not list the task Leases (HTTP ${code})" >&2; return 0; }
  while read -r key t run noted; do
    [ -n "$key" ] || continue
    repo="${key%#*}"; n="${key##*#}"
    # A repository outside FACTORY_REPOS (when set) is outside the token's scope: gitops#875/#876/#894 gave 541 x 403 in 48 h
    # (2026-12-27, "Resource not accessible by integration"). The drop is only remembered, nothing is posted.
    if [ -n "${FACTORY_REPOS:-}" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then
      tl_write "$key" '.metadata.annotations["ai-factory/review-drop-noted"] = $drop' --arg drop "$t" >/dev/null 2>&1 || true
      continue
    fi
    if [ $(( now - t )) -gt "$REVIEW_DROP_NOTE_MAX_AGE" ] || [ $(( t - noted )) -lt "$REVIEW_DROP_NOTE_EVERY" ]; then
      # Too old to tell, or a note went out just before: only remembered
      tl_write "$key" '.metadata.annotations["ai-factory/review-drop-noted"] = $drop' --arg drop "$t" >/dev/null 2>&1 || true
      continue
    fi
    gh_token || { echo "review-drop: no GitHub token, ${key} waits" >&2; return 0; }
    budget_take 1 || { echo "$(date -u +%FT%TZ) review-drop: ${key} waits: ${BUDGET_WHY:-budget}" >&2; return 0; }
    code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(review_drop_body "$run")" "$STATE/rd-out.json")"
    # The token may not write to this repository (403/404/410/422, e.g. gitops#876: 82 lines in 16 h, 2026-12-27): said once in the
    # log, the drop is remembered, never retried (a retry every tick spends the GitHub write budget for nothing)
    # A 403 that is a rate limit (retry-after, x-ratelimit-remaining 0, body) is not permanent: gapi_post set the backoff, next tick tries again
    if [ "$code" = 403 ] && rate_limited "$STATE/post.headers" "$STATE/rd-out.json"; then
      echo "review-drop: could not comment on ${key} (HTTP 403, rate limit), tried again after the backoff" >&2
      continue
    fi
    case "$code" in 403|404|410|422)
      echo "$(date -u +%FT%TZ) review-drop: ${key}: no note possible (HTTP ${code}), ${run} is remembered and not tried again" >&2
      tl_write "$key" '.metadata.annotations["ai-factory/review-drop-noted"] = $drop' --arg drop "$t" >/dev/null 2>&1 || true
      continue ;;
    esac
    if [ "$code" = 201 ]; then
      echo "$(date -u +%FT%TZ) review-drop: ${key}: said on the pull request that ${run} was skipped at the daily limit"
      tl_write "$key" '.metadata.annotations["ai-factory/review-drop-noted"] = $drop' --arg drop "$t" >/dev/null 2>&1 \
        || echo "review-drop: could not remember the note on the Lease of ${key}" >&2
    else
      echo "review-drop: could not comment on ${key} (HTTP ${code}), next tick" >&2
    fi
  done < <(review_drop_pending "$STATE/rd.json" "$now")
  return 0
}

# A waiting `@ai review` of a person that a newer `@ai review` of the same pull request replaced (run-dispatcher, MANUAL_REVIEW_SUPERSEDE):
# the dispatcher notes it on the Lease ("<epoch>:<run>:replaced:<newer run>", task_review_note). One short comment per replaced request, so
# a request that gets no review of its own is never silent. Remembered in annotation ai-factory/review-replaced-noted (the last 10 runs).
# Older than REVIEW_DROP_NOTE_MAX_AGE is only remembered. 403/404/410/422: remembered, not retried (as review_drop_tick).

# review_replaced_pending LEASES_JSON NOW: "<key> <run> <newer run> <age> <kind>" per replaced ("replaced": waiting, deleted; "stale": running on an old commit,
# cancelled by review_stale_tick in review-seen.sh) request not noted yet
review_replaced_pending() {
  jq -r --argjson now "$2" --argjson max "$REVIEW_DROP_NOTE_MAX_AGE" '.items[]? | (.metadata.annotations // {}) as $a
    | ($a["ai-factory/task"] // "") as $k | select($k | test("^[^#/ ]+/[^# ]+#[0-9]+$"))
    | (($a["ai-factory/review-replaced-noted"] // "") | split(" ")) as $noted
    | ($a["ai-factory/review-dropped"] // "") | split(" ")[] | split(":") | select(length >= 4 and (.[2] == "replaced" or .[2] == "stale"))
    | select(([.[1]] | inside($noted)) | not) | "\($k) \(.[1]) \(.[3]) \($now - ((.[0] | tonumber?) // 0)) \(.[2])"' "$1" 2>/dev/null
}

review_replaced_body() {
  local run="$1" newer="$2" cid="" ncid="" key="$3" kind="${4:-replaced}"
  [[ "$run" =~ ^pr-review-agent-([0-9]+)$ ]] && cid="${BASH_REMATCH[1]}"
  [[ "$newer" =~ ^pr-review-agent-([0-9]+)$ ]] && ncid="${BASH_REMATCH[1]}"
  jq -cn --arg run "$run" --arg c "$cid" --arg n "$ncid" --arg u "https://github.com/${key%#*}/pull/${key##*#}" --arg kind "$kind" '{body: (
    "<!-- ai-factory:review-replaced \($run) -->\n:information_source: **Review request replaced:** "
    + (if $c != "" then "your earlier [`@ai review`](\($u)#issuecomment-\($c))" else "an earlier `@ai review`" end)
    + (if $kind == "stale" then " was reviewing a commit that this pull request had left when a newer one" else " had not started when a newer one" end)
    + (if $n != "" then " ([comment](\($u)#issuecomment-\($n)))" else "" end)
    + (if $kind == "stale" then " arrived, so it was stopped before it published (its commit is no longer the head) and the newer one reviews the current head."
       else " arrived for this pull request, so only the newer one runs. A review that is already running is never stopped." end))}'
}

review_replaced_tick() {
  [ "${REVIEW_DROP_NOTE:-1}" = 1 ] || return 0
  local now key run newer age code n repo kind
  now="$(date +%s)"
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/rr.json")"
  [ "$code" = 200 ] || { echo "review-replaced: could not list the task Leases (HTTP ${code})" >&2; return 0; }
  local remember='(((.metadata.annotations["ai-factory/review-replaced-noted"] // "") | split(" ") | map(select(. != ""))) + [$run] | .[-10:] | join(" ")) as $v
      | .metadata.annotations["ai-factory/review-replaced-noted"] = $v'
  while read -r key run newer age kind; do
    [ -n "$key" ] || continue
    repo="${key%#*}"; n="${key##*#}"
    if { [ -n "${REVIEW_SEEN_REPOS:-${FACTORY_REPOS:-}}" ] && [[ " ${REVIEW_SEEN_REPOS:-$FACTORY_REPOS} " != *" ${repo} "* ]]; } || [ "$age" -gt "$REVIEW_DROP_NOTE_MAX_AGE" ]; then
      tl_write "$key" "$remember" --arg run "$run" >/dev/null 2>&1 || true
      continue
    fi
    gh_token || { echo "review-replaced: no GitHub token, ${key} waits" >&2; return 0; }
    budget_take 1 || { echo "$(date -u +%FT%TZ) review-replaced: ${key} waits: ${BUDGET_WHY:-budget}" >&2; return 0; }
    code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(review_replaced_body "$run" "$newer" "$key" "$kind")" "$STATE/rr-out.json")"
    if [ "$code" = 403 ] && rate_limited "$STATE/post.headers" "$STATE/rr-out.json"; then
      echo "review-replaced: could not comment on ${key} (HTTP 403, rate limit), tried again after the backoff" >&2; continue
    fi
    case "$code" in 201|403|404|410|422)
      [ "$code" = 201 ] && echo "$(date -u +%FT%TZ) review-replaced: ${key}: said on the pull request that ${run} was replaced by ${newer}" \
        || echo "$(date -u +%FT%TZ) review-replaced: ${key}: no note possible (HTTP ${code}), ${run} is remembered and not tried again" >&2
      tl_write "$key" "$remember" --arg run "$run" >/dev/null 2>&1 || echo "review-replaced: could not remember the note on the Lease of ${key}" >&2 ;;
    *) echo "review-replaced: could not comment on ${key} (HTTP ${code}), next tick" >&2 ;;
    esac
  done < <(review_replaced_pending "$STATE/rr.json" "$now")
  return 0
}
