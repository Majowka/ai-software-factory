#!/usr/bin/env bash
# Auto-resume after a transient failure (#63: moved from the dispatch container of run-dispatcher into the reconcile
# loop, the same rules). Every RESUME_EVERY ticks (1: every tick) after a complete reconcile tick, resume_tick reads the
# result `resume` of the report-failure TaskRuns (decided by run-resume.sh in agent-config). A failed run whose wait is
# over is created again: the same spec, waiting (the dispatcher starts it FIFO), named <run>-resume<n> (idempotent),
# labelled ai-factory/resume-attempt and ai-factory/failure-class, annotated ai-factory/resume-of, resume-max,
# requested-at (of the original request) and the original delivery. Not when the issue / pull request was closed after
# the run was requested (CLOSED_FILE, also a backlog), nor while its state is unknown, nor when a newer run of it exists,
# nor when its task used RUN_RESUME_MAX resumes or its budget (task Lease; switch lease observe: logged, resumed anyway).
# An oom resume is a re-plan that must know the history of the task (annotation ai-factory/history of its Lease, written by
# outcomes_tick together with ai-factory/reconciled): it starts only when the run it follows is reconciled. When that does
# not happen within RUN_RESUME_RECONCILED_WAIT (600 s) after the run ended (the Lease could not be written), it starts
# without the history and logs it (the same limit is meant for the start of a `go` run, planning flow D2).
# Files in RS_DIR ($STATE/resume): runs.jsonl and closed.json of this tick, resumed.txt (handled resumes).
# Sourced by reconcile.sh; needs api, mode, task_resume_take / task_resume_give, NAMESPACE, STATE, CLOSED_FILE,
# TASK_OF_FILE.

RS_DIR="${RS_DIR:-$STATE/resume}"
mkdir -p "$RS_DIR"

