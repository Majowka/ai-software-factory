#!/usr/bin/env bash
# Stranded runs: a Running run whose next pod can never be scheduled, because the node that holds its `work` volume is gone.
# The workspace of a run is a local-path PVC; the first pod that uses it (load-factory-config) binds it to its node, and every
# later pod of the run must run there. Karpenter removes an empty node after consolidateAfter (5 min), so a long task
# (authorize took 6 min 45 s) could end up with its next pod Pending for ever: FailedScheduling "didn't match PersistentVolume's
# node affinity" (mm#10174, 2026-12-29, run pr-comment-agent-i8186957783, Pending since 13:31Z). The `finally` tasks use the same
# PVC, so report-failure never runs and the resume of resume.sh never sees the run; run-pruner touches only finished runs.
#
# stranded_tick (every tick, after resume_runs): a Pending pod of a run, unscheduled for STRANDED_MINUTES (10), whose
# PodScheduled message names the PersistentVolume node affinity, and whose volume (PVC claim) was last noted on a node that does
# not exist any more. The node is noted every tick from the pods that mount the claim (stranded_note): the earlier pods are deleted by
# the pod garbage collector once the node is gone, and a pod without a workspace (authorize) may run elsewhere. Then the run is created again as <base>-resume<n> (waiting; same spec,
# labels ai-factory/failure-class=stranded) and the stranded run is cancelled. At most STRANDED_MAX (3) such resumes per chain.
# The same loop also frees a run whose FIRST pods cannot be scheduled because of the node affinity written at its start (Free egress pinning,
# e.g. `pool In [kamil-poc]` while every node of the pool is cordoned or NotReady, 2026-12-31): a Pending pod unscheduled for STRANDED_MINUTES
# with "didn't match Pod's node affinity/selector", of a run that has not bound a volume yet (no ai-factory/volume-node-* annotation: nothing
# was written, nothing is lost). It is created again WITHOUT the pod-template affinity, the expected egress IP and the egress annotation, so the dispatcher
# chooses the route again, and the old run is cancelled (failure-class unrouted, same STRANDED_MAX per chain).
# Switch `stranded` (mode.sh): off | observe | enforce; observe logs once per run what it would do and writes nothing but the
# volume-node annotation of stranded_note (metadata the detection reads; it changes no behaviour of the run). Needs only what run-dispatcher
# already has: pods list, nodes list (ClusterRole run-dispatcher-capacity), pipelineruns get / create / patch. No Role change.
# Sourced by resume.sh's caller (reconcile.sh) after resume.sh; needs api, mode, resume_fit, NAMESPACE, STATE.

STRANDED_DIR="${STRANDED_DIR:-$STATE/stranded}"
mkdir -p "$STRANDED_DIR"

# stranded_note: remembers where the volume of each run is, on the run itself: one annotation ai-factory/volume-node-<10 hex of the
# sha1 of the claim name> = "<claim> <node>" per claim, read from every pod that mounts a PVC. The earlier pods of a run are deleted by
# the pod garbage collector once their node is gone (completed ones too), so the node of the volume cannot be read afterwards, only
# noted before; a run annotation survives a restart of this container and needs no new permission (pipelineruns patch). A pod without
# a workspace (authorize) mounts no PVC and is not noted: it may run on another node. $STRANDED_DIR/patched.txt (the last 2000 lines)
# only saves the repeated patches; losing it costs one idempotent patch per run.
stranded_note() {
  local d="$STRANDED_DIR" code run claim node key bad=0
  rm -f "$d/note-ok"   # set again only when every volume seen this tick is noted on its run: unrouted_find needs it (no note = "nothing written yet" cannot be trusted)
  code="$(api GET "/api/v1/namespaces/${NAMESPACE}/pods?labelSelector=tekton.dev%2FpipelineRun" "$d/all-pods.json" --max-time 20)"
  [ "${code: -3}" = 200 ] || return 0
  jq -r '.items[] | select((.spec.nodeName // "") != "") | .spec.nodeName as $n | .metadata.labels["tekton.dev/pipelineRun"] as $r
    | select($r != null) | .spec.volumes[]? | select(.persistentVolumeClaim != null) | "\($r) \(.persistentVolumeClaim.claimName) \($n)"' \
    "$d/all-pods.json" 2>/dev/null | sort -u > "$d/noted.txt" || return 0
  while read -r run claim node; do
    [ -n "$node" ] || continue
    grep -qxF "$run $claim $node" "$d/patched.txt" 2>/dev/null && continue
    key="ai-factory/volume-node-$(printf '%s' "$claim" | sha1sum | cut -c1-10)"
    code="$(api PATCH "/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns/${run}" "$d/note.json" -H 'Content-Type: application/merge-patch+json' \
      --data "$(jq -cn --arg k "$key" --arg v "$claim $node" '{metadata:{annotations:{($k): $v}}}')")"
    case "${code: -3}" in 200|404) echo "$run $claim $node" >> "$d/patched.txt" ;; *) bad=1 ;; esac
  done < "$d/noted.txt"
  [ "$bad" = 0 ] && : > "$d/note-ok"
  [ ! -f "$d/patched.txt" ] || { tail -n 2000 "$d/patched.txt" > "$d/patched.new" && mv "$d/patched.new" "$d/patched.txt"; }
}

