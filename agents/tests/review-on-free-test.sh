#!/usr/bin/env bash
# Review on the free model as the last resort (REVIEW_ON_FREE): the dispatcher admits automatic reviews in free_only mode (after every fix, at most
# REVIEW_FREE_MAX at a time), the review pipeline switches to opencode-free only when every paid engine is blocked and the run has a Free egress IP,
# and the free model is the one the factory already uses for private code.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
d="$repo_root/tekton/deployment-run-dispatcher.yaml"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
# 1. the plan filter of free_only: with REVIEW_ON_FREE=on a review stays in the plan, fixes keep the lead, the rest stays out
grep -q 'select($freeonly == 0 or ($revfree == "on" and .review != null and (.afterfree | not)) or (.review == null and ((.pipe == "pr-comment-agent"' "$d" || fail "dispatcher: the free_only filter does not admit reviews under REVIEW_ON_FREE"
sel='[.[] | select($freeonly == 0 or ($revfree == "on" and .review != null and (.afterfree | not)) or (.review == null and (.pipe == "pr-comment-agent"))) | .name]'
runs='[{"name":"rev","review":"A:o/r#1","pipe":"pr-review-agent","afterfree":false},{"name":"paid","review":"A:o/r#2","pipe":"pr-review-agent","afterfree":true},{"name":"fix","review":null,"pipe":"pr-comment-agent"},{"name":"issue","review":null,"pipe":"issue-agent"}]'
got="$(jq -c --argjson freeonly 1 --arg revfree on "$sel" <<<"$runs")"; [ "$got" = '["rev","fix"]' ] || fail "free_only + REVIEW_ON_FREE=on: the follow-up review (after-free) must wait for a paid engine: $got"
got="$(jq -c --argjson freeonly 1 --arg revfree off "$sel" <<<"$runs")"; [ "$got" = '["fix"]' ] || fail "free_only + REVIEW_ON_FREE=off: $got"
got="$(jq -c --argjson freeonly 0 --arg revfree off "$sel" <<<"$runs")"; [ "$got" = '["rev","paid","fix","issue"]' ] || fail "not free_only (the engine is back): the queued paid review starts like any review: $got"
ok "free_only plan: reviews join only under REVIEW_ON_FREE=on; off keeps the old rule"
# 2. fixes first, reviews last, and at most REVIEW_FREE_MAX at a time (a review never takes a normal free start)
grep -q 'sort_by(\[($freeonly == 1 and .review != null), ' "$d" || fail "dispatcher: in free_only a review sorts after every fix"
grep -q 'elif \[ "$free_only" = 1 \] && \[\[ "$run" == pr-review-agent-\* \]\]; then continue' "$d" || fail "dispatcher: in free_only a review that finds no review slot must not use a normal free start"
grep -q 'REVIEW_FREE_MAX=' "$d" && grep -q '^REVIEW_FREE_MAX=1' "$repo_root/agents/agent-config/routing.env" || fail "REVIEW_FREE_MAX missing"
ok "free_only: fixes first, reviews in the review lane only, REVIEW_FREE_MAX=1"
# 3. the review pipeline: free only when every paid engine is blocked, the run has a Free IP, REVIEW_ON_FREE=on
for p in tekton/pipeline-pr-review-agent.yaml tekton/components/stateless-review/pipeline.yaml; do
  f="$repo_root/$p"
  grep -q 'OPENCODE_FREE_EXPECTED_EGRESS_IP:-}" \] && \[ -f /config/llm-slot.sh \]' "$f" || fail "$p: no Free egress IP condition"
  grep -q 'for e in opencode claude claude-api agy; do' "$f" || fail "$p: every paid engine must be checked"
  grep -q 'case "$ENGINE" in opencode|opencode-free|claude|claude-api|agy)' "$f" && grep -q 'REVIEW_ENGINE_LABEL" in opencode|opencode-free|claude|claude-api|agy)' "$f" || fail "$p: opencode-free not accepted"
done
grep -q 'opencode|opencode-free|claude|claude-api|agy) engine="$AGENT_ENGINE_FIXED"' "$repo_root/agents/agent-config/agent-run.sh" || fail "agent-run.sh: opencode-free not accepted as a fixed engine"
python3 "$repo_root/tekton/gen-stateless-review.py" --check || fail "stateless pipeline is stale"
ok "pipeline: opencode-free only with every paid engine blocked and a Free egress IP"
# 4. the model is the one the factory already sends private code to, with the longer cap for a review
grep -q '^OPENCODE_FREE_MODEL=opencode/deepseek-v4.1-flash-free' "$repo_root/agents/agent-config/routing.env" || fail "OPENCODE_FREE_MODEL changed"
grep -q '^OPENCODE_FREE_MAX_SECONDS_REVIEW=900' "$repo_root/agents/agent-config/routing.env" || fail "review cap on free missing"
ok "model unchanged (deepseek-v4.1-flash-free), review cap 900 s"
grep -q 'afterfree: ((.metadata.annotations\["ai-factory/review-for"\] // "") == "after-free")' "$d" || fail "dispatcher: afterfree flag missing"
ok "the follow-up review (review_for after-free) never starts on the free model, starts normally when a paid engine is back"
grep -qF 'review_suffix' "$repo_root/tekton/eventlistener-new-issue.yaml" && grep -qF '$(extensions.review_suffix)' "$repo_root/tekton/triggerbinding-factory-review.yaml" || fail "the paid follow-up has no run name of its own (-paid)"
grep -qF '$by.afterfree and ($by.name == ($r.name + "-paid"))' "$d" || fail "dispatcher: the paid follow-up would supersede (cancel) the free review that requests it"
grep -qF 'and (.afterfree | not) then "F:' "$d" && grep -qF 'or .afterfree or .ci_ok' "$d" || fail "dispatcher: the follow-up is limited by the daily review count or waits for CI"
grep -qF 'nrev_wait' "$d" && grep -qF '[ "$nrev_wait" -le "$free" ] || rfree=0' "$d" || fail "dispatcher: a free review may take the slot of a waiting fix"
grep -qF 'OPENCODE_FREE_MAX_SECONDS_REVIEW' "$repo_root/agents/agent-config/agent-run.sh" || fail "agent-run: the free review cap is not applied"
for f in tekton/pipeline-pr-review-agent.yaml tekton/components/stateless-review/pipeline.yaml; do
  grep -qF '"$ENG" != opencode-free ] && [ -s /workspace/out/review.md ]' "$repo_root/$f" || fail "$f: a failed free review is recovered and posted"
done
ok "own run name for the follow-up, no self-cancel, no daily limit or CI wait for it, fixes before reviews in capacity, review cap applied, no late recovery on free"
echo "review-on-free tests passed"
