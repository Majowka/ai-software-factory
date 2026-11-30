#!/usr/bin/env bash
# State labels as a mirror (switch `mirror`, ConfigMap reconcile-mode): the bot keeps exactly one ai:* state label on
# every task's issue and on its pull request, derived from the runs, their outcomes (task Lease) and GitHub. Nothing is
# read from people yet (step 4, switch `input`). Sourced by reconcile.sh; needs gapi_get, header, backoff, budget_take,
# kapi, tl_write, task_lease_name, mode, STATE, ns, TASK_OF_FILE.
#   ai:queued       a run waits, and the engine's usage limit is used up (Powód: czeka na limit do <time>)
#   ai:working      a run waits or works, or a resume is scheduled
#   ai:review       the last run opened / pushed to a pull request that is open
#   ai:merge        that pull request has auto-merge on
#   ai:done         the issue was closed as completed, or its pull request merged; closed as not planned / duplicate:
#                   ai:done with Powód "anulowane"
#   ai:needs-human  questions to the author, a failure without a resume, a cancelled run, or the pull request closed
#                   without a merge while the issue is open (Powód: "PR zamknięty")
# (ai:backlog and ai:triage are set by people and the triage step, never by this mirror.)
# Writes: only on a change, 30 s after the wanted label settled (debounce), at most MIRROR_PER_TICK transitions a tick
# (tasks never mirrored before: at most MIRROR_ADOPT_PER_TICK), each one GraphQL request with all its label mutations
# (issue and pull request), within the shared write budget (gh-budget.sh). Before it: the intent goes to the task Lease
# (ai-factory/mirror-intent, finished by the next tick if the request dies half way) and the issue's labels are read
# again (a change since the tick read skips the write). After it: ai-factory/mirror on the Lease, and the write in
# MIRROR_ECHO_FILE (target, label, time) so the input step can tell the bot's own label events from people's.
# observe: logs every transition it would write, writes nothing.

MIRROR_LABELS="ai:backlog ai:triage ai:queued ai:working ai:review ai:merge ai:done ai:needs-human"
MIRROR_DEBOUNCE="${MIRROR_DEBOUNCE:-30}"
MIRROR_PER_TICK="${MIRROR_PER_TICK:-30}"
MIRROR_ADOPT_PER_TICK="${MIRROR_ADOPT_PER_TICK:-20}"
MIRROR_ECHO_FILE="${MIRROR_ECHO_FILE:-/shared/mirror-echo.log}"
MCACHE="$STATE/mcache"
mkdir -p "$MCACHE" "$STATE/mirror"

# mirror_label_color NAME: the colour of a state label when it has to be created
mirror_label_color() {
  case "$1" in
    ai:backlog) echo ededed ;; ai:triage) echo c5def5 ;; ai:queued) echo bfd4f2 ;; ai:working) echo fbca04 ;;
    ai:review) echo 0e8a16 ;; ai:merge) echo 5319e7 ;; ai:done) echo 0b6e1f ;; ai:needs-human) echo d93f0b ;;
  esac
}

# mirror_fetch KIND REPO NUMBER: conditional GET of an issue (KIND issues) or pull request (pulls), reduced into
# $MCACHE/<repo>_<kind>_<nr>.json; prints the file, nothing on an error
mirror_fetch() {
  local kind="$1" repo="$2" number="$3" base code etag
  base="$MCACHE/$(printf '%s' "${repo}_${kind}_${number}" | tr '/' '_')"
  etag="$(cat "$base.etag" 2>/dev/null)"
  code="$(gapi_get "repos/${repo}/${kind}/${number}" "$etag" "$STATE/m.json" "$STATE/m.headers")"
  case "$code" in
    200)
      jq -c '{node_id, state, state_reason: (.state_reason // null), merged: (.merged // (.pull_request.merged_at != null)),
        auto_merge: (.auto_merge != null), labels: [.labels[]?.name], is_pr: (.pull_request != null or .head != null),
        head_repo: (.head.repo.full_name // null)}' "$STATE/m.json" > "$base.json" 2>/dev/null || return
      header "$STATE/m.headers" etag > "$base.etag"; echo "$base.json" ;;
    304) [ -s "$base.json" ] && echo "$base.json" ;;
    403|429) backoff "$STATE/m.headers" ;;
    *) echo "mirror: could not read ${repo} ${kind} ${number} (HTTP ${code})" >&2 ;;
  esac
}

