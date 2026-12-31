#!/usr/bin/env bash
# Emergency-path canary of the run-dispatcher (CronJob engine-fallback-canary): runs the LIVE dispatch script (taken from Deployment run-dispatcher, so
# it is the code that really runs) against an isolated namespace (SIM_NS, default ai-factory-sim) with test Leases llm-block-<engine> and four
# Pending PipelineRuns, for a series of "engines used up" scenarios, and checks (model: engine-fallback-model.sh, same as the CI matrix test):
#   - a code-writing run starts within START_MAX_S (the dispatcher polls every POLL_SECONDS) on the engine the routing order gives, within its slots;
#   - with only OpenCode free left only fix and ci-fix runs on pull requests start (the pinned start patch goes through the REAL Tekton webhook,
#     which refuses a spec change of a Pending run: the dispatcher must fall back to a status-only patch, asf#720);
#   - with no engine left nothing starts and the log gives the reason.
# Isolation: nothing in namespace ai-factory is written. The Leases and runs of the production dispatcher, the Max thresholds and the real llm-block
# Leases are not read or changed; SIM_NS holds only the test objects (Pipelines with a never-true `when`, so a started run makes no pod).
# Result: one JSON line {"suite":"engine-fallback","ok":bool,"failed":[...],...} (alert factory-engine-fallback-failed) and exit 1 when not ok.
set -uo pipefail
NS="${NAMESPACE:-ai-factory}"; SIM_NS="${SIM_NS:-ai-factory-sim}"
START_MAX_S="${START_MAX_S:-60}"; SCENARIO_TIMEOUT_S="${SCENARIO_TIMEOUT_S:-45}"
ROUTING_ENV="${ROUTING_ENV:-/config/routing.env}"
MODEL_SH="${MODEL_SH:-/script/engine-fallback-model.sh}"
work="$(mktemp -d)"
log() { echo "engine-fallback-canary: $*" >&2; }
now_iso() { date -u -d "@$(( $(date +%s) + $1 ))" +%FT%TZ; }
# shellcheck disable=SC1090
source "$MODEL_SH" || { log "cannot read $MODEL_SH"; exit 2; }
k() { kubectl -n "$SIM_NS" "$@"; }
# Test objects carry label ai-factory/sim=true; the dispatcher's own task Leases carry ai-factory/task-lease. Only those are deleted between scenarios.
sim_clean() { k delete pipelineruns -l ai-factory/sim=true --wait=true >/dev/null 2>&1; k delete leases -l 'ai-factory/sim=true' --wait=true >/dev/null 2>&1
  k delete leases -l ai-factory/task-lease --wait=true >/dev/null 2>&1; }
# One check at a time in SIM_NS (a manual Job may overlap a scheduled one, and both use the same fixture names): Lease canary-lock, stale after 25 min
lock_taken=0
unlock() { [ "$lock_taken" = 0 ] || k delete lease canary-lock >/dev/null 2>&1; }
trap 'unlock; rm -rf "$work"' EXIT
take_lock() {
  local i started
  for i in $(seq 1 60); do
    if jq -cn --arg t "$(date +%s)" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: "canary-lock", annotations: {"ai-factory/started": $t}}, spec: {}}' | k create -f - >/dev/null 2>&1; then lock_taken=1; return 0; fi
    started="$(k get lease canary-lock -o jsonpath='{.metadata.annotations.ai-factory/started}' 2>/dev/null)"
    [[ "$started" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - started )) -gt 1500 ] && k delete lease canary-lock >/dev/null 2>&1
    sleep 15
  done
  return 1
}

