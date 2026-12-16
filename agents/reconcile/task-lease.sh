#!/usr/bin/env bash
# One Lease per task (issue, or the issue of a pull request): Lease task-<repo>-<number>-<hash> (task_lease_name), label ai-factory/task-lease,
# annotation ai-factory/task = "<repo>#<number>". Sourced by the dispatch container of run-dispatcher.
#   holderIdentity  the PipelineRun that works on the task now ("" = nobody). The dispatcher starts a waiting run only
#                   after it took the Lease for it (create, or update at the read resourceVersion: a conflict = taken),
#                   and gives it back when the run ended or is gone.
#   ai-factory/resumes  automatic resumes of the task so far (all its runs together), at most RUN_RESUME_MAX.
#   ai-factory/history  the last 8 runs of the task as enums and short hashes (outcomes_tick, at most 1 KB, no free text);
#   ai-factory/size, ai-factory/plan  size and plan of the task (planning flow). All three count as state (never GC'd as untracked).
# A run that took the task gets label ai-factory/task (task_label) and annotation ai-factory/task = "<repo>#<number>".
# The holder is given back as soon as its run ended or is gone (Tekton's pipeline timeout, 3h15m, ends every run, so a
# held Lease never outlives its run by more than a round). A Lease without a holder whose task has no run left and whose
# task is finished or parked (annotation ai-factory/mirror ai:done or ai:backlog) is deleted after TASK_LEASE_IDLE_SECONDS
# (30 days; the resume count starts over). A task in any other state (needs-human, review, merge, ...) keeps its Lease:
# outcome, human, accepted-sha, budget and resumes live there and the daily digest reads them. The Lease of a pull request
# that belongs to another task (TASK_OF_FILE) follows that task's state instead of its own.
# Needs api METHOD PATH OUTFILE [curl args] (prints the HTTP code) and NAMESPACE.

TASK_LEASE_IDLE_SECONDS="${TASK_LEASE_IDLE_SECONDS:-2592000}"
# A Lease of a task the factory does not keep (no ai-factory/mirror: never mirrored, e.g. no-auto-dispatch; or a
# repository outside FACTORY_REPOS, which the reconcile token cannot read) goes after a day idle without runs
TASK_LEASE_UNTRACKED_SECONDS="${TASK_LEASE_UNTRACKED_SECONDS:-86400}"
TL_DIR="${TL_DIR:-/tmp/task-lease}"
mkdir -p "$TL_DIR"
tl_path() { echo "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases"; }
tl_now() { date -u +%Y-%m-%dT%H:%M:%S.000000Z; }

# task_lease_name KEY: a valid object name for the task, unique per KEY: task-<slug of KEY, at most 40>-<10 hex of its
# sha1> (at most 56 characters, so it is a valid label value as well; "o/a-b#1" and "o/a_b#1" get different names)
task_lease_name() {
  local n h
  n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
  n="${n:0:40}"; n="${n%-}"
  h="$(printf '%s' "$1" | sha1sum | cut -c1-10)"
  printf 'task-%s-%s' "$n" "$h"
}