# resume_prepare: the runs of this tick with their task, and the closed tasks (switch cancel not enforce: none)
resume_prepare() {
  jq -c --rawfile m "$TASK_OF_FILE" '($m | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $of
    | {name, key, created, requested, done, reconciled, quota, pipe, task: (if .key == null then null else ($of[.key] // .key) end)}' "$STATE/runs.jsonl" > "$RS_DIR/runs.jsonl" 2>/dev/null \
    || return 1
  if [ "$(mode cancel)" = enforce ]; then
    { cat "$CLOSED_FILE" 2>/dev/null || true; } | jq -Rn '[inputs | split(" ") | select(length == 2) | {key: .[0], value: .[1]}] | from_entries' \
      > "$RS_DIR/closed.json" 2>/dev/null || echo '{}' > "$RS_DIR/closed.json"
  else echo '{}' > "$RS_DIR/closed.json"; fi
}

# resume_tick: after a complete reconcile tick (the dispatcher's former fail-closed gate), every RESUME_EVERY ticks
resume_tick() {
  local lmode runs_path="/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns"
  resume_ticks=$(( ${resume_ticks:-0} + 1 ))
  [ $(( resume_ticks % ${RESUME_EVERY:-1} )) -eq 0 ] || return 0
  lmode="$(mode lease)"
  resume_prepare || return 1
  resume_runs
}

# resume_engine_wait: epoch until which no engine that can take a resumed run is usable (0 = one is, or the Leases cannot be read).
# Engines: opencode, claude, claude-api and agy (agy: its own Lease, or both pools used up). OpenCode free is left out: it takes only fix
# runs and has per-IP Leases; the dispatcher still lets a run start earlier when it can use it (engok).
resume_engine_wait() {
  [ "$(api GET "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases?labelSelector=ai-factory%2Fllm-block" ${RS_DIR}/blocks.json)" = 200 ] || { echo 0; return; }
  jq -r --argjson now "$(date +%s)" '[.items[] | {e: (.metadata.labels["ai-factory/llm-block"] // ""), u: ((.metadata.annotations["ai-factory/until"] // "") | fromdateiso8601? // 0)} | select(.u > $now)]
    | (map({key: .e, value: .u}) | from_entries) as $b
    | ([$b.agy, (if $b["agy-gemini"] and $b["agy-claude"] then ([$b["agy-gemini"], $b["agy-claude"]] | min) else null end)] | map(select(. != null)) | max) as $agy
    | [$b.opencode, $b.claude, $b["claude-api"], $agy] as $u
    | if any($u[]; . == null) then 0 else ($u | min) end' ${RS_DIR}/blocks.json 2>/dev/null || echo 0
}

# resume_superseded RUN RUNS_JSONL: succeeds when a newer run of the same issue / PR replaces the resume of RUN (a person asked again).
# A newer pr-review-agent run (the automatic review of a push) does not: it answers no request, so the resume of a person's
# `@ai fix` / comment run that died on an engine limit must still happen (2026-12-20: 3 resumes were dropped for an auto review).
resume_superseded() {
  jq -se --arg r "$1" '(map(select(.name == $r)) | first) as $o | $o != null and $o.key != null
    and any(.[]; .key == $o.key and .created > $o.created and .name != $o.name
      and (.pipe != "pr-review-agent" or $o.pipe == "pr-review-agent"))' "$2" >/dev/null
}

# resume_fit NAME: NAME (<run>-resume<n>) as a valid resource name (at most 63 characters). A longer one (a conflict run of a PR of
# mesh-manager: pr-comment-agent-conflict-<repo 24>-<sha8>-resume1 = 67) is cut in its middle: the head is shortened and gets
# 6 hex of the sha1 of the whole base name, the tail (the last 13 characters: -<sha12> that review-ci.sh reads, or -<sha8>) and
# -resume<n> stay. The same base gives the same name (idempotent); a name that already fits is left alone.
resume_fit() {
  local n="$1" sfx base t p h keep
  [ "${#n}" -le 63 ] && { printf '%s\n' "$n"; return; }
  sfx="-${n##*-}"; base="${n%"$sfx"}"; t="${base: -13}"; p="${base:0:$(( ${#base} - 13 ))}"
  h="$(printf '%s' "$base" | sha1sum | cut -c1-6)"; keep=$(( 63 - ${#sfx} - 13 - 7 ))
  p="${p:0:keep}"; printf '%s-%s%s%s\n' "${p%-}" "$h" "$t" "$sfx"
}

# resume_pr_gate RUN ORIG_JSON: prints ok, gone or unknown for the resume of RUN (ORIG_JSON: the failed PipelineRun). A run about a
# pull request (params repo-full-name + pr-number) is resumed only while the PR is open and still at the commit of the run: the
# annotation ai-factory/conflict-head (conflict run), the param head-sha (ci-fix) or the sha in the name (automatic review, mode
# observe: not in runs.jsonl, so a newer run cannot supersede it). gone: closed / merged / moved on. unknown: GitHub did not answer.
resume_pr_gate() {
  local run="$1" orig="$2" orepo onum ohead="" gcode
  orepo="$(jq -r '[.spec.params[]? | select(.name == "repo-full-name") | .value] | first // ""' "$orig")"
  onum="$(jq -r '[.spec.params[]? | select(.name == "pr-number") | .value] | first // ""' "$orig")"
  if [ -z "$orepo" ] || [ -z "$onum" ]; then echo ok; return; fi
  if jq -e '(.spec.params // []) | any(.name == "mode" and .value == "observe")' "$orig" >/dev/null 2>&1; then
    ohead="${run%%-resume[0-9]*}"; ohead="${ohead##*-}"
  else
    ohead="$(jq -r '(.metadata.annotations["ai-factory/conflict-head"] // ([.spec.params[]? | select(.name == "head-sha") | .value] | first) // "")' "$orig")"
  fi
  gcode="$(gapi_get "repos/${orepo}/pulls/${onum}" "" ${RS_DIR}/opr.json ${RS_DIR}/opr.hdr)"
  if [ "$gcode" != 200 ]; then echo unknown; return; fi
  if [ "$(jq -r '.state' ${RS_DIR}/opr.json)" != open ] \
     || { [ -n "$ohead" ] && [[ "$(jq -r '.head.sha' ${RS_DIR}/opr.json)" != "$ohead"* ]]; }; then echo gone; return; fi
  echo ok
}

resume_runs() {
  local code run new attempt task seen
  code="$(api GET "/apis/tekton.dev/v1/namespaces/${NAMESPACE}/taskruns?labelSelector=tekton.dev%2FpipelineTask%3Dreport-failure" ${RS_DIR}/rf.json)"
  if [ "$code" != 200 ]; then echo "could not list report-failure TaskRuns (HTTP $code)" >&2; return; fi
  # Due resumes: run, new name, attempt, class, max, not-before (epoch, 0 = none). An engine limit longer than
  # RUN_RESUME_MAX_WAIT (too_long, class quota or rate-limit, with a known reset) is resumed at once as a waiting run with annotation
  # ai-factory/not-before = the end of the report + the provider's wait: the dispatcher starts it only after that (and only
  # when an engine is usable), the mirror shows it as ai:queued "czeka na limit do X" (I5), and run-pruner cannot lose it.
  jq -r '.items[] | .metadata.labels["tekton.dev/pipelineRun"] as $run
    | ([.status.results[]? | select(.name == "resume") | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {}) as $r
    | ((.status.completionTime // .metadata.creationTimestamp) | fromdateiso8601? // now) as $ended
    | if $run != null and ($r.after // "") != "" and ($r.attempt // 0) > 0 and ($r.after | fromdateiso8601) <= now then
        "\($run) \($run | sub("-resume[0-9]+$"; ""))-resume\($r.attempt) \($r.attempt) \($r.class // "transient") \($r.max // 0) 0 \(if $r.instant then 1 else 0 end)"
      elif $run != null and ($r.too_long // false) and (($r.class // "") | IN("quota", "rate-limit")) and (($r.retry_after_s // 0) > 0)
        and (($r.attempt // 0) < ($r.max // 0)) then
        "\($run) \($run | sub("-resume[0-9]+$"; ""))-resume\(($r.attempt // 0) + 1) \(($r.attempt // 0) + 1) \($r.class) \($r.max) \($ended + ($r.retry_after_s // 0) | floor) \(if $r.instant then 1 else 0 end)"
      else empty end' \
    ${RS_DIR}/rf.json 2> ${RS_DIR}/resume.err > ${RS_DIR}/resume.txt \
    || { : > ${RS_DIR}/resume.txt; echo "resume: could not read the report-failure results, no run is resumed this tick: $(head -c 300 ${RS_DIR}/resume.err)" >&2; }
  while read -r run new attempt class max notbefore instant; do
    new="$(resume_fit "$new")"
    grep -qxF "$new" ${RS_DIR}/resumed.txt 2>/dev/null && continue
    # The issue / PR was closed after this run started (container reconcile): no resume
    # (state unknown: not now, maybe later, so it is not marked as done)
    closed="$(jq -rs --arg r "$run" --slurpfile c ${RS_DIR}/closed.json '(map(select(.name == $r)) | first) as $o
        | if $o == null or $o.key == null or ($c[0][$o.key] // "") == "" then "open"
          elif $c[0][$o.key] == "unknown" then "unknown" elif $o.requested <= $c[0][$o.key] then "closed" else "open" end' ${RS_DIR}/runs.jsonl)"
    if [ "$closed" = closed ]; then
      echo "$(date -u +%FT%TZ) not resuming ${run}: its issue / pull request is closed"; echo "$new" >> ${RS_DIR}/resumed.txt; continue
    elif [ "$closed" = unknown ]; then
      echo "$(date -u +%FT%TZ) not resuming ${run} now: the state of its issue / pull request is unknown"; continue
    fi
    # Already there (created earlier), or superseded by a newer run of the same issue / PR
    if jq -se --arg n "$new" 'any(.[]; .name == $n)' ${RS_DIR}/runs.jsonl >/dev/null; then echo "$new" >> ${RS_DIR}/resumed.txt; continue; fi
    if resume_superseded "$run" ${RS_DIR}/runs.jsonl; then
      echo "$(date -u +%FT%TZ) not resuming ${run}: a newer run of the same issue / PR exists"; echo "$new" >> ${RS_DIR}/resumed.txt; continue
    fi
    # oom: the history of the task must be in its Lease before the new plan runs: wait for ai-factory/reconciled of the run,
    # at most RUN_RESUME_RECONCILED_WAIT seconds after it ended (then without the history). Not marked: asked again next tick.
    if [ "$class" = oom ]; then
      case "$(jq -rs --arg r "$run" --argjson now "$(date +%s)" --argjson lim "${RUN_RESUME_RECONCILED_WAIT:-600}" '(map(select(.name == $r)) | first) as $o
          | if $o == null or ($o.reconciled // "") != "" or ($o.done // "") == "" then "ready"
            elif ($now - (($o.done | fromdateiso8601?) // $now)) < $lim then "wait" else "late" end' ${RS_DIR}/runs.jsonl)" in
        wait) echo "$(date -u +%FT%TZ) not resuming ${run} (oom) yet: its outcome is not in the task Lease (ai-factory/reconciled), waiting up to ${RUN_RESUME_RECONCILED_WAIT:-600}s after the run ended"; continue ;;
        late) echo "$(date -u +%FT%TZ) resuming ${run} (oom) without the task history: not reconciled ${RUN_RESUME_RECONCILED_WAIT:-600}s after it ended" ;;
      esac
    fi
    # The resume budget of the task, over all its runs
    # (resumes made before the Lease existed count as well: the task's runs named *-resume<n>)
    task="$(jq -rs --arg r "$run" 'map(select(.name == $r)) | first | .task // "" | if . == "?" then "" else . end' ${RS_DIR}/runs.jsonl)"
    took=""
    if [ -n "$task" ] && [ "$lmode" != off ]; then
      seen="$(jq -s --arg t "$task" '[.[] | select(.task == $t and .quota != true and (.name | test("-resume[0-9]+$")))] | length' ${RS_DIR}/runs.jsonl)"
      # quota: a wait for a usage limit does not use up the task's resumes (only the task's own budget still applies)
      count=1; [ "$class" != quota ] || count=0
      task_resume_take "$task" "${RUN_RESUME_MAX:-2}" "$seen" "$new" "$count"
      case $? in
        0) [ "$count" != 1 ] || took=1 ;;   # a quota resume counted nothing: nothing to give back
        1) if [ "$lmode" = enforce ]; then
             echo "$(date -u +%FT%TZ) not resuming ${run}: task ${task} used its ${RUN_RESUME_MAX:-2} resumes or its budget"
             echo "$new" >> ${RS_DIR}/resumed.txt; continue
           fi
           echo "$(date -u +%FT%TZ) observe: task ${task} used its ${RUN_RESUME_MAX:-2} resumes, resuming ${run} anyway" ;;
        *) if [ "$lmode" = enforce ]; then
             echo "$(date -u +%FT%TZ) not resuming ${run} now: the Lease of task ${task} could not be written"; continue
           fi
           echo "$(date -u +%FT%TZ) observe: the Lease of task ${task} could not be written, resuming ${run} anyway" ;;
      esac
    fi
    code="$(api GET "${runs_path}/${run}" ${RS_DIR}/orig.json)"
    if [ "$code" != 200 ]; then
      echo "could not read ${run} to resume it (HTTP ${code})" >&2
      # Its counted resume is given back; the original run gone (404), the resume is done, but only once
      # that worked (otherwise the next round takes it again, which counts nothing new, and gives it back)
      gave=0
      if [ -n "$took" ]; then task_resume_give "$task" "$new"; [ $? = 1 ] && gave=1; fi
      [ "$code" = 404 ] && [ "$gave" = 0 ] && echo "$new" >> ${RS_DIR}/resumed.txt
      continue
    fi
    # A resume of a run about a pull request starts only when there is still something to do (resume_pr_gate below)
    # (mm#10250, #10269, #10270, infrastructure#2539, 2026-12-31: resumes and conflict runs worked on merged or fixed PRs)
    case "$(resume_pr_gate "$run" ${RS_DIR}/orig.json)" in
      unknown) echo "$(date -u +%FT%TZ) not resuming ${run} now: its pull request could not be read"
               [ -z "$took" ] || task_resume_give "$task" "$new"; continue ;;
      gone) echo "$(date -u +%FT%TZ) not resuming ${run}: its pull request is closed or no longer at the commit of the run"
            # done only when the budget is given back (or none was taken): a failed give is tried again next tick
            if [ -z "$took" ] || task_resume_give "$task" "$new"; then echo "$new" >> ${RS_DIR}/resumed.txt; fi; continue ;;
    esac
    # A limit resume waits for an engine that can take it: while every engine (OpenCode Go, Claude Max, claude-api, agy) is used up, its
    # not-before is the nearest `until` of their llm-block Leases, so it is not started (and not failed at once) before then
    if [ "$class" = quota ] || [ "$class" = rate-limit ]; then
      ew="$(resume_engine_wait)"
      if [ "${ew:-0}" -gt "${notbefore:-0}" ] 2>/dev/null; then
        echo "$(date -u +%FT%TZ) ${new} waits for an engine: every engine is used up until $(date -u -d "@${ew}" +%FT%TZ) at the earliest"
        notbefore="$ew"
      fi
    fi
    jq -c --arg n "$new" --arg a "$attempt" --arg c "$class" --arg m "$max" --arg nb "${notbefore:-0}" --arg ins "${instant:-0}" '{apiVersion, kind,
      metadata: {name: $n,
        labels: ((.metadata.labels // {}) | with_entries(select(.key | startswith("tekton.dev/") | not))
          | . + {"ai-factory/resume-attempt": $a, "ai-factory/failure-class": $c}
          # here "." is the labels map of the failed run: its count of usage-limit resumes plus this one
          # an instant failure of a resume (no engine could take it, report-failure: instant) is not a try: no count, only its own tally
          | if $c == "quota" and $ins != "1" then .["ai-factory/resume-quota"] = (((.["ai-factory/resume-quota"] // "0") | tonumber) + 1 | tostring) else . end
          | if $ins == "1" then .["ai-factory/resume-instant"] = (((.["ai-factory/resume-instant"] // "0") | tonumber) + 1 | tostring) else . end),
        annotations: ({"ai-factory/resume-of": .metadata.name, "ai-factory/resume-max": $m,
          "ai-factory/requested-at": (.metadata.annotations["ai-factory/requested-at"] // .metadata.creationTimestamp)}
          # The webhook delivery of the original request: webhook-replay must still see that it has a run
          + (if .metadata.annotations["ai-factory/delivery"] then {"ai-factory/delivery": .metadata.annotations["ai-factory/delivery"]} else {} end)
          # The commit a conflict run was made for: the next resume of it (and the guard above) must still see it
          + (if .metadata.annotations["ai-factory/conflict-head"] then {"ai-factory/conflict-head": .metadata.annotations["ai-factory/conflict-head"]} else {} end)
          + (if ($nb | tonumber) > 0 then {"ai-factory/not-before": ($nb | tonumber | todate)} else {} end))},
      spec: (.spec | .status = "PipelineRunPending")}' ${RS_DIR}/orig.json > ${RS_DIR}/resume.json
    code="$(api POST "${runs_path}" ${RS_DIR}/created.json -H 'Content-Type: application/json' --data @${RS_DIR}/resume.json)"
    case "$code" in
      201) echo "$(date -u +%FT%TZ) resumed ${run} as ${new} (resume ${attempt}/${max}, ${class})"; echo "$new" >> ${RS_DIR}/resumed.txt ;;
      409) echo "$new" >> ${RS_DIR}/resumed.txt ;;
      400|422) # The API refuses the run itself (an invalid name or spec): the same request is refused every tick (55 times in 55 min
               # for mm#9788, 25.12), so it is given back and not asked again; the failed run stays as it is
         echo "could not create ${new} (HTTP ${code}, refused for good, not asked again): $(jq -r '.message // .' ${RS_DIR}/created.json 2>/dev/null)" >&2
         # done only when the budget is given back (or none was taken): a failed give is tried again next tick
         if [ -z "$took" ] || task_resume_give "$task" "$new"; then echo "$new" >> ${RS_DIR}/resumed.txt; fi ;;
      *) echo "could not create ${new} (HTTP ${code}): $(jq -r '.message // .' ${RS_DIR}/created.json 2>/dev/null)" >&2
         [ -z "$took" ] || task_resume_give "$task" "$new" ;;
    esac
  done < ${RS_DIR}/resume.txt
}
