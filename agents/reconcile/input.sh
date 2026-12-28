#!/usr/bin/env bash
# State labels as input (#61, switch `input`, ConfigMap reconcile-mode). People own ai:backlog, ai:triage, ai:queued
# (and closing); the bot owns the other states (mirror.sh). Input comes only from webhook deliveries that wake.sh
# looked up at GitHub (WAKE_LOG: event, action, task, actor, actor_type, label), so the actor is known and never taken
# from a ConfigMap; a change seen only by polling starts nothing.
#   ai:queued      by a person with write: a new issue-agent run of the task (TriggerTemplate new-issue; the dispatcher
#                  claims the task Lease, FIFO), unless a run of the task waits or works. The title + description hash
#                  is recorded as accepted (ai-factory/accepted-sha): changed later, the mirror sends the task back to
#                  ai:triage ("opis zmieniony").
#   ai:triage      by a person with write: a triage-agent run (TriggerTemplate triage), same authorization.
#   ai:backlog     by a person with write: stop now, no debounce: reconcile_tick treats the task as closed at that
#                  moment (waiting runs deleted, active runs cancelled, none started or resumed); a run requested later
#                  (`@ai`, ai:queued) works again.
#   a bot-owned state set by a person: the label is taken off again with a comment "ten stan ustawia fabryka".
#   no write: the label is taken off again with a comment.
# Bots (sender type Bot, including the factory itself and Projects automation), the bot's own label writes (the mirror's
# echo log) and repositories outside FACTORY_REPOS (when set) are ignored. The person's state goes to the task Lease
# (ai-factory/human = "<label> <epoch> <actor>"): the mirror keeps it until a run of the task starts after it.
# observe: logs what it would do, writes nothing. Sourced by reconcile.sh after mirror.sh; needs kapi, gapi_get,
# gapi_post, gapi_req, mirror_issue_sha, budget_take, tl_write, list_runs, mode, ns, STATE, WAKE_LOG, MIRROR_ECHO_FILE,
# TASK_OF_FILE.

INPUT_HUMAN_LABELS="ai:backlog ai:triage ai:queued"
INPUT_ECHO_WINDOW="${INPUT_ECHO_WINDOW:-300}"
FACTORY_REPOS="${FACTORY_REPOS:-}"

# input_can_write LOGIN REPO: 0 when LOGIN has write, maintain or admin on REPO (cached 10 minutes)
input_can_write() {
  local f="$STATE/perm-$(printf '%s_%s' "$2" "$1" | tr '/' '_')" code p
  [[ "$1" =~ ^[A-Za-z0-9-]{1,39}$ ]] || return 1
  if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt 600 ]; then p="$(cat "$f")"
  else
    code="$(gapi_get "repos/$2/collaborators/$1/permission" "" "$STATE/perm.json" "$STATE/perm.headers")"
    case "$code" in
      200) p="$(jq -r '.permission // "none"' "$STATE/perm.json")" ;;
      404) p=none ;;
      403|429) backoff "$STATE/perm.headers" "$STATE/perm.json" || true; return 2 ;;
      *) return 2 ;;
    esac
    printf '%s' "$p" > "$f"
  fi
  case "$p" in admin|maintain|write) return 0 ;; esac
  return 1
}

# input_echo TARGET LABEL AT_EPOCH: 0 when the bot itself wrote LABEL on TARGET around that time (mirror echo log)
input_echo() {
  awk -v k="$1" -v l="$2" -v t="$3" -v w="$INPUT_ECHO_WINDOW" \
    '$1 == k && $2 == l && ($3 - t <= w) && (t - $3 <= w) { f = 1 } END { exit !f }' "$MIRROR_ECHO_FILE" 2>/dev/null
}

# input_revert REPO NUMBER LABEL MESSAGE [card]: takes LABEL off the issue / pull request and explains it in a comment
# (a card move: only the comment; the full read of sync.sh puts the card back in its label's column)
input_revert() {
  local repo="$1" n="$2" label="$3" msg="$4" code
  budget_take 2 || { echo "input: ${repo}#${n} ${label} not reverted: ${BUDGET_WHY}" >&2; return 1; }
  if [ "${5:-}" != card ]; then
    code="$(gapi_req DELETE "repos/${repo}/issues/${n}/labels/$(jq -rn --arg l "$label" '$l | @uri')" "" "$STATE/out.json")"
    case "$code" in 200|404) ;; *) echo "input: could not take ${label} off ${repo}#${n} (HTTP ${code})" >&2 ;; esac
    printf '%s %s %s\n' "${repo}#${n}" "-${label}" "$(date +%s)" >> "$MIRROR_ECHO_FILE" 2>/dev/null
  fi
  code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(jq -cn --arg b "$msg" '{body: $b}')" "$STATE/out.json")"
  [ "$code" = 201 ] || { echo "input: could not comment on ${repo}#${n} (HTTP ${code})" >&2; return 1; }
}

