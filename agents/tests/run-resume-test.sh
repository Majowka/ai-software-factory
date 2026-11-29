#!/usr/bin/env bash
# Test of the auto-resume after a transient failure: run-resume.sh in agents/configmap-agent-config.yaml (which
# failures are transient, the decision with its limit and wait) and agent-run.sh (the class it writes to the run log,
# the liveness guard that stops a silent engine). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml"; }
key run-resume.sh > "$w/run-resume.sh"
source "$w/run-resume.sh"

# --- resume_class -----------------------------------------------------------------------------------------------
tr() { # <pipelineTask> <reason> <message> [pod]: one failed TaskRun
  jq -cn --arg t "$1" --arg r "$2" --arg m "$3" --arg p "${4:-pod-x}" \
    '{metadata: {labels: {"tekton.dev/pipelineTask": $t}}, status: {podName: $p, conditions: [{type: "Succeeded", status: "False", reason: $r, message: $m}]}}'; }
items() { jq -s '{items: .}' > "$w/tr.json"; }
mkdir -p "$w/out"; echo '{}' > "$w/pods.json"
class() { resume_class "$w/tr.json" "$w/pods.json" "$w/out"; }
expect() { local got; got="$(class)"; [ "$got" = "$1" ] || fail "$2: expected '$1', got '$got'"; ok "$2 -> ${1:-not transient}"; }

{ tr implement-and-create-pr TaskRunTimeout 'TaskRun "x" failed to finish within "1h0m0s"'; } | items
echo '{"task":"implement","rc":1,"transient":"rate-limit"}' > "$w/out/agent-tasks.jsonl"
expect "" "timeout wins over an agent class"
{ tr implement-and-create-pr Failed '"step-agent" exited with code 137' pod-a; } | items
echo '{"pod-a": {"reason": "Evicted", "disruption": ""}}' > "$w/pods.json"; : > "$w/out/agent-tasks.jsonl"
expect evicted "pod evicted (pod status)"
echo '{"pod-a": {"reason": "", "disruption": "TerminationByKubelet"}}' > "$w/pods.json"
expect evicted "pod with a DisruptionTarget condition"
echo '{}' > "$w/pods.json"
expect "" "exit 137 without pod information (could be OOM)"
{ tr verify Failed 'The node was low on resource: ephemeral-storage.'; } | items
expect evicted "eviction message"
{ tr verify Failed 'failed to create task run pod "x": pods "x" not found'; } | items
expect evicted "pod gone"
{ tr fetch-skills TaskRunImagePullFailed 'the step "fetch" in TaskRun "x" failed to pull the image'; } | items
expect image-pull "image pull"
{ tr implement-and-create-pr Failed '"step-agent" exited with code 1'; tr report-failure Failed 'evicted'; } | items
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
{ tr implement-and-create-pr Failed '"step-agent" exited with code 1'; } | items
expect "" "an ordinary failure"
rm -rf "$w/out"
expect "" "no work volume"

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
ok "resume_plan: waits, limit, pipelines"

# --- agent-run.sh: class in the run log and the liveness guard ---------------------------------------------------
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
run() { # <opencode script body>: runs the implement task, prints the run log line
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$w/bin/opencode"; chmod +x "$w/bin/opencode"
  : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"
  (cd "$w/repo" && PATH="$w/bin:$PATH" HOME="$w/home" AGENT_STALL_SECONDS=3 AGENT_STALL_CHECK_SECONDS=1 \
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
echo "all run-resume tests passed"
