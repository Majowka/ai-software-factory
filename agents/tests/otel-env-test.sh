#!/usr/bin/env bash
# Test of otel_env_for in agents/configmap-agent-config.yaml (agent-run.sh): off without FACTORY_OTLP_ENDPOINT, no prompt/tool
# detail export, no token in the agent environment.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
fn="$(awk '/^    otel_env_for\(\) \{/ { p = 1 } /^    engine_session=/ { exit } p { print }' "$repo_root/agents/configmap-agent-config.yaml" | sed 's/^    //')"
[ -n "$fn" ] || fail "otel_env_for not found"
eval "$fn"
set -u
unset FACTORY_OTLP_ENDPOINT
otel_env_for plan sonnet
[ "${#otel_env[@]}" -eq 0 ] || fail "must be empty without an endpoint"
# the call form used in agent-run.sh works with an empty array under set -u
[ "$(env ${otel_env[@]+"${otel_env[@]}"} echo ok)" = ok ] || fail "empty array expansion"
FACTORY_OTLP_ENDPOINT=http://otel.agents.svc:4318 HOSTNAME=pod-1 task=IMPLEMENT size=S engine=claude REPO_FULL_NAME=o/r otel_env_for implement claude-sonnet-5-5
printf '%s\n' "${otel_env[@]}" > /tmp/otel-env-test.out
for want in CLAUDE_CODE_ENABLE_TELEMETRY=1 OTEL_LOG_USER_PROMPTS=0 OTEL_LOG_TOOL_DETAILS=0 OTEL_METRICS_INCLUDE_SESSION_ID=false \
  OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=cumulative \
  OTEL_EXPORTER_OTLP_ENDPOINT=http://otel.agents.svc:4318 "OTEL_RESOURCE_ATTRIBUTES=service.name=factory-agent,factory.task=implement,factory.model=claude-sonnet-5-5,factory.pod=pod-1,factory.pipeline=unknown,factory.phase=implement,factory.repo=o/r,factory.size=s,factory.engine=claude"; do
  grep -qxF "$want" /tmp/otel-env-test.out || fail "missing $want"
done
grep -qi 'headers\|token\|authorization' /tmp/otel-env-test.out && fail "a credential in the agent environment"
rm -f /tmp/otel-env-test.out
# task event: pipeline and run id from the pod name, Bash classes, no command text, no identity
w="$(mktemp -d)"; printf '#!/bin/sh\ncat > %s/body.json\n' "$w" > "$w/curl"; chmod +x "$w/curl"
tools_file="$w/tools.jsonl"
printf '%s\n' '{"tool":"bash","a":{"c":"go test ./..."}}' '{"tool":"bash","a":{"c":"sed -n 1,5p x.go"}}' '{"tool":"bash","a":{"c":"go build ./..."}}' '{"tool":"bash","a":{"c":"foo --bar"}}' '{"tool":"read","a":{"f":"x"}}' > "$tools_file"
HOSTNAME=pr-review-agent-abc12-review-pod task=REVIEW size="" engine=opencode FACTORY_TEL_REPO=o/r FACTORY_TEL_NUMBER=7 FACTORY_OTLP_ENDPOINT=http://c:4318 PATH="$w:$PATH" \
  otel_task_event 0 12 '{"n":5,"by":{"lsp":1},"denied":0}' "opencode x"
b="$(cat "$w/body.json")"
for want in '"factory.run_id"' 'pr-review-agent-abc12' '"factory.pipeline"' '"stringValue":"review"' '"factory.number"' '"stringValue":"7"'; do
  grep -qF "$want" <<<"$b" || fail "task event lacks $want"
done
[ "$(jq -r '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key=="factory.bash.test") | .value.intValue' <<<"$b")" = 1 ] || fail "bash test class"
[ "$(jq -r '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key=="factory.bash.other") | .value.intValue' <<<"$b")" = 1 ] || fail "bash other class"
grep -qF 'go test' <<<"$b" && fail "command text exported"
while read -r h want pl; do
  HOSTNAME="$h"
  [ "$(otel_run_id)" = "$want" ] || fail "run id of $h is $(otel_run_id), want $want"
  [ "$(otel_pipeline)" = "$pl" ] || fail "pipeline of $h is $(otel_pipeline), want $pl"
done <<'NAMES'
pr-review-agent-auto-7160-7e3ae824306b-review-pod pr-review-agent-auto-7160-7e3ae824306b pr-review-agent
pr-review-agent-obs-1239095803-review-pod pr-review-agent-obs-1239095803 pr-review-agent
pr-review-agent-7465058316-review-pod pr-review-agent-7465058316 pr-review-agent
pr-comment-agent-i7464394242-handle-pr-comment-pod pr-comment-agent-i7464394242 pr-comment-agent
pr-review-agent-auto-7170-abcdefabcdef-review-pod pr-review-agent-auto-7170-abcdefabcdef pr-review-agent
NAMES
# FACTORY_TEL_RUN (PipelineRun name) wins over a cut pod name (63 characters + hash) and over an unrecognised one
HOSTNAME=pr-comment-agent-conflic7a73e3b4d5f6-handle-pr-comment-pod FACTORY_TEL_RUN=pr-comment-agent-conflicts-pr7000-r1x2z
[ "$(otel_run_id)" = "pr-comment-agent-conflicts-pr7000-r1x2z" ] || fail "run id from FACTORY_TEL_RUN: $(otel_run_id)"
[ "$(otel_pipeline)" = "pr-comment-agent" ] || fail "pipeline from FACTORY_TEL_RUN: $(otel_pipeline)"
HOSTNAME=x-pod FACTORY_TEL_RUN=pr-review-agent-7492308794
[ "$(otel_run_id)" = "pr-review-agent-7492308794" ] || fail "run id from FACTORY_TEL_RUN, odd pod name"
# an empty FACTORY_TEL_RUN (verify-build run-name default) falls back to the pod name
HOSTNAME=pr-review-agent-7465058316-review-pod FACTORY_TEL_RUN=""
[ "$(otel_run_id)" = "pr-review-agent-7465058316" ] || fail "empty FACTORY_TEL_RUN must fall back to the pod name"
unset FACTORY_TEL_RUN
rm -rf "$w"
echo "otel env test passed"

# FACTORY_OTLP_ENDPOINT must not be exported to the engine's environment: tests run by an agent on this repo would post fake
# factory.task events (rc 1/124 from stubs) to the prod collector. telemetry.env is sourced outside `set -a`.
grep -qF '[ -f /config/telemetry.env ] && source /config/telemetry.env; set +a' "$repo_root/agents/configmap-agent-config.yaml" \
  && fail "telemetry.env is sourced under set -a (exported to the engine and its tests)"
grep -qxF '    [ -f /config/telemetry.env ] && source /config/telemetry.env' "$repo_root/agents/configmap-agent-config.yaml" \
  || fail "telemetry.env sourcing line not found"
echo "ok: telemetry.env not exported"