# input_template_run TEMPLATE NAME PARAMS_JSON ANNOTATIONS_JSON: creates the PipelineRun of a TriggerTemplate (read
# from the cluster, so it is the same run a webhook would start), named NAME, waiting for the dispatcher
input_template_run() {
  local code
  code="$(kapi GET "/apis/triggers.tekton.dev/v1beta1/namespaces/${ns}/triggertemplates/$1" "$STATE/tt.json")"
  [ "$code" = 200 ] || { echo "input: could not read TriggerTemplate $1 (HTTP ${code})" >&2; return 1; }
  jq -c --arg name "$2" --argjson p "$3" --argjson a "$4" '
    (((.spec.params // []) | map({key: .name, value: (.default // "")}) | from_entries) + $p) as $v
    | .spec.resourcetemplates[0]
    | walk(if type == "string" then
        reduce ($v | to_entries[]) as $e (.; gsub("\\$\\(tt\\.params\\.\($e.key)\\)"; $e.value | tostring)) else . end)
    | .metadata.name = $name | .metadata.annotations = ((.metadata.annotations // {}) + $a)' "$STATE/tt.json" > "$STATE/run.json" \
    || { echo "input: could not render TriggerTemplate $1" >&2; return 1; }
  code="$(kapi POST "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns" "$STATE/out.json" -H 'Content-Type: application/json' --data @"$STATE/run.json")"
  case "$code" in
    201) echo "$(date -u +%FT%TZ) input: created $2 (waiting for the dispatcher)" ;;
    409) echo "$(date -u +%FT%TZ) input: $2 exists already" ;;
    *) echo "input: could not create $2 (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2; return 1 ;;
  esac
}

# input_task_runs TASK: the runs of TASK (directly or through a pull request of it) that wait or work: "name pending rv"
input_task_runs() {
  jq -r --arg t "$1" --rawfile m "$TASK_OF_FILE" '
    ($m | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $of
    | select(.key != null and ($of[.key] // .key) == $t and .done == null and (.cancelling | not)) | "\(.name) \(.pending) \(.rv)"' \
    "$STATE/runs.jsonl" 2>/dev/null
}

# input_human TASK LABEL EPOCH ACTOR: a person's state on the task Lease (mirror.sh keeps it until a run starts after it)
input_human() {
  tl_write "$1" '.metadata.annotations["ai-factory/human"] = $h' --arg h "$2 $3 $4" >/dev/null 2>&1 \
    || echo "input: could not record $2 on the Lease of $1" >&2
  return 0
}

# input_apply REC: one labeled delivery (switch mode in $im)
input_apply() {
  local rec="$1" target label actor atype at repo n task trepo tn code why issue base name via hat
  target="$(jq -r '.task // ""' <<<"$rec")"; label="$(jq -r '.label // ""' <<<"$rec")"
  actor="$(jq -r '.actor // ""' <<<"$rec")"; atype="$(jq -r '.actor_type // ""' <<<"$rec")"
  at="$(jq -r '.at // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0' <<<"$rec")"; via="$(jq -r '.via // ""' <<<"$rec")"
  # size:* is written by the bot from the Lease (commands.sh) and only shows it: a person adding or taking one off changes
  # nothing (the Lease rules), so the delivery is ignored; its echo and `unlabeled` never get here
  if [[ "$label" == size:* ]]; then echo "$(date -u +%FT%TZ) input: ${target} ${label}: a size label does not set the size (\`@ai size\` does), ignored"; return 0; fi
  [ -n "$target" ] && [[ "$label" == ai:* ]] || return 0
  repo="${target%#*}"; n="${target##*#}"
  task="$(awk -v k="$target" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null)"; task="${task:-$target}"
  trepo="${task%#*}"; tn="${task##*#}"
  if [ "$atype" != User ]; then echo "$(date -u +%FT%TZ) input: ${target} ${label} by ${actor:-?} (${atype:-?}): not a person, ignored"; return 0; fi
  # The mirror and the sync of this round read this task before the move: they leave it alone until the next one
  printf '%s\n%s\n' "$task" "$target" >> "$STATE/input.touched"
  # (no echo check here: the factory's own label writes come from the App, a Bot, and are ignored above; a person setting
  # the same label as the bot a moment later is a person's move, I12)
  if [ -n "$FACTORY_REPOS" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then
    echo "$(date -u +%FT%TZ) input: ${target} is outside FACTORY_REPOS, ignored"; return 0
  fi
  if [[ " $INPUT_HUMAN_LABELS " != *" ${label} "* ]]; then
    why="ten stan ustawia fabryka"
    if [ "$im" = observe ]; then echo "$(date -u +%FT%TZ) observe: input: would take ${label} off ${target} (${actor}): ${why}"; return 0; fi
    input_revert "$repo" "$n" "$label" "@${actor} \`${label}\`: ${why}. Możesz ustawić \`ai:backlog\`, \`ai:triage\` albo \`ai:queued\` (na tablicy: Backlog, Triage, W kolejce), albo zamknąć zadanie." "$via"
    return 0
  fi
  input_can_write "$actor" "$trepo"; code=$?
  [ "$code" = 2 ] && return 2
  if [ "$code" != 0 ]; then
    if [ "$im" = observe ]; then echo "$(date -u +%FT%TZ) observe: input: would take ${label} off ${target}: ${actor} has no write"; return 0; fi
    input_revert "$repo" "$n" "$label" "@${actor} \`${label}\` nie uruchamia fabryki: potrzebne jest prawo zapisu do ${trepo}." "$via"
    return 0
  fi
  if [ "$im" = observe ]; then echo "$(date -u +%FT%TZ) observe: input: ${task} ${label} by ${actor}: would act"; return 0; fi
  hat="$(date +%s)"
  # A late delivery (more than 10 min): acted on only while the label is still there (a card move: sync_input checks it)
  if [ "$via" != card ] && [ "$at" -gt 0 ] && [ $(( hat - at )) -gt 600 ]; then
    code="$(gapi_get "repos/${repo}/issues/${n}" "" "$STATE/late.json" "$STATE/late.headers")"
    case "$code" in
      200) ;;
      # Try again only what may pass: a deleted or transferred issue must not block the deliveries behind it
      000|429|5*) return 2 ;;
      *) echo "input: ${target} ${label}: a late delivery, the issue answers HTTP ${code}, dropped" >&2; return 0 ;;
    esac
    jq -e --arg l "$label" 'any(.labels[]?; .name == $l)' "$STATE/late.json" >/dev/null 2>&1       || { echo "$(date -u +%FT%TZ) input: ${target} ${label} by ${actor}: a late delivery, the label is gone, nothing to do"; return 0; }
  fi
  case "$label" in
    # Stop: reconcile_tick (the same loop, right after this) treats the task as closed at this moment: its waiting runs
    # are deleted, its active runs cancelled, none of them started or resumed (CLOSED_FILE)
    ai:backlog)
      input_human "$task" "$label" "$hat" "$actor"
      echo "$(date -u +%FT%TZ) input: ${task} to backlog by ${actor}: its runs stop" ;;
    # A person's ai:queued / ai:triage is recorded on the Lease only once its run exists, so the label never outlives a
    # run that was not started (the mirror then shows the run, then its outcome)
    ai:queued|ai:triage)
      # A run of the task waits or works: no second run; the label goes and a comment says why (I10)
      if [ -n "$(input_task_runs "$task")" ]; then
        echo "$(date -u +%FT%TZ) input: ${task} ${label}: a run of it waits or works, no new run"
        input_revert "$repo" "$n" "$label" "@${actor} \`${label}\`: run tego zadania już trwa albo czeka, drugi nie startuje. Żeby go przerwać, ustaw \`ai:backlog\` (na tablicy: Backlog)." "$via"
        return 0
      fi
      code="$(gapi_get "repos/${trepo}/issues/${tn}" "" "$STATE/issue.json" "$STATE/issue.headers")"
      [ "$code" = 200 ] || { echo "input: could not read ${task} (HTTP ${code})" >&2; return 2; }
      [ "$(jq -r .state "$STATE/issue.json")" = open ] || { echo "$(date -u +%FT%TZ) input: ${task} is closed, no run"; return 0; }
      code="$(gapi_get "repos/${trepo}" "" "$STATE/repo.json" "$STATE/repo.headers")"
      [ "$code" = 200 ] || { echo "input: could not read ${trepo} (HTTP ${code})" >&2; return 2; }
      base="$(jq -r '.default_branch // "master"' "$STATE/repo.json" 2>/dev/null)"
      name="$(jq -r '.delivery // ""' <<<"$rec" | tr -cd 'a-f0-9' | cut -c1-10)"
      if [ "$label" = ai:queued ]; then
        tl_write "$task" '.metadata.annotations["ai-factory/accepted-sha"] = $s' --arg s "$(mirror_issue_sha "$STATE/issue.json")" >/dev/null 2>&1 || true
        input_template_run new-issue "issue-agent-$(jq -r .id "$STATE/issue.json")-q${name}" "$(jq -c --arg r "$trepo" --arg b "$base" --arg a "$actor" --arg d "$(jq -r '.delivery // ""' <<<"$rec")" \
          '{"repo-url": "https://github.com/\($r).git", "repo-full-name": $r, issue: (.number | tostring), "issue-title": .title,
            "issue-body": (.body // ""), "base-branch": $b, "issue-id": (.id | tostring), "issue-author": $a, delivery: $d, "started-by": "person"}' "$STATE/issue.json")" \
          "$(jq -cn --arg a "$actor" '{"ai-factory/actor": $a, "ai-factory/started-by": "label ai:queued"}')" \
          && input_human "$task" "$label" "$hat" "$actor"
      else
        input_template_run triage "triage-agent-l${name}" "$(jq -c --arg r "$trepo" --arg b "$base" --arg a "$actor" --arg d "$(jq -r '.delivery // ""' <<<"$rec")" --arg c "l${name}" \
          '{"event-type": "label", "repo-url": "https://github.com/\($r).git", "repo-full-name": $r, issue: (.number | tostring),
            "issue-title": .title, "comment-id": $c, "comment-author": $a, "comment-body": "", "base-branch": $b, delivery: $d}' "$STATE/issue.json")" \
          "$(jq -cn --arg a "$actor" '{"ai-factory/actor": $a, "ai-factory/started-by": "label ai:triage"}')" \
          && input_human "$task" "$label" "$hat" "$actor"
      fi ;;
  esac
}

# input_review REC TASK: a card moved to the people's column "Zrob review" of the board (sync.sh): a person with write
# orders a review of it. A pull request gets the run `@ai review` would start (TriggerTemplate pr-review, reads only); an
# issue gets an assessment of its description (TriggerTemplate triage, as ai:triage). 2 on a GitHub error (again next tick).
input_review() {
  local rec="$1" task="$2" im repo n actor code name base d
  im="$(mode input)"; [ "$im" = off ] && return 0
  repo="${task%#*}"; n="${task##*#}"; actor="$(jq -r '.actor // ""' <<<"$rec")"
  if [ -n "$FACTORY_REPOS" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then
    echo "$(date -u +%FT%TZ) input: ${task} is outside FACTORY_REPOS, review card ignored"; return 0
  fi
  printf '%s\n' "$task" >> "$STATE/input.touched"
  input_can_write "$actor" "$repo"; code=$?
  [ "$code" = 2 ] && return 2
  if [ "$im" = observe ]; then echo "$(date -u +%FT%TZ) observe: input: review card ${task} by ${actor}: would act"; return 0; fi
  if [ "$code" != 0 ]; then
    input_revert "$repo" "$n" "" "@${actor} \`Zrob review\` nie uruchamia fabryki: potrzebne jest prawo zapisu do ${repo}." card || return 2
    return 0
  fi
  # a pull request of a task counts as that task (TASK_OF_FILE), as in input_task_runs
  d="$(awk -v k="$task" '$1 == k { v = $2 } END { print v }' "$TASK_OF_FILE" 2>/dev/null)"
  if [ -n "$(input_task_runs "${d:-$task}")" ]; then
    input_revert "$repo" "$n" "" "@${actor} \`Zrob review\`: run tego zadania już trwa albo czeka, drugi nie startuje." card || return 2
    return 0
  fi
  code="$(gapi_get "repos/${repo}/issues/${n}" "" "$STATE/issue.json" "$STATE/issue.headers")"
  [ "$code" = 200 ] || { echo "input: could not read ${task} (HTTP ${code})" >&2; return 2; }
  [ "$(jq -r .state "$STATE/issue.json")" = open ] || { echo "$(date -u +%FT%TZ) input: ${task} is closed, no review"; return 0; }
  # a run that could not be created is said on the card's issue, never dropped silently
  local failed="@${actor} \`Zrob review\`: nie udało się uruchomić przeglądu, przenieś kartę jeszcze raz."
  d="$(jq -r '.delivery // ""' <<<"$rec")"; name="b$(tr -cd 'a-f0-9' <<<"$d" | cut -c1-10)"
  if jq -e '.pull_request != null' "$STATE/issue.json" >/dev/null; then
    input_template_run pr-review "pr-review-agent-${name}" "$(jq -cn --arg r "$repo" --arg n "$n" --arg a "$actor" --arg c "$name" --arg d "$d" \
      '{"repo-url": "https://github.com/\($r).git", "repo-full-name": $r, "pr-number": $n, "comment-id": $c, "comment-author": $a,
        "comment-body": "@ai review", delivery: $d}')" \
      "$(jq -cn --arg a "$actor" '{"ai-factory/actor": $a, "ai-factory/started-by": "card Zrob review"}')" \
      || input_revert "$repo" "$n" "" "$failed" card || return 2
  else
    code="$(gapi_get "repos/${repo}" "" "$STATE/repo.json" "$STATE/repo.headers")"
    [ "$code" = 200 ] || { echo "input: could not read ${repo} (HTTP ${code})" >&2; return 2; }
    base="$(jq -r '.default_branch // "master"' "$STATE/repo.json" 2>/dev/null)"
    if input_template_run triage "triage-agent-${name}" "$(jq -c --arg r "$repo" --arg b "$base" --arg a "$actor" --arg d "$d" --arg c "$name" \
      '{"event-type": "label", "repo-url": "https://github.com/\($r).git", "repo-full-name": $r, issue: (.number | tostring),
        "issue-title": .title, "comment-id": $c, "comment-author": $a, "comment-body": "", "base-branch": $b, delivery: $d}' "$STATE/issue.json")" \
      "$(jq -cn --arg a "$actor" '{"ai-factory/actor": $a, "ai-factory/started-by": "card Zrob review"}')"
    then input_human "$task" ai:triage "$(date +%s)" "$actor"
    else input_revert "$repo" "$n" "" "$failed" card || return 2; fi
  fi
}

