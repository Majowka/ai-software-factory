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

# phase_lines: queue wait and the duration of every task, in order of start
cat > "$w/ph-pr.json" <<'JSON'
{"metadata": {"name": "run1", "creationTimestamp": "2026-12-26T02:41:03Z"}, "status": {"startTime": "2026-12-26T02:41:22Z", "completionTime": "2026-12-26T02:51:50Z"}}
JSON
cat > "$w/ph-tr.json" <<'JSON'
{"items": [
 {"metadata": {"name": "run1-implement", "labels": {"tekton.dev/pipelineTask": "implement"}}, "status": {"startTime": "2026-12-26T02:43:00Z", "completionTime": "2026-12-26T02:51:40Z", "podName": "run1-implement-pod"}},
 {"metadata": {"name": "run1-clone", "labels": {"tekton.dev/pipelineTask": "clone"}}, "status": {"startTime": "2026-12-26T02:41:23Z", "completionTime": "2026-12-26T02:42:50Z", "podName": "run1-clone-pod"}},
 {"metadata": {"name": "run1-notstarted", "labels": {"tekton.dev/pipelineTask": "later"}}, "status": {}}
]}
JSON
pl="$(phase_lines "$w/ph-pr.json" "$w/ph-tr.json")"
[ "$(head -n1 <<<"$pl" | jq -c '[.phase, .queued_s, .ran_s]')" = '["run",19,628]' ] || fail "run phase: $(head -n1 <<<"$pl")"
[ "$(sed -n 2p <<<"$pl" | jq -c '[.task, .started, .secs, .pod]')" = '["later","",null,""]' ] || fail "unstarted task must come first with empty fields: $pl"
[ "$(grep '"clone"' <<<"$pl" | jq -r .secs)" = 87 ] && [ "$(grep '"implement"' <<<"$pl" | jq -r .secs)" = 520 ] || fail "task durations: $pl"

