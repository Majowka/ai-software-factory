#!/usr/bin/env bash
# Plan of an issue whose body already is a plan (plan-spec.sh, CLAUDE_MODEL_PLAN_SPEC): detection, escalation, size floor.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
export AGENT_CONFIG_DIR="$t" PLAN_OUT="$t"
source "$root/agents/agent-config/plan-spec.sh"
is_bug() { return 1; }; factory_size() { :; }
fail() { echo "FAIL: $1"; exit 1; }

printf '## What\nx\n## Files to Modify (only this task)\n- src/a.tsx\n- src/b.ts\n## Steps\n1. do\n## Verification\nnpm test\n' > "$t/issue.txt"
echo 'CLAUDE_MODEL_PLAN_SPEC=' > "$t/routing.env"; if plan_spec_body "$t/issue.txt"; then fail "flag empty must be off"; fi
echo 'CLAUDE_MODEL_PLAN_SPEC=haiku' > "$t/routing.env"; plan_spec_body "$t/issue.txt" || fail "full template not detected"
( is_bug() { return 0; }; ! plan_spec_body "$t/issue.txt" ) || fail "a bug is planned as before"
( factory_labels() { echo "engine-plan:opencode"; }; ! plan_spec_body "$t/issue.txt" ) || fail "another engine by label is planned as before"
( factory_size() { echo "m human"; }; ! plan_spec_body "$t/issue.txt" ) || fail "a set size is planned as before"
sed '/^## Steps/d' "$t/issue.txt" > "$t/nosteps.txt"; if plan_spec_body "$t/nosteps.txt"; then fail "no Steps"; fi
sed 's|^- src/b.ts|- src/b.ts src/c.ts src/d.ts src/e.ts src/f.ts src/g.ts|' "$t/issue.txt" > "$t/many.txt"
if plan_spec_body "$t/many.txt"; then fail "more than 6 files"; fi
awk '{print} /^## Files/ {for (i = 1; i <= 8; i++) printf "- frontend/public/locales/x%d/a.json\n- frontend/src/x%d.test.ts\n", i, i}' "$t/issue.txt" > "$t/l10n.txt"
plan_spec_body "$t/l10n.txt" || fail "tests and translations counted against the file limit"
echo "plan-spec-body-test: detection ok"

plan_spec_escalate || fail "no plan must escalate"
echo "### Implementation plan" > "$t/plan.md"
plan_spec_escalate || fail "no plan.json must escalate"
j() { printf '{"size":"%s","confidence":"%s","files":[%s]}\n' "$1" "${3:-high}" "$2" > "$t/plan.json"; }
j S '"a.ts"'; if plan_spec_escalate; then fail "S with 1 file escalated"; fi
j M '"a","b","c","d","e","f","x.test.ts","public/locales/pl/a.json"'; if plan_spec_escalate; then fail "tests and translations counted"; fi
j M '"a","b","c","d","e","f","g"'; plan_spec_escalate || fail "7 files must escalate"
j M '"a"' low; plan_spec_escalate || fail "low confidence must escalate"
j L '"a"'; plan_spec_escalate || fail "size L must escalate"
j M '"a"'; echo q > "$t/questions.md"; plan_spec_escalate || fail "questions must escalate"; rm "$t/questions.md"
echo "plan-spec-body-test: escalation ok"

j S '"a"'; plan_spec_floor; [ "$(jq -r .size "$t/plan.json")" = M ] || fail "S not raised to M"
j M '"a"'; plan_spec_floor; [ "$(jq -r .size "$t/plan.json")" = M ] || fail "M changed"
grep -q 'plan_spec_body /workspace/issue.txt' "$root/tekton/pipeline-issue-agent.yaml" || fail "not used by the pipeline"
echo "plan-spec-body-test: floor ok"
