# run_cancelled TASKRUNS_JSON: 0 when a TaskRun of the run ended TaskRunCancelled because its PipelineRun "has been cancelled" (message of Tekton;
# a PipelineRun that timed out also cancels its TaskRuns, with "has timed out": that stays a failure), i.e. the run was cancelled on purpose (dispatcher: superseded by a
# newer review, or a ci-fix / @ai fix takes precedence). Tekton then ends the PipelineRun Failed and the finally report-failure would post
# "The agent run failed" and resume it (mm#9139, 2026-12-22: the resume of a review was preempted by ci-fix and reported as failed).
run_cancelled() {
  jq -e '[.items[]? | select(.metadata.labels["tekton.dev/pipelineTask"] != "report-failure")
    | .status.conditions[]? | select(.type == "Succeeded" and .status == "False" and (.reason // "") == "TaskRunCancelled"
      and ((.message // "") | test("has been cancelled")))] | length > 0' "$1" >/dev/null 2>&1
}

resume_class() {
  local c=""
  if [ -s "$3/pr-url.txt" ] || [ -s "$3/pushed" ]; then return 0; fi
  c="$(jq -r --slurpfile pods "$2" --argjson marker "$([ -f "$3/oom" ] && echo true || echo false)" '
    ($pods[0] // {}) as $pods
    | [.items[]? | select((.metadata.labels["tekton.dev/pipelineTask"] // "") as $t | $t != "report-failure" and $t != "record-run")
        | ((.status.conditions // []) | map(select(.type == "Succeeded")) | first // {}) as $c
        | select($c.status == "False")
        | {pod: (.status.podName // ""), reason: ($c.reason // ""), text: (($c.reason // "") + " " + ($c.message // "")),
           oomkilled: any(.status.steps[]?; (.terminated.reason // "") == "OOMKilled"),
           k137: any(.status.steps[]?; (.terminated.exitCode // 0) == 137)}] as $failed
    | if any($failed[]; .reason | test("Timeout|Cancel"; "i")) then "none"
      elif $marker or any($failed[]; .oomkilled) then "oom"
      elif any($failed[]; ($pods[.pod] // {}) | (.reason == "Evicted" or .reason == "Preempting" or (.disruption // "") != "" or (.gone // false) or (.deleted // false))) then "evicted"
      elif any($failed[]; .text | test("evict|low on resource|DiskPressure|NodeLost|NodeShutdown|node .*not ready|preempt|pods? \"[^\"]*\" not found"; "i")) then "evicted"
      elif any($failed[]; .text | test("ImagePull|pull image|ErrImage"; "i")) then "image-pull"
      elif any($failed[]; .text | test("CreateContainerConfigError|CreateContainerError|RunContainerError|failed to sync (secret|configmap) cache|Failed to create pod due to config error|couldn.t find key|configmap \"[^\"]*\" not found|secret \"[^\"]*\" not found"; "i")) then "pod-start"
      elif any($failed[]; .k137) then "oom"
      else "" end' "$1" 2>/dev/null)"
  [ "$c" = none ] && return 0
  # out/net-error (git_retry / net_retry used up, gh pr create unreachable after the push): GitHub unreachable from the node (KRA network, 2026-12-20)
  if [ -z "$c" ] && [ -s "$3/net-error" ]; then c=network; fi
  if [ -z "$c" ] && [ -s "$3/agent-tasks.jsonl" ]; then
    c="$(jq -rs '[.[] | objects] | last // {} | if (.rc // 0) != 0 or .transient then (.transient // "") else "" end' \
      "$3/agent-tasks.jsonl" 2>/dev/null)"
  fi
  printf '%s' "$c"
}
# resume_retry_after <out dir>: seconds the provider asked to wait (Retry-After seen by the liveness guard), or 0
resume_retry_after() {
  [ -s "$1/agent-tasks.jsonl" ] || { echo 0; return 0; }
  jq -rs '[.[] | objects] | last // {} | .retry_after_s // 0 | floor' "$1/agent-tasks.jsonl" 2>/dev/null || echo 0
}
# resume_plan <class> <attempt so far> <pipeline> [retry-after s]: prints the decision as compact JSON. {} for no
# transient class; {class, attempt, max, wait_s, after} to resume (the wait is at least the provider's Retry-After);
# {class, attempt, max, exhausted: true} when the resumes are used up or the pipeline is not in RUN_RESUME_PIPELINES
# (max 0); {class, attempt, max, retry_after_s, too_long: true} when the provider asked for a longer wait than
# RUN_RESUME_MAX_WAIT (the failed run is pruned after an hour, so its resume would be lost). Class oom: wait 0 (nothing
# to wait for), the same counter RUN_RESUME_MAX as the transient classes (an eviction and an OOM together use it up).
# A used-up usage limit (class quota) is a wait, not a failure of the run: these resumes are counted apart (label
# ai-factory/resume-quota, at most RUN_RESUME_QUOTA_MAX per request) and use up neither RUN_RESUME_MAX nor the task's resume budget.
# attempt is the number of the resume over all classes; max is the highest attempt the class of this failure still allows.
# Settings: RUN_RESUME_QUOTA_MAX (10), RUN_RESUME_MAX, RUN_RESUME_BACKOFF, RUN_RESUME_PODSTART_WAIT (30 s, class pod-start only), RUN_RESUME_PIPELINES, RUN_RESUME_MAX_WAIT.
# resume_plan <class> <attempt> <pipeline> [retry-after s] [quota resumes so far] [instant 0|1] [instant resumes so far]:
# instant=1 is a run that was itself a resume, ended on a used-up limit within RUN_RESUME_INSTANT_SECONDS (no engine could take
# it). Such a failure is a wait, not an attempt: the plan carries instant: true, resume.sh does not raise ai-factory/resume-quota
# for it, and report-failure posts no comment. At most RUN_RESUME_INSTANT_MAX (3) in a row; then it counts like any limit failure.
resume_plan() {
  local class="$1" n="${2:-0}" pipeline="$3" ra="${4:-0}" q="${5:-0}" inst="${6:-0}" insn="${7:-0}" max="${RUN_RESUME_MAX:-2}" waits wait used instant=false
  [ -n "$class" ] || { echo '{}'; return 0; }
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [[ "$insn" =~ ^[0-9]+$ ]] || insn=0
  # A refused login (claude-api 401): a repeat gets the same answer, a person has to look
  if [ "$class" = auth ]; then
    jq -cn --argjson n "$n" '{class: "auth", attempt: $n, max: 0, auth_refused: true}'
    return 0
  fi
  [[ " ${RUN_RESUME_PIPELINES:-issue-agent issue-comment-agent pr-comment-agent} " == *" $pipeline "* ]] || max=0
  # oom: one re-plan at most (RUN_RESUME_OOM_MAX) until the history is in the prompts of the plans (B2): without it a retry is blind
  if [ "$class" = oom ] && [ "$max" -gt "${RUN_RESUME_OOM_MAX:-1}" ]; then max="${RUN_RESUME_OOM_MAX:-1}"; fi
  [[ "$q" =~ ^[0-9]+$ ]] && [ "$q" -le "$n" ] || q=0
  # An instant failure of a resume is not counted: the label of the failed run already holds its own count, give it back
  if [ "$inst" = 1 ] && [ "$class" = quota ] && [ "$insn" -lt "${RUN_RESUME_INSTANT_MAX:-3}" ] && [ "$q" -gt 0 ]; then q=$(( q - 1 )); instant=true; fi
  used=$(( n - q ))
  if [ "$class" = quota ]; then used="$q"; [ "$max" -eq 0 ] || max="${RUN_RESUME_QUOTA_MAX:-10}"; fi
  max=$(( n - used + max ))
  if [ "$n" -ge "$max" ]; then
    jq -cn --arg c "$class" --argjson n "$n" --argjson m "$max" '{class: $c, attempt: $n, max: $m, exhausted: true}'
    return 0
  fi
  read -ra waits <<< "${RUN_RESUME_BACKOFF:-300 1200}"
  wait="${waits[$used]:-${waits[${#waits[@]}-1]:-300}}"
  [[ "$ra" =~ ^[0-9]+$ ]] || ra=0
  # A used-up quota with no known reset: resuming after the usual waits would only hit it again
  if [ "$ra" -gt "${RUN_RESUME_MAX_WAIT:-2700}" ] || { [ "$class" = quota ] && [ "$ra" -eq 0 ]; }; then
    jq -cn --arg c "$class" --argjson n "$n" --argjson m "$max" --argjson r "$ra" \
      '{class: $c, attempt: $n, max: $m, retry_after_s: $r, too_long: true}' \
      | jq -c --argjson i "$instant" 'if $i then . + {instant: true} else . end'
    return 0
  fi
  [ "$ra" -gt "$wait" ] && wait=$(( ra + 30 ))
  [ "$class" = oom ] && wait=0
  # pod-start: nothing to wait for but the kubelet's own retry (it started the containers seconds after Tekton had marked the TaskRun
  # failed: mm#9005 and gitops#799, 2026-12-22, failed to sync secret cache), so the resume starts after RUN_RESUME_PODSTART_WAIT, not 5 min
  if [ "$class" = pod-start ] && [ "$ra" -eq 0 ]; then wait="${RUN_RESUME_PODSTART_WAIT:-30}"; fi
  jq -cn --arg c "$class" --argjson n "$((n + 1))" --argjson m "$max" --argjson w "$wait" \
    '{class: $c, attempt: $n, max: $m, wait_s: $w, after: ((now + $w) | floor | todate)}' \
    | jq -c --argjson i "$instant" 'if $i then . + {instant: true} else . end'
}
# run_head12 <PipelineRun name>: the 12 characters of the head commit at the end of the name of an automatic review
# (pr-review-agent-obs-<repo id>-<pr>-<head 12>, also with -resume<n>), empty for any other name
run_head12() {
  local n="${1%%-resume[0-9]*}"; n="${n##*-}"
  [[ "$n" =~ ^[0-9a-f]{12}$ ]] && printf '%s' "$n"
  return 0
}
# resume_duration <seconds>: "3 h 20 min", "45 min"
resume_duration() {
  local s="${1:-0}"
  if [ "$s" -ge 86400 ]; then echo "$(( s / 86400 )) d $(( s % 86400 / 3600 )) h"
  elif [ "$s" -ge 3600 ]; then echo "$(( s / 3600 )) h $(( s % 3600 / 60 )) min"
  else echo "$(( (s + 59) / 60 )) min"; fi
}
# failed_summary <taskruns.json>: one line per failed TaskRun (other than report-failure): the task, the step that
# ended badly and why the container ended (Tekton keeps terminated.reason and exitCode of every step in the TaskRun,
# no pod log needed). OOMKilled / exit 137 is named, because a build killed for memory leaves no note of its own.
failed_summary() {
  jq -r '.items[]
    | select(.metadata.labels["tekton.dev/pipelineTask"] != "report-failure")
    | select(any(.status.conditions[]?; .type == "Succeeded" and .status == "False"))
    | (.metadata.labels["tekton.dev/pipelineTask"] // "?") as $t
    | ([.status.steps[]? | select((.terminated.exitCode // 0) != 0)] | first) as $s
    | "- task `" + $t + "`" + (if $s then ", step `" + ($s.name | sub("^step-"; "")) + "`: "
        + (if $s.terminated.reason == "OOMKilled" or $s.terminated.exitCode == 137
           then "OOMKilled (exit " + ($s.terminated.exitCode | tostring) + ", the container ran out of memory, e.g. a test stuck in a busy loop)"
           else ($s.terminated.reason // "Error") + " (exit " + ($s.terminated.exitCode | tostring) + ")" end)
      else ": " + ((.status.conditions[]? | select(.type == "Succeeded") | (.reason // "") ) // "failed") end)' "$1" 2>/dev/null
}
# resume_reason <class>: the class in words, for the comment on the issue / PR
resume_reason() {
  case "$1" in
    evicted) echo "the pod was evicted or its node went away" ;;
    image-pull) echo "the agent image could not be pulled" ;;
    network) echo "GitHub was not reachable from the node (clone, push or API call cut off after 3 tries)" ;;
    pod-start) echo "the pod could not start its container (CreateContainerConfigError: a Secret, ConfigMap or key was not available on the node yet)" ;;
    rate-limit) echo "the model provider kept answering with its rate limit" ;;
    quota) echo "the model provider's usage limit is used up" ;;
    slow) echo "the free model hit its time limit and no other engine could take the task (all used up); the next try waits only a few minutes" ;;
    auth) echo "the model provider refused the factory's login (HTTP 401), not a usage limit" ;;
    provider) echo "the model provider was not reachable or answered with a server error" ;;
    stalled) echo "the agent produced no output and changed no file for ${AGENT_STALL_MINUTES:-30} minutes" ;;
    oom) echo "a process of the build or the container ran out of memory (OOM); the new run is a re-plan that is told about it, not a plain repeat" ;;
    *) echo "$1" ;;
  esac
}
