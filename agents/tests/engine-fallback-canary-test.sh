#!/usr/bin/env bash
# Plumbing test of agents/canary/engine-fallback-canary.sh with a fake kubectl and a fake dispatch script (the real dispatcher is tested by
# engine-block-matrix-test.sh): scenario loop, test objects, expected starts from the model, the verdict line and the exit code.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
mkdir -p "$w/bin" "$w/f"; cp "$repo_root/agents/agent-config/routing.env" "$w/routing.env"
export FAKE="$w/f" MODEL="$repo_root/agents/canary/engine-fallback-model.sh" ROUTING="$w/routing.env"

# The "live" dispatch script of the fake Deployment: reads the test Leases, applies the model, starts runs like the dispatcher would (BREAK=1: starts nothing)
cat > "$w/fake-dispatch.sh" <<'DISPATCH'
source "$MODEL"
blocked=" $(cat "$FAKE/blocks.txt" 2>/dev/null | tr '\n' ' ') "
read -r eng cap <<<"$(ef_expect "$blocked" "$ROUTING")"
echo "$(date -u +%FT%TZ) LLM: fake $eng"
if [ "${BREAK:-}" = 1 ] && [ "$eng" != none ]; then exit 0; fi
if [ -f "$FAKE/runs.json" ] && jq -e '[.items[].metadata.name] | index("issue-agent-sim-resume1")' "$FAKE/runs.json" >/dev/null 2>&1; then
  # a limit resume: waits while no engine can take it, starts otherwise
  if [ "$eng" = none ]; then echo "$(date -u +%FT%TZ) LLM: opencode used up, no usable fallback"; else echo "$(date -u +%FT%TZ) started issue-agent-sim-resume1"; echo issue-agent-sim-resume1 >> "$FAKE/started.txt"; fi
  exit 0
fi
case "$eng" in
  none) echo "$(date -u +%FT%TZ) LLM: opencode used up, no usable fallback"; names="" ;;
  opencode-free) echo "$(date -u +%FT%TZ) LLM: opencode used up, on opencode-free: at most $cap slots in use (fix and ci-fix runs on pull requests, and with PLAN_UNAVAILABLE_SKIP=on issue runs of the free repositories without a plan; review and triage wait)"; names="pr-comment-agent-sim-fix issue-agent-sim-code" ;;
  default) names="issue-agent-sim-code pr-comment-agent-sim-fix issue-agent-sim-other pr-review-agent-sim-review" ;;
  claude-api) echo "$(date -u +%FT%TZ) LLM: opencode used up, on $eng: at most $cap slots in use"
    if ef_api_only "$blocked" "$ROUTING"; then names="pr-review-agent-sim-review"   # the reserve: only the review (CLAUDE_API_TASKS)
    else names="$(echo pr-review-agent-sim-review issue-agent-sim-code pr-comment-agent-sim-fix issue-agent-sim-other | tr ' ' '\n' | head -n "$(ef_starts "$cap" "${MAX_ACTIVE:-6}" "${REVIEW_LANE:-0}")" | tr '\n' ' ')"; fi ;;
  *) echo "$(date -u +%FT%TZ) LLM: opencode used up, on $eng: at most $cap slots in use"; names="$(echo pr-review-agent-sim-review issue-agent-sim-code pr-comment-agent-sim-fix issue-agent-sim-other | tr ' ' '\n' | head -n "$(ef_starts "$cap" "${MAX_ACTIVE:-6}" "${REVIEW_LANE:-0}")" | tr '\n' ' ')" ;;
esac
echo "$(date -u +%FT%TZ) active 0/6, waiting 4 (0 held behind a run of the same task, 0 waiting for the task of their pull request)"
for n in $names; do echo "$(date -u +%FT%TZ) started $n"; echo "$n" >> "$FAKE/started.txt"; done
# the next round (12 s later, slots free again as the test runs end at once) starts the rest: it must not count
if [ "$eng" != none ] && [ "$eng" != default ] && [ "$eng" != opencode-free ]; then
  echo "$(date -u -d '+11 sec' +%FT%TZ) active 0/6, waiting 1 (0 held behind a run of the same task, 0 waiting for the task of their pull request)"; echo "$(date -u -d '+12 sec' +%FT%TZ) started issue-agent-sim-other"; echo issue-agent-sim-other >> "$FAKE/started.txt"
