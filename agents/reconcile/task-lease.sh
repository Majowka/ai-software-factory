#!/usr/bin/env bash
# One Lease per task (issue, or the issue of a pull request): Lease task-<repo>-<number>, label ai-factory/task-lease,
# annotation ai-factory/task = "<repo>#<number>". Sourced by the dispatch container of run-dispatcher.
#   holderIdentity  the PipelineRun that works on the task now ("" = nobody). The dispatcher starts a waiting run only
#                   after it took the Lease for it (create, or update at the read resourceVersion: a conflict = taken),
#                   and gives it back when the run ended or is gone.
#   ai-factory/resumes  automatic resumes of the task so far (all its runs together), at most RUN_RESUME_MAX.
# A run that took the task gets label ai-factory/task (task_label) and annotation ai-factory/task = "<repo>#<number>".
# The holder is given back as soon as its run ended or is gone (Tekton's pipeline timeout, 3h15m, ends every run, so a
# held Lease never outlives its run by more than a round). A Lease without a holder whose task has no run left is
# deleted after TASK_LEASE_IDLE_SECONDS (the resume count starts over).
# Needs api METHOD PATH OUTFILE [curl args] (prints the HTTP code) and NAMESPACE.

TASK_LEASE_IDLE_SECONDS="${TASK_LEASE_IDLE_SECONDS:-86400}"
TL_DIR="${TL_DIR:-/tmp/task-lease}"
mkdir -p "$TL_DIR"
tl_path() { echo "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases"; }
tl_now() { date -u +%Y-%m-%dT%H:%M:%S.000000Z; }

# task_lease_name KEY: a valid object name for the task
task_lease_name() {
  local n
  n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
  printf 'task-%s' "${n:0:240}"
}

# task_leases_load OUTFILE: every task Lease as {name, key, holder, rv, acquired, renewed, resumes}, one per line;
# 1 when they could not be listed (then nothing may be started)
task_leases_load() {
  local code
  code="$(api GET "$(tl_path)?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$TL_DIR/list.json")"
  if [ "$code" != 200 ]; then echo "could not list the task Leases (HTTP ${code})" >&2; return 1; fi
  jq -c '.items[] | {name: .metadata.name, key: (.metadata.annotations["ai-factory/task"] // ""),
    holder: (.spec.holderIdentity // ""), rv: .metadata.resourceVersion,
    acquired: (.spec.acquireTime // .metadata.creationTimestamp), renewed: (.spec.renewTime // .spec.acquireTime // .metadata.creationTimestamp),
    resumes: ((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0)}' "$TL_DIR/list.json" > "$1"
}

# tl_get KEY: the Lease of the task from the API into $TL_DIR/lease.json; prints the HTTP code
tl_get() { api GET "$(tl_path)/$(task_lease_name "$1")" "$TL_DIR/lease.json"; }

# tl_write KEY JQ [args]: changes the Lease (read now) with JQ and writes it at its resourceVersion, or creates it.
# 0 when written; 1 when someone else changed it in between (409), on an error, or when JQ says "skip" (empty output).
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
  [ -s "$TL_DIR/new.json" ] || return 1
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

# task_resume_take KEY MAX [SEEN]: counts one automatic resume of the task; 1 when its MAX resumes are used up. SEEN:
# resumes of the task that exist already (made before its Lease did), the count starts there at least.
task_resume_take() {
  tl_write "$1" '([((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0), ($seen | tonumber)] | max) as $n
    | if $n >= ($max | tonumber) then empty else .metadata.annotations["ai-factory/resumes"] = ($n + 1 | tostring) end' \
    --arg max "$2" --arg seen "${3:-0}"
}

# task_label KEY: the value of label ai-factory/task of the task's runs (the Lease name; a hash past 63 characters)
task_label() {
  local n; n="$(task_lease_name "$1")"
  if [ "${#n}" -le 63 ]; then printf '%s' "$n"; else printf 'task-%s' "$(printf '%s' "$1" | sha1sum | cut -c1-40)"; fi
}

# task_run_meta KEY: merge patch of a run's metadata: label ai-factory/task, annotation ai-factory/task = KEY
task_run_meta() {
  jq -cn --arg l "$(task_label "$1")" --arg k "$1" '{metadata: {labels: {"ai-factory/task": $l}, annotations: {"ai-factory/task": $k}}}'
}

# task_leases_tidy LEASES RUNS: gives back the Leases whose run ended or is gone and deletes idle Leases. RUNS: the dispatcher's runs.jsonl ({name, done, task}). Prints what it did.
task_leases_tidy() {
  local leases="$1" runs="$2" name key holder verb
  jq -rn --slurpfile l "$leases" --slurpfile r "$runs" --argjson now "$(date +%s)" \
    --argjson idle "$TASK_LEASE_IDLE_SECONDS" '
    ($r | map({key: .name, value: .}) | from_entries) as $byname
    | ($r | map(select(.task != null) | .task) | unique) as $tasks
    | def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    $l[] | select(.key != "")
    | if .holder != "" then
        ($byname[.holder]) as $run
        | if $run == null or $run.done then "release \(.name) \(.key) \(.holder)" else empty end
      elif (.key as $k | $tasks | index($k)) == null and ($now - (.renewed | ts)) > $idle then "delete \(.name) \(.key) -"
      else empty end' | while read -r verb name key holder; do
    case "$verb" in
      release) task_release "$key" "$holder" && echo "$(date -u +%FT%TZ) task ${key} free (${holder} ended)" ;;
      delete) api DELETE "$(tl_path)/${name}" "$TL_DIR/out.json" >/dev/null ;;
    esac
  done
}
