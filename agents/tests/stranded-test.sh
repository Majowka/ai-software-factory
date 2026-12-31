#!/usr/bin/env bash
# Test of agents/reconcile/stranded.sh with a stubbed Kubernetes API: a run whose pod waits for a volume on a node that is gone is
# created again (<run>-resume<n>) and cancelled; a run whose node still exists, a fresh pod, a pod with another reason, a used-up
# chain, observe and off touch nothing. Needs bash, jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
export STATE="$w/state" NAMESPACE=ai-factory MODE_DIR="$w/mode"; mkdir -p "$STATE" "$MODE_DIR"
source "$repo_root/agents/reconcile/mode.sh"
source "$repo_root/agents/reconcile/resume.sh"
source "$repo_root/agents/reconcile/stranded.sh"
now=$(date +%s); iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
PVMSG="0/20 nodes are available: 5 node(s) didn't match PersistentVolume's node affinity, 15 node(s) had untolerated taint."
# pending pod <run> <pod> <age s> <message>
pp() { printf '{"metadata":{"name":"%s","labels":{"tekton.dev/pipelineRun":"%s"},"creationTimestamp":"%s"},"spec":{"volumes":[{"name":"ws","persistentVolumeClaim":{"claimName":"pvc-%s"}}]},"status":{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","lastTransitionTime":"%s","message":"%s"}]}}' "$2" "$1" "$(iso $((now - $3)))" "$1" "$(iso $((now - $3)))" "$4"; }
{ echo '{"items":['; pp gone-run gone-run-pod 1200 "$PVMSG"; echo ,; pp live-run live-run-pod 1200 "$PVMSG"; echo ,
  pp fresh-run fresh-run-pod 120 "$PVMSG"; echo ,; pp other-run other-run-pod 1200 "0/20 nodes are available: 20 Insufficient cpu."; echo ,
  pp max-run-resume3 max-pod 1200 "$PVMSG"; echo ']}'; } > "$w/pending.json"
echo '{"items":[{"metadata":{"name":"n1"}},{"metadata":{"name":"n2"}},{"metadata":{"name":"n3","labels":{"pool":"full"}},"status":{"conditions":[{"type":"Ready","status":"True"}]}},{"metadata":{"name":"n4","labels":{"kubernetes.io/hostname":"h4"}},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}' > "$w/nodes.json"
# every pod of every run, with its node and its volume: the workspace pod and the authorize pod (no PVC, another node)
allpods() { cat <<J
{"items":[
 {"metadata":{"name":"gone-auth","labels":{"tekton.dev/pipelineRun":"gone-run"}},"spec":{"nodeName":"n2"}},
 {"metadata":{"name":"gone-load","labels":{"tekton.dev/pipelineRun":"gone-run"}},"spec":{"nodeName":"kamil-poc-gone","volumes":[{"persistentVolumeClaim":{"claimName":"pvc-gone-run"}}]}},
 {"metadata":{"name":"live-load","labels":{"tekton.dev/pipelineRun":"live-run"}},"spec":{"nodeName":"n1","volumes":[{"persistentVolumeClaim":{"claimName":"pvc-live-run"}}]}},
 {"metadata":{"name":"live-auth","labels":{"tekton.dev/pipelineRun":"live-run"}},"spec":{"nodeName":"kamil-poc-gone"}},
 {"metadata":{"name":"max-load","labels":{"tekton.dev/pipelineRun":"max-run-resume3"}},"spec":{"nodeName":"kamil-poc-gone","volumes":[{"persistentVolumeClaim":{"claimName":"pvc-max-run-resume3"}}]}}
]}
J
}
mkdir -p "$w/ann"
# the annotations written by PATCH (stranded_note) come back on GET, as on the cluster
orig() { local a='{}'; [ ! -f "$w/ann/$1" ] || a="$(cat "$w/ann/$1")"; jq -cn --arg n "$1" --argjson a "$a" '{apiVersion:"tekton.dev/v1",kind:"PipelineRun",metadata:{name:$n,labels:{"tekton.dev/pipeline":"p","ai-factory/x":"1"},annotations:({"ai-factory/requested-at":"2026-12-29T13:24:23Z","ai-factory/delivery":"d1"} + $a)},spec:({pipelineRef:{name:"pr-comment-agent"},params:[{name:"pr-number",value:"10176"}]} + (if ($n | startswith("unr")) then {taskRunTemplate:{serviceAccountName:"pipeline",podTemplate:{priorityClassName:"ai-factory",affinity:{nodeAffinity:{requiredDuringSchedulingIgnoredDuringExecution:{nodeSelectorTerms:[{matchExpressions:[{key:(if $n == "unr-host" then "kubernetes.io/hostname" else "pool" end),operator:"In",values:[(if $n == "unr-full" then "full" elif $n == "unr-host" then "h4" else "kamil-poc" end)]}]}]}}},env:[{name:"OPENCODE_FREE_EXPECTED_EGRESS_IP",value:"79.187.38.203"},{name:"X",value:"1"}]}}} else {} end)),status:(if $n == "unr-ran" then {childReferences:[{kind:"TaskRun",name:"unr-ran-done"}]} elif $n == "unr-run" then {childReferences:[{kind:"TaskRun",name:"unr-run-tr"}]} else {} end)}'; }
: > "$w/k8s.log"
api() { local m="$1" p="$2" out="$3"; shift 3; echo "$m $p $*" >> "$w/k8s.log"
  case "$m $p" in
    "GET /api/v1/namespaces/ai-factory/pods?fieldSelector"*) cp "$w/pending.json" "$out"; echo 200 ;;
    "GET /api/v1/namespaces/ai-factory/pods?labelSelector"*) if [ "$GONE_PODS" = 1 ]; then echo '{"items":[]}' > "$out"; else allpods > "$out"; fi; echo 200 ;;
    "GET /api/v1/nodes") cp "$w/nodes.json" "$out"; echo 200 ;;
    "GET /apis/tekton.dev/v1/namespaces/ai-factory/pipelineruns/"*) orig "${p##*/}" > "$out"; echo 200 ;;
    "POST "*) echo '{}' > "$out"; echo 201 ;;
    "PATCH "*) echo '{}' > "$out"
      # a merge patch of annotations: kept per run; the cancel patch (spec.status) has none
      jq -c '.metadata.annotations // empty' <<<"${*: -1}" 2>/dev/null > "$w/ann.new" || true
      [ ! -s "$w/ann.new" ] || { r="${p##*/}"; jq -c -s '.[0] + .[1]' <(cat "$w/ann/$r" 2>/dev/null || echo '{}') "$w/ann.new" > "$w/ann.m" && mv "$w/ann.m" "$w/ann/$r"; }
      echo 200 ;;
    *) echo '{}' > "$out"; echo 404 ;; esac; }
