#!/usr/bin/env bash
# Stateless review (P1, tekton/components/stateless-review): the generated pipeline is up to date and keeps its guarantees;
# the fix round left by publish is rebuilt and checked before it is sent (factory-event.sh).
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

python3 "$repo_root/tekton/gen-stateless-review.py" --check || fail "generated pipeline is stale"

python3 - "$repo_root" "$w" <<'PY' || fail "pipeline guarantees"
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
p = yaml.safe_load(open(f"{root}/tekton/components/stateless-review/pipeline.yaml", encoding="utf-8"))
tasks = {t["name"]: t for t in p["spec"]["tasks"]}
assert list(tasks) == ["authorize", "review"], "the NetworkPolicy selects the task name review"
steps = {s["name"]: s for s in tasks["review"]["taskSpec"]["steps"]}
for name, s in steps.items():
    for m in s.get("volumeMounts", []):
        if m["name"] == "trusted":
            assert m.get("readOnly", False) == (name != "load"), f"trusted must be writable in load only: {name}"
assert any(m.get("subPath") == "repo" and m.get("readOnly") for m in steps["review"]["volumeMounts"]), "checkout read-only for the agent"
secrets = {e["valueFrom"]["secretKeyRef"]["name"] for e in steps["review"]["env"] if "valueFrom" in e}
assert "github-app" not in secrets and "factory-run-log" not in secrets, f"agent step holds {secrets}"
assert "FACTORY_WEBHOOK_SECRET" not in [e["name"] for e in steps["publish"]["env"]]
for s in steps.values():
    for e in s.get("env", []):
        assert "$(tasks." not in e.get("value", ""), "no task result inside the pod"
assert ': > "$(results.event.path)"' in steps["publish"]["script"]
assert all("results" not in str(x.get("params", "")) for x in p["spec"]["finally"] if x["name"] == "report-failure")
open(f"{w}/factory-event.sh", "w", newline="\n").write(open(f"{root}/agents/agent-config/factory-event.sh", encoding="utf-8").read())
PY

. "$w/factory-event.sh"
factory_event() { printf '%s' "$2" > "$w/sent.json"; }
export REPO_FULL_NAME=o/r PR_NUMBER=7
ev() { jq -cn --arg url "$1" --arg base "${2:-main}" '{id: "123", url: $url, title: "t", base: $base, round: "1", max: "2", body: "evil"}'; }
factory_send_review_fix "$(ev https://github.com/o/r/pull/7#pullrequestreview-123)" || fail "a good event is not sent"
[ "$(jq -r '[.repository.full_name, .pull_request.number, .review.id] | @tsv' "$w/sent.json" | tr -d '\r')" = "$(printf 'o/r\t7\t123')" ] || fail "payload fields"
jq -r .comment_body "$w/sent.json" | grep -q 'automatic round 1 of 2' || fail "body not rebuilt"
grep -q evil "$w/sent.json" && fail "text of the event taken as it is"
rm "$w/sent.json"
factory_send_review_fix "$(ev 'https://github.com/o/r/pull/7#x' 'release/a+b@1')" || fail "a valid branch name is refused"
rm "$w/sent.json"
for bad in 'https://github.com/o/other/pull/7#x' 'https://github.com/o/r/pull/70#x' 'https://github.com/o/r/pull/7#x y'; do
  factory_send_review_fix "$(ev "$bad")" 2>/dev/null && fail "accepted url $bad"
done
factory_send_review_fix "$(ev 'https://github.com/o/r/pull/7#x' 'main; rm -rf')" 2>/dev/null && fail "accepted base"
[ ! -e "$w/sent.json" ] || fail "a rejected event was sent"
# report-failure: the agents' log is rebuilt from the result summary of the task review, only after record-summary exited 0
python3 - "$repo_root" "$w" <<'PY' || fail "report-failure filter extraction"
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
t = yaml.safe_load(open(f"{root}/tekton/task-report-failure.yaml", encoding="utf-8"))
script = next(s["script"] for s in t["spec"]["steps"] if "record-summary" in s.get("script", ""))
head = "jq -r '"
start = script.index(head + ".items[] | select(.metadata.labels[\"tekton.dev/pipelineTask\"] == \"review\")") + len(head)
open(f"{w}/rebuild.jq", "w").write(script[start:script.index("' /tmp/taskruns.json", start)])
nstart = script.index("jq -e '") + len("jq -e '")
open(f"{w}/net.jq", "w").write(script[nstart:script.index("' /tmp/taskruns.json", nstart)])
PY
tr_json() { # tr_json <exit code of record-summary>
  jq -cn --argjson c "$1" '{items: [{metadata: {labels: {"tekton.dev/pipelineTask": "review"}},
    status: {steps: [{name: "record-summary", terminated: {exitCode: $c}}],
      results: [{name: "summary", value: "{\"agents\":[{\"task\":\"a\",\"err\":\"boom\"}]}"}]}}]}'
}
[ "$(tr_json 0 | jq -r -f "$w/rebuild.jq" | jq -r .err)" = boom ] || fail "agents' log not rebuilt from summary"
[ -z "$(tr_json 1 | jq -r -f "$w/rebuild.jq")" ] || fail "agents' log rebuilt although record-summary failed"
# publish could not reach GitHub: the summary says net: true, report-failure writes out/net-error (resume_class reads it as network)
tr_net() { # tr_net <exit code of record-summary> <summary>
  jq -cn --argjson c "$1" --arg s "$2" '{items: [{metadata: {labels: {"tekton.dev/pipelineTask": "review"}},
    status: {steps: [{name: "record-summary", terminated: {exitCode: $c}}], results: [{name: "summary", value: $s}]}}]}'
}
tr_net 0 '{"agents":[],"net":true}' | jq -e -f "$w/net.jq" >/dev/null || fail "summary net: true not detected"
tr_net 0 '{"agents":[]}' | jq -e -f "$w/net.jq" >/dev/null && fail "net detected without net: true"
tr_net 1 '{"agents":[],"net":true}' | jq -e -f "$w/net.jq" >/dev/null && fail "net read although record-summary failed"
python3 - "$repo_root" <<'PY' || fail "stateless publish workspace writable"
import sys, yaml
p = yaml.safe_load(open(f"{sys.argv[1]}/tekton/components/stateless-review/pipeline.yaml", encoding="utf-8"))
steps = {s["name"]: s for s in next(t for t in p["spec"]["tasks"] if t["name"] == "review")["taskSpec"]["steps"]}
w = next(m for m in steps["publish"]["volumeMounts"] if m["name"] == "work")
assert not w.get("readOnly"), "publish must be able to write out/net-error"
PY
echo "stateless-review test passed"