# queued_run: a run the dispatcher still holds (PipelineRunPending, never started) is "queued"; a started, finished or foreign one is not
cat > "$w/q.json" <<'JSON'
{"items": [
 {"metadata": {"name": "held", "creationTimestamp": "2026-12-23T02:41:30Z"}, "status": {}, "spec": {"status": "PipelineRunPending", "pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "79"}]}},
 {"metadata": {"name": "running", "creationTimestamp": "2026-12-23T02:41:31Z"}, "status": {"startTime": "2026-12-23T02:45:00Z"}, "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "80"}]}},
 {"metadata": {"name": "other", "creationTimestamp": "2026-12-23T02:41:32Z"}, "status": {}, "spec": {"status": "PipelineRunPending", "pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "81"}]}}
]}
JSON
[ "$(queued_run "$w/q.json" issue-comment-agent o/c issue 79 2026-12-23T02:41:00Z)" = held ] || fail "held run not seen as queued"
[ -z "$(queued_run "$w/q.json" issue-comment-agent o/c issue 80 2026-12-23T02:41:00Z)" ] || fail "a started run is not queued"
[ -z "$(queued_run "$w/q.json" issue-comment-agent o/c issue 79 2026-12-23T03:00:00Z)" ] || fail "run older than the start counted as queued"
# a real failure stays failure: the verdict of a run that did not succeed is unchanged by queued_run (no entry -> implement-missing, failure status)
[ "$(canary_verdict /dev/null /dev/null 1514 | jq -c '.pass')" = false ] || fail "run without entry must still fail the verdict"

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

# whole run, DRY_RUN=false: a run still held by the dispatcher at the deadline -> exit 0 and status `pending` (inconclusive); no run at all -> exit 1 and `failure`
cat > "$w/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *"repos/o/c/issues "*-f\ title=*) echo 42; exit 0 ;;
  *"commits/HEAD"*) echo abc123; exit 0 ;;
  *) exit 0 ;;
esac
SH
cat > "$w/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in *"get pipelineruns"*) cat "$RUNS_JSON" ;; esac
SH
chmod +x "$w/bin/gh" "$w/bin/kubectl"
cat > "$w/held.json" <<'JSON'
{"items": [{"metadata": {"name": "held-run", "creationTimestamp": "2999-01-01T00:00:00Z"}, "status": {}, "spec": {"status": "PipelineRunPending", "pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "42"}]}}]}
JSON
echo '{"items": []}' > "$w/none.json"
run_canary() { # runs-json log -> exit code
  : > "$2"; set +e
  PATH="$w/bin:$PATH" CANARY_LIB="" CANARY_REPO=o/c STATUS_REPO=o/g DRY_RUN=false WAIT_S=2 POLL_S=0 RUNS_JSON="$1" \
    RUN_LOG_SH="$w/run-log.sh" GH_TOKEN_SH="$w/gh-token.sh" GH_LOG="$2" bash "$repo_root/agents/canary/canary.sh" >"$2.out" 2>&1
  local rc=$?; set -e; return $rc
}
rc=0; run_canary "$w/held.json" "$w/gh-held.log" || rc=$?
[ "$rc" -eq 0 ] || fail "a run held by the dispatcher must be inconclusive (exit 0), got $rc: $(cat "$w/gh-held.log.out")"
grep -q 'statuses/abc123 -f state=pending -f context=factory/canary' "$w/gh-held.log" || fail "queued run: status must be pending: $(cat "$w/gh-held.log")"
! grep -q 'state=failure' "$w/gh-held.log" || fail "queued run must not write failure"
rc=0; run_canary "$w/none.json" "$w/gh-none.log" || rc=$?
[ "$rc" -eq 1 ] || fail "no implement run at all must fail (exit 1), got $rc"
grep -q 'statuses/abc123 -f state=failure -f context=factory/canary' "$w/gh-none.log" || fail "no run: status must be failure: $(cat "$w/gh-none.log")"
# a run that started and ended on the engine limit (rc 75, fail class `limit`) is inconclusive too (2026-12-26 13:14Z: "implement-failed,review-missing" with
# every engine closed); a real failure class (verify) still fails
cat > "$w/done.json" <<'JSON'
{"items": [{"metadata": {"name": "done-run", "creationTimestamp": "2999-01-01T00:00:00Z"}, "status": {"startTime": "2999-01-01T00:00:01Z", "completionTime": "2999-01-01T00:00:09Z"}, "spec": {"pipelineRef": {"name": "issue-comment-agent"}, "params": [{"name": "repo-full-name", "value": "o/c"}, {"name": "issue", "value": "42"}]}}]}
JSON
cat > "$w/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in *"get pipelineruns -o json"*) cat "$RUNS_JSON" ;; *"get pipelinerun "*|*"get taskruns"*) echo '{}' ;; esac
SH
cat > "$w/run-log.sh" <<'SH'
run_log_entry() { echo "$ENTRY"; }
SH
export ENTRY='{"result":"failed","fail":{"cls":"limit"}}'
rc=0; run_canary "$w/done.json" "$w/gh-lim.log" || rc=$?
[ "$rc" -eq 0 ] || fail "a run ended on the engine limit must be inconclusive (exit 0), got $rc: $(cat "$w/gh-lim.log.out")"
grep -q 'statuses/abc123 -f state=pending -f context=factory/canary' "$w/gh-lim.log" || fail "limit: status must be pending: $(cat "$w/gh-lim.log")"
! grep -q 'state=failure' "$w/gh-lim.log" || fail "limit must not write failure"
export ENTRY='{"result":"failed","fail":{"cls":"verify"}}'
rc=0; run_canary "$w/done.json" "$w/gh-vf.log" || rc=$?
[ "$rc" -eq 1 ] || fail "a verify failure must fail the canary (exit 1), got $rc"
grep -q 'state=failure' "$w/gh-vf.log" || fail "verify failure: status must be failure"
unset ENTRY
cat > "$w/run-log.sh" <<'SH'
run_log_entry() { echo '{"result":"succeeded"}'; }
SH
# the last poll failed (stale `queued`) and the confirmation fails too: unknown state -> exit 2, no status at all
cat > "$w/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in *"get pipelineruns"*) if [ ! -e "$KCOUNT" ]; then : > "$KCOUNT"; cat "$RUNS_JSON"; else exit 1; fi ;; esac
SH
rm -f "$w/kcount"; rc=0
KCOUNT="$w/kcount" run_canary "$w/held.json" "$w/gh-unk.log" || rc=$?
[ "$rc" -eq 2 ] || fail "unconfirmed queued state must exit 2, got $rc: $(cat "$w/gh-unk.log.out")"
! grep -q 'context=factory/canary' "$w/gh-unk.log" || fail "unconfirmed state must write no status"
# a status write that fails is a job failure (exit 2), not a silent success
cat > "$w/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in *"get pipelineruns"*) cat "$RUNS_JSON" ;; esac
SH
cp "$w/bin/gh" "$w/bin/gh.ok"
cat > "$w/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"repos/o/c/issues "*-f\ title=*) echo 42 ;;
  *"commits/HEAD"*) echo abc123 ;;
  *"statuses/abc123"*) exit 1 ;;
esac
SH
rc=0; run_canary "$w/held.json" "$w/gh-wf.log" || rc=$?
[ "$rc" -eq 2 ] || fail "failed pending status write must exit 2, got $rc"
rc=0; run_canary "$w/none.json" "$w/gh-wf2.log" || rc=$?
[ "$rc" -eq 2 ] || fail "failed failure status write must exit 2, got $rc"
cp "$w/bin/gh.ok" "$w/bin/gh"
# a real failure already on the commit is not replaced by pending
cp "$w/bin/gh.ok" "$w/bin/gh"
sed -i 's#  \*"commits/HEAD"\*) echo abc123; exit 0 ;;#  *"commits/HEAD"*) echo abc123; exit 0 ;;\n  *"commits/abc123/statuses"*) echo "${PREV_STATE:-none}"; exit 0 ;;#' "$w/bin/gh"
PREV_STATE=failure rc=0; PREV_STATE=failure run_canary "$w/held.json" "$w/gh-keep.log" || rc=$?
[ "$rc" -eq 0 ] || fail "inconclusive over an existing failure must exit 0, got $rc"
! grep -q 'state=pending' "$w/gh-keep.log" || fail "a real failure on the commit must not be replaced by pending: $(cat "$w/gh-keep.log")"
rc=0; PREV_STATE=none run_canary "$w/held.json" "$w/gh-keep2.log" || rc=$?
grep -q 'state=pending' "$w/gh-keep2.log" || fail "no earlier verdict: pending expected"
# inconclusive_since: the series start survives from commit to commit; a conclusive status ends it
cat > "$w/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"commits?per_page=100"*) printf '%s\n' c3 c2 c1 ;;
  *"commits/c3/statuses"*) echo "none|" ;;
  *"commits/c2/statuses"*) echo "pending|canary inconclusive since 2026-12-21T03:06:00Z: run queued 1514s" ;;
  *"commits/c1/statuses"*) echo "failure|canary failed: time" ;;
esac
SH
[ "$(PATH="$w/bin:$PATH" inconclusive_since tok o/g)" = 2026-12-21T03:06:00Z ] || fail "series start not kept: $(PATH="$w/bin:$PATH" inconclusive_since tok o/g)"
sed -i 's#\*"commits/c2/statuses"\*) echo .*#*"commits/c2/statuses"*) echo "success|canary ok" ;;#' "$w/bin/gh"
[ "$(PATH="$w/bin:$PATH" inconclusive_since tok o/g)" != 2026-12-21T03:06:00Z ] || fail "a success must end the series"
grep -q 'inconclusive since' "$w/gh-held.log" || fail "status description must say since when: $(cat "$w/gh-held.log")"
echo "ok: engine-less canary is pending, a real failure is failure"
echo "ok: canary verdict, run selection, and EXIT trap cleanup"
