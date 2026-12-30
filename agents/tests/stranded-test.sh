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
pp() { printf '{"metadata":{"name":"%s","labels":{"tekton.dev/pipelineRun":"%s"},"creationTimestamp":"%s"},"status":{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","lastTransitionTime":"%s","message":"%s"}]}}' "$2" "$1" "$(iso $((now - $3)))" "$(iso $((now - $3)))" "$4"; }
{ echo '{"items":['; pp gone-run gone-run-pod 1200 "$PVMSG"; echo ,; pp live-run live-run-pod 1200 "$PVMSG"; echo ,
  pp fresh-run fresh-run-pod 120 "$PVMSG"; echo ,; pp other-run other-run-pod 1200 "0/20 nodes are available: 20 Insufficient cpu."; echo ,
  pp max-run-resume3 max-pod 1200 "$PVMSG"; echo ']}'; } > "$w/pending.json"
echo '{"items":[{"metadata":{"name":"n1"}},{"metadata":{"name":"n2"}}]}' > "$w/nodes.json"
runpods() { case "$1" in
  gone-run) echo '{"items":[{"metadata":{"name":"gone-run-load"},"spec":{"nodeName":"kamil-poc-gone"}},{"metadata":{"name":"gone-run-pod"},"spec":{}}]}' ;;
  live-run) echo '{"items":[{"metadata":{"name":"live-run-load"},"spec":{"nodeName":"n1"}},{"metadata":{"name":"live-run-pod"},"spec":{}}]}' ;;
  max-run-resume3) echo '{"items":[{"metadata":{"name":"x"},"spec":{"nodeName":"kamil-poc-gone"}}]}' ;;
  *) echo '{"items":[]}' ;; esac; }
orig() { jq -cn --arg n "$1" '{apiVersion:"tekton.dev/v1",kind:"PipelineRun",metadata:{name:$n,labels:{"tekton.dev/pipeline":"p","ai-factory/x":"1"},annotations:{"ai-factory/requested-at":"2026-12-29T13:24:23Z","ai-factory/delivery":"d1"}},spec:{pipelineRef:{name:"pr-comment-agent"},params:[{name:"pr-number",value:"10176"}]}}'; }
: > "$w/k8s.log"
api() { local m="$1" p="$2" out="$3"; shift 3; echo "$m $p $*" >> "$w/k8s.log"
  case "$m $p" in
    "GET /api/v1/namespaces/ai-factory/pods?fieldSelector"*) cp "$w/pending.json" "$out"; echo 200 ;;
    "GET /api/v1/namespaces/ai-factory/pods?labelSelector"*) runpods "${p##*%3D}" > "$out"; echo 200 ;;
    "GET /api/v1/nodes") cp "$w/nodes.json" "$out"; echo 200 ;;
    "GET /apis/tekton.dev/v1/namespaces/ai-factory/pipelineruns/"*) orig "${p##*/}" > "$out"; echo 200 ;;
    "POST "*) echo '{}' > "$out"; echo 201 ;;
    "PATCH "*) echo '{}' > "$out"; echo 200 ;;
    *) echo '{}' > "$out"; echo 404 ;; esac; }
echo enforce > "$MODE_DIR/stranded"
out="$(stranded_tick 2>&1)"; echo "$out" | sed 's/^/  | /'
check "stranded run is created again as <run>-resume1" "grep -q '^POST .*pipelineruns ' '$w/k8s.log' && [ \"\$(grep -c '^POST ' '$w/k8s.log')\" = 1 ]"
check "the new run is waiting, class stranded, resume-of the old one" "jq -e '.metadata.name == \"gone-run-resume1\" and .spec.status == \"PipelineRunPending\" and .metadata.labels[\"ai-factory/failure-class\"] == \"stranded\" and .metadata.annotations[\"ai-factory/resume-of\"] == \"gone-run\" and .metadata.annotations[\"ai-factory/delivery\"] == \"d1\" and (.metadata.labels | has(\"tekton.dev/pipeline\") | not)' '$STATE/stranded/new.json' >/dev/null"
check "the old run is cancelled, and only it" "[ \"\$(grep '^PATCH ' '$w/k8s.log' | wc -l)\" = 1 ] && grep -q '^PATCH .*pipelineruns/gone-run .*Cancelled' '$w/k8s.log'"
check "node still exists / fresh / other reason: untouched" "! grep -q 'live-run\|fresh-run\|other-run' <<<\"\$(grep '^POST \|^PATCH ' '$w/k8s.log')\""
check "used-up chain (resume3) is left and said so" "grep -q 'max-run-resume3.*used up' <<<\"\$out\" && ! grep -q 'max-run-resume4' '$w/k8s.log'"
check "the log line factory.stranded is written" "grep -q 'factory.stranded {\"run\":\"gone-run\"' <<<\"\$out\""
: > "$w/k8s.log"; echo observe > "$MODE_DIR/stranded"; rm -f "$STATE/stranded/seen.txt"
out="$(stranded_tick 2>&1)"
check "observe writes nothing" "! grep -q '^POST \|^PATCH ' '$w/k8s.log' && grep -q 'observe: would cancel gone-run' <<<\"\$out\""
: > "$w/k8s.log"; echo off > "$MODE_DIR/stranded"
stranded_tick >/dev/null 2>&1
check "off reads nothing" "[ ! -s '$w/k8s.log' ]"
echo "$fails failed"; exit $((fails > 0))