# The live dispatch script and its literal environment (volumes and secrets are not needed: no OpenCode key means no usage poll)
kubectl -n "$NS" get deploy run-dispatcher -o json > "$work/deploy.json" || { log "cannot read Deployment run-dispatcher"; exit 2; }
jq -r '.spec.template.spec.containers[] | select(.name == "dispatch") | .args[0]' "$work/deploy.json" > "$work/dispatch.sh"
[ -s "$work/dispatch.sh" ] || { log "no dispatch script in Deployment run-dispatcher"; exit 2; }
jq -r '.spec.template.spec.containers[] | select(.name == "dispatch") | .env[]? | select(.value != null)
  | select(.name | IN("NAMESPACE","OK_FILE","CLOSED_FILE","TASK_OF_FILE","HOME","POLL_SECONDS","RECONCILE_MAX_AGE") | not) | "export \(.name)=\(.value | @sh)"' "$work/deploy.json" > "$work/env.sh"
poll="$(jq -r '.spec.template.spec.containers[] | select(.name == "dispatch") | .env[]? | select(.name == "POLL_SECONDS") | .value' "$work/deploy.json")"
[[ "$poll" =~ ^[0-9]+$ ]] || poll=10
MAX_ACTIVE="$(jq -r '.spec.template.spec.containers[] | select(.name == "dispatch") | .env[]? | select(.name == "MAX_ACTIVE") | .value' "$work/deploy.json")"
REVIEW_LANE="$(jq -r '.spec.template.spec.containers[] | select(.name == "dispatch") | .env[]? | select(.name == "REVIEW_LANE") | .value' "$work/deploy.json")"
[[ "$MAX_ACTIVE" =~ ^[0-9]+$ ]] || MAX_ACTIVE=6; [[ "$REVIEW_LANE" =~ ^[0-9]+$ ]] || REVIEW_LANE=0
free_repo="$(sed -n 's/^FREE_DEFAULT_REPOS=["'"'"']\{0,1\}\([^"'"'"' ,]*\).*/\1/p' "$ROUTING_ENV" | tail -n1)"; free_repo="${free_repo:-Majowka/mesh-manager}"
other_repo="Majowka/engine-fallback-sim"
k get pipeline issue-agent pr-comment-agent pr-review-agent >/dev/null 2>&1 || { log "namespace $SIM_NS is not ready (Pipelines issue-agent, pr-comment-agent, pr-review-agent missing)"; exit 2; }
take_lock || { log "cannot take the lock canary-lock in $SIM_NS (another check holds it for over 15 min)"; exit 2; }

mkrun() { # name pipeline repo param value [mode] -> a Pending PipelineRun that starts only through the dispatcher
  jq -cn --arg n "$1" --arg pl "$2" --arg repo "$3" --arg p "$4" --arg v "$5" --arg m "${6:-}" --arg c "$(now_iso -900)" \
    '{apiVersion: "tekton.dev/v1", kind: "PipelineRun", metadata: {name: $n, labels: {"ai-factory/sim": "true"}},
      spec: {status: "PipelineRunPending", pipelineRef: {name: $pl},
        params: ([{name: "repo-full-name", value: $repo}, {name: $p, value: $v}] + (if $m != "" then [{name: "mode", value: $m}] else [] end))}}'
}
mkblock() { jq -cn --arg e "$1" --arg u "$(now_iso 3600)" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: ("llm-block-" + $e), labels: {"ai-factory/llm-block": $e, "ai-factory/sim": "true"},
  annotations: {"ai-factory/until": $u, "ai-factory/reason": "engine-fallback-canary", "ai-factory/set-by": "engine-fallback-canary"}}, spec: {}}'; }

ALL=(opencode claude claude-api agy-gemini agy-claude opencode-free)
minus() { local x="$1" e out=(); shift; for e in "$@"; do [ "$e" = "$x" ] || out+=("$e"); done; echo "${out[*]}"; }
SCENARIOS=(
  ""                                                         # nothing used up
  "opencode"                                                 # Go -> Claude Max
  "opencode claude"                                          # + Max -> claude-api
  "opencode claude claude-api"                               # + claude-api -> agy
  "opencode claude claude-api agy-gemini"                    # one agy pool used up (asf#719): agy still works
  "opencode claude claude-api agy-gemini agy-claude"         # only OpenCode free left
  "opencode claude claude-api agy-gemini agy-claude opencode-free"  # nothing left
  "$(minus claude "${ALL[@]}")"                              # everything except Max
  "$(minus claude-api "${ALL[@]}")"                          # everything except claude-api
)

