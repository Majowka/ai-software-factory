#!/usr/bin/env bash
# Test of the auto-resume after a transient failure: run-resume.sh in agents/configmap-agent-config.yaml (which
# failures are transient, the decision with its limit and wait) and agent-run.sh (the class it writes to the run log,
# the liveness guard that stops a silent engine). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }
key run-resume.sh > "$w/run-resume.sh"
source "$w/run-resume.sh"

# --- resume_class -----------------------------------------------------------------------------------------------
ftr() { # <pipelineTask> <reason> <message> [pod]: one failed TaskRun
  jq -cn --arg t "$1" --arg r "$2" --arg m "$3" --arg p "${4:-pod-x}" \
    '{metadata: {labels: {"tekton.dev/pipelineTask": $t}}, status: {podName: $p, conditions: [{type: "Succeeded", status: "False", reason: $r, message: $m}]}}'; }
items() { jq -s '{items: .}' > "$w/tr.json"; }
mkdir -p "$w/out"; echo '{}' > "$w/pods.json"
class() { resume_class "$w/tr.json" "$w/pods.json" "$w/out"; }
expect() { local got; got="$(class)"; [ "$got" = "$1" ] || fail "$2: expected '$1', got '$got'"; ok "$2 -> ${1:-not transient}"; }

# --- run_cancelled: a purposely cancelled run is not reported or resumed (mm#9139) ---
{ ftr prepare TaskRunCancelled 'TaskRun "x" was cancelled as the PipelineRun it belongs to has been cancelled.'; } | items
run_cancelled "$w/tr.json" || fail "TaskRunCancelled must count as a cancelled run"
{ ftr review TaskRunTimeout 'TaskRun "x" failed to finish'; ftr prepare Failed 'boom'; } | items
run_cancelled "$w/tr.json" && fail "a timeout or a failure is not a cancellation"
{ ftr prepare TaskRunCancelled 'TaskRun "x" was cancelled as the PipelineRun it belongs to has timed out.'; } | items
run_cancelled "$w/tr.json" && fail "a PipelineRun timeout (TaskRunCancelled, has timed out) is still a failure"
{ ftr report-failure TaskRunCancelled 'was cancelled as the PipelineRun it belongs to has been cancelled.'; } | items
run_cancelled "$w/tr.json" && fail "report-failure itself does not count"
ok "run_cancelled"

{ ftr implement-and-create-pr TaskRunTimeout 'TaskRun "x" failed to finish within "1h0m0s"'; } | items
echo '{"task":"implement","rc":1,"transient":"rate-limit"}' > "$w/out/agent-tasks.jsonl"
expect "" "timeout wins over an agent class"
{ ftr implement-and-create-pr Failed '"step-agent" exited with code 137' pod-a; } | items
echo '{"pod-a": {"reason": "Evicted", "disruption": ""}}' > "$w/pods.json"; : > "$w/out/agent-tasks.jsonl"
expect evicted "pod evicted (pod status)"
echo '{"pod-a": {"reason": "", "disruption": "TerminationByKubelet"}}' > "$w/pods.json"
expect evicted "pod with a DisruptionTarget condition"
echo '{"pod-a": {"reason": "", "disruption": "", "gone": true}}' > "$w/pods.json"
expect evicted "pod gone (404) after a step error: taken away from outside"
echo '{"pod-a": {"reason": "", "disruption": "", "deleted": true}}' > "$w/pods.json"
expect evicted "pod being deleted"
{ ftr prepare Failed '"step-prepare" exited with code 255: Error' pod-b; } | items
echo '{"pod-b": {"reason": "", "disruption": "", "deleted": false}}' > "$w/pods.json"
expect "" "a retained pod with exit 255 is a real failure, no resume"
{ ftr prepare Failed '"step-prepare" exited with code 255: Error' pod-b; } | items
echo '{"pod-b": {"reason": "", "disruption": "", "gone": true}}' > "$w/pods.json"
expect evicted "prepare pod deleted by hand (exit 255, pod gone) is resumed"
{ ftr implement-and-create-pr Failed '"step-agent" exited with code 137' pod-a; } | items
echo '{}' > "$w/pods.json"
expect "" "exit 137 without pod information (could be OOM)"
{ ftr verify Failed 'The node was low on resource: ephemeral-storage.'; } | items
expect evicted "eviction message"
{ ftr verify Failed 'failed to create task run pod "x": pods "x" not found'; } | items
expect evicted "pod gone"
{ ftr fetch-skills TaskRunImagePullFailed 'the step "fetch" in TaskRun "x" failed to pull the image'; } | items
expect image-pull "image pull"
{ ftr load-factory-config CreateContainerConfigError 'secret "github-app" not found'; } | items
expect pod-start "CreateContainerConfigError"
{ ftr review CreateContainerConfigError 'Failed to create pod due to config error'; } | items
expect pod-start "Tekton message: Failed to create pod due to config error"
{ ftr prepare Failed '"step-prepare" exited with code 128'; } | items
echo 'network: git clone' > "$w/out/net-error"
expect network "git clone / gh unreachable marker"
rm "$w/out/net-error"
{ ftr implement-and-create-pr Failed '"step-agent" exited with code 1'; ftr report-failure Failed 'evicted'; } | items
printf '%s\n' '{"task":"plan","rc":0}' '{"task":"implement","rc":0,"transient":"provider"}' > "$w/out/agent-tasks.jsonl"
expect provider "last agent task answered almost nothing on a provider error"
printf '%s\n' '{"task":"implement","rc":1,"transient":"rate-limit"}' '{"task":"fix","rc":0}' > "$w/out/agent-tasks.jsonl"
expect "" "an earlier transient task that a later one followed"
printf '%s\n' '{"task":"implement","rc":143,"transient":"stalled"}' > "$w/out/agent-tasks.jsonl"
expect stalled "stalled agent"
echo 'https://github.com/o/r/pull/1' > "$w/out/pr-url.txt"
expect "" "a pull request was opened"
rm "$w/out/pr-url.txt"; echo abc > "$w/out/pushed"
expect "" "a commit was pushed"
rm "$w/out/pushed"; rm "$w/out/agent-tasks.jsonl"
{ ftr implement-and-create-pr Failed '"step-agent" exited with code 1'; } | items
expect "" "an ordinary failure"
rm -rf "$w/out"
expect "" "no work volume"