fi
DISPATCH

cat > "$w/bin/kubectl" <<'KUBECTL'
#!/usr/bin/env bash
args=("$@"); [ "$1" = -n ] && { ns="$2"; shift 2; }
case "$*" in
  "get deploy run-dispatcher -o json") jq -n --rawfile s "$FAKE_DISPATCH" '{spec: {template: {spec: {containers: [{name: "dispatch", args: [$s],
      env: [{name: "MAX_ACTIVE", value: "6"}, {name: "REVIEW_LANE", value: "3"}, {name: "POLL_SECONDS", value: "10"}, {name: "NAMESPACE", valueFrom: {}}]}]}}}}' ;;
  "get pipeline "*) ;;
  "get pipelineruns -o json") jq --rawfile s "$FAKE/started.txt" '.items |= map(if (.metadata.name as $n | ($s | split("\n") | index($n))) != null then .spec.status = null else . end)' "$FAKE/runs.json" ;;
  "delete pipelineruns -l ai-factory/sim=true "*) rm -f "$FAKE/runs.json" "$FAKE/started.txt"; : > "$FAKE/started.txt" ;;
  "delete leases -l ai-factory/sim=true "*) rm -f "$FAKE/blocks.txt" ;;
  "delete leases -l ai-factory/task-lease "*) ;;
  "delete lease canary-lock") rm -f "$FAKE/lock" ;;
  "get lease canary-lock "*) echo "$(date +%s)" ;;
  "create -f -") in="$(cat)"
    if jq -e '.kind == "List"' <<<"$in" >/dev/null; then echo "$in" > "$FAKE/runs.json"
    elif jq -e '.kind == "PipelineRun"' <<<"$in" >/dev/null; then jq -s '{items: .}' <<<"$in" > "$FAKE/runs.json"
    elif jq -e '.metadata.name == "canary-lock"' <<<"$in" >/dev/null; then [ ! -e "$FAKE/lock" ] || exit 1; : > "$FAKE/lock"
    else jq -r '.metadata.labels["ai-factory/llm-block"]' <<<"$in" >> "$FAKE/blocks.txt"; fi ;;
  *) echo "fake kubectl: unexpected: $*" >&2; exit 1 ;;
esac
KUBECTL
cat > "$w/bin/timeout" <<'T'
#!/usr/bin/env bash
shift; exec "$@"
T
chmod +x "$w/bin/kubectl" "$w/bin/timeout"
export FAKE_DISPATCH="$w/fake-dispatch.sh" PATH="$w/bin:$PATH"

run() { env ROUTING_ENV="$w/routing.env" MODEL_SH="$MODEL" SCENARIO_TIMEOUT_S=5 bash "$repo_root/agents/canary/engine-fallback-canary.sh" > "$w/out.json" 2> "$w/err.log"; }
if run; then rc=0; else rc=$?; fi
v="$(tail -n1 "$w/out.json")"
[ "$rc" = 0 ] && [ "$(jq -r '.ok' <<<"$v")" = true ] && [ "$(jq -r '.suite' <<<"$v")" = engine-fallback ] && [ "$(jq -r '.scenarios' <<<"$v")" = 11 ] \
  && [ ! -e "$w/f/lock" ] && ok "all scenarios pass against a dispatcher that follows the model, lock given back: verdict $(jq -c . <<<"$v")" || bad "pass case rc=$rc: $v $(tail -5 "$w/err.log")"
rm -f "$w/f/"*
[ ! -e "$w/f/lock" ] && ok "the lock Lease is given back" || bad "lock left behind"
if BREAK=1 run; then rc=0; else rc=$?; fi
v="$(tail -n1 "$w/out.json")"
[ "$rc" = 1 ] && [ "$(jq -r '.ok' <<<"$v")" = false ] && [ "$(jq -r '.failed | length' <<<"$v")" -ge 1 ] \
  && ok "a dispatcher that starts nothing although an engine works fails the canary (exit 1, verdict ok:false, $(jq -r '.failed | length' <<<"$v") scenarios)" || bad "broken case rc=$rc: $v"
[ "$fail" = 0 ] && echo "engine-fallback-canary-test: passed" || { echo "engine-fallback-canary-test: FAILED"; exit 1; }