failed=(); max_start=0; pin_refused=0; pinned_n=0; n=0
for blocked in "${SCENARIOS[@]}"; do
  n=$((n + 1)); name="blocked: ${blocked:-nothing}"
  sim_clean
  for e in $blocked; do mkblock "$e" | k create -f - >/dev/null || { log "cannot create the test block $e"; exit 2; }; done
  { mkrun issue-agent-sim-code issue-agent "$free_repo" issue 1
    mkrun pr-comment-agent-sim-fix pr-comment-agent "$free_repo" pr-number 4
    mkrun issue-agent-sim-other issue-agent "$other_repo" issue 2
    mkrun pr-review-agent-sim-review pr-review-agent "$free_repo" pr-number 3 comment; } | jq -s '{apiVersion: "v1", kind: "List", items: .}' | k create -f - >/dev/null || { log "cannot create the test runs"; exit 2; }
  # The production safeguard stays on: a PR run waits for its task mapping (TASK_MAP_WAIT 180 s); the canary writes the identity mappings reconcile would
  : > "$work/closed.txt"; printf '%s#4 %s#4\n%s#3 %s#3\n' "$free_repo" "$free_repo" "$free_repo" "$free_repo" > "$work/task-of.txt"; date +%s > "$work/ok"
  rm -rf "$work/tmp"; mkdir -p "$work/tmp"
  t0="$(date +%s)"
  ( export NAMESPACE="$SIM_NS" OK_FILE="$work/ok" CLOSED_FILE="$work/closed.txt" TASK_OF_FILE="$work/task-of.txt" HOME="$work/tmp" POLL_SECONDS="$poll" RECONCILE_MAX_AGE=0
    # shellcheck disable=SC1090
    source "$work/env.sh"; export NAMESPACE="$SIM_NS" FREE_EGRESS_REQUIRE_FIT=0   # the canary SA reads no nodes/pods (and the sim namespace has none): without a reading #954 would pin no Free egress route
    # the dispatch script keeps its state in /tmp/*: a private scratch directory per scenario instead of the real /tmp
    timeout "$SCENARIO_TIMEOUT_S" bash -c "$(sed "s#/tmp/#$work/tmp/#g" "$work/dispatch.sh")" ) > "$work/out.log" 2>&1
  read -r eng cap <<<"$(ef_expect " $blocked " "$ROUTING_ENV")"
  # A started test run ends at once (its Pipeline skips every task), so its slot is free again after ~12 s and the NEXT dispatch round starts more runs.
  # Only the first round is judged: the "started" lines of the first dispatcher round. The runs are still read from the API (a failed read is no pass).
  k get pipelineruns -o json > "$work/runs.json" || { failed+=("$name: cannot read the PipelineRuns"); log "FAIL $name: cannot read the PipelineRuns"; continue; }
  # The first round = the "started" lines between the first and the second "active N/M, waiting" line of the dispatcher (not a time window: a round can last longer than 4 s)
  started="$(awk '/ active [0-9]+\/[0-9]+, waiting / { r++; next } r == 1 && / started [^ ]+/ { for (i = 1; i <= NF; i++) if ($i == "started") { print $(i + 1); break } }' "$work/out.log" | sort | tr '\n' ' ')"
  nstarted="$(wc -w <<<"$started")"
  # and those runs must really have left Pending in the API
  for r in $started; do jq -e --arg n "$r" '.items[] | select(.metadata.name == $n and (.spec.status // "") == "PipelineRunPending")' "$work/runs.json" >/dev/null 2>&1 && { failed+=("$name: $r logged as started but still Pending"); }; done
  # start latency: the dispatcher's own "started" line timestamps
  lat="$(sed -n 's/^\([0-9T:Z-]*\) started .*/\1/p' "$work/out.log" | while read -r ts; do echo $(( $(date -u -d "$ts" +%s) - t0 )); done | sort -n | tail -n1)"
  [ -z "$lat" ] || { [ "$lat" -le "$max_start" ] || max_start="$lat"; }
  grep -q "the spec of a Pending run cannot be changed (HTTP 400)" "$work/out.log" && pin_refused=1
  bad=""
  # Egress pinning (the Free engine): a run that started "via OpenCode Free egress" must carry the node affinity in the API (it was re-created with it,
  # Tekton 1.6 refuses a spec patch of a Pending run); "re-creating failed" with a route selected is a failure of the pin
  for r in $(sed -n 's/^[0-9T:Z-]* started \([^ ]*\) .*via OpenCode Free egress.*/\1/p' "$work/out.log"); do
    pinned_n=$((pinned_n + 1))
    jq -e --arg n "$r" '.items[] | select(.metadata.name == $n) | .spec.taskRunTemplate.podTemplate.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution' "$work/runs.json" >/dev/null 2>&1 \
      || bad="$r started via a Free egress route but the run in the API has no node affinity"
  done
  grep -qE "re-creating failed, starting without Free egress pinning|could not create it with pinning|deleted but not created" "$work/out.log" && bad="${bad:+$bad; }a run could not be re-created with the Free egress pinning"
  # a free scenario that starts runs while a route is configured must pin at least one of them (pinned_runs must not stay 0 unnoticed)
  [ "$eng" = opencode-free ] && [ -r /egress/routes.json ] && ! grep -q "via OpenCode Free egress" "$work/out.log" && bad="${bad:+$bad; }no run was started via a Free egress route although routes are configured"
  case "$eng" in
    default) want="$(ef_starts 99 "${MAX_ACTIVE:-6}" "${REVIEW_LANE:-0}")"; [ "$nstarted" = "$want" ] || bad="expected $want starts, got $nstarted ($started)" ;;
    none) { [ "$nstarted" = 0 ] && grep -q "LLM: opencode used up, no usable fallback" "$work/out.log"; } || bad="expected nothing to start with a logged reason, started: ${started:-none}" ;;
    opencode-free) { [ "$nstarted" = 2 ] && [[ "$started" == *"pr-comment-agent-sim-fix "* && "$started" == *"issue-agent-sim-code "* ]] && grep -q "on opencode-free: at most $cap slots in use (fix and ci-fix runs on pull requests" "$work/out.log"; } \
      || bad="expected the fix run and the issue run of $free_repo on opencode-free (no plan), not the other repository or the review, started: ${started:-none}; $(grep -E 'LLM' "$work/out.log" | tail -n1)" ;;
    *) want="$(ef_starts "$cap" "${MAX_ACTIVE:-6}" "${REVIEW_LANE:-0}")"
       # claude-api as the reserve (CLAUDE_API_TASKS, agy used up too): only the review starts; the plan, implement and fix runs wait
       if [ "$eng" = claude-api ] && ef_api_only " $blocked " "$ROUTING_ENV"; then
         want="$(ef_api_only_starts "${REVIEW_LANE:-0}")"
         if [ "$nstarted" = "$want" ] && ! [[ "$started" == *"issue-agent-sim-"* || "$started" == *"pr-comment-agent-sim-fix "* ]] && grep -q "on $eng: at most $cap slots in use" "$work/out.log"; then :
         else bad="expected only the review to start on the claude-api reserve, got $nstarted: ${started:-none}; $(grep -E 'LLM' "$work/out.log" | tail -n1)"; fi
       else
       { [ "$nstarted" = "$want" ] && grep -q "on $eng: at most $cap slots in use" "$work/out.log"; } || bad="expected $want start(s) on $eng, got $nstarted; $(grep -E 'LLM' "$work/out.log" | tail -n1)"
       fi ;;
  esac
  [ -z "$bad" ] || true
  [ -z "$bad" ] && [ "$eng" != none ] && [ -n "${lat:-}" ] && [ "$lat" -gt "$START_MAX_S" ] && bad="first start after ${lat}s (limit ${START_MAX_S}s)"
  if [ -n "$bad" ]; then failed+=("$name: $bad"); log "FAIL $name: $bad"; tail -n 12 "$work/out.log" >&2; else log "ok   $name -> $eng$([ -n "${lat:-}" ] && echo ", first start ${lat}s")"; fi