# oom: marker out/oom (variant b), step terminated OOMKilled or exit 137 (state.terminated of the TaskRun step), not lastState
mkdir -p "$w/out"; : > "$w/out/agent-tasks.jsonl"; echo '{}' > "$w/pods.json"
{ ftr verify Failed '"step-verify" exited with code 1'; } | items
echo backend > "$w/out/oom"
expect oom "marker out/oom"
rm "$w/out/oom"; expect "" "no marker, an ordinary failure"
echo 'https://github.com/o/r/pull/1' > "$w/out/pr-url.txt"; echo x > "$w/out/oom"
expect "" "a marker after a pull request was opened: no resume"
rm "$w/out/pr-url.txt" "$w/out/oom"
{ ftr verify Failed 'x' | jq -c '.status.steps = [{name: "verify", terminated: {reason: "OOMKilled", exitCode: 137}}]'; } | items
expect oom "step terminated OOMKilled"
{ ftr verify Failed 'x' | jq -c '.status.steps = [{name: "verify", terminated: {reason: "Error", exitCode: 137}}]'; } | items
expect oom "step terminated with exit code 137 and no other explanation"
echo '{"pod-x": {"reason": "Evicted", "disruption": ""}}' > "$w/pods.json"
expect evicted "exit code 137 of an evicted pod is an eviction, not oom"
echo '{}' > "$w/pods.json"
{ ftr verify Failed 'x' | jq -c '.status.steps = [{name: "verify", terminated: {reason: "Completed", exitCode: 1}}]'; } | items
expect "" "step terminated with another code"
{ ftr verify TaskRunTimeout 'x' | jq -c '.status.steps = [{name: "verify", terminated: {reason: "OOMKilled", exitCode: 137}}]'; } | items
expect "" "timeout wins over oom"
{ ftr verify Failed 'x' | jq -c '.status.steps = [{name: "verify", terminated: {reason: "OOMKilled", exitCode: 137}}]'; ftr report-failure Failed 'x'; } | items
expect oom "oom of the verify step, report-failure itself ignored"
rm -rf "$w/out"
# --- failed_summary: which task and step failed, and why the container ended -------------------------------------
jq -cn '{items: [
  {metadata: {labels: {"tekton.dev/pipelineTask": "plan"}}, status: {conditions: [{type: "Succeeded", status: "True"}]}},
  {metadata: {labels: {"tekton.dev/pipelineTask": "verify"}}, status: {conditions: [{type: "Succeeded", status: "False", reason: "Failed"}],
    steps: [{name: "step-prepare", terminated: {exitCode: 0}}, {name: "step-verify", terminated: {exitCode: 137, reason: "OOMKilled"}}]}},
  {metadata: {labels: {"tekton.dev/pipelineTask": "publish"}}, status: {conditions: [{type: "Succeeded", status: "False", reason: "Failed"}],
    steps: [{name: "step-push", terminated: {exitCode: 1, reason: "Error"}}]}},
  {metadata: {labels: {"tekton.dev/pipelineTask": "fetch"}}, status: {conditions: [{type: "Succeeded", status: "False", reason: "TaskRunTimeout"}]}},
  {metadata: {labels: {"tekton.dev/pipelineTask": "report-failure"}}, status: {conditions: [{type: "Succeeded", status: "False", reason: "Failed"}]}}]}' > "$w/fs.json"
fs="$(failed_summary "$w/fs.json")"
grep -q '^- task `verify`, step `verify`: OOMKilled (exit 137' <<<"$fs" || fail "OOM line: $fs"
grep -q '^- task `publish`, step `push`: Error (exit 1)' <<<"$fs" || fail "exit line: $fs"
grep -q '^- task `fetch`: TaskRunTimeout' <<<"$fs" || fail "TaskRun without steps: $fs"
! grep -qE 'plan|report-failure' <<<"$fs" || fail "succeeded and report-failure tasks left out: $fs"
ok "failed_summary names the task, the step and the end of the container"

