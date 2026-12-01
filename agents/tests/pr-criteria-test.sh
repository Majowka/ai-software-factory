#!/usr/bin/env bash
# A comment on a pull request that asks for several things (test #4, 2026-12-01: fix counters in sender.go and update
# two tests, the agent changed one and the self-review did not notice) goes through the acceptance-criteria mechanism:
#  1. plan-spec.sh has PLAN_PR_CRITERIA_RULES / _IMPLEMENT (one criterion per requested point);
#  2. pr-comment-agent's plan step asks for the criteria (and sources plan-spec.sh before it builds the prompt), its
#     agent step hands the criteria to the implementer;
#  3. the self-review of verify-build checks every requested point of the task, with or without criteria.
# Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(root + "/agents/configmap-agent-config.yaml"))["data"]
open(w + "/plan-spec.sh", "w").write(d["plan-spec.sh"])
p = yaml.safe_load(open(root + "/tekton/pipeline-pr-comment-agent.yaml"))
for t in p["spec"]["tasks"]:
    for s in t.get("taskSpec", {}).get("steps", []):
        open(w + "/pr-%s-%s.sh" % (t["name"], s["name"]), "w").write(s.get("script", ""))
v = yaml.safe_load(open(root + "/tekton/task-verify-build.yaml"))["spec"]["steps"]
open(w + "/verify.sh", "w").write("\n".join(s.get("script", "") for s in v))
PY
for v in PLAN_PR_CRITERIA_RULES PLAN_PR_CRITERIA_IMPLEMENT; do
  bash -c 'set -u; source "$1" >/dev/null 2>&1; [ -n "${!2:-}" ]' _ "$w/plan-spec.sh" "$v" && ok "$v is set" || bad "$v is not set"
done
bash -c 'source "$1"; grep -q "one numbered line for every accepted point" <<<"$PLAN_PR_CRITERIA_RULES" && grep -q "Not testable" <<<"$PLAN_PR_CRITERIA_RULES"' _ "$w/plan-spec.sh" \
  && ok "rules ask for one criterion per point, with test or Not testable" || bad "rules text"
plan="$(grep -l 'PLAN_PROMPT=' "$w"/pr-*.sh | head -n 1)"
[ -n "$plan" ] || bad "no plan step with PLAN_PROMPT"
# the plan prompt uses ${PLAN_PR_CRITERIA_RULES} under set -u: plan-spec.sh must be sourced before PLAN_PROMPT is built
src_line="$(grep -n 'source /config/plan-spec.sh' "$plan" | head -n 1 | cut -d: -f1)"
prompt_line="$(grep -n '^PLAN_PROMPT=' "$plan" | head -n 1 | cut -d: -f1)"
[ -n "$src_line" ] && [ "$src_line" -lt "$prompt_line" ] && ok "plan-spec.sh is sourced before the plan prompt" || bad "plan-spec.sh sourced after the plan prompt"
grep -q '\${PLAN_PR_CRITERIA_RULES}' "$plan" && ok "plan prompt asks for acceptance criteria" || bad "plan prompt lacks the criteria rules"
agent="$(grep -l 'PLAN_PR_CRITERIA_IMPLEMENT' "$w"/pr-*.sh | head -n 1)"
[ -n "$agent" ] && ok "agent step hands the criteria to the implementer" || bad "agent step lacks PLAN_PR_CRITERIA_IMPLEMENT"
grep -q "5b. Requested points, always" "$w/verify.sh" && ok "self-review checks every requested point" || bad "self-review lacks the requested-points check"
grep -q "Known limitations" "$w/verify.sh" && grep -q 'scope: partial' "$w/verify.sh" && ok "deliberately partial scope is not a remark" || bad "no exception for partial scope"
grep -q "even when the plan has no acceptance criteria" "$w/verify.sh" && ok "...also without criteria" || bad "requested-points check depends on criteria"
[ "$fail" -eq 0 ] && echo "all tests passed" || { echo "tests failed"; exit 1; }
