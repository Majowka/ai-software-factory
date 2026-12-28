# A run that waits in the queue is said on its pull request or issue, with the reason, so a Pending run is never silent (mm PR 8307,
# 2026-12-19: a person's `@ai fix` waited 20 min behind an automatic review of an older head and nothing on the pull request said
# so; the label ai:working suggested work). A run that still waits QUEUE_NOTE_AFTER (90 s) after it was requested gets one comment:
#   - its task is held by another run: "waiting behind <that run>" (an automatic review is named with its commit),
#   - nobody holds the task: "waiting for a free slot or a model engine".
# Remembered per task in annotation ai-factory/queue-noted of the Lease (the last 10 run names), so one note per run. A run that
# waited longer than QUEUE_NOTE_MAX_AGE (6 h; e.g. after a deploy) is only remembered. The automatic reviews (pr-review-agent-auto-*)
# say nothing: they write nothing to GitHub by design. QUEUE_NOTE=0 turns it off.
# Sourced by reconcile.sh; needs kapi, gapi_post, gh_token, budget_take, tl_write, STATE, ns, TASK_OF_FILE and $STATE/runs.jsonl.

QUEUE_NOTE_AFTER="${QUEUE_NOTE_AFTER:-90}"
QUEUE_NOTE_MAX_AGE="${QUEUE_NOTE_MAX_AGE:-21600}"

# queue_note_pending LEASES_JSON RUNS_JSONL TASK_OF NOW: one line "<task> <run> <key> <holder or -> <age>" per waiting run not noted yet
queue_note_pending() {
  jq -rn --arg scope "${QN_SCOPE:-$([ "${REVIEW_SEEN:-1}" = 1 ] && echo rest || echo all)}" --argjson now "$4" --argjson after "$QUEUE_NOTE_AFTER" --slurpfile l "$1" --rawfile m "$3" --slurpfile r "$2" '
    ($m | split("\n") | map(select(length > 0) | split(" ")) | map({key: .[0], value: .[1]}) | from_entries) as $of
    | ([$l[0].items[]? | (.metadata.annotations // {}) as $a | select(($a["ai-factory/task"] // "") != "")
        | {key: $a["ai-factory/task"], value: {holder: (.spec.holderIdentity // ""), noted: (($a["ai-factory/queue-noted"] // "") | split(" "))}}] | from_entries) as $lease
    | $r[] | select(.pending == true and (.done == null) and (.cancelling | not) and .key != null and (.name | startswith("pr-review-agent-auto-") | not))
    | select(($scope == "all") or (($scope == "manual") == (.name | test("^pr-review-agent-[0-9]+$"))))
    | ($of[.key] // .key) as $task | ($lease[$task] // {holder: "", noted: []}) as $le
    | (.name) as $name | select(($le.noted | index($name)) == null)
    | ($now - ((.requested // .created) | fromdateiso8601)) as $age | select($age >= $after)
    | "\($task) \($name) \(.key) \(if $le.holder != "" and $le.holder != $name then $le.holder else "-" end) \($age)"' 2>/dev/null
}

# queue_note_body RUN HOLDER: the comment
queue_note_body() {
  local run="$1" holder="$2" head="" what
  if [ "$holder" = - ]; then
    what="This run is waiting for a free slot or for a model engine (the factory runs a limited number of runs at a time); it starts by itself."
  elif [[ "$holder" =~ ^pr-review-agent-auto-[0-9]+-([0-9a-f]{7,12})$ ]]; then
    head="${BASH_REMATCH[1]}"
    what="This run is queued behind the automatic review of \`${head:0:7}\` (run \`${holder}\`), which holds the task. A request from a person takes precedence over an automatic review: the review is stopped and this run starts within a minute or two."
  else
    what="This run is queued behind \`${holder}\`, which works on the same task (one run per task at a time); it starts when that run ends."
  fi
  jq -cn --arg run "$run" --arg what "$what" '{body: ("<!-- ai-factory:queued \($run) -->\n:hourglass: **Queued:** " + $what + " The status comment follows when it starts.")}'
}

queue_note_tick() {
  [ "${QUEUE_NOTE:-1}" = 1 ] || return 0
  [ "${RUNS_OK:-0}" = 1 ] || return 0
  local now task run key holder age code n repo
  now="$(date +%s)"
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/qn.json")"
  [ "$code" = 200 ] || { echo "queue-note: could not list the task Leases (HTTP ${code})" >&2; return 0; }
  touch "$TASK_OF_FILE" 2>/dev/null || true
  while read -r task run key holder age; do
    [ -n "$run" ] || continue
    repo="${key%#*}"; n="${key##*#}"
    if [ "$age" -gt "$QUEUE_NOTE_MAX_AGE" ]; then
      tl_write "$task" '(((.metadata.annotations["ai-factory/queue-noted"] // "") | split(" ") | map(select(. != ""))) + [$run] | .[-10:] | join(" ")) as $v
        | .metadata.annotations["ai-factory/queue-noted"] = $v' --arg run "$run" >/dev/null 2>&1 || true
      continue
    fi
    gh_token || { echo "queue-note: no GitHub token, ${run} waits" >&2; return 0; }
    budget_take 1 || { echo "$(date -u +%FT%TZ) queue-note: ${run} waits: ${BUDGET_WHY:-budget}" >&2; return 0; }
    code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(queue_note_body "$run" "$holder")" "$STATE/qn-out.json")"
    # The token may not write to this repository (403/404/410/422, e.g. gitops#720, 2026-12-19): said once in the log, remembered, never retried
    # (a retry every tick would spend the GitHub write budget for nothing)
    case "$code" in 403|404|410|422)
      echo "$(date -u +%FT%TZ) queue-note: ${key}: no note possible (HTTP ${code}), ${run} is remembered and not tried again" >&2
      tl_write "$task" '(((.metadata.annotations["ai-factory/queue-noted"] // "") | split(" ") | map(select(. != ""))) + [$run] | .[-10:] | join(" ")) as $v
        | .metadata.annotations["ai-factory/queue-noted"] = $v' --arg run "$run" >/dev/null 2>&1 || true
      continue ;;
    esac
    if [ "$code" = 201 ]; then
      echo "$(date -u +%FT%TZ) queue-note: ${key}: ${run} waits $([ "$holder" = - ] && echo "for a slot" || echo "behind ${holder}") (${age}s), said on the pull request"
      tl_write "$task" '(((.metadata.annotations["ai-factory/queue-noted"] // "") | split(" ") | map(select(. != ""))) + [$run] | .[-10:] | join(" ")) as $v
        | .metadata.annotations["ai-factory/queue-noted"] = $v' --arg run "$run" >/dev/null 2>&1 \
        || echo "queue-note: could not remember the note on the Lease of ${task}" >&2
    else
      echo "queue-note: could not comment on ${key} (HTTP ${code}), next tick" >&2
    fi
  done < <(queue_note_pending "$STATE/qn.json" "$STATE/runs.jsonl" "$TASK_OF_FILE" "$now")
  return 0
}