GONE_PODS=0
echo enforce > "$MODE_DIR/stranded"
out="$(stranded_tick 2>&1)"; echo "$out" | sed 's/^/  | /'
check "stranded run is created again as <run>-resume1" "grep -q '^POST .*pipelineruns ' '$w/k8s.log' && [ \"\$(grep -c '^POST ' '$w/k8s.log')\" = 1 ]"
check "the new run is waiting, class stranded, resume-of the old one" "jq -e '.metadata.name == \"gone-run-resume1\" and .spec.status == \"PipelineRunPending\" and .metadata.labels[\"ai-factory/failure-class\"] == \"stranded\" and .metadata.annotations[\"ai-factory/resume-of\"] == \"gone-run\" and .metadata.annotations[\"ai-factory/delivery\"] == \"d1\" and (.metadata.labels | has(\"tekton.dev/pipeline\") | not)' '$STATE/stranded/new.json' >/dev/null"
check "the old run is cancelled" "grep -q '^PATCH .*pipelineruns/gone-run .*Cancelled' '$w/k8s.log'"
check "authorize pod on a live node, workspace node gone: detected (pod order and the authorize node do not matter)" "grep -q 'gone-run gone-run-pod kamil-poc-gone' '$STATE/stranded/found.txt'"
check "workspace node alive, authorize node gone: not detected" "! grep -q 'live-run' '$STATE/stranded/found.txt'"
check "node still exists / fresh / other reason: untouched" "! grep -q 'live-run\|fresh-run\|other-run' <<<\"\$(grep '^POST \|^PATCH .*Cancelled' '$w/k8s.log')\""
check "used-up chain (resume3) is left and said so" "grep -q 'max-run-resume3.*used up' <<<\"\$out\" && ! grep -q 'max-run-resume4' '$w/k8s.log'"
check "the log line factory.stranded is written" "grep -q 'factory.stranded {\"run\":\"gone-run\"' <<<\"\$out\""
: > "$w/k8s.log"; echo observe > "$MODE_DIR/stranded"; rm -f "$STATE/stranded/seen.txt"
out="$(stranded_tick 2>&1)"
check "observe writes nothing" "! grep -q '^POST \|^PATCH ' '$w/k8s.log' && grep -q 'observe: would cancel gone-run' <<<\"\$out\""
: > "$w/k8s.log"; echo off > "$MODE_DIR/stranded"
stranded_tick >/dev/null 2>&1
check "off reads nothing" "[ ! -s '$w/k8s.log' ]"
# the earlier pods are gone (pod garbage collector): the noted node of the volume still decides, a run never noted is left
: > "$w/k8s.log"; echo enforce > "$MODE_DIR/stranded"; GONE_PODS=1
stranded_tick >/dev/null 2>&1
check "earlier pods deleted: the noted node still detects it" "grep -q '^PATCH .*pipelineruns/gone-run ' '$w/k8s.log'"
# a restart of the container loses the state directory: the node is on the run annotation, so it still detects it
rm -rf "$STATE/stranded"; mkdir -p "$STATE/stranded"; : > "$w/k8s.log"
stranded_tick >/dev/null 2>&1
check "container restart (state lost), earlier pods deleted: the run annotation still detects it" "grep -q '^PATCH .*pipelineruns/gone-run .*Cancelled' '$w/k8s.log'"
rm -rf "$STATE/stranded" "$w/ann"; mkdir -p "$STATE/stranded" "$w/ann"; : > "$w/k8s.log"
stranded_tick >/dev/null 2>&1
check "earlier pods deleted and never noted: nothing is touched" "! grep -q '^POST \|^PATCH ' '$w/k8s.log'"
# --- a run whose first pod waits for a node its egress-pinning affinity names (every node of the pool cordoned): created again unpinned ---
AFFMSG="0/25 nodes are available: 10 node(s) were unschedulable, 7 node(s) didn't match Pod's node affinity/selector, 8 node(s) had untolerated taint."
upp() { local pool=kamil-poc key=pool; [ "$1" != unr-full ] || pool=full; [ "$1" != unr-host ] || { pool=h4; key=kubernetes.io/hostname; }; printf '{"metadata":{"name":"%s","labels":{"tekton.dev/pipelineRun":"%s","tekton.dev/taskRun":"%s-tr"},"creationTimestamp":"%s"},"spec":{"affinity":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"%s","operator":"In","values":["%s"]}]}]}}}},"status":{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","lastTransitionTime":"%s","message":"%s"}]}}' "$2" "$1" "$1" "$(iso $((now - $3)))" "$key" "$pool" "$(iso $((now - $3)))" "$4"; }
{ echo '{"items":['; upp unr-run unr-pod 1200 "$AFFMSG"; echo ,; upp unr-fresh unr-fresh-pod 120 "$AFFMSG"; echo ,; upp unr-vol unr-vol-pod 1200 "$AFFMSG"; echo ,; upp unr-full unr-full-pod 1200 "$AFFMSG"; echo ,; upp unr-host unr-host-pod 1200 "$AFFMSG"; echo ,; upp unr-ran unr-ran-pod 1200 "$AFFMSG"; echo ']}'; } > "$w/pending.json"
GONE_PODS=0; rm -rf "$STATE/stranded" "$w/ann"; mkdir -p "$STATE/stranded" "$w/ann"
echo '{"ai-factory/volume-node-0123456789":"pvc-unr-vol n1"}' > "$w/ann/unr-vol"
: > "$w/k8s.log"; echo enforce > "$MODE_DIR/stranded"
out="$(stranded_tick 2>&1)"; echo "$out" | sed 's/^/  | /'
check "unrouted: the run is created again waiting, class unrouted, without affinity and the expected egress IP (other env kept)" "jq -e '.metadata.name == \"unr-run-resume1\" and .spec.status == \"PipelineRunPending\" and .metadata.labels[\"ai-factory/failure-class\"] == \"unrouted\" and (.spec.taskRunTemplate.podTemplate | has(\"affinity\") | not) and ([.spec.taskRunTemplate.podTemplate.env[].name] == [\"X\"]) and .spec.taskRunTemplate.podTemplate.priorityClassName == \"ai-factory\" and (.metadata.annotations | has(\"ai-factory/egress-ip\") | not)' '$STATE/stranded/new.json' >/dev/null"
check "unrouted: the old run is cancelled" "grep -q '^PATCH .*pipelineruns/unr-run .*Cancelled' '$w/k8s.log'"
check "unrouted: a fresh pod, a run with a noted volume and a pin that a Ready node still matches are left" "! grep -q 'unr-fresh\|unr-vol\|unr-full\|unr-host\|unr-ran' <<<\"\$(grep '^POST \|^PATCH .*Cancelled' '$w/k8s.log')\""
echo "$fails failed"; exit $((fails > 0))
