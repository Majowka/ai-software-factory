#!/usr/bin/env bash
# Test of the verdict of agents/canary/canary.sh (CronJob factory-canary): which run-log entries pass and which assertion fails.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
export CANARY_LIB=1
source "$repo_root/agents/canary/canary.sh"
bash -n "$repo_root/agents/canary/canary.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
impl() { # result lsp denied waits size
  jq -cn --arg r "$1" --argjson l "$2" --argjson d "$3" --argjson wt "$4" --arg s "$5" '{result: $r, size: $s, size_src: "human",
    agents: [{task: "plan", tools: {by: {lsp: 0}}}, {task: "implement", tools: {n: 30, by: {lsp: $l}, denied: $d, waits: $wt}}]}'
}
rev() { jq -cn --arg r "$1" '{result: $r}'; }
v() { canary_verdict "$w/i.json" "$w/r.json" "$1"; }
impl succeeded 3 0 0 s > "$w/i.json"; rev succeeded > "$w/r.json"
[ "$(v 600 | jq -c '[.pass, .failed]')" = '[true,[]]' ] || fail "good run refused: $(v 600)"
[ "$(v 901 | jq -c '.failed')" = '["time"]' ] || fail "slow run: $(v 901)"
impl succeeded 0 0 0 s > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["lsp"]' ] || fail "no lsp: $(v 600)"
impl succeeded 3 2 0 s > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["denied"]' ] || fail "denied: $(v 600)"
impl succeeded 3 0 4 s > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["waits"]' ] || fail "waits: $(v 600)"
impl succeeded 3 0 0 m > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["size"]' ] || fail "size: $(v 600)"
impl failed 3 0 0 s > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["implement-failed"]' ] || fail "failed implement: $(v 600)"
impl succeeded 3 0 0 s > "$w/i.json"; rev failed > "$w/r.json"; [ "$(v 600 | jq -c '.failed')" = '["review-failed"]' ] || fail "failed review: $(v 600)"
[ "$(canary_verdict "$w/i.json" /dev/null 600 | jq -c '.failed')" = '["review-missing"]' ] || fail "no review"
impl succeeded 0 1 0 s > "$w/i.json"; rev succeeded > "$w/r.json"; [ "$(v 1000 | jq -c '.failed')" = '["time","lsp","denied"]' ] || fail "several: $(v 1000)"
# run selection from `kubectl get pipelineruns -o json`
cat > "$w/runs.json" <<'JSON'
{"items": [
 {"metadata": {"name": "old", "creationTimestamp": "2026-12-03T01:00:00Z"}, "status": {"completionTime": "2026-12-03T01:05:00Z"},
  "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "7"}]}},
 {"metadata": {"name": "other-issue", "creationTimestamp": "2026-12-03T02:41:30Z"}, "status": {"completionTime": "2026-12-03T02:50:00Z"},
  "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "8"}]}},
 {"metadata": {"name": "other-repo", "creationTimestamp": "2026-12-03T02:41:30Z"}, "status": {"completionTime": "2026-12-03T02:50:00Z"},
  "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/x"}, {"name": "issue", "value": "7"}]}},
 {"metadata": {"name": "running", "creationTimestamp": "2026-12-03T02:42:00Z"}, "status": {},
  "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "7"}]}},
 {"metadata": {"name": "impl", "creationTimestamp": "2026-12-03T02:42:10Z"}, "status": {"completionTime": "2026-12-03T02:50:00Z"},
  "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "7"}]}},
 {"metadata": {"name": "review", "creationTimestamp": "2026-12-03T02:51:00Z"}, "status": {"completionTime": "2026-12-03T02:53:00Z"},
  "spec": {"pipelineRef": {"name": "pr-review-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "pr-number", "value": "9"}]}}
]}
JSON
[ "$(pick_run "$w/runs.json" issue-comment-agent o/c issue 7 2026-12-03T02:41:00Z)" = impl ] || fail "implement run selection: $(pick_run "$w/runs.json" issue-comment-agent o/c issue 7 2026-12-03T02:41:00Z)"
[ -z "$(pick_run "$w/runs.json" issue-comment-agent o/c issue 7 2026-12-03T03:00:00Z)" ] || fail "run older than start picked"
[ "$(pick_run "$w/runs.json" pr-review-agent o/c pr-number 9 2026-12-03T02:41:00Z)" = review ] || fail "review run selection"
[ -z "$(pick_run "$w/runs.json" pr-review-agent o/c pr-number 10 2026-12-03T02:41:00Z)" ] || fail "review of another PR picked"
echo "ok: canary verdict and run selection"