# --- resume_plan ------------------------------------------------------------------------------------------------
[ "$(resume_plan "" 0 issue-agent)" = '{}' ] || fail "no class: expected {}"
p="$(resume_plan provider 0 issue-agent)"
[ "$(jq -c '[.class, .attempt, .max, .wait_s]' <<<"$p")" = '["provider",1,2,300]' ] || fail "first resume: $p"
d=$(( $(jq -r '.after | fromdateiso8601' <<<"$p") - $(date +%s) )); [ "$d" -ge 298 ] && [ "$d" -le 301 ] || fail "after: $d s"
p="$(resume_plan evicted 1 pr-comment-agent)"
[ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[2,1200]' ] || fail "second resume: $p"
p="$(resume_plan evicted 2 issue-agent)"
[ "$(jq -c '[.attempt, .exhausted, .after]' <<<"$p")" = '[2,true,null]' ] || fail "used up: $p"
p="$(resume_plan evicted 0 pr-review-agent)"
[ "$(jq -c '[.max, .exhausted]' <<<"$p")" = '[0,true]' ] || fail "pipeline not resumed: $p"
p="$(RUN_RESUME_MAX=0 resume_plan evicted 0 issue-agent)"; [ "$(jq -c .exhausted <<<"$p")" = true ] || fail "RUN_RESUME_MAX=0: $p"
p="$(RUN_RESUME_MAX=3 RUN_RESUME_BACKOFF="60" resume_plan evicted 2 issue-agent)"
[ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[3,60]' ] || fail "short backoff list: $p"
p="$(resume_plan pod-start 0 issue-comment-agent)"
[ "$(jq -c '[.class, .attempt, .wait_s]' <<<"$p")" = '["pod-start",1,30]' ] || fail "pod-start resumes after 30 s, not the backoff: $p"
p="$(RUN_RESUME_PODSTART_WAIT=10 resume_plan pod-start 1 issue-agent)"
[ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[2,10]' ] || fail "RUN_RESUME_PODSTART_WAIT: $p"
p="$(resume_plan pod-start 2 issue-agent)"; [ "$(jq -c .exhausted <<<"$p")" = true ] || fail "pod-start uses RUN_RESUME_MAX: $p"
# observe runs (pr-review-agent, mode=observe) say nothing on the PR but are resumed after an infrastructure failure
# (asf#848: the approval of an observed review of a pin starts its auto-merge): report-failure runs in observe mode, gets the mode,
# and its script ends before the comment for observe
awk '/- name: report-failure/{f=1} f&&/notin/{n=1} f&&n&&/- observe/{print "bad"; exit}' "$(dirname "$0")/../../tekton/pipeline-pr-review-agent.yaml" | grep -q bad && fail "report-failure of pr-review-agent must run in mode observe too"
awk '/- name: report-failure/{f=1} f&&/- name: mode/{print "ok"; exit}' "$(dirname "$0")/../../tekton/pipeline-pr-review-agent.yaml" | grep -q ok || fail "report-failure of pr-review-agent must get the mode"
rf="$(dirname "$0")/../../tekton/task-report-failure.yaml"
awk '/REVIEW_MODE" = observe/{o=NR} /pod-start\|evicted\|image-pull\|network/{k=NR} /gh api -X POST "repos\/\$\{REPO_FULL_NAME\}\/issues/{c=NR} END{exit !(o && k && c && o < k && k < c)}' "$rf" || fail "report-failure: mode observe must end (class filter) before the failure comment"
grep -q 'authorize failed: no failure comment, no resume' "$rf" || fail "report-failure: a failed authorize must be skipped inside the task (the pipeline no longer has the when)"
awk '/- name: report-failure/{f=1} f&&/tasks.authorize.status/{print "bad"; exit}' "$(dirname "$0")/../../tekton/pipeline-pr-review-agent.yaml" | grep -q bad && fail "report-failure of pr-review-agent must also run when authorize failed (observe: pod start of authorize)"
grep -q "echo '{}' > \"\$(results.resume.path)\"; else printf" "$rf" || fail "report-failure: the result of an observed review stays {} until its checks pass"
rs="$(dirname "$0")/../reconcile/resume.sh"
grep -q 'is closed or no longer at the commit' "$rs" || fail "resume.sh must recheck the head of an observed review when it creates the resume"
# every resume of a run about a pull request (not only the observed review) must see the PR open and at the commit of the run
# (mm#10250/#10269/#10270, infrastructure#2539: resumes and conflict runs worked on merged or already fixed PRs): behaviour of resume_pr_gate
RS_DIR="$w/rsg"; mkdir -p "$RS_DIR"
source <(sed -n '/^resume_pr_gate() {/,/^}/p' "$rs")
PR_CODE=200; PR_JSON='{"state":"open","head":{"sha":"aaaa1111bbbb2222"}}'
gapi_get() { printf '%s' "$PR_JSON" > "$3"; : > "$4"; echo "$PR_CODE"; }
gate() { # <name> <expected> <annotation head or ""> <param head-sha or ""> <mode>: orig run JSON -> resume_pr_gate
  jq -cn --arg a "$3" --arg h "$4" --arg m "$5" '{metadata: {annotations: (if $a != "" then {"ai-factory/conflict-head": $a} else {} end)},
    spec: {params: ([{name: "repo-full-name", value: "o/r"}, {name: "pr-number", value: "7"}] + (if $h != "" then [{name: "head-sha", value: $h}] else [] end) + (if $m != "" then [{name: "mode", value: $m}] else [] end))}}' > "$w/orig.json"
  local got; got="$(resume_pr_gate "${6:-pr-comment-agent-x-aaaa1111}" "$w/orig.json")"
  [ "$got" = "$2" ] || fail "resume_pr_gate: $1: expected $2, got $got"; ok "resume_pr_gate: $1 -> $2"
}
gate "open PR, conflict head unchanged" ok aaaa1111 "" ""
gate "open PR, conflict head moved" gone cccc3333 "" ""
gate "ci-fix head moved" gone "" cccc3333 ""
gate "ci-fix head unchanged" ok "" aaaa1111bbbb2222 ""
gate "no commit named (comment run)" ok "" "" ""
gate "observed review at its commit" ok "" "" observe "pr-review-agent-r-aaaa1111bbbb-resume1"
gate "observed review, head moved" gone "" "" observe "pr-review-agent-r-dddd4444eeee-resume1"
PR_JSON='{"state":"closed","head":{"sha":"aaaa1111bbbb2222"}}'; gate "merged / closed PR" gone "" "" ""
PR_CODE=502; gate "PR unreadable" unknown "" "" ""
[ "$(run_head12 pr-review-agent-obs-1471545507-847-e3ad70d6bf08)" = e3ad70d6bf08 ] || fail "run_head12"
[ "$(run_head12 pr-review-agent-obs-1471545507-847-e3ad70d6bf08-resume1)" = e3ad70d6bf08 ] || fail "run_head12 of a resume"
[ -z "$(run_head12 pr-review-agent-run-abc)" ] || fail "run_head12 of a non-review name"
p="$(RUN_RESUME_PIPELINES="$(sed -n 's/^RUN_RESUME_PIPELINES="\(.*\)"$/\1/p' "$(dirname "$0")/../agent-config/routing.env")" resume_plan pod-start 0 pr-review-agent)"
[ "$(jq -c '[.class, .wait_s]' <<<"$p")" = '["pod-start",30]' ] || fail "pr-review-agent is resumed after a pod start: $p"
for f in pipeline-pr-review-agent.yaml components/stateless-review/pipeline.yaml; do
  pf="$(dirname "$0")/../../tekton/$f"
  # the retry itself: a loop of 3 that fetches the pull ref and the commit with the stall limit, never through net_retry
  grep -q 'for try in 1 2 3; do' "$pf" || fail "prepare of $f: the re-fetch loop is missing (mm#9685)"
  [ "$(grep -c 'GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 git -C /workspace/repo fetch -q origin' "$pf")" -ge 2 ] || fail "prepare of $f: the two re-fetches need the stall limit"
  # only inside the retry loop (the first fetch above it legitimately uses net_retry)
  ! sed -n '/is not readable yet/,/checkout -q --detach/p' "$pf" | grep -v '^ *#' | grep -q 'net_retry' || fail "the re-fetch in prepare of $f must not use net_retry (out/net-error would mark a run that succeeds)"
done
ok "resume_plan: waits, limit, pipelines"
p="$(resume_plan quota 2 issue-agent 1200 0)"
[ "$(jq -c '[.attempt, .max, .exhausted]' <<<"$p")" = '[3,12,null]' ] || fail "quota after two failures of other classes: $p"
p="$(resume_plan evicted 3 issue-agent 0 3)"
[ "$(jq -c '[.attempt, .max, .wait_s]' <<<"$p")" = '[4,5,300]' ] || fail "limit waits do not use up RUN_RESUME_MAX: $p"
p="$(resume_plan evicted 5 issue-agent 0 3)"; [ "$(jq -c .exhausted <<<"$p")" = true ] || fail "two real failures besides the limit waits: $p"
p="$(resume_plan quota 10 issue-agent 1200 10)"; [ "$(jq -c .exhausted <<<"$p")" = true ] || fail "RUN_RESUME_QUOTA_MAX: $p"
p="$(RUN_RESUME_MAX=0 resume_plan quota 0 issue-agent 1200 0)"; [ "$(jq -c .exhausted <<<"$p")" = true ] || fail "off switch covers quota: $p"
ok "resume_plan: a usage limit is counted apart"
p="$(resume_plan quota 3 issue-agent 1200 3 1 0)"
[ "$(jq -c '[.instant, .attempt, .max]' <<<"$p")" = '[true,4,11]' ] || fail "instant failure of a resume is not counted (the count of the failed run is given back): $p"
p="$(resume_plan quota 3 issue-agent 1200 3 1 3)"; [ "$(jq -c '.instant' <<<"$p")" = null ] || fail "after RUN_RESUME_INSTANT_MAX instant failures it counts again: $p"
p="$(resume_plan quota 1 issue-agent 1200 0 1 0)"; [ "$(jq -c '.instant' <<<"$p")" = null ] || fail "instant without a counted limit resume: $p"
p="$(resume_plan evicted 1 issue-agent 0 0 1 0)"; [ "$(jq -c '.instant' <<<"$p")" = null ] || fail "instant is for the usage limit only: $p"
p="$(resume_plan quota 10 issue-agent 1200 10 1 0)"; [ "$(jq -c '[.instant, .exhausted]' <<<"$p")" = '[true,null]' ] || fail "the last counted resume failed instantly, the budget is given back: $p"
ok "resume_plan: an instant failure of a resume (no engine) is not counted"
p="$(resume_plan rate-limit 0 issue-agent 900)"
[ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[1,930]' ] || fail "Retry-After longer than the backoff: $p"
p="$(resume_plan quota 0 issue-agent 300000)"
[ "$(jq -c '[.too_long, .retry_after_s, .after]' <<<"$p")" = '[true,300000,null]' ] || fail "quota resets in days: $p"
p="$(resume_plan quota 0 issue-agent 0)"
[ "$(jq -c '[.too_long, .retry_after_s]' <<<"$p")" = '[true,0]' ] || fail "quota without a reset: $p"
p="$(resume_plan quota 0 issue-agent 1200)"
[ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[1,1230]' ] || fail "quota that resets soon: $p"
[ "$(resume_duration 300000)" = "3 d 11 h" ] && [ "$(resume_duration 2700)" = "45 min" ] || fail "resume_duration"
ok "resume_plan: provider waits (Retry-After, quota reset)"

# oom: no wait, the same counter as the transient classes, a re-plan (not a repeat) in the reason
p="$(resume_plan oom 0 issue-agent)"
[ "$(jq -c '[.class, .attempt, .max, .wait_s]' <<<"$p")" = '["oom",1,1,0]' ] || fail "oom first resume: $p"
d=$(( $(jq -r '.after | fromdateiso8601' <<<"$p") - $(date +%s) )); [ "$d" -le 1 ] || fail "oom after: $d s"
p="$(resume_plan oom 1 pr-comment-agent)"; [ "$(jq -c '[.exhausted]' <<<"$p")" = '[true]' ] || fail "oom capped at one resume: $p"
p="$(RUN_RESUME_OOM_MAX=2 resume_plan oom 1 pr-comment-agent)"; [ "$(jq -c '[.attempt, .wait_s]' <<<"$p")" = '[2,0]' ] || fail "oom second resume with RUN_RESUME_OOM_MAX=2: $p"
p="$(RUN_RESUME_OOM_MAX=2 resume_plan oom 2 issue-agent)"; [ "$(jq -c '[.exhausted, .after]' <<<"$p")" = '[true,null]' ] || fail "eviction + oom use up the same counter: $p"
p="$(RUN_RESUME_BACKOFF="900" resume_plan oom 0 issue-agent 600)"; [ "$(jq -c .wait_s <<<"$p")" = 0 ] || fail "oom wait with a backoff setting: $p"
[ "$(resume_plan evicted 0 issue-agent | jq -c .wait_s)" = 300 ] || fail "other classes keep their wait"
resume_reason oom | grep -q "re-plan" && resume_reason oom | grep -q "not a plain repeat" || fail "oom reason: $(resume_reason oom)"
[ "$(resume_reason evicted)" = "the pod was evicted or its node went away" ] || fail "other reasons changed"
ok "resume_plan / resume_reason: oom (wait 0, shared counter, a re-plan)"

# --- agent-run.sh: class in the run log and the liveness guard ---------------------------------------------------
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
run() { # <opencode script body>: runs the implement task, prints the run log line
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$w/bin/opencode"; chmod +x "$w/bin/opencode"
  : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"
  (cd "$w/repo" && PATH="$w/bin:$PATH" HOME="$w/home" AGENT_STALL_SECONDS="${AGENT_STALL_SECONDS:-3}" AGENT_RATE_QUIET_SECONDS="${AGENT_RATE_QUIET_SECONDS:-180}" AGENT_STALL_CHECK_SECONDS=1 \
    bash "$w/agent-run.sh" implement 60 "$w/log" prompt > /dev/null 2>&1) || true
  tail -n 1 "$w/workspace/out/agent-tasks.jsonl"
}
l="$(run 'echo "Error: 503 Service Unavailable"; exit 1')"
[ "$(jq -c '[.rc, .transient]' <<<"$l")" = '[1,"provider"]' ] || fail "provider: $l"
ok "agent-run: provider outage -> transient provider"
l="$(run 'echo "AI_APICallError: Rate limit exceeded (HTTP 429)"; exit 1')"
[ "$(jq -c .transient <<<"$l")" = '"rate-limit"' ] || fail "rate limit: $l"
ok "agent-run: rate limit after the retries -> transient rate-limit"
l="$(run 'echo "compile error in Foo.java"; exit 1')"
[ "$(jq -c .transient <<<"$l")" = null ] || fail "ordinary error: $l"
ok "agent-run: ordinary error -> not transient"
l="$(run 'head -c 600 /dev/zero | tr "\\0" x; exit 0')"
[ "$(jq -c '[.rc, .transient]' <<<"$l")" = '[0,null]' ] || fail "success: $l"
ok "agent-run: success -> no class"
t0=$(date +%s)
l="$(run 'echo working; sleep 30')"
el=$(( $(date +%s) - t0 ))
[ "$(jq -c .transient <<<"$l")" = '"stalled"' ] || fail "stalled: $l ($(cat "$w/log"))"
[ "$el" -lt 15 ] || fail "stalled engine stopped after ${el}s"
grep -q "Liveness guard" "$w/log" || fail "no liveness guard line in the log"
ok "agent-run: silent engine stopped after ${el}s -> transient stalled"
l="$(run 'for i in 1 2 3 4 5 6; do sleep 1; echo step $i; done; head -c 600 /dev/zero | tr "\\0" x')"
[ "$(jq -c '[.rc, .transient]' <<<"$l")" = '[0,null]' ] || fail "talking engine was stopped: $l"
ok "agent-run: an engine that keeps writing is not stopped"
l="$(run 'for i in 1 2 3 4 5 6; do sleep 1; touch "file$i"; done; head -c 600 /dev/zero | tr "\\0" x')"
[ "$(jq -c '[.rc, .transient]' <<<"$l")" = '[0,null]' ] || fail "engine changing files was stopped: $l"
ok "agent-run: an engine that changes files is not stopped"
# reset_seconds of agent-run.sh (defined at the top of the script; taken out with the functions it needs)
sed -n '/^quota_re=/p; /^reset_seconds() {/,/^}/p' "$w/agent-run.sh" > "$w/reset.sh"; source "$w/reset.sh"
[ "$(reset_seconds 'weekly usage limit reached. It will reset in 3 days 15 hours. To continue')" = $(( 3*86400 + 15*3600 )) ] || fail "reset in days/hours: $(reset_seconds 'weekly usage limit reached. It will reset in 3 days 15 hours. To continue')"
[ "$(reset_seconds 'usage limit reached (weekly, resets in 3d 15h)')" = $(( 3*86400 + 15*3600 )) ] || fail "resets in 3d 15h"
[ "$(reset_seconds 'GoUsageLimitError retry-after: 7200')" = 7200 ] || fail "retry-after"
[ "$(reset_seconds 'usage limit reached')" = 0 ] || fail "no reset"
ok "reset_seconds: '3 days 15 hours', '3d 15h', retry-after"
# free_block_until: a refusal right after the IP's previous block doubles it (1 h, 2 h, 4 h, 8 h); a quiet spell or no previous block starts at 1 h
sed -n '/^free_block_until() {/,/^}/p' "$w/agent-run.sh" > "$w/fbu.sh"; source "$w/fbu.sh"
n=1800000000
b0="$(free_block_until 0 $n)"; d0=$(( b0 - n ))
[ "$d0" -ge 3600 ] && [ "$d0" -le 3630 ] && [ $(( b0 % 16 )) = 12 ] || fail "free block, first refusal: $d0 s, $((b0 % 16))"
b1="$(free_block_until "$b0" $(( b0 + 30 )))"; d1=$(( b1 - b0 - 30 ))
[ "$d1" -ge 7200 ] && [ "$d1" -le 7230 ] && [ $(( b1 % 16 )) = 13 ] || fail "free block, failed probe: $d1 s, $((b1 % 16))"
b2="$(free_block_until "$b1" $(( b1 + 30 )))"; [ $(( b2 - b1 - 30 )) -ge 14400 ] && [ $(( b2 % 16 )) = 14 ] || fail "free block, second failed probe: $((b2 - b1 - 30))"
b3="$(free_block_until "$b2" $(( b2 + 30 )))"; [ $(( b3 - b2 - 30 )) -ge 28800 ] && [ $(( b3 % 16 )) = 15 ] || fail "free block, third: $((b3 - b2 - 30))"
b4="$(free_block_until "$b3" $(( b3 + 30 )))"; [ $(( b4 - b3 - 30 )) -ge 28800 ] && [ $(( b4 - b3 - 30 )) -le 28830 ] || fail "free block capped at 8 h: $((b4 - b3 - 30))"
bq="$(free_block_until "$b3" $(( b3 + 8000 )))"; [ $(( bq - b3 - 8000 )) -le 3630 ] || fail "after a quiet spell the block starts again at 1 h: $((bq - b3 - 8000))"
ok "free_block_until: backoff 1 h -> 2 h -> 4 h -> 8 h on failed probes, reset after a quiet spell"
# a reset the provider names lengthens the block (never shortens it); an absurd one (> 24 h, < 60 s) is ignored
br="$(free_block_until 0 $n 18000)"; [ $(( br - n )) -ge 18030 ] && [ $(( br - n )) -le 18075 ] && [ $(( br % 16 )) = 12 ] || fail "free block with a named reset of 5 h: $((br - n))"
bs="$(free_block_until 0 $n 600)"; [ $(( bs - n )) -ge 3600 ] && [ $(( bs - n )) -le 3630 ] || fail "a named reset shorter than the step does not shorten it: $((bs - n))"
bz="$(free_block_until 0 $n 900000)"; [ $(( bz - n )) -ge 3600 ] && [ $(( bz - n )) -le 3630 ] || fail "a reset over 7 days is ignored: $((bz - n))"
bo="$(free_block_until 0 $n 018000)"; [ -n "$bo" ] && [ $(( bo - n )) -ge 18000 ] || fail "a zero-prefixed reset is read as decimal: ${bo:-empty}"
bw="$(free_block_until 0 $n 176400)"; [ $(( bw - n )) -ge 176430 ] && [ $(( bw - n )) -le 176460 ] || fail "a reset of 2 days 1 h (a weekly window) lengthens the block: $((bw - n))"
ok "free_block_until: a reset named by the provider lengthens the block, weekly resets count, absurd values are ignored"
sed -n '/^provider_refusal_text() {/,/^}/p' "$w/agent-run.sh" > "$w/prt.sh"; source "$w/prt.sh"
t="$(provider_refusal_text 'ERROR message="stream error" error="Free usage limit reached, resets in 5h" Authorization: Bearer sk-abcdefghijklmnopqrstuvwx key=abcdefghijklmnop1234')"
grep -q "resets in 5h" <<<"$t" && ! grep -q "abcdefghijklmnopqrstuvwx" <<<"$t" && ! grep -q "abcdefghijklmnop1234" <<<"$t" || fail "refusal text: $t"
t2="$(provider_refusal_text 'OPENCODE_API_KEY=abcdefghijklmnopqrstuvwxyz TOKEN=zyxwvutsrqponmlkjihgfedcba {"api_key":"qwertyuiopasdfghjkl123"} BEARER mnbvcxzlkjhgfdsapoiuy limit reached')"
for secret in abcdefghijklmnopqrstuvwxyz zyxwvutsrqponmlkjihgfedcba qwertyuiopasdfghjkl123 mnbvcxzlkjhgfdsapoiuy; do ! grep -q "$secret" <<<"$t2" || fail "refusal text keeps a secret ($secret): $t2"; done
grep -q "limit reached" <<<"$t2" || fail "refusal text lost the message: $t2"
t3="$(provider_refusal_text 'Authorization: Basic dXNlcjpwYXNzd29yZA== Bearer abcdefghijk password=hunter2 limit resets in 2 days')"
[[ "$t3" != *dXNlcjpw* && "$t3" != *abcdefghijk* && "$t3" != *hunter2* && "$t3" == *"resets in 2 days"* ]] || fail "short or Basic credentials not redacted: $t3"
[ "$(provider_refusal_text "$(head -c 4000 /dev/zero | tr '\0' x)" | wc -c)" -le 1501 ] || fail "refusal text length"
ok "provider_refusal_text: the provider's words kept, secrets removed, at most 1500 characters"
t0=$(date +%s)
l="$(run 'mkdir -p "$HOME/.local/share/opencode/log"; echo "ERROR service=session error=weekly usage limit reached. It will reset in 2 days 1 hours. To continue using this model now, enable usage" >> "$HOME/.local/share/opencode/log/run.log"; sleep 30')"
el=$(( $(date +%s) - t0 ))
[ "$(jq -c '[.transient, .retry_after_s]' <<<"$l")" = '["quota",176400]' ] || fail "silent quota wait: $l ($(cat "$w/log"))"
[ "$el" -lt 10 ] || fail "quota: engine stopped after ${el}s"
ok "agent-run: OpenCode silently waiting on a used-up quota stopped after ${el}s -> quota, reset in 2 d 1 h"
rm -rf "$w/home/.local/share/opencode/log"
# The quota line while the engine KEEPS WRITING (the free model, 2026-12-21: session files changed, the line was read only when the activity stopped ~3 min later,
# the IP was blocked late): stopped at the next check anyway
t0=$(date +%s)
l="$(AGENT_STALL_SECONDS=60 run 'mkdir -p "$HOME/.local/share/opencode/log"; echo "ERROR service=session error=weekly usage limit reached. It will reset in 1 hours. To continue" >> "$HOME/.local/share/opencode/log/run.log"; for i in $(seq 1 30); do touch "busy$i"; sleep 1; done')"
el=$(( $(date +%s) - t0 ))
[ "$(jq -c '.transient' <<<"$l")" = '"quota"' ] || fail "quota while the engine writes: $l ($(cat "$w/log"))"
[ "$el" -lt 12 ] || fail "quota while the engine writes: stopped after ${el}s"
ok "agent-run: a used-up quota is read while the engine still changes files (stopped after ${el}s)"
rm -rf "$w/home/.local/share/opencode/log"
t0=$(date +%s)
l="$(AGENT_RATE_QUIET_SECONDS=2 run 'mkdir -p "$HOME/.local/share/opencode/log"; echo "WARN retrying status=429 Too Many Requests retry-after=600" >> "$HOME/.local/share/opencode/log/run.log"; sleep 30')"
el=$(( $(date +%s) - t0 ))
[ "$(jq -c '[.transient, .retry_after_s]' <<<"$l")" = '["rate-limit",600]' ] || fail "silent rate-limit wait: $l ($(cat "$w/log"))"
ok "agent-run: OpenCode silently waiting on a 429 stopped after ${el}s -> rate-limit, Retry-After 600"
rm -rf "$w/home/.local/share/opencode/log"

# An old limit line in a log file that already existed (earlier step, e.g. the free model) must not stop this call
mkdir -p "$w/home/.local/share/opencode/log"
echo "ERROR service=session error=usage limit reached. It will reset in 5 hours (old free-model line)" > "$w/home/.local/share/opencode/log/run.log"
l="$(AGENT_STALL_SECONDS=20 AGENT_RATE_QUIET_SECONDS=1 run 'echo "next call, appended" >> "$HOME/.local/share/opencode/log/run.log"; sleep 6; head -c 600 /dev/zero | tr "\\0" x')"
[ "$(jq -c '[.rc, .transient]' <<<"$l")" = '[0,null]' ] || fail "old log line stopped the engine: $l ($(cat "$w/log"))"
ok "agent-run: a limit line written before this call (same log file) does not stop the engine"
rm -rf "$w/home/.local/share/opencode/log"

# Used-up OpenCode quota: kept until the reset (fake llm-slot.sh: the block in a file), tasks go to Claude Code
cat > "$w/config/llm-slot.sh" <<EOF2
llm_block_until() { cat "$w/block-\$1" 2>/dev/null || echo 0; }
llm_block_set() { echo "\$2" > "$w/block-\$1"; }
EOF2
printf '#!/usr/bin/env bash\necho claude-ran >> %s/claude-calls; head -c 600 /dev/zero | tr "\\0" y\n' "$w" > "$w/bin/claude"; chmod +x "$w/bin/claude"
export CLAUDE_CODE_OAUTH_TOKEN=x
t0=$(date +%s)
l="$(run 'mkdir -p "$HOME/.local/share/opencode/log"; echo "weekly usage limit reached. It will reset in 5 hours" >> "$HOME/.local/share/opencode/log/run.log"; sleep 30')"
[ "$(jq -c '[.rc, .transient, .fallback, (.ran | length)]' <<<"$l")" = '[0,null,"opencode usage limit used up",2]' ] || fail "quota then Claude: $l ($(cat "$w/log"))"
b="$(cat "$w/block-opencode")"; d=$(( b - t0 - 5 * 3600 )); [ "$d" -ge -2 ] && [ "$d" -le 15 ] || fail "block until: $b (t0 $t0)"
ok "agent-run: quota found -> OpenCode blocked for 5 h, the task done by Claude Code"
rm -rf "$w/home/.local/share/opencode/log"; : > "$w/claude-calls"
l="$(run 'touch '"$w"'/opencode-called; exit 0')"
[ ! -e "$w/opencode-called" ] || fail "OpenCode called while its quota is used up"
[ "$(jq -c '[.rc, .ran[0], .fallback]' <<<"$l")" = '[0,"opencode (usage limit used up)","opencode usage limit used up"]' ] || fail "blocked: $l"
[ -s "$w/claude-calls" ] || fail "Claude not called"
ok "agent-run: while blocked OpenCode is not called, Claude Code takes the task"
l="$(LLM_QUOTA_FALLBACK=none run 'exit 0')"
[ "$(jq -c '[.rc, .transient, (.retry_after_s > 17900)]' <<<"$l")" = '[75,"quota",true]' ] || fail "no fallback: $l"
ok "agent-run: LLM_QUOTA_FALLBACK=none -> the task fails as quota with the time to the reset"
echo "$(( $(date +%s) - 10 ))" > "$w/block-opencode"
l="$(run 'head -c 600 /dev/zero | tr "\\0" x')"
[ "$(jq -c '[.rc, .ran[0]]' <<<"$l")" = '[0,"opencode"]' ] || fail "after the reset: $l"
ok "agent-run: after the reset OpenCode is called again"
# Every pipeline whose failure may be an engine limit gives report-failure the work volume: without out/agent-tasks.jsonl
# there is no class and no reset time, and the run is never resumed (the pr-review-agent lacked it until this check)
for f in issue-agent issue-comment-agent pr-comment-agent triage-agent pr-review-agent; do
  [ "$(awk '/name: report-failure/{p=1} p&&/workspace: work/{print "yes"; exit} /name: record-run/{exit}' "$repo_root/tekton/pipeline-$f.yaml")" = yes ] \
    || fail "pipeline-$f: report-failure has no work workspace"
done
ok "pipelines: report-failure of every resumed pipeline mounts the work workspace"
# --- jq compatibility of resume.sh (the pods run jq 1.6: `end` is a keyword there, `$end` did not compile and no
# resume was ever created, 2026-12-08) -----------------------------------------------------------------------------
if grep -qE '(^|[^{"A-Za-z_])\$(end|def|if|then|elif|else|as|reduce|foreach|try|catch|label|import|include|and|or|not)\b' "$repo_root/agents/reconcile/resume.sh"; then
  fail "resume.sh uses a jq 1.6 keyword as a variable name"
fi
ok "resume.sh: no jq keyword used as a variable name"

# --- class auth (a refused login is no quota and is never resumed; mm#7563) -----------------------------------------
auth_plan="$(resume_plan auth 0 pr-comment-agent 0)"
[ "$(jq -r '.max' <<<"$auth_plan")" = 0 ] && [ "$(jq -r '.auth_refused' <<<"$auth_plan")" = true ] && [ -z "$(jq -r '.after // empty' <<<"$auth_plan")" ] \
  || fail "class auth must not be resumed: $auth_plan"
ok "class auth: no resume"
echo "$(resume_reason auth)" | grep -q "HTTP 401" || fail "resume_reason auth"
ok "class auth: reason in words"
grep -q 'Token exchange failed' "$repo_root/agents/agent-config/agent-run.sh" && grep -q 'transient=auth' "$repo_root/agents/agent-config/agent-run.sh" || fail "agent-run.sh must map a refused login to transient=auth"
ok "agent-run.sh: refused login -> transient=auth"
grep -q '== "auth"' "$repo_root/agents/agent-config/run-log.sh" || fail "run-log.sh must have class auth"
ok "run-log.sh: class auth"
echo "all run-resume tests passed"
