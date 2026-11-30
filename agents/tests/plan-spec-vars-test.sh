#!/usr/bin/env bash
# The plan and agent steps of issue-agent and issue-comment-agent run under `set -u` and use ${PLAN_*} variables of
# plan-spec.sh (agents/configmap-agent-config.yaml). A variable that a pipeline uses and plan-spec.sh no longer defines
# fails the step ("PLAN_CRITERIA_RULES: unbound variable", 2026-11-30). Every ${PLAN_*} used in tekton/ must be set,
# non-empty, by plan-spec.sh. Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$w/plan-spec.sh" <<'PY'
import sys, yaml
open(sys.argv[2], "w").write(yaml.safe_load(open(sys.argv[1]))["data"]["plan-spec.sh"])
PY
vars="$(grep -ohE '\$\{PLAN_[A-Z_]+\}' "$repo_root"/tekton/*.yaml | sort -u | tr -d '${}')"
[ -n "$vars" ] || { echo "FAIL no \${PLAN_*} found in tekton/ (test out of date?)"; exit 1; }
for v in $vars; do
  if bash -c 'set -u; source "$1" >/dev/null 2>&1; [ -n "${!2:-}" ]' _ "$w/plan-spec.sh" "$v"; then
    echo "ok   $v is set by plan-spec.sh"
  else
    echo "FAIL $v is used in tekton/ but not set by plan-spec.sh"; fails=$((fails + 1))
  fi
done
if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
