#!/usr/bin/env bash
# Test of otel_env_for in agents/configmap-agent-config.yaml (agent-run.sh): off without FACTORY_OTLP_ENDPOINT, no prompt/tool
# detail export, no token in the agent environment.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
fn="$(awk '/^    otel_env_for\(\) \{/ { p = 1 } p { print } p && /^    \}$/ { exit }' "$repo_root/agents/configmap-agent-config.yaml" | sed 's/^    //')"
[ -n "$fn" ] || fail "otel_env_for not found"
eval "$fn"
set -u
unset FACTORY_OTLP_ENDPOINT
otel_env_for plan sonnet
[ "${#otel_env[@]}" -eq 0 ] || fail "must be empty without an endpoint"
# the call form used in agent-run.sh works with an empty array under set -u
[ "$(env ${otel_env[@]+"${otel_env[@]}"} echo ok)" = ok ] || fail "empty array expansion"
FACTORY_OTLP_ENDPOINT=http://otel.agents.svc:4318 HOSTNAME=pod-1 otel_env_for implement claude-sonnet-5-5
printf '%s\n' "${otel_env[@]}" > /tmp/otel-env-test.out
for want in CLAUDE_CODE_ENABLE_TELEMETRY=1 OTEL_LOG_USER_PROMPTS=0 OTEL_LOG_TOOL_DETAILS=0 OTEL_METRICS_INCLUDE_SESSION_ID=false \
  OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=cumulative \
  OTEL_EXPORTER_OTLP_ENDPOINT=http://otel.agents.svc:4318 "OTEL_RESOURCE_ATTRIBUTES=service.name=factory-agent,factory.task=implement,factory.model=claude-sonnet-5-5,factory.pod=pod-1"; do
  grep -qxF "$want" /tmp/otel-env-test.out || fail "missing $want"
done
grep -qi 'headers\|token\|authorization' /tmp/otel-env-test.out && fail "a credential in the agent environment"
rm -f /tmp/otel-env-test.out
echo "otel env test passed"
