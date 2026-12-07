#!/usr/bin/env bash
# Table test of order_plan in tekton/deployment-run-dispatcher.yaml: the start order of waiting runs by priority
# (0 aged pull request run, 1 other aged run, 2 pull request run, 3 new claim, 4 automatic review), the plan order inside one.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fn="$(awk '/^            order_plan\(\) \{/,/^            \}/' "$repo_root/tekton/deployment-run-dispatcher.yaml" | sed 's/^            //')"
[ -n "$fn" ] || { echo "FAIL: order_plan not found" >&2; exit 1; }
eval "$fn"
fail() { echo "FAIL: $*" >&2; exit 1; }
got="$(printf '%s\n' \
  'issue-agent-run-n1 o/r#1 -' \
  'pr-review-agent-run-a1 - A:o/r#5' \
  'pr-comment-agent-run-p1 o/r#2 -' \
  'issue-comment-agent-run-n2 o/r#3 - aged' \
  'pr-review-agent-run-a2 - A:o/r#6 aged' \
  'pr-comment-agent-run-p2 o/r#4 - aged' \
  'pr-comment-agent-run-p3 o/r#7 -' \
  'issue-agent-run-n3 o/r#8 -' \
  | order_plan | awk '{print $1}' | tr '\n' ' ')"
# pr-review-agent runs are "pr-" runs too (priority 0 when aged, in plan order with p2)
want='pr-review-agent-run-a2 pr-comment-agent-run-p2 issue-comment-agent-run-n2 pr-comment-agent-run-p1 pr-comment-agent-run-p3 issue-agent-run-n1 issue-agent-run-n3 pr-review-agent-run-a1 '
[ "$got" = "$want" ] || fail "order: got '$got', want '$want'"
[ -z "$(printf '' | order_plan)" ] || fail "empty plan"
echo "order-plan ok"
