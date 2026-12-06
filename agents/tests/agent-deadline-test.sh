#!/usr/bin/env bash
# Test of the time limits of agent tasks: agent-run.sh in agents/configmap-agent-config.yaml cuts the engine's time
# to what is left before AGENT_DEADLINE and does not start an engine with less than a minute left; the pipelines give
# every task that runs an agent a timeout of its own, the agent stops before it, and the tasks fit the run's budget.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# agent-run.sh with /config and /workspace moved into the temp dir, fake engines and a fake timeout(1) that records
# the limit it was given
mkdir -p "$w/config" "$w/workspace/out" "$w/bin"
awk '/^  agent-run\.sh: \|/ { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml" | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\n' > "$w/config/routing.env"
# agent-run.sh refuses to run without the shared policy (#368, fail closed), so the harness provides it like the pod does
awk '/^  agent-policy\.sh: \|/ { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml" > "$w/config/agent-policy.sh"
printf '#!/usr/bin/env bash\necho "$1" >> %s/limits\nshift\n"$@"\n' "$w" > "$w/bin/timeout"
printf '#!/usr/bin/env bash\nhead -c 600 /dev/zero | tr "\\0" x\n' > "$w/bin/opencode"
cp "$w/bin/opencode" "$w/bin/claude"
chmod +x "$w/bin/"*
run() { # <task> <limit> [deadline]
  : > "$w/limits"
  PATH="$w/bin:$PATH" AGENT_DEADLINE="${3:-}" CLAUDE_CODE_OAUTH_TOKEN=x bash "$w/agent-run.sh" "$1" "$2" "$w/log" "prompt" > /dev/null 2>&1
}
now() { date +%s; }

run implement 10m && [ "$(cat "$w/limits")" = 600 ] || fail "no deadline: limit 10m, got $(cat "$w/limits")"
ok "no deadline: the task's own limit"
run implement 10m $(( $(now) + 3600 )) && [ "$(cat "$w/limits")" = 600 ] || fail "far deadline: got $(cat "$w/limits")"
ok "deadline after the limit: the task's own limit"
run implement 3h $(( $(now) + 1200 ))
l="$(cat "$w/limits")"; [ "$l" -le 1200 ] && [ "$l" -ge 1195 ] || fail "opencode near deadline: expected ~1200, got $l"
ok "opencode: cut to the deadline ($l s)"
run plan 3h $(( $(now) + 900 ))
l="$(cat "$w/limits")"; [ "$l" -le 900 ] && [ "$l" -ge 895 ] || fail "claude near deadline: expected ~900, got $l"
ok "claude: cut to the deadline ($l s)"
rc=0; run implement 3h $(( $(now) + 30 )) || rc=$?
[ "$rc" = 124 ] && [ ! -s "$w/limits" ] || fail "30 s left: expected exit 124 and no engine, got rc $rc, limits '$(cat "$w/limits")'"
grep -q "no time left" "$w/log" || fail "30 s left: no log line"
ok "under a minute left: engine not started, exit 124"
rc=0; run plan 3h $(( $(now) - 10 )) || rc=$?
[ "$rc" = 124 ] && [ ! -s "$w/limits" ] || fail "deadline passed (claude): rc $rc"
ok "deadline passed: claude not started, exit 124"

# Pipelines: duration of a Tekton timeout in seconds (1h25m0s, 15m0s, 3h0m0s)
dur() { local s=0 v="$1" n
  [[ "$v" =~ ([0-9]+)h ]] && s=$(( s + BASH_REMATCH[1] * 3600 ))
  [[ "$v" =~ ([0-9]+)m ]] && s=$(( s + BASH_REMATCH[1] * 60 ))
  [[ "$v" =~ ([0-9]+)s$ ]] && s=$(( s + BASH_REMATCH[1] ))
  echo "$s"; }
task_timeout() { # <pipeline file> <task>
  awk -v t="$2" '$0 == "    - name: " t { inside = 1; next } inside && /^    - name: / { exit } inside && /^      timeout: / { print $2; exit }' "$1"; }
for p in issue-agent:implement-and-create-pr:new-issue issue-comment-agent:handle-issue-comment:issue-comment \
         pr-comment-agent:handle-pr-comment:pr-comment pr-comment-agent:handle-pr-comment:ci-fix; do
  IFS=: read -r pipeline task trigger <<<"$p"
  f="$repo_root/tekton/pipeline-$pipeline.yaml"
  h="$(task_timeout "$f" "$task")"; v="$(task_timeout "$f" verify)"
  [ -n "$h" ] || fail "$pipeline: task $task has no timeout (Tekton's default 1h kills the agent)"
  [ -n "$v" ] || fail "$pipeline: task verify has no timeout"
  budget="$(awk '/^          tasks: / { print $2; exit }' "$repo_root/tekton/triggertemplate-$trigger.yaml")"
  [ -n "$budget" ] || fail "$trigger: no timeouts.tasks"
  # 15 minutes for authorize, print-event, fetch-skills and publish
  [ $(( $(dur "$h") + $(dur "$v") + 900 )) -le "$(dur "$budget")" ] \
    || fail "$pipeline: $task $h + verify $v + 15m do not fit timeouts.tasks $budget of $trigger"
  d="$(grep -oE 'date \+%s\) \+ [0-9]+ \* 60 \)\) > /workspace/task-deadline' "$f" | grep -oE '[0-9]+ \* 60' | grep -oE '^[0-9]+')"
  [ "$(grep -c 'task-deadline' "$f")" -ge 3 ] || fail "$pipeline: plan and agent steps do not read the task deadline"
  [ $(( d * 60 + 900 )) -le "$(dur "$h")" ] || fail "$pipeline: deadline ${d} min leaves under 15 min of the $h timeout"
  ok "$pipeline ($trigger): $task $h (agent deadline ${d} min), verify $v, run tasks $budget"
done
vd="$(grep -oE 'VERIFY_AGENT_MINUTES:-[0-9]+' "$repo_root/tekton/task-verify-build.yaml" | grep -oE '[0-9]+$')"
for pipeline in issue-agent issue-comment-agent pr-comment-agent; do
  v="$(task_timeout "$repo_root/tekton/pipeline-$pipeline.yaml" verify)"
  [ $(( vd * 60 + 900 )) -le "$(dur "$v")" ] || fail "$pipeline: verify agent deadline ${vd} min leaves under 15 min of $v"
done
ok "verify: agent deadline ${vd} min"
echo "All agent deadline checks passed"
grep -q 'cap_s "\$(build_secs)"' "$repo_root/tekton/task-verify-build.yaml" && ! grep -q 'timeout 15m bash' "$repo_root/tekton/task-verify-build.yaml" \
  || fail "verify: build and regression checks are not capped by the hard end"
ok "verify: build and regression checks capped by the hard end"
grep -q 'leaving the queue' "$repo_root/agents/configmap-agent-config.yaml" || fail "waiting for an LLM slot does not stop at the deadline"
ok "waiting for an LLM slot stops at the deadline"
