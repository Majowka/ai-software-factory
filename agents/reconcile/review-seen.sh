# `@ai review` by a person: the sign that it was seen (an `eyes` reaction on the comment) and, when the run has to wait, the reason, within seconds
# of the request, not when the pod of the review has started (2026-12-27, 84 manual reviews: eyes after 62 s median, p90 246 s, max 1865 s; the
# pr-review-agent pipeline reacted in its prepare step, behind the queue and two pod starts). review_seen_tick runs on its own clock (every
# REVIEW_SEEN_SECONDS, 5 s) next to the main tick, which takes minutes, with its own state directory (STATE) and its own task-Lease scratch (TL_DIR):
#   1. a pr-review-agent run of mode comment (name pr-review-agent-<comment id>) without annotation ai-factory/seen gets `eyes` on its comment and
#      the annotation (also when the reaction cannot be made: 403/404/422 are remembered, never retried; a rate limit tries again),
#   2. a waiting one that still waits REVIEW_QUEUE_NOTE_AFTER (15 s) gets the queue note of queue-note.sh (scope "manual": the main tick leaves these
#      runs to this loop, QN_SCOPE=rest), saying behind which run it waits.
# Runs older than REVIEW_SEEN_MAX_AGE (1 h) are only marked (no burst of reactions after a deploy). The review step still reacts (the same
# reaction: GitHub answers 200). REVIEW_SEEN=0 turns the loop off (the queue note of these runs then comes from the main tick, after 90 s).
# Sourced by reconcile.sh; needs kapi, gapi_post, cmd_react (commands.sh), gh_token, budget_take, queue-note.sh, reduce_runs, STATE, ns.

REVIEW_SEEN="${REVIEW_SEEN:-1}"
REVIEW_SEEN_SECONDS="${REVIEW_SEEN_SECONDS:-5}"
REVIEW_SEEN_MAX_AGE="${REVIEW_SEEN_MAX_AGE:-3600}"
REVIEW_QUEUE_NOTE_AFTER="${REVIEW_QUEUE_NOTE_AFTER:-15}"

