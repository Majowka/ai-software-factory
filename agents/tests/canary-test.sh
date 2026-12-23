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
ran() { # engine [ran...]: an implement run without LSP calls
  impl succeeded 0 0 0 s | jq -c --arg e "$1" '.agents[1] += {engine: $e, ran: $ARGS.positional}' --args "${@:2}"
}
rev() { jq -cn --arg r "$1" '{result: $r}'; }
v() { canary_verdict "$w/i.json" "$w/r.json" "$1"; }
impl succeeded 3 0 0 s > "$w/i.json"; rev succeeded > "$w/r.json"
[ "$(v 600 | jq -c '[.pass, .failed]')" = '[true,[]]' ] || fail "good run refused: $(v 600)"
[ "$(v 901 | jq -c '.failed')" = '["time"]' ] || fail "slow run: $(v 901)"
impl succeeded 0 0 0 s > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["lsp"]' ] || fail "no lsp: $(v 600)"
ran agy "agy gemini" > "$w/i.json"; [ "$(v 600 | jq -c '[.pass, .failed]')" = '[true,[]]' ] || fail "agy without lsp refused: $(v 600)"
ran claude "claude (usage threshold)" "agy gemini" > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '[]' ] || fail "fallback to agy refused: $(v 600)"
ran agy "agy (quota used up)" "claude sonnet" > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '["lsp"]' ] || fail "fallback from agy to claude without lsp passed: $(v 600)"
ran agy > "$w/i.json"; [ "$(v 600 | jq -c '.failed')" = '[]' ] || fail "agy entry without ran: $(v 600)"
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

# EXIT trap cleanup: closes opened issue both on failed `@ai implement` comment (exit 2) and on normal main() return (#321)
mkdir -p "$w/bin"
cat > "$w/run-log.sh" <<'SH'
run_log_entry() { echo '{"result":"succeeded"}'; }
SH
cat > "$w/gh-token.sh" <<'SH'
echo dummy-token
SH
cat > "$w/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *"repos/o/c/issues "*-f\ title=*) echo 42; exit 0 ;;
  *"repos/o/c/issues/42/comments"*"@ai implement"*) [ "${FAIL_IMPL_COMMENT:-0}" = 1 ] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$w/bin/gh"

: > "$w/gh-early.log"
set +e
PATH="$w/bin:$PATH" CANARY_LIB="" CANARY_REPO=o/c DRY_RUN=true WAIT_S=0 POLL_S=0 \
  RUN_LOG_SH="$w/run-log.sh" GH_TOKEN_SH="$w/gh-token.sh" GH_LOG="$w/gh-early.log" FAIL_IMPL_COMMENT=1 \
  bash "$repo_root/agents/canary/canary.sh" >/dev/null 2>&1
rc_early=$?
set -e
[ "$rc_early" -eq 2 ] || fail "expected exit 2 on failed @ai implement comment, got $rc_early"
grep -q "PATCH repos/o/c/issues/42 -f state=closed" "$w/gh-early.log" || fail "EXIT trap did not close orphan issue on exit 2: $(cat "$w/gh-early.log")"

: > "$w/gh-normal.log"
set +e
PATH="$w/bin:$PATH" CANARY_LIB="" CANARY_REPO=o/c DRY_RUN=true WAIT_S=0 POLL_S=0 \
  RUN_LOG_SH="$w/run-log.sh" GH_TOKEN_SH="$w/gh-token.sh" GH_LOG="$w/gh-normal.log" FAIL_IMPL_COMMENT=0 \
  bash "$repo_root/agents/canary/canary.sh" >/dev/null 2>&1
set -e
grep -q "PATCH repos/o/c/issues/42 -f state=closed" "$w/gh-normal.log" || fail "EXIT trap did not close issue on normal main() return: $(cat "$w/gh-normal.log")"

# canary_engines_blocked: 0 while one paid engine is usable, else the nearest until (free per-IP Leases do not count)
now=1797000000
lease() { printf '{"metadata":{"labels":{"ai-factory/llm-block":"%s"},"annotations":{"ai-factory/until":"%s"}}}' "$1" "$2"; }
all="{\"items\":[$(lease opencode 2026-12-28T00:00:00Z),$(lease claude 2026-12-27T18:00:00Z),$(lease claude-api 2027-01-01T00:00:00Z),$(lease agy-claude 2026-12-25T22:41:51Z),$(lease agy-gemini 2026-12-26T22:44:16Z),$(lease opencode-free-1 2026-12-23T09:00:00Z)]}"
echo "$all" > "$w/l-all.json"
now_ts="$(date -u -d 2026-12-23T04:00:00Z +%s)"
got="$(canary_engines_blocked "$w/l-all.json" "$now_ts")"
[ "$got" = "$(date -u -d 2026-12-25T22:41:51Z +%s)" ] || fail "all paid engines blocked: nearest until expected 25.12 22:41:51Z (agy), got $got"
echo "${all/lease_x/}" | jq -c '.items |= map(select(.metadata.labels["ai-factory/llm-block"] != "claude"))' > "$w/l-claude-free.json"
[ "$(canary_engines_blocked "$w/l-claude-free.json" "$now_ts")" = 0 ] || fail "claude not blocked: a paid engine is usable, expected 0"
echo '{"items":[]}' > "$w/l-none.json"
[ "$(canary_engines_blocked "$w/l-none.json" "$now_ts")" = 0 ] || fail "no Lease: expected 0"
echo 'not json' > "$w/l-bad.json"
[ "$(canary_engines_blocked "$w/l-bad.json" "$now_ts")" = 0 ] || fail "unreadable Leases: expected 0 (the canary runs as before)"
echo "ok: canary verdict, run selection, engines blocked, and EXIT trap cleanup"