# stranded_find: lines "<run> <pod> <node>" of the stranded runs, nothing when none or when something cannot be read
# (fail closed: a run is never touched on a partial reading)
stranded_find() {
  local d="$STRANDED_DIR" code
  rm -f "$d/pending.json"   # a failed listing must not leave the one of an earlier tick for unrouted_find
  code="$(api GET "/api/v1/namespaces/${NAMESPACE}/pods?fieldSelector=status.phase%3DPending&limit=200" "$d/pending.json" --max-time 20)"
  [ "${code: -3}" = 200 ] || return 0
  # candidates: a pod of a run, unschedulable for the whole grace, because of the volume's node affinity: "<run> <pod> <claim>" per claim
  jq -r --argjson min "${STRANDED_MINUTES:-10}" '.items[] | select(.metadata.labels["tekton.dev/pipelineRun"] != null)
    | (.status.conditions // [] | map(select(.type == "PodScheduled" and .status == "False")) | first) as $c
    | select($c != null and (($c.message // "") | contains("PersistentVolume'"'"'s node affinity"))
      and ((now - (($c.lastTransitionTime // .metadata.creationTimestamp) | fromdateiso8601? // now)) > ($min * 60)))
    | . as $p | ($p.spec.volumes // [])[] | select(.persistentVolumeClaim != null)
    | "\($p.metadata.labels["tekton.dev/pipelineRun"]) \($p.metadata.name) \(.persistentVolumeClaim.claimName)"' "$d/pending.json" > "$d/cand.txt" 2>/dev/null || return 0
  [ -s "$d/cand.txt" ] || return 0
  code="$(api GET "/api/v1/nodes" "$d/nodes.json" --max-time 20)"
  [ "${code: -3}" = 200 ] || return 0
  jq -e '.items | length > 0' "$d/nodes.json" >/dev/null 2>&1 || return 0
  local run pod claim node
  while read -r run pod claim; do
    # the node of this claim, as noted on the run while its earlier pods still existed
    code="$(api GET "/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns/${run}" "$d/run-note.json" --max-time 20)"
    [ "${code: -3}" = 200 ] || continue
    node="$(jq -r --arg c "$claim" '[.metadata.annotations // {} | to_entries[] | select(.key | startswith("ai-factory/volume-node-"))
      | .value | split(" ") | select(.[0] == $c) | .[1]] | first // ""' "$d/run-note.json" 2>/dev/null)"
    [ -n "$node" ] || continue
    jq -e --arg n "$node" 'any(.items[]; .metadata.name == $n)' "$d/nodes.json" >/dev/null 2>&1 && continue
    echo "$run $pod $node"
  done < "$d/cand.txt" | sort -u
}

# unrouted_find: lines "<run> <pod> unrouted" of the runs whose first pod waits for a node its affinity names, and that bound no volume yet
unrouted_find() {
  local d="$STRANDED_DIR" code run pod
  [ -s "$d/pending.json" ] && [ -f "$d/note-ok" ] || return 0
  # a pod that a Ready schedulable node still matches waits for capacity, not for a route (the scheduler message can name both reasons): fail closed without a node list
  code="$(api GET "/api/v1/nodes" "$d/unodes.json" --max-time 20)"
  [ "${code: -3}" = 200 ] && jq -e '.items | length > 0' "$d/unodes.json" >/dev/null 2>&1 || return 0
  jq -r --slurpfile nodes "$d/unodes.json" --argjson min "${STRANDED_MINUTES:-10}" '.items[] | select(.metadata.labels["tekton.dev/pipelineRun"] != null)
    | (.status.conditions // [] | map(select(.type == "PodScheduled" and .status == "False")) | first) as $c
    | (.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms // []) as $t
    | select($c != null and (($c.message // "") | contains("node affinity/selector"))
      and ($t | length > 0) and ($t | all(.[]; (.matchExpressions // []) as $e | ($e | length > 0) and ($e | all(.[]; (.key == "kubernetes.io/hostname" or .key == "pool") and .operator == "In"))))
      and ([$nodes[0].items[] | select(((.spec.unschedulable // false) | not) and any(.status.conditions[]?; .type == "Ready" and .status == "True"))
            | . as $n | select($t | any(.[]; (.matchExpressions // []) | all(.[]; (($n.metadata.labels // {})[.key] // "") as $v | .values | index($v) != null)))] | length == 0)
      and ((now - (($c.lastTransitionTime // .metadata.creationTimestamp) | fromdateiso8601? // now)) > ($min * 60)))
    | "\(.metadata.labels["tekton.dev/pipelineRun"]) \(.metadata.name)"' "$d/pending.json" 2>/dev/null | sort -u > "$d/ucand.txt" || return 0
  while read -r run pod; do
    code="$(api GET "/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns/${run}" "$d/run-note.json" --max-time 20)"
    [ "${code: -3}" = 200 ] || continue
    # a volume noted on the run means a step already ran (its work is on that node): not for this path
    jq -e '[.metadata.annotations // {} | keys[] | select(startswith("ai-factory/volume-node-"))] | length == 0' "$d/run-note.json" >/dev/null 2>&1 || continue
    # nothing of the run ever started: every task run of the run still has a pod in the Pending list (label tekton.dev/taskRun: a long task run name gives the pod a hashed name) (a task whose pod finished or was
    # garbage collected has none, so a run that used its workspace is never taken, even when no volume could be noted)
    jq -e --slurpfile pend "$d/pending.json" '([.status.childReferences // [] | .[] | select(.kind == "TaskRun") | .name]) as $want
      | ([$pend[0].items[].metadata.labels["tekton.dev/taskRun"] // empty]) as $have | ($want - $have) | length == 0' "$d/run-note.json" >/dev/null 2>&1 || continue
    # nor one of whose pods already ran on a node with a workspace volume (the pod list of stranded_note)
    jq -e --arg r "$run" '[.items[] | select(.metadata.labels["tekton.dev/pipelineRun"] == $r and (.spec.nodeName // "") != "") | .spec.volumes[]? | select(.persistentVolumeClaim != null)] | length == 0' "$d/all-pods.json" >/dev/null 2>&1 || continue
    echo "$run $pod unrouted"
  done < "$d/ucand.txt" | sort -u
}

# stranded_tick
stranded_tick() {
  local m d="$STRANDED_DIR" runs_path="/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns"
  m="$(mode stranded)"; [ "$m" != off ] || return 0
  stranded_note
  stranded_find > "$d/found.txt" 2>/dev/null || return 0
  unrouted_find >> "$d/found.txt" 2>/dev/null || true
  [ -s "$d/found.txt" ] || return 0
  local run pod node base cur new code
  while read -r run pod node; do
    code="$(api GET "${runs_path}/${run}" "$d/orig.json")"
    [ "${code: -3}" = 200 ] || continue
    # finished, being cancelled, or waiting: nothing to do
    jq -e '.status.completionTime == null and ((.spec.status // "") | startswith("Cancelled") | not) and (.spec.status // "") != "PipelineRunPending"' "$d/orig.json" >/dev/null 2>&1 || continue
    base="${run%-resume[0-9]*}"
    case "$run" in *-resume[0-9]*) cur="${run##*-resume}" ;; *) cur=0 ;; esac
    [[ "$cur" =~ ^[0-9]+$ ]] || continue
    # a long name was cut in its middle (resume_fit): the chain is counted by the annotation of the original run
    cur="$(jq -r --argjson c "$cur" '[($c), ((.metadata.labels["ai-factory/resume-attempt"] // "0") | tonumber? // 0)] | max' "$d/orig.json")"
    if [ "$cur" -ge "${STRANDED_MAX:-3}" ]; then
      grep -qxF "max $run" "$d/seen.txt" 2>/dev/null || { echo "max $run" >> "$d/seen.txt"; echo "$(date -u +%FT%TZ) stranded: ${run} lost its node ${node} again, ${STRANDED_MAX:-3} resumes of this chain are used up, left as it is"; }
      continue
    fi
    new="$(resume_fit "${base}-resume$((cur + 1))")"
    local cls=stranded why="its volume is on node ${node}, which no longer exists"
    [ "$node" != unrouted ] || { cls=unrouted; why="its node affinity (Free egress pinning) matches no schedulable node; the route is chosen again"; }
    if [ "$m" != enforce ]; then
      grep -qxF "obs $run" "$d/seen.txt" 2>/dev/null && continue
      echo "obs $run" >> "$d/seen.txt"
      echo "$(date -u +%FT%TZ) factory.stranded {\"run\":\"${run}\",\"pod\":\"${pod}\",\"node\":\"${node}\",\"class\":\"${cls}\",\"mode\":\"observe\"}"
      echo "$(date -u +%FT%TZ) observe: would cancel ${run} (pod ${pod} cannot be scheduled: ${why}) and create ${new}"
      continue
    fi
    jq -c --arg n "$new" --arg a "$((cur + 1))" --arg m "${STRANDED_MAX:-3}" --arg cls "$cls" '{apiVersion, kind,
      metadata: {name: $n,
        labels: ((.metadata.labels // {}) | with_entries(select(.key | startswith("tekton.dev/") | not))
          | . + {"ai-factory/resume-attempt": $a, "ai-factory/failure-class": $cls}),
        annotations: ({"ai-factory/resume-of": .metadata.name, "ai-factory/resume-max": $m,
          "ai-factory/requested-at": (.metadata.annotations["ai-factory/requested-at"] // .metadata.creationTimestamp)}
          + (if .metadata.annotations["ai-factory/delivery"] then {"ai-factory/delivery": .metadata.annotations["ai-factory/delivery"]} else {} end))},
      spec: (.spec | .status = "PipelineRunPending"
        | if $cls == "unrouted" then del(.taskRunTemplate.podTemplate.affinity)
            | .taskRunTemplate.podTemplate.env |= (if . == null then null else map(select(.name != "OPENCODE_FREE_EXPECTED_EGRESS_IP")) end) else . end)}' "$d/orig.json" > "$d/new.json" || continue
    # the new run first (waiting, the dispatcher starts it once the old one is finished), then the old one is cancelled:
    # the task never has a moment without a run (the mirror would label it needs-human at once)
    code="$(api POST "${runs_path}" "$d/created.json" -H 'Content-Type: application/json' --data @"$d/new.json")"
    case "${code: -3}" in
      201|409) ;;
      *) echo "$(date -u +%FT%TZ) stranded: could not create ${new} (HTTP ${code}), ${run} is left, tried again next tick" >&2; continue ;;
    esac
    code="$(api PATCH "${runs_path}/${run}" "$d/cancel.json" -H 'Content-Type: application/merge-patch+json' --data '{"spec":{"status":"Cancelled"}}')"
    echo "$(date -u +%FT%TZ) factory.stranded {\"run\":\"${run}\",\"pod\":\"${pod}\",\"node\":\"${node}\",\"class\":\"${cls}\",\"new\":\"${new}\",\"mode\":\"enforce\"}"
    if [ "${code: -3}" = 200 ]; then
      echo "$(date -u +%FT%TZ) stranded: cancelled ${run} (pod ${pod} cannot be scheduled: ${why}), created ${new}"
    else
      echo "$(date -u +%FT%TZ) stranded: created ${new} but could not cancel ${run} (HTTP ${code}), tried again next tick" >&2
    fi
  done < "$d/found.txt"
}