# mirror_want FACTS: the wanted state label and its reason, as "<label>\t<reason>" (empty: no opinion, nothing written).
# FACTS: {issue: {state, state_reason, is_pr, merged?}, pr: {state, merged, auto_merge}|null, active, pending, quota_until,
#         now, outcome: {status, pr_url, questions, skipped, failure_class, resume_after}|null, current}
mirror_want() {
  jq -r '
    def out($l; $r): "\($l)\t\($r)";
    . as $f | ($f.outcome // {}) as $o
    | if $f.issue.state == "closed" then
        (if $f.issue.is_pr then (if $f.issue.merged then out("ai:done"; "") else out("ai:done"; "anulowane") end)
         elif ($f.issue.state_reason // "completed") == "completed" then out("ai:done"; "")
         else out("ai:done"; "anulowane") end)
      elif $f.active then out("ai:working"; "")
      elif $f.pending and ($f.quota_until // 0) > $f.now then out("ai:queued"; "czeka na limit do \($f.quota_until | todate)")
      elif $f.pending then out("ai:working"; "")
      elif (($o.resume_after // "") != "" and ($o.resume_after | fromdateiso8601? // 0) > ($f.now - 600)) then out("ai:working"; "wznowienie")
      elif $f.pr != null and $f.pr.merged then out("ai:done"; "")
      elif $f.pr != null and $f.pr.state == "closed" then out("ai:needs-human"; "PR zamknięty")
      elif $o.questions then out("ai:needs-human"; "pytania")
      elif ($o.status // "") == "failed" then out("ai:needs-human"; "błąd\(if ($o.failure_class // "") != "" then ": \($o.failure_class)" else "" end)")
      elif ($o.status // "") == "cancelled" then out("ai:needs-human"; "run anulowany")
      elif $f.pr != null and $f.pr.auto_merge then out("ai:merge"; "")
      elif $f.pr != null and $f.pr.state == "open" then out("ai:review"; "")
      else empty end' <<<"$1"
}

# mirror_quota_until: epoch until which new runs wait for an engine (the default engine's usage limit used up and no
# usable fallback, as the dispatcher decides), 0 when they do not
mirror_quota_until() {
  local env="${ROUTING_ENV:-/config/routing.env}" def fb
  def="$(sed -n 's/^AGENT_ENGINE_DEFAULT=//p' "$env" 2>/dev/null | tail -n1)"; def="${def:-opencode}"
  fb="$(sed -n 's/^LLM_QUOTA_FALLBACK=//p' "$env" 2>/dev/null | tail -n1)"; fb="${fb:-none}"
  [ "$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Fllm-block" "$STATE/blocks.json")" = 200 ] || { echo 0; return; }
  jq -r --arg d "$def" --arg fb "$fb" --argjson now "$(date +%s)" '
    [.items[] | {key: .metadata.labels["ai-factory/llm-block"], value: (.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0)}
      | select(.value > $now)] | from_entries as $b
    | if ($b[$d] // 0) == 0 then 0
      elif $fb == "none" or $fb == $d or ($b[$fb] // 0) > 0 then ([$b[$d], ($b[$fb] // $b[$d])] | min)
      else 0 end' "$STATE/blocks.json" 2>/dev/null || echo 0
}

# mirror_repo_labels REPO: "name id" of the state labels of the repository (GraphQL, cached for an hour); creates the
# missing ones (REST, within the budget). 1 on an error.
mirror_repo_labels() {
  local repo="$1" file l code q
  file="$MCACHE/labels-$(printf '%s' "$repo" | tr '/' '_')"
  if [ -s "$file" ] && [ $(( $(date +%s) - $(stat -c %Y "$file") )) -lt 3600 ] && [ "$(wc -l < "$file")" -ge 8 ]; then cat "$file"; return 0; fi
  q="$(jq -cn --arg o "${repo%/*}" --arg n "${repo#*/}" '{query: "query($o: String!, $n: String!) { repository(owner: $o, name: $n) { labels(first: 100, query: \"ai:\") { nodes { id name } } } }", variables: {o: $o, n: $n}}')"
  code="$(gql "$q" "$STATE/labels.json")"
  [ "$code" = 200 ] || { echo "mirror: could not read the labels of ${repo} (HTTP ${code})" >&2; return 1; }
  jq -r '.data.repository.labels.nodes[] | "\(.name) \(.id)"' "$STATE/labels.json" > "$file.tmp" 2>/dev/null || return 1
  for l in $MIRROR_LABELS; do
    grep -q "^${l} " "$file.tmp" && continue
    budget_take 1 || { echo "mirror: label ${l} not created in ${repo}: ${BUDGET_WHY}" >&2; return 1; }
    code="$(gapi_post "repos/${repo}/labels" "$(jq -cn --arg n "$l" --arg c "$(mirror_label_color "$l")" '{name: $n, color: $c, description: "AI factory: task state"}')" "$STATE/label.json")"
    case "$code" in
      201) jq -r '"\(.name) \(.node_id)"' "$STATE/label.json" >> "$file.tmp"; echo "$(date -u +%FT%TZ) mirror: created label ${l} in ${repo}" ;;
      *) echo "mirror: could not create label ${l} in ${repo} (HTTP ${code})" >&2; return 1 ;;
    esac
  done
  mv "$file.tmp" "$file"; cat "$file"
}

# gql BODY OUT: GraphQL request; prints the HTTP code (a 200 with errors is reported as 422)
gql() {
  local code
  code="$(curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    -D "$STATE/gql.headers" -o "$2" -w '%{http_code}' --data "$1" "${GITHUB_API:-https://api.github.com}/graphql" 2>/dev/null || echo 000)"
  budget_note "$STATE/gql.headers"
  case "$code" in 403|429) backoff "$STATE/gql.headers" ;; esac
  if [ "$code" = 200 ] && jq -e '(.errors // []) | length > 0' "$2" >/dev/null 2>&1; then
    echo "graphql: $(jq -c '.errors' "$2" | cut -c1-300)" >&2; echo 422; return
  fi
  echo "$code"
}
# gapi_post PATH BODY OUT: REST POST; prints the HTTP code
gapi_post() {
  local code
  code="$(curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.github+json' \
    -D "$STATE/post.headers" -o "$3" -w '%{http_code}' --data "$2" "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000)"
  budget_note "$STATE/post.headers"
  case "$code" in 403|429) backoff "$STATE/post.headers" ;; esac
  echo "$code"
}

# mirror_tasks LEASES RUNS: one line per task: {task, prs: [<repo>#<nr>], active, pending, outcome, mirror, intent}
mirror_tasks() {
  jq -c -n --slurpfile l "$1" --slurpfile r "$2" --rawfile m "$TASK_OF_FILE" '
    ($m | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $of
    | ($r | map(select(.key != null) | . + {task: ($of[.key] // .key)})) as $runs
    | ([$l[] | select(.key != "")] | map({key: .key, value: .}) | from_entries) as $leases
    | (([$runs[].task] + ($leases | keys)) | unique)[] as $t
    | ($leases[$t] // {}) as $lease | (($lease.outcome // "") | fromjson? // null) as $o
    | {task: $t, active: any($runs[]; .task == $t and (.pending | not) and .done == null),
       pending: any($runs[]; .task == $t and .pending and .done == null),
       prs: ([$of | to_entries[] | select(.value == $t and .key != $t) | .key]
         + ([$o.pr_url // "" | capture("github\\.com/(?<r>[^/]+/[^/]+)/pull/(?<n>[0-9]+)") | "\(.r)#\(.n)"])
         | unique | map(select(startswith(($t | split("#"))[0] + "#")))),
       outcome: $o, mirror: ($lease.mirror // ""), intent: ($lease.intent // "")}' 2>/dev/null
}

# mirror_tick: one round (switch mirror observe or enforce)
mirror_tick() {
  local m now quota line task repo number facts want label reason f issue_json pr_json pr labels cur n=0 adopted=0 \
    targets mutations ids ok
  m="$(mode mirror)"; [ "$m" = off ] && return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  gh_token || return 1
  task_leases_load_mirror "$STATE/mleases.jsonl" || return 1
  now="$(date +%s)"; quota="$(mirror_quota_until)"
  mirror_tasks "$STATE/mleases.jsonl" "$STATE/runs.jsonl" > "$STATE/mtasks.jsonl"
  while IFS= read -r line; do
    [ "$n" -lt "$MIRROR_PER_TICK" ] || break
    task="$(jq -r .task <<<"$line")"; repo="${task%#*}"; number="${task##*#}"
    # A finished task already mirrored as done is not asked again (its Lease goes after a day)
    [ "$(jq -r '.mirror | split(" ")[0]' <<<"$line")" = ai:done ] && [ "$(jq -r '.active or .pending' <<<"$line")" = false ] && continue
    if [ -z "$(jq -r .mirror <<<"$line")" ]; then
      [ "$adopted" -lt "$MIRROR_ADOPT_PER_TICK" ] || continue
      adopted=$((adopted + 1))
    fi
    issue_json="$(mirror_fetch issues "$repo" "$number")"
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
    [ -n "$issue_json" ] || continue
    pr_json="null"; pr=""
    if [ "$(jq -r .is_pr "$issue_json")" = true ]; then
      # The task is a pull request of its own
      f="$(mirror_fetch pulls "$repo" "$number")"; [ -n "$f" ] || continue
      pr_json="$(cat "$f")"
    else
      for pr in $(jq -r '.prs[]' <<<"$line"); do
        f="$(mirror_fetch pulls "${pr%#*}" "${pr##*#}")"; [ -n "$f" ] && pr_json="$(jq -c --arg k "$pr" '. + {key: $k}' "$f")"
      done
    fi
    facts="$(jq -cn --slurpfile i "$issue_json" --argjson p "$pr_json" --argjson t "$line" --argjson q "${quota:-0}" --argjson now "$now" \
      '{issue: ($i[0] + (if $i[0].is_pr then {merged: ($p.merged // false)} else {} end)),
        pr: $p, active: $t.active, pending: $t.pending, quota_until: $q, now: $now, outcome: $t.outcome}')"
    want="$(mirror_want "$facts")"
    [ -n "$want" ] || continue
    label="${want%%$'\t'*}"; reason="${want#*$'\t'}"
    # Labels now on the targets: the issue, and the pull request whose label mirrors it
    targets="$(jq -cn --slurpfile i "$issue_json" --argjson p "$pr_json" --arg t "$task" \
      '[{key: $t, id: $i[0].node_id, labels: $i[0].labels}] + (if $p != null and ($i[0].is_pr | not) then [{key: $p.key, id: $p.node_id, labels: $p.labels}] else [] end)')"
    cur="$(jq -r --arg l "$label" '[.[] | select((.labels | map(select(startswith("ai:"))) | sort) != [$l])] | length' <<<"$targets")"
    # Debounce: act only once the wanted label held for MIRROR_DEBOUNCE seconds
    f="$STATE/mirror/$(printf '%s' "$task" | tr '/#' '__')"
    if [ "$(awk '{ print $1 }' "$f" 2>/dev/null)" != "$label" ]; then echo "$label $now" > "$f"; fi
    [ "$cur" -gt 0 ] || { [ "$(jq -r .mirror <<<"$line")" = "$label${reason:+ $reason}" ] || mirror_record "$task" "$label" "$reason" "$m"; continue; }
    [ $(( now - $(awk '{ print $2 }' "$f") )) -ge "$MIRROR_DEBOUNCE" ] || continue
    n=$((n + 1))
    if [ "$m" = observe ]; then
      echo "$(date -u +%FT%TZ) observe: ${task} $(jq -r '[.[] | "\(.key): \(.labels | map(select(startswith("ai:"))) | join(",") | if . == "" then "-" else . end)"] | join(", ")' <<<"$targets") -> ${label}${reason:+ (${reason})}"
      continue
    fi
    mirror_write "$task" "$label" "$reason" "$targets" "$issue_json" || { [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1; }
  done < "$STATE/mtasks.jsonl"
  # Old cache entries (tasks gone for two days)
  find "$MCACHE" -type f -mmin +2880 -delete 2>/dev/null
  return 0
}

# task_leases_load_mirror OUT: the task Leases with their outcome, mirror and intent annotations
task_leases_load_mirror() {
  local code
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/ml.json")"
  [ "$code" = 200 ] || { echo "mirror: could not list the task Leases (HTTP ${code})" >&2; return 1; }
  jq -c '.items[] | {key: (.metadata.annotations["ai-factory/task"] // ""), outcome: (.metadata.annotations["ai-factory/outcome"] // ""),
    mirror: (.metadata.annotations["ai-factory/mirror"] // ""), intent: (.metadata.annotations["ai-factory/mirror-intent"] // "")}' "$STATE/ml.json" > "$1"
}

# mirror_record TASK LABEL REASON MODE: the label the task has now, on its Lease (no GitHub write)
mirror_record() {
  [ "$4" = enforce ] || return 0
  tl_write "$1" '.metadata.annotations["ai-factory/mirror"] = $m | del(.metadata.annotations["ai-factory/mirror-intent"])' \
    --arg m "$2${3:+ $3}" >/dev/null 2>&1 || true
}

# mirror_write TASK LABEL REASON TARGETS ISSUE_JSON: one transition = one GraphQL request (remove the other state labels
# and add LABEL on every target). 0 when written or nothing was to do.
mirror_write() {
  local task="$1" label="$2" reason="$3" targets="$4" issue_json="$5" repo="${1%#*}" ids want_id mutations count body code fresh
  ids="$(mirror_repo_labels "$repo")" || return 1
  want_id="$(awk -v l="$label" '$1 == l { print $2 }' <<<"$ids")"
  [ -n "$want_id" ] || { echo "mirror: no label ${label} in ${repo}" >&2; return 1; }
  # Re-read before the write: a label changed since this tick read it is left alone (next tick)
  fresh="$(mirror_fetch issues "$repo" "${task##*#}")" || return 1
  if [ "$(jq -c '.labels | sort' "$fresh")" != "$(jq -c '.labels | sort' "$issue_json")" ]; then
    echo "$(date -u +%FT%TZ) mirror: labels of ${task} changed meanwhile, next tick"; return 0
  fi
  mutations="$(jq -r --arg want "$label" --arg wid "$want_id" --rawfile ids <(printf '%s\n' "$ids") '
    ($ids | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $id
    | to_entries[] | .key as $i | .value as $t
    | ($t.labels | map(select(startswith("ai:") and . != $want and $id[.] != null) | $id[.])) as $rm
    | (if ($rm | length) > 0 then "r\($i): removeLabelsFromLabelable(input: {labelableId: \"\($t.id)\", labelIds: \($rm | tojson)}) { clientMutationId }" else empty end),
      (if ($t.labels | index($want)) == null then "a\($i): addLabelsToLabelable(input: {labelableId: \"\($t.id)\", labelIds: [\"\($wid)\"]}) { clientMutationId }" else empty end)' <<<"$targets")"
  [ -n "$mutations" ] || return 0
  count="$(grep -c . <<<"$mutations")"
  budget_take "$count" || { echo "$(date -u +%FT%TZ) mirror: ${task} -> ${label} waits: ${BUDGET_WHY}"; return 1; }
  # Intent first: the next tick finishes a transition this one did not
  tl_write "$task" '.metadata.annotations["ai-factory/mirror-intent"] = $i' --arg i "$label${reason:+ $reason}" >/dev/null 2>&1 || true
  body="$(jq -cn --arg m "mutation { $(tr '\n' ' ' <<<"$mutations")}" '{query: $m}')"
  code="$(gql "$body" "$STATE/mut.json")"
  if [ "$code" != 200 ]; then echo "mirror: ${task} -> ${label} failed (HTTP ${code})" >&2; return 1; fi
  echo "$(date -u +%FT%TZ) mirror: ${task} -> ${label}${reason:+ (${reason})} ($count mutations, one request)"
  jq -r --arg l "$label" --arg t "$(date +%s)" '.[] | "\(.key) \($l) \($t)"' <<<"$targets" >> "$MIRROR_ECHO_FILE" 2>/dev/null
  mirror_record "$task" "$label" "$reason" enforce
  # Drop the cached issue: its labels changed (next read is a full one)
  rm -f "$MCACHE/$(printf '%s' "${repo}_issues_${task##*#}" | tr '/' '_').etag"
  return 0
}