# task_leases_load OUTFILE: every task Lease as {name, key, holder, rv, acquired, renewed, resumes, mirror, state}, one per line;
# 1 when they could not be listed (then nothing may be started)
task_leases_load() {
  local code
  code="$(api GET "$(tl_path)?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$TL_DIR/list.json")"
  if [ "$code" != 200 ]; then echo "could not list the task Leases (HTTP ${code})" >&2; return 1; fi
  jq -c '.items[] | {name: .metadata.name, key: (.metadata.annotations["ai-factory/task"] // ""),
    holder: (.spec.holderIdentity // ""), rv: .metadata.resourceVersion,
    acquired: (.spec.acquireTime // .metadata.creationTimestamp), renewed: (.spec.renewTime // .spec.acquireTime // .metadata.creationTimestamp),
    resumes: ((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0),
    mirror: (.metadata.annotations["ai-factory/mirror"] // ""),
    state: ([.metadata.annotations // {} | to_entries[] | select(.value != "" and .value != "0" and (.key | test("^ai-factory/(outcome|human|accepted-sha|budget|budget-over|conflict|resumes|resumed-runs|mirror-intent|not-before|size|plan|history|cmd-pending)$")))] | length > 0)}' "$TL_DIR/list.json" > "$1"
}

# tl_get KEY: the Lease of the task from the API into $TL_DIR/lease.json; prints the HTTP code
tl_get() { api GET "$(tl_path)/$(task_lease_name "$1")" "$TL_DIR/lease.json"; }

# tl_write KEY JQ [args]: changes the Lease (read now) with JQ and writes it at its resourceVersion, or creates it.
# 0 when written; 1 when someone else changed it in between (409) or on an error; 2 when JQ says "skip" (empty output).
tl_write() {
  local key="$1" filter="$2" code; shift 2
  code="$(tl_get "$key")"
  case "$code" in
    200) ;;
    404) jq -n --arg n "$(task_lease_name "$key")" --arg k "$key" --arg t "$(tl_now)" \
           '{apiVersion: "coordination.k8s.io/v1", kind: "Lease",
             metadata: {name: $n, labels: {"ai-factory/task-lease": "true"}, annotations: {"ai-factory/task": $k, "ai-factory/resumes": "0"}},
             spec: {holderIdentity: "", acquireTime: $t, renewTime: $t}}' > "$TL_DIR/lease.json" ;;
    *) echo "could not read the task Lease of ${key} (HTTP ${code})" >&2; return 1 ;;
  esac
  jq -c --arg t "$(tl_now)" "$@" "$filter" "$TL_DIR/lease.json" > "$TL_DIR/new.json" 2>/dev/null || return 1
  [ -s "$TL_DIR/new.json" ] || return 2
  if [ "$code" = 200 ]; then
    code="$(api PUT "$(tl_path)/$(task_lease_name "$key")" "$TL_DIR/out.json" -H 'Content-Type: application/json' --data @"$TL_DIR/new.json")"
  else
    code="$(api POST "$(tl_path)" "$TL_DIR/out.json" -H 'Content-Type: application/json' --data @"$TL_DIR/new.json")"
  fi
  case "$code" in
    200|201) return 0 ;;
    409) return 1 ;;
    *) echo "could not write the task Lease of ${key} (HTTP ${code}): $(jq -r '.message // .' "$TL_DIR/out.json" 2>/dev/null)" >&2; return 1 ;;
  esac
}

# task_acquire KEY RUN: RUN takes the task. 0 when it holds it now (or already held it), 1 when another run holds it.
task_acquire() {
  tl_write "$1" 'if (.spec.holderIdentity // "") != "" and .spec.holderIdentity != $run then empty
    else .spec.holderIdentity = $run | .spec.acquireTime = $t | .spec.renewTime = $t end' --arg run "$2"
}

# task_release KEY RUN: gives the task back when RUN still holds it
task_release() {
  tl_write "$1" 'if (.spec.holderIdentity // "") != $run then empty else .spec.holderIdentity = "" | .spec.renewTime = $t end' --arg run "$2"
}

# task_resume_take KEY MAX SEEN NEW: counts the automatic resume NEW (the name of the resumed run) of the task. SEEN:
# resumes of the task that exist already (made before its Lease did), the count starts there at least. NEW is kept in
# annotation ai-factory/resumed-runs, so taking the same resume again counts it once. 0 when counted (or counted
# before), 1 when the task's MAX resumes are used up (or the task is over its budget, ai-factory/budget-over), 2 when the Lease could not be read or written.
# COUNT 0 (a resume after a usage limit): only the task's budget is checked, nothing is counted or recorded; the cap of
# these resumes is per request (label ai-factory/resume-quota, run-resume.sh), not per task.
task_resume_take() {
  tl_write "$1" '((.metadata.annotations["ai-factory/resumed-runs"] // "") | split(" ") | map(select(. != ""))) as $runs
    | ([((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0), ($seen | tonumber)] | max) as $n
    | if ($runs | index($new)) != null then .
      elif $count == "1" and $n >= ($max | tonumber) then empty
      elif (.metadata.annotations["ai-factory/budget-over"] // "") == "true" then empty
      elif $count != "1" then .
      else .metadata.annotations["ai-factory/resumes"] = ($n + 1 | tostring)
        | .metadata.annotations["ai-factory/resumed-runs"] = ($runs + [$new] | .[-20:] | join(" ")) end' \
    --arg max "$2" --arg seen "${3:-0}" --arg new "$4" --arg count "${5:-1}"
  case $? in 0) return 0 ;; 2) return 1 ;; *) return 2 ;; esac
}

