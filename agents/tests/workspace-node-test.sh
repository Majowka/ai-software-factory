#!/usr/bin/env bash
# Workspaces on one node: the pipelines' volumeClaimTemplates are local-path volumes (node-bound, WaitForFirstConsumer)
# and Tekton's coschedule is disabled, so the first pod that uses a volume binds it to its node. A task that uses
# `skills` and `work` can only run where both are. So in a pipeline with both, every task that uses `work` must also
# use `skills`, or run after (directly or not) a task that uses both. Otherwise `work` can be bound on another node
# and the agent task stays Pending for ever (issue-agent-6705354965, 2026-11-30). Needs python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 - "$repo_root"/tekton/pipeline-*.yaml <<'PY'
import sys, yaml
fails = 0
for f in sys.argv[1:]:
    d = yaml.safe_load(open(f))
    names = {w["name"] for w in d["spec"].get("workspaces", [])}
    if not {"skills", "work"} <= names:
        continue
    tasks = {t["name"]: t for t in d["spec"]["tasks"]}
    uses = {n: {w["workspace"] for w in t.get("workspaces", [])} for n, t in tasks.items()}
    def ancestors(n, seen=None):
        seen = set() if seen is None else seen
        for a in tasks[n].get("runAfter", []) or []:
            if a not in seen:
                seen.add(a); ancestors(a, seen)
        return seen
    for n, u in uses.items():
        if "work" in u and "skills" not in u and not any({"skills", "work"} <= uses[a] for a in ancestors(n)):
            print(f"FAIL {f.split('/')[-1]}: task {n} uses work without skills and before any task that uses both")
            fails += 1
    # fetch-skills with an empty skills-artifact must be skipped, not fail (oras pull "" is an error)
    fs = tasks.get("fetch-skills")
    if fs is not None:
        w = fs.get("when") or []
        ok = any(x.get("input") == "$(params.skills-artifact)" and x.get("operator") == "notin" and "" in x.get("values", []) for x in w)
        if not ok:
            print(f"FAIL {f.split('/')[-1]}: fetch-skills has no when guard on an empty skills-artifact")
            fails += 1
    # finally tasks run after all tasks
    print(f"ok   {f.split('/')[-1]}: work is first bound by a pod that also has skills")
sys.exit(1 if fails else 0)
PY
rc=$?
[ "$rc" -eq 0 ] && echo "all tests passed" || { echo "test(s) failed"; exit 1; }