# review_seen_pending PAGE_JSON NOW: "<run> <repo> <comment id> <age> <author>" per manual review run not seen yet
review_seen_pending() {
  jq -r --argjson now "$2" '.items[]? | select(.status.completionTime == null and ((.spec.status // "") | startswith("Cancelled") | not)
      and ((.metadata.annotations["ai-factory/seen"] // "") == "") and (.metadata.name | test("^pr-review-agent-[0-9]+$")))
    | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
    | select(($p.mode // "comment") == "comment" and ($p["comment-id"] // "") != "" and ($p["repo-full-name"] // "") != "")
    | "\(.metadata.name) \($p["repo-full-name"]) \($p["comment-id"]) \($now - (.metadata.creationTimestamp | fromdateiso8601)) \($p["comment-author"] // "-")"' "$1" 2>/dev/null
}

# review_seen_mark RUN [ok]: annotation ai-factory/seen on the run; with `ok` also ai-factory/author-ok (the author may write to the repository:
# only such a request may replace another one, run-dispatcher)
review_seen_mark() {
  local code
  code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/$1" "$STATE/mark.json" -H 'Content-Type: application/merge-patch+json' \
    --data "$(jq -cn --arg t "$(date -u +%FT%TZ)" --arg ok "${2:-}" '{metadata: {annotations: ({"ai-factory/seen": $t} + (if $ok == "ok" then {"ai-factory/author-ok": "true"} else {} end))}}')")"
  # 404: the run is gone, nothing to mark; any other answer is tried again next pass
  case "$code" in 200|404) echo "$1" >> "$STATE/seen.done"; return 0 ;; esac
  echo "review-seen: could not mark ${1} (HTTP ${code}), next pass" >&2; return 1
}

# review_seen_tick: one pass; 0 always
review_seen_tick() {
  [ "$REVIEW_SEEN" = 1 ] || return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 0
  local code now run repo cid age rc waiting author
  now="$(date +%s)"
  code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?labelSelector=tekton.dev%2Fpipeline%3Dpr-review-agent&resourceVersion=0" "$STATE/page.json")"
  [ "$code" = 200 ] || { echo "review-seen: could not list the review runs (HTTP ${code})" >&2; return 0; }
  while read -r run repo cid age author; do
    [ -n "$run" ] || continue
    # The list comes from the API server's cache (resourceVersion=0: no etcd read) and can be a moment old: a run marked a second ago is not done twice
    grep -qxF "$run" "$STATE/seen.done" 2>/dev/null && continue
    if [ "$age" -gt "$REVIEW_SEEN_MAX_AGE" ] || { [ -n "${REVIEW_SEEN_REPOS:-${FACTORY_REPOS:-}}" ] && [[ " ${REVIEW_SEEN_REPOS:-$FACTORY_REPOS} " != *" ${repo} "* ]]; }; then
      review_seen_mark "$run" >/dev/null; continue
    fi
    gh_token || { echo "review-seen: no GitHub token, ${run} waits" >&2; return 0; }
    # A person without write access gets no sign (authorize-author refuses the run; a sign would promise a review) and cannot replace another request
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 0
    input_can_write "$author" "$repo"; rc=$?
    if [ "$rc" = 2 ]; then echo "review-seen: could not read the permission of ${author} on ${repo}, ${run} waits" >&2; continue; fi
    if [ "$rc" = 1 ]; then
      review_seen_mark "$run" >/dev/null
      echo "$(date -u +%FT%TZ) review-seen: ${run}: ${author} cannot write to ${repo}, no sign"; continue
    fi
    budget_take 1 || { echo "$(date -u +%FT%TZ) review-seen: ${run} waits: ${BUDGET_WHY:-budget}" >&2; return 0; }
    cmd_react "$repo" "$cid" eyes 2>"$STATE/seen.err"; rc=$?
    if [ "$rc" != 0 ] && ! grep -qE 'HTTP (403|404|410|422)' "$STATE/seen.err" 2>/dev/null; then cat "$STATE/seen.err" >&2; continue; fi
    # A 403 that is a rate limit is tried again after the backoff (gapi_post set it); any other refusal is remembered
    if grep -q 'HTTP 403' "$STATE/seen.err" 2>/dev/null && rate_limited "$STATE/post.headers" "$STATE/out.json"; then cat "$STATE/seen.err" >&2; continue; fi
    [ "$rc" = 0 ] || cat "$STATE/seen.err" >&2
    review_seen_mark "$run" ok >/dev/null
    echo "$(date -u +%FT%TZ) review-seen: ${run}: eyes on comment ${cid} of ${repo} after ${age} s"
  done < <(review_seen_pending "$STATE/page.json" "$now")
  # The queue note: only when a manual review still waits after REVIEW_QUEUE_NOTE_AFTER
  jq -c "$reduce_runs" "$STATE/page.json" > "$STATE/runs.jsonl" 2>/dev/null || return 0
  waiting="$(jq -s --argjson now "$now" --argjson after "$REVIEW_QUEUE_NOTE_AFTER" 'any(.[]; .pending == true and .done == null and (.cancelling | not)
    and (.name | test("^pr-review-agent-[0-9]+$")) and ($now - ((.requested // .created) | fromdateiso8601)) >= $after)' "$STATE/runs.jsonl" 2>/dev/null)"
  [ "$waiting" = true ] || return 0
  # The Lease list of the note: at most every REVIEW_NOTE_EVERY (15 s) while a manual review waits
  [ -z "$(find "$STATE/qn.last" -mmin -0.25 2>/dev/null)" ] || return 0
  : > "$STATE/qn.last"
  RUNS_OK=1 QN_SCOPE=manual QUEUE_NOTE_AFTER="$REVIEW_QUEUE_NOTE_AFTER" queue_note_tick
  return 0
}

# review_seen_loop: on its own clock, in a subshell with its own STATE and TL_DIR (started by reconcile.sh)
review_seen_loop() {
  STATE="$STATE/seen"; TL_DIR="$STATE/task-lease"; mkdir -p "$STATE" "$TL_DIR"
  while kill -0 "$$" 2>/dev/null; do review_seen_tick; sleep "$REVIEW_SEEN_SECONDS"; done
}