# task_resume_give KEY NEW: takes back the resume NEW counted by task_resume_take (the resumed run was not created)
task_resume_give() {
  tl_write "$1" '((.metadata.annotations["ai-factory/resumed-runs"] // "") | split(" ") | map(select(. != ""))) as $runs
    | if ($runs | index($new)) == null then empty
      else .metadata.annotations["ai-factory/resumed-runs"] = ($runs - [$new] | join(" "))
        | .metadata.annotations["ai-factory/resumes"] = ([((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0) - 1, 0] | max | tostring) end' \
    --arg new "$2"
}

# task_review_take KEY RUN MAX WINDOW: counts the start of review run RUN of the pull request KEY in annotation
# ai-factory/review-starts ("<epoch>:<run>" pairs, those of the last WINDOW seconds are kept). 0 when counted (or counted
# before), 1 when MAX (> 0; 0 = only count) runs started in the window already, 2 when the Lease could not be read or written.
task_review_take() {
  tl_write "$1" '((.metadata.annotations["ai-factory/review-starts"] // "") | split(" ") | map(select(. != ""))
      | map(select((split(":")[0] | tonumber? // 0) > ($now - ($win | tonumber))))) as $s
    | if ($s | map(split(":")[1:] | join(":")) | index($run)) != null then .
      elif ($max | tonumber) > 0 and ($s | length) >= ($max | tonumber) then empty
      else .metadata.annotations["ai-factory/review-starts"] = ($s + ["\($now):\($run)"] | .[-([($max | tonumber) + 1, 50] | max):] | join(" ")) | .spec.renewTime = $t end' \
    --arg run "$2" --arg max "$3" --arg win "$4" --argjson now "$(date +%s)"
  case $? in 0) return 0 ;; 2) return 1 ;; *) return 2 ;; esac
}

# task_review_note KEY RUN REASON [BY]: a trace that a review run was taken away without having reviewed (superseded, cancelled,
# over the daily limit): annotation ai-factory/review-dropped of the pull request's Lease, "<epoch>:<run>:<reason>[:<by>]"
# pairs separated by spaces, the last 10 kept. It outlives the dispatcher's log (a rollout restarts the pod). Best effort: 0 when written.
task_review_note() {
  tl_write "$1" '((.metadata.annotations["ai-factory/review-dropped"] // "") | split(" ") | map(select(. != ""))) as $d
    | .metadata.annotations["ai-factory/review-dropped"] = (($d + ["\($now):\($run):\($why)\(if $by != "" then ":" + $by else "" end)"]) | .[-10:] | join(" "))' \
    --arg run "$2" --arg why "$3" --arg by "${4:-}" --argjson now "$(date +%s)"
}

# task_review_count KEY WINDOW: prints the review starts of the pull request KEY in the last WINDOW seconds (read only):
# 0 when there is no Lease (404), "err" when it could not be read or parsed (callers then admit and supersede nothing)
task_review_count() {
  local code; code="$(tl_get "$1")"
  [ "$code" = 404 ] && { echo 0; return 0; }
  [ "$code" = 200 ] || { echo err; return 0; }
  jq -er --argjson now "$(date +%s)" --argjson win "$2" '((.metadata.annotations["ai-factory/review-starts"] // "") | split(" ")
    | map(select(. != "" and ((split(":")[0] | tonumber? // 0) > ($now - $win)))) | length)' "$TL_DIR/lease.json" 2>/dev/null || echo err
}

# task_label KEY: the value of label ai-factory/task of the task's runs (the Lease name, a valid label value)
task_label() { task_lease_name "$1"; }

# task_run_meta KEY: merge patch of a run's metadata: label ai-factory/task, annotation ai-factory/task = KEY
task_run_meta() {
  jq -cn --arg l "$(task_label "$1")" --arg k "$1" '{metadata: {labels: {"ai-factory/task": $l}, annotations: {"ai-factory/task": $k}}}'
}

# task_leases_tidy LEASES RUNS: gives back the Leases whose run ended, or is gone for TASK_LEASE_MISSING_SECONDS (a
# run missing from one listing only keeps its task), and deletes idle Leases of done or backlog tasks. RUNS: the dispatcher's runs.jsonl
# ({name, done, task}). The time a holder was first seen missing is kept in $TL_DIR/missing.txt. A Lease held longer
# than TASK_LEASE_STALE_SECONDS (the pipeline timeout 3h15m + 15 min) is stale and given back whatever its run shows
# (a run stuck past its timeout no longer blocks the task). Prints what it did.
TASK_LEASE_MISSING_SECONDS="${TASK_LEASE_MISSING_SECONDS:-900}"
TASK_LEASE_STALE_SECONDS="${TASK_LEASE_STALE_SECONDS:-12600}"
task_leases_tidy() {
  local leases="$1" runs="$2" name key holder verb now since
  now="$(date +%s)"
  touch "$TL_DIR/missing.txt"; : > "$TL_DIR/missing.new"
  jq -rn --slurpfile l "$leases" --slurpfile r "$runs" --argjson now "$now" \
    --argjson idle "$TASK_LEASE_IDLE_SECONDS" --argjson stale "$TASK_LEASE_STALE_SECONDS" \
    --rawfile m <(cat "${TASK_OF_FILE:-/dev/null}" 2>/dev/null || true) \
    --argjson untracked "$TASK_LEASE_UNTRACKED_SECONDS" --arg repos "${FACTORY_REPOS:-}" \
    --arg mm "$( (type mode >/dev/null 2>&1 && mode mirror) || echo observe)" '
    ($r | map({key: .name, value: .}) | from_entries) as $byname
    # A pull request mapped to another task (Resolves / Closes, TASK_OF_FILE) has a Lease of its own from an older run
    # only; that task decides: its Lease goes with the owner done or parked
    | ($m | split("\n") | map(select(length > 0) | split(" ") | select(length == 2 and .[0] != .[1]) | {key: .[0], value: .[1]}) | from_entries) as $of
    | ([$l[] | select(.key != "") | {key: .key, value: (.mirror // "")}] | from_entries) as $mirror
    | ($r | map(select(.task != null) | .task) | unique) as $tasks
    | def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    $l[] | select(.key != "")
    | if .holder != "" then
        ($byname[.holder]) as $run
        | if ($now - (.acquired | ts)) > $stale then "stale \(.name) \(.key) \(.holder)"
          elif $run == null then "missing \(.name) \(.key) \(.holder)" elif $run.done then "release \(.name) \(.key) \(.holder)" else empty end
      elif (.key as $k | $tasks | index($k)) != null then empty
      elif ($of[.key] // "") != "" then
        (if ($now - (.renewed | ts)) > $idle and ($of[.key] as $o | ($tasks | index($o)) == null and (($mirror[$o] // "") | test("^ai:(done|backlog)( |$)")))
         then "delete \(.name) \(.key) -" else empty end)
      # Not kept by the factory: a repository outside FACTORY_REPOS, or never mirrored (mirror on enforce) and holding no
      # state of the task (outcome, human, budget, resumes ...: a Lease with any of them stays as before)
      elif (.key | split("#")[0]) as $rp | ($repos != "" and ((" " + $repos + " ") | contains(" " + $rp + " ") | not))
           or ($mm == "enforce" and (.mirror // "") == "" and (.state | not)) then
        (if ($now - (.renewed | ts)) > $untracked then "delete \(.name) \(.key) -" else empty end)
      elif ($now - (.renewed | ts)) > $idle and ((.mirror // "") | test("^ai:(done|backlog)( |$)")) then "delete \(.name) \(.key) -"
      else empty end' > "$TL_DIR/tidy.txt"
  while read -r verb name key holder; do
    case "$verb" in
      release) task_release "$key" "$holder" && echo "$(date -u +%FT%TZ) task ${key} free (${holder} ended)" ;;
      stale) task_release "$key" "$holder" && echo "$(date -u +%FT%TZ) task ${key} free (${holder} held it past the pipeline timeout + 15 min)" ;;
      missing)
        since="$(awk -v h="$holder" '$1 == h {print $2}' "$TL_DIR/missing.txt")"; since="${since:-$now}"
        if [ $((now - since)) -ge "$TASK_LEASE_MISSING_SECONDS" ]; then
          task_release "$key" "$holder" && echo "$(date -u +%FT%TZ) task ${key} free (${holder} gone)"
        else echo "${holder} ${since}" >> "$TL_DIR/missing.new"; fi ;;
      delete) api DELETE "$(tl_path)/${name}" "$TL_DIR/out.json" >/dev/null ;;
    esac
  done < "$TL_DIR/tidy.txt"
  mv "$TL_DIR/missing.new" "$TL_DIR/missing.txt"
}
