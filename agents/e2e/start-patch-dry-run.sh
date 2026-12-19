#!/usr/bin/env bash
# Start patches of the run-dispatcher against a REAL Tekton API server (kubectl patch --dry-run=server, nothing is changed): a Pending
# PipelineRun is started by a merge patch of its spec.status (+ labels/annotations). Tekton 1.6 refuses a patch that changes anything else in the
# spec of a run ("only status updates are allowed: spec", HTTP 400, 41 times on 2026-12-19, 22 runs stayed Pending, asf#720).
# Usage: start-patch-dry-run.sh <dir with free-pinned.json free-recreated.json normal.json> (agents/tests/engine-block-matrix-test.sh PATCH_OUT_DIR)
# Needs kubectl on a cluster with Tekton Pipelines (CI: kind, .github/workflows/engine-fallback-e2e.yml). Namespace: DRYRUN_NS (default factory-dryrun).
#   normal -> must be ACCEPTED; free-recreated (create of the pinned run) -> must be ACCEPTED
#   control (changes spec.params) -> must be REFUSED, or the webhook does not judge dry-runs and this test proves nothing
#   free-pinned (egress pinning in the pod template) -> reported; refused is expected on Tekton >= 1.6 (that is why the fallback exists)
set -uo pipefail
dir="${1:?patch directory}"; ns="${DRYRUN_NS:-factory-dryrun}"; run=dryrun-pending
fail=0
kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns" >/dev/null || exit 2
kubectl -n "$ns" delete pipelinerun "$run" --ignore-not-found >/dev/null
kubectl -n "$ns" create -f - >/dev/null <<YAML || { echo "cannot create the Pending PipelineRun" >&2; exit 2; }
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata: {name: $run}
spec:
  status: PipelineRunPending
  pipelineSpec:
    tasks:
      - name: t
        taskSpec: {steps: [{name: s, image: busybox, script: "true"}]}
YAML
try() { # name file -> prints the API answer, returns kubectl's status
  kubectl -n "$ns" patch pipelinerun "$run" --type merge --patch-file "$2" --dry-run=server -o name 2>&1
}
for n in normal; do
  [ -s "$dir/$n.json" ] || { echo "FAIL missing $dir/$n.json"; fail=1; continue; }
  if out="$(try "$n" "$dir/$n.json")"; then echo "ok   $n start patch accepted by dry-run=server: $out"
  else echo "FAIL $n start patch refused by the API server: $out"; fail=1; fi
done
echo '{"spec":{"params":[{"name":"x","value":"y"}]}}' > "$dir/control.json"
if out="$(try control "$dir/control.json")"; then echo "FAIL control patch (spec.params) was accepted: dry-run=server does not enforce the Tekton spec check, the test proves nothing: $out"; fail=1
elif grep -q "only status updates are allowed" <<<"$out"; then echo "ok   control: a spec change is refused as in production ($(tr '\n' ' ' <<<"$out" | cut -c1-160))"
else echo "FAIL control refused for another reason: $out"; fail=1; fi
if [ -s "$dir/free-pinned.json" ]; then
  if out="$(try pinned "$dir/free-pinned.json")"; then echo "note free-pinned (egress pinning) is ACCEPTED by this Tekton: the fallback of #720 is not needed here"
  else echo "note free-pinned (egress pinning) is refused as expected: $(tr '\n' ' ' <<<"$out" | cut -c1-160)"; fi
fi
# What the dispatcher does instead (asf: re-create): the Pending run is deleted and created again WITH the pod template pinning and without spec.status.
# The API server must ACCEPT that create (a create is not a "status update", the webhook validates the whole spec).
if [ -s "$dir/free-recreated.json" ]; then
  jq --arg ns "$ns" '.apiVersion = "tekton.dev/v1" | .kind = "PipelineRun" | .metadata.namespace = $ns | .metadata.name = "dryrun-recreated"
    | .spec.pipelineSpec = {tasks: [{name: "t", taskSpec: {steps: [{name: "s", image: "busybox", script: "true"}]}}]} | del(.spec.pipelineRef, .spec.params)' \
    "$dir/free-recreated.json" > "$dir/free-recreated-dryrun.json"
  if out="$(kubectl create --dry-run=server -f "$dir/free-recreated-dryrun.json" -o name 2>&1)"; then echo "ok   free-recreated (pinned create) accepted by dry-run=server: $out"
  else echo "FAIL free-recreated (pinned create) refused by the API server: $out"; fail=1; fi
else echo "FAIL missing $dir/free-recreated.json"; fail=1; fi
kubectl -n "$ns" delete pipelinerun "$run" --ignore-not-found >/dev/null
exit "$fail"