done
sim_clean

# A resume after a usage limit (label failure-class quota, not-before already past) must WAIT while every engine is used up and start when one can take
# it (2026-12-19: 29 such resumes started with no usable engine and failed at once, each with a failure comment)
resume_round() { # blocked engines...: one dispatch round with a single Pending limit resume; prints the names of the runs started
  local e
  sim_clean
  for e in "$@"; do mkblock "$e" | k create -f - >/dev/null || { log "cannot create the test block $e"; return 2; }; done
  mkrun issue-agent-sim-resume1 issue-agent "$free_repo" issue 1 | jq -c '.metadata.labels += {"ai-factory/failure-class": "quota", "ai-factory/resume-quota": "1", "ai-factory/resume-attempt": "1"}
    | .metadata.annotations = {"ai-factory/not-before": "2020-01-01T00:00:00Z"}' | k create -f - >/dev/null || { log "cannot create the test resume"; return 2; }
  : > "$work/closed.txt"; : > "$work/task-of.txt"; date +%s > "$work/ok"; rm -rf "$work/tmp"; mkdir -p "$work/tmp"
  ( export NAMESPACE="$SIM_NS" OK_FILE="$work/ok" CLOSED_FILE="$work/closed.txt" TASK_OF_FILE="$work/task-of.txt" HOME="$work/tmp" POLL_SECONDS="$poll" RECONCILE_MAX_AGE=0
    # shellcheck disable=SC1090
    source "$work/env.sh"; export NAMESPACE="$SIM_NS" FREE_EGRESS_REQUIRE_FIT=0   # the canary SA reads no nodes/pods (and the sim namespace has none): without a reading #954 would pin no Free egress route
    timeout "$SCENARIO_TIMEOUT_S" bash -c "$(sed "s#/tmp/#$work/tmp/#g" "$work/dispatch.sh")" ) > "$work/out.log" 2>&1
  sed -n 's/^[0-9T:Z-]* started \([^ ]*\).*/\1/p' "$work/out.log" | tr '\n' ' '
}
n=$((n + 1)); got="$(resume_round "${ALL[@]}")"
if [ -n "$got" ]; then failed+=("limit resume with every engine used up started: $got"); log "FAIL limit resume started with every engine used up: $got"; else log "ok   limit resume waits while every engine is used up"; fi
n=$((n + 1)); agy_free=(); for e in "${ALL[@]}"; do case "$e" in agy-gemini|agy-claude) ;; *) agy_free+=("$e") ;; esac; done
got="$(resume_round "${agy_free[@]}")"
if [ "$got" != "issue-agent-sim-resume1 " ]; then failed+=("limit resume with agy usable did not start: ${got:-none}"); log "FAIL limit resume with agy usable: ${got:-none}"; else log "ok   limit resume starts once an engine (agy) is usable"; fi
sim_clean

ok=true; [ "${#failed[@]}" = 0 ] || ok=false
jq -cn --argjson ok "$ok" --argjson n "$n" --argjson max "$max_start" --argjson pin "$pin_refused" --argjson pinned "$pinned_n" --argjson f "$(printf '%s\n' "${failed[@]:-}" | jq -R . | jq -sc 'map(select(. != ""))')" \
  '{suite: "engine-fallback", ok: $ok, scenarios: $n, failed: $f, max_start_s: $max, tekton_refused_pinned_patch: ($pin == 1), pinned_runs: $pinned}'
[ "$ok" = true ]
