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
# the headings of real issue bodies (mesh-manager, 2026-12-22)
printf '## What\nx\n## Files to Modify\n- src/a.tsx\n## Implementation Steps\n1. do\n## Acceptance Criteria\nok\n' > "$t/real.txt"
plan_spec_body "$t/real.txt" || fail "Implementation Steps / Acceptance Criteria not detected"
printf '## What\nx\n## Files to Modify\n- src/a.tsx\n## Implementation Notes\nn\n## Acceptance Criteria\nok\n' > "$t/notes.txt"
if plan_spec_body "$t/notes.txt"; then fail "Implementation Notes must not count as Steps"; fi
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
# The reason goes to out/plan-spec (closed set, run log field plan_esc)
rs() { plan_spec_escalate; head -n 1 "$t/plan-spec"; }
j S '"a"'; [ "$(rs)" = kept ] || fail "reason kept: $(rs)"
j M '"a","b","c","d","e","f","g"'; [ "$(rs)" = files ] || fail "reason files: $(rs)"
j M '"a"' low; [ "$(rs)" = low_confidence ] || fail "reason low_confidence"
j L '"a"'; [ "$(rs)" = size_l ] || fail "reason size_l"
echo q > "$t/questions.md"; [ "$(rs)" = questions ] || fail "reason questions"; rm "$t/questions.md"
echo '{' > "$t/plan.json"; [ "$(rs)" = no_json ] || fail "reason no_json"
rm "$t/plan.md"; [ "$(rs)" = no_plan ] || fail "reason no_plan"
echo "### Implementation plan" > "$t/plan.md"
# record-run reads both closed sets again
rr="$root/tekton/task-record-run.yaml"
grep -q 'plan_esc=.*(kept|no_plan|questions|no_json|low_confidence|size_l|files)' "$rr" || fail "record-run: plan_esc closed set"
grep -q 'REVIEW_RESULT_OUT' "$root/agents/agent-config/review-publish.sh" && grep -q 'name: review-result' "$root/tekton/pipeline-pr-review-agent.yaml" && grep -q 'name: review-result' "$root/tekton/components/stateless-review/pipeline.yaml" || fail "review result not passed to the run log"
# producer of no_push: every failure branch of the push sets its reason, the publish step writes the file when nothing was pushed
pc="$root/tekton/pipeline-pr-comment-agent.yaml"
for r in factory_config fetch_failed conflict moved push_failed; do grep -q "NP_WHY=$r" "$pc" || fail "pr-comment: NP_WHY=$r not set"; done
grep -q 'NP_WHY=""' "$pc" || fail "pr-comment: NP_WHY not reset"
grep -q 'echo "${NP_WHY:-no_change}" > /workspace/out/no-push-reason' "$pc" || fail "pr-comment: no-push-reason not written"
grep -q 'no-push-reason' "$rr" || fail "record-run does not read no-push-reason"
echo "plan-spec-body-test: run log fields ok"

j S '"a"'; plan_spec_floor; [ "$(jq -r .size "$t/plan.json")" = M ] || fail "S not raised to M"
j M '"a"'; plan_spec_floor; [ "$(jq -r .size "$t/plan.json")" = M ] || fail "M changed"
grep -q 'plan_spec_body /workspace/issue.txt' "$root/tekton/pipeline-issue-agent.yaml" || fail "not used by the pipeline"
echo "plan-spec-body-test: floor ok"
