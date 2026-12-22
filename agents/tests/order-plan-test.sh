#!/usr/bin/env bash
# Table test of order_plan in tekton/deployment-run-dispatcher.yaml: the start order of waiting runs by priority
# (0 canary run, 1 pull request run, 2 aged automatic review, 3 new claim, 4 automatic review), the plan order inside one;
# `fair` puts the oldest run first. The age of a run never lifts it above its class.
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
  'issue-comment-agent-run-n2 o/r#3 -' \
  'pr-review-agent-run-a2 - A:o/r#6 aged' \
  'pr-comment-agent-run-p2 o/r#4 - canary' \
  'pr-review-agent-run-a3 - A:o/r#9 canary' \
  'pr-comment-agent-run-p3 o/r#7 -' \
  'issue-agent-run-n3 o/r#8 -' \
  | order_plan | awk '{print $1}' | tr '\n' ' ')"
# repairs of pull requests first, then an aged review, then new claims, then the other reviews; the canary run (marked canary, a review too) goes first
want='pr-comment-agent-run-p2 pr-review-agent-run-a3 pr-comment-agent-run-p1 pr-comment-agent-run-p3 pr-review-agent-run-a2 issue-agent-run-n1 issue-comment-agent-run-n2 issue-agent-run-n3 pr-review-agent-run-a1 '
[ "$got" = "$want" ] || fail "order: got '$got', want '$want'"
# A queue after a block of 5 days: the plan lines come oldest first and every run is old, none is marked. Repairs of pull requests still
# go before new claims; with fair = 1 the oldest run (an issue) goes first, the rest in class order.
queue=$(printf '%s\n' 'issue-agent-run-o1 o/r#1 -' 'pr-comment-agent-run-o2 o/r#2 -' 'issue-comment-agent-run-o3 o/r#3 -' 'pr-comment-agent-run-o4 o/r#4 -' 'pr-review-agent-run-o5 - A:o/r#5')
got="$(printf '%s\n' "$queue" | order_plan | awk '{print $1}' | tr '\n' ' ')"
want='pr-comment-agent-run-o2 pr-comment-agent-run-o4 issue-agent-run-o1 issue-comment-agent-run-o3 pr-review-agent-run-o5 '
[ "$got" = "$want" ] || fail "old queue: got '$got', want '$want'"
got="$(printf '%s\n' "$queue" | order_plan 1 | awk '{print $1}' | tr '\n' ' ')"
want='issue-agent-run-o1 pr-comment-agent-run-o2 pr-comment-agent-run-o4 issue-comment-agent-run-o3 pr-review-agent-run-o5 '
[ "$got" = "$want" ] || fail "fair: got '$got', want '$want'"
[ -z "$(printf '' | order_plan)" ] || fail "empty plan"
# The counter of the fair start (default RUN_FAIR_EVERY 4): three ordinary starts, then the oldest run is due; its start resets the counter.
eval "$(awk '/^            fair_due\(\) /,/^            fair_count\(\) /' "$repo_root/tekton/deployment-run-dispatcher.yaml" | sed 's/^            //')"
unset RUN_FAIR_EVERY; fair_n=0
for i in 1 2 3; do ! fair_due || fail "fair due after $((i - 1)) starts"; fair_count "r$i" "o1"; done
fair_due || fail "fair not due after 3 starts (default 4)"
fair_count o1 o1; [ "$fair_n" = 0 ] || fail "fair start does not reset the counter"
! fair_due || fail "fair due right after a fair start"
RUN_FAIR_EVERY=2; fair_count r9 ""; fair_due || fail "fair not due after 1 start (RUN_FAIR_EVERY=2)"
fair_count r9 ""; [ "$fair_n" = 2 ] || fail "counter not incremented when the oldest did not start"
echo "order-plan ok"