# input_tick: the labeled deliveries that wake.sh logged since the last tick (switch input observe or enforce; off: they
# are skipped, so turning it on later does not replay old ones)
input_tick() {
  local off rec im ev
  im="$(mode input)"
  off="$(cat "$STATE/input.offset" 2>/dev/null || echo 0)"
  [ -f "$WAKE_LOG" ] || return 0
  # The log was cut short by wake.sh: start over at its beginning
  [ "$off" -le "$(wc -l < "$WAKE_LOG")" ] || off=0
  if [ "$im" = off ]; then wc -l < "$WAKE_LOG" > "$STATE/input.offset"; return 0; fi
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  gh_token || return 1
  touch "$STATE/input.seen"
  # Something to do: the runs as they are now (one run per task)
  if [ "$im" = enforce ] && tail -n +"$((off + 1))" "$WAKE_LOG" | grep -q '"action":"labeled"\|"action":"edited"'; then
    list_runs "$STATE/runs.jsonl" || return 1
  fi
  while IFS= read -r rec; do
    off=$((off + 1))
    ev="$(jq -r '"\(.event) \(.action)"' <<<"$rec" 2>/dev/null)"
    case "$ev" in "issues labeled"|"pull_request labeled"|"projects_v2_item edited"|"issue_comment created") ;; *) continue ;; esac
    grep -qxF "$(jq -r .delivery <<<"$rec")" "$STATE/input.seen" && continue
    # A reserved command in a comment (commands.sh): the scan runs now; the scan reads the comment itself
    if [ "$ev" = "issue_comment created" ]; then cmd_wake "$rec"; jq -r .delivery <<<"$rec" >> "$STATE/input.seen"; continue; fi
    # A card move on the project board (sync.sh) is the same move as the label
    if [ "$ev" = "projects_v2_item edited" ]; then
      if [ "$(jq -r '.actor_type // ""' <<<"$rec")" != User ]; then :; elif [ "$(mode sync)" = off ]; then :; else sync_input "$rec"; fi
    else
      input_apply "$rec"
    fi
    # A GitHub error: this delivery again next tick
    if [ $? = 2 ]; then off=$((off - 1)); break; fi
    jq -r .delivery <<<"$rec" >> "$STATE/input.seen"
  done < <(tail -n +"$((off + 1))" "$WAKE_LOG")
  echo "$off" > "$STATE/input.offset"
  [ "$(wc -l < "$STATE/input.seen")" -le 2000 ] || { tail -n 1000 "$STATE/input.seen" > "$STATE/input.seen.tmp" && mv "$STATE/input.seen.tmp" "$STATE/input.seen"; }
  return 0
}
