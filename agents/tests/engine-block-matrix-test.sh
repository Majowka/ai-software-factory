#!/usr/bin/env bash
# Emergency-path test of the run-dispatcher (tekton/deployment-run-dispatcher.yaml, dispatch loop) with a stubbed cluster:
# every combination of used-up engines (llm-block Leases of OpenCode Go, Claude Max, claude-api, agy Gemini pool, agy Claude pool,
# OpenCode free: 2^6 = 64), with the PRODUCTION routing (agents/agent-config/routing.env). Why: on 2026-12-19 three bugs sat in paths that run
# only while several engines are blocked at once (no free fallback in the dispatcher #718, Tekton refusing the start of a Pending run with a
# changed spec #720, one agy Lease for two models #719), and the normal-path tests never reach them.
# Per combination it checks, from an independent model of the routing order (Go -> Claude Max -> claude-api -> agy -> opencode-free):
#   - a code-writing run starts in the FIRST dispatch round (the loop sleeps POLL_SECONDS, which is <= 60 s, so well inside 5 min) whenever any
#     engine can work, on the right engine and within that engine's slots,
#   - when only OpenCode free is left, only code-writing runs of FREE_DEFAULT_REPOS start (not reviews, not other repositories),
#   - when nothing is left, nothing starts and the log gives the reason ("no usable fallback") so the wait is explained,
#   - a start patch changes only the status of a Pending run (plus labels/annotations), except the egress pinning of OpenCode free; and when the
#     API server refuses the pinning ("only status updates are allowed: spec", #720) the run starts without it.
# Isolation: only files in a temp dir and a stubbed curl; nothing touches a cluster, a Lease of production or a Max threshold.
# PATCH_OUT_DIR=<dir> keeps the start patches the dispatcher built (free-pinned, free-fallback, normal) for the dry-run test. Needs jq and python3 (yaml). The kubectl --dry-run=server test of the start patch against a real Tekton is .github/workflows/engine-fallback-e2e.yml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0; checks=0
ok() { checks=$((checks + 1)); [ -z "${VERBOSE:-}" ] || echo "ok   $*"; }
bad() { checks=$((checks + 1)); echo "FAIL $*"; fail=1; }
now_iso() { date -u -d "@$(( $(date +%s) + $1 ))" +%FT%TZ; }

FREE_REPO="Majowka/mesh-manager"; OTHER_REPO="Majowka/other"
python3 - "$repo_root/tekton/deployment-run-dispatcher.yaml" > "$w/dispatch.sh" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
c = [c for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "dispatch"][0]
print(c["args"][0])
PY
poll="$(python3 - "$repo_root/tekton/deployment-run-dispatcher.yaml" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
c = [c for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "dispatch"][0]
print(next((e["value"] for e in c.get("env", []) if e["name"] == "POLL_SECONDS"), ""))
PY
)"
max_active="$(python3 - "$repo_root/tekton/deployment-run-dispatcher.yaml" MAX_ACTIVE <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
c = [c for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "dispatch"][0]
print(next((e["value"] for e in c.get("env", []) if e["name"] == sys.argv[2]), ""))
PY
)"
review_lane="$(python3 - "$repo_root/tekton/deployment-run-dispatcher.yaml" REVIEW_LANE <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
c = [c for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "dispatch"][0]
print(next((e["value"] for e in c.get("env", []) if e["name"] == sys.argv[2]), ""))
PY
)"
[[ "$max_active" =~ ^[0-9]+$ && "$review_lane" =~ ^[0-9]+$ ]] || { echo "FAIL cannot read MAX_ACTIVE/REVIEW_LANE of the dispatcher ($max_active/$review_lane)"; exit 1; }
[[ "$poll" =~ ^[0-9]+$ ]] && [ "$poll" -le 60 ] && ok "POLL_SECONDS=$poll: a start follows within a minute of the engine becoming usable" \
  || bad "POLL_SECONDS of the dispatcher is '$poll' (must be a number <= 60 so a run starts <= 5 min after the engine is usable)"

D="$w/d"; mkdir -p "$D/tmp" "$D/leases" "$D/mode" "$D/tl" "$D/lb" "$w/sa"; : > "$w/sa/token"
cp "$repo_root/agents/agent-config/routing.env" "$D/routing.env"   # the production routing
{ echo "# curl stub of the dispatcher tests"; cat "$repo_root/agents/tests/lib/dispatch-stub.sh"; } > "$D/stub.sh"
: > "$D/closed.txt"; : > "$D/task-of.txt"
printf '{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[{"key":"k","operator":"In","values":["a"]}]},{"ip":"198.51.100.2","priority":0,"matchExpressions":[{"key":"k","operator":"In","values":["b"]}]}]}\n' > "$D/routes.json"

# Four waiting (Pending) runs, all old enough to be "aged", each of its own task
run() { # name repo number [mode]
  local param=issue; case "$1" in pr-*) param=pr-number ;; esac
  jq -cn --arg n "$1" --arg repo "$2" --arg nr "$3" --arg p "$param" --arg c "$(now_iso -900)" --arg m "${4:-}" \
    '{metadata: {name: $n, creationTimestamp: $c, resourceVersion: "rv"}, spec: {pipelineRef: {name: ($n | sub("-run-.*$"; ""))}, status: "PipelineRunPending",
      params: ([{name: "repo-full-name", value: $repo}, {name: $p, value: $nr}] + (if $m != "" then [{name: "mode", value: $m}] else [] end))}}'
}
{
  run issue-agent-run-code "$FREE_REPO" 1             # coding, a repository of FREE_DEFAULT_REPOS
  run pr-comment-agent-run-fix "$FREE_REPO" 4         # coding (`@ai fix`), free repository
  run issue-agent-run-other "$OTHER_REPO" 2           # coding, a repository that is not in FREE_DEFAULT_REPOS
  run pr-review-agent-run-rev "$FREE_REPO" 3 comment  # `@ai review` of a person: needs a plan/review engine
} | jq -s '{items: ., metadata: {}}' > "$D/runs.json"
echo '{"items":[]}' > "$D/taskruns.json"

dispatch() { # run one dispatch round; the output is $D/out.log
  : > "$D/calls.log"; rm -rf "$D/tmp/"* ; rm -f "$D/patch-"*; rm -rf "$D/tl/"* "$D/lb/"*
  find "$D/leases" -name 'task-*' -delete
  date +%s > "$D/ok"; mkdir -p "$D/mode"; echo enforce > "$D/mode/lease"; echo enforce > "$D/mode/cancel"; echo enforce > "$D/mode/mirror"
  ( export D ROUND_START="${ROUND_START:-0}" FREE_EGRESS_REQUIRE_FIT=0 FREE_EGRESS_ROUTES_FILE="$D/routes.json" MAX_ACTIVE="$max_active" REVIEW_LANE="$review_lane" POLL_SECONDS=0 RESUME_EVERY=1 NAMESPACE=ai-factory CLOSED_FILE="$D/closed.txt" OK_FILE="$D/ok" \
      TASK_OF_FILE="$D/task-of.txt" TASK_LEASE_SH="$repo_root/agents/reconcile/task-lease.sh" LLM_BLOCK_SH="$repo_root/agents/reconcile/llm-block.sh" \
      LB_DIR="$D/lb" TL_DIR="$D/tl" FACTORY_REPOS="$FREE_REPO $OTHER_REPO" MODE_DIR="$D/mode" MODE_SH="$repo_root/agents/reconcile/mode.sh" ROUTING_ENV="$D/routing.env"
    cd "$D" && bash -c "source '$D/stub.sh'; $(sed "s#/tmp/#$D/tmp/#g; s#/var/run/secrets/kubernetes.io/serviceaccount#$w/sa#; s#/egress/routes.json#$D/routes.json#g; s#/config/free-egress-routing.sh#$repo_root/agents/agent-config/free-egress-routing.sh#g; s#/config/engine-state.sh#$repo_root/agents/agent-config/engine-state.sh#g" "$w/dispatch.sh")" > "$D/out.log" 2>&1 ) || true
}
set_blocks() { # engine names... : leases llm-block-<engine> (only these) until one hour ahead
  find "$D/leases" -name 'llm-block-*' -delete
  local e
  for e in "$@"; do
    jq -n --arg e "$e" --arg u "$(now_iso 3600)" '{metadata: {name: ("llm-block-" + $e), labels: {"ai-factory/llm-block": $e}, annotations: {"ai-factory/until": $u}}, spec: {}}' > "$D/leases/llm-block-$e.json"
  done
}
started() { grep -q " started $1\( \|$\)" "$D/out.log"; }
n_started() { grep -c " started " "$D/out.log" || true; }
source "$repo_root/agents/canary/engine-fallback-model.sh"
slots_of() { ef_slots "$D/routing.env" "$1"; }
ENGINES=(opencode claude claude-api agy-gemini agy-claude opencode-free)
expect_for() { ef_expect "$1" "$D/routing.env"; }

n_free_only=0; n_none=0; n_fallback=0; n_apionly=0
for mask in $(seq 0 $(( (1 << ${#ENGINES[@]}) - 1 ))); do
  blocked=(); for i in "${!ENGINES[@]}"; do [ $(( (mask >> i) & 1 )) = 1 ] && blocked+=("${ENGINES[$i]}"); done
  set_blocks "${blocked[@]}"; dispatch
  b=" ${blocked[*]:-} "; name="blocked: ${blocked[*]:-nothing}"
  read -r eng cap <<<"$(expect_for "$b")"
  grep -q "jq: error" "$D/out.log" && bad "$name: jq error: $(grep 'jq: error' "$D/out.log" | head -2)"
  # engine-state observe hook (stage S1): engine_decide agrees with the dispatcher; the first round of a case may log nothing
  grep -q "engine-state compared" "$D/out.log" || bad "$name: engine-state hook did not run (no 'engine-state compared' line)"
  grep -q "engine-state mismatch" "$D/out.log" && bad "$name: $(grep 'engine-state mismatch' "$D/out.log" | head -1)"
  case "$eng" in
    default)
      [ "$(n_started)" = "$(ef_starts 99 "$max_active" "$review_lane")" ] && ok "$name: Go usable, all four runs start" || bad "$name: Go usable but $(n_started) of 4 runs started: $(grep -E 'LLM|started' "$D/out.log")" ;;
    none)
      n_none=$((n_none + 1))
      [ "$(n_started)" = 0 ] && grep -q "LLM: opencode used up, no usable fallback" "$D/out.log" \
        && ok "$name: no engine, nothing starts and the log says why" || bad "$name: expected no start with a reason: $(grep -E 'LLM|started' "$D/out.log")" ;;
    opencode-free)
      n_free_only=$((n_free_only + 1))
      started pr-comment-agent-run-fix && started issue-agent-run-code && ! started issue-agent-run-other && [ "$(n_started)" = 2 ] \
        && grep -q "LLM: opencode used up, on opencode-free: at most $cap slots in use (fix and ci-fix runs on pull requests, and with PLAN_UNAVAILABLE_SKIP=on issue runs of the free repositories without a plan; review and triage wait)" "$D/out.log" \
        && ok "$name: only OpenCode free left: the fix run and the issue run of a free repository (no plan) start; other repositories and review wait" \
        || bad "$name: free last resort: $(grep -E 'LLM|started' "$D/out.log")" ;;
    *)
      n_fallback=$((n_fallback + 1))
      want="$(ef_starts "$cap" "$max_active" "$review_lane")"
      # claude-api is the reserve for CLAUDE_API_TASKS (REVIEW CI_FIX) while agy is used up too: only the review run of the four starts (api_only round)
      if [ "$eng" = claude-api ] && ef_api_only "$b" "$D/routing.env"; then
        want="$(ef_api_only_starts "$review_lane")"; started pr-review-agent-run-rev || bad "$name: claude-api reserve: the review run did not start: $(grep -E 'LLM|started' "$D/out.log")"
        n_apionly=$((n_apionly + 1))
      fi
      [ "$(n_started)" = "$want" ] && grep -q "LLM: opencode used up, on $eng: at most $cap slots in use" "$D/out.log" \
        && ok "$name: on $eng, $want run(s) start within its $cap slots" || bad "$name: expected $want start(s) on $eng: $(grep -E 'LLM|started' "$D/out.log")" ;;
  esac
done
[ "$n_apionly" -gt 0 ] && ok "claude-api reserve: $n_apionly combination(s) start only the review (the plan, implement and fix runs wait)" || bad "no claude-api api_only combination ran"
ok "matrix: $(( 1 << ${#ENGINES[@]} )) combinations ($n_fallback on a fallback engine, $n_free_only on OpenCode free only, $n_none with nothing usable)"

# Lease llm-block-agy itself (written by the agent when no agy pool can take a task, agy_no_pool_block): agy counts as used up although its pool
# Leases are open, so the review waits and only the free runs start (2026-12-26: reviews started on agy and ended rc75 within seconds)
set_blocks opencode claude claude-api agy; dispatch
started pr-comment-agent-run-fix && started issue-agent-run-code && ! started issue-agent-run-other && [ "$(n_started)" = 2 ] \
  && grep -q "LLM: opencode used up, on opencode-free" "$D/out.log" \
  && ok "llm-block-agy with OpenCode and Claude used up: review waits, the fix and free-repository issue runs start on free" \
  || bad "llm-block-agy: $(grep -E 'LLM|started' "$D/out.log")"

# Half-open (ENGINE_HALF_OPEN, 2026-12-27; mm#9905, mm#10022, mm#10025: plan/implement started on agy seconds after its block expired and ended rc75):
# the engine that takes the runs claude-api cannot take is unconfirmed for ENGINE_HALF_OPEN_SECONDS (600) after its Lease ran out
expired_lease() { # engine seconds_ago: a Lease whose block ran out
  jq -n --arg e "$1" --arg u "$(now_iso -$2)" '{metadata: {name: ("llm-block-" + $e), labels: {"ai-factory/llm-block": $e}, annotations: {"ai-factory/until": $u}}, spec: {}}' > "$D/leases/llm-block-$1.json"
}
ho_mode() { sed -i '/^ENGINE_HALF_OPEN=/d' "$D/routing.env"; echo "ENGINE_HALF_OPEN=$1" >> "$D/routing.env"; }
ho_mode enforce
set_blocks opencode claude; dispatch; base_n="$(n_started)"
expired_lease agy 120; dispatch
started pr-review-agent-run-rev && [ "$(n_started)" = 1 ] && grep -q "agy unconfirmed 1[0-9][0-9]s after its block expired: one probe run, only a run that can fall back to claude-api" "$D/out.log" \
  && [ "$(jq -r '.metadata.annotations["ai-factory/half-open-probe"] // ""' "$D/patch-pr-review-agent-run-rev.json")" = agy ] \
  && ok "half-open: agy block ran out 2 min ago, claude-api usable: only the review (can fall back to claude-api) starts, one probe, marked as the probe of agy" \
  || bad "half-open, claude-api usable: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude claude-api; expired_lease agy 120; dispatch
# the free route (fix runs of the free repositories, its own slots) is another working engine: it is not held
[ "$(grep " started " "$D/out.log" | grep -vc 'via OpenCode Free egress')" = 1 ] && grep -q "agy unconfirmed .*: one probe run" "$D/out.log" && ! grep -q "fall back to claude-api" "$D/out.log" \
  && ok "half-open: agy block ran out 2 min ago, claude-api blocked: one probe run of any kind" || bad "half-open, no claude-api: $(grep -E 'LLM|started' "$D/out.log")"
expired_lease agy 2400; dispatch
[ "$(n_started)" -gt 1 ] && ! grep -q "unconfirmed" "$D/out.log" && ok "half-open: the window (1800 s) is over: agy takes its normal slots (the queue is never held longer)" || bad "half-open window over: $(grep -E 'LLM|started' "$D/out.log")"
# still unconfirmed after 12 minutes (no run since the block ran out); confirmed once a run that started after it ran out is still active after 120 s
set_blocks opencode claude claude-api; expired_lease agy 720; dispatch
grep -q "agy unconfirmed 7[0-9][0-9]s" "$D/out.log" && ok "half-open: 12 min after the block ran out and no run confirmed agy: still one probe" || bad "half-open 12 min: $(grep -E 'LLM|started' "$D/out.log")"
cp "$D/runs.json" "$D/runs.keep.json"
jq -s '{items: (.[0].items + [{metadata: {name: "issue-agent-run-confirmer", creationTimestamp: (now - 400 | todate)}, spec: {pipelineRef: {name: "issue-agent"}, params: [{name: "repo-full-name", value: "Majowka/other"}, {name: "issue", value: "9"}]}, status: {startTime: (now - 300 | todate)}}]), metadata: {}}' "$D/runs.keep.json" > "$D/runs.json"
dispatch
grep -q "agy unconfirmed" "$D/out.log" && ok "half-open: a long active run that was NOT the probe of agy (another engine) does not confirm agy" || bad "half-open foreign run confirmed agy: $(grep -E 'LLM|unconfirmed' "$D/out.log")"
jq '.items |= map(if .metadata.name == "issue-agent-run-confirmer" then .metadata.annotations = {"ai-factory/half-open-probe": "agy"} else . end)' "$D/runs.json" > "$D/x.json" && mv "$D/x.json" "$D/runs.json"
dispatch
! grep -q "unconfirmed" "$D/out.log" && ok "half-open: the probe run of agy is still active after 120 s: agy is confirmed, no hold" || bad "half-open probe of agy not confirmed: $(grep -E 'LLM|unconfirmed' "$D/out.log")"
jq '.items |= map(if .metadata.name == "issue-agent-run-confirmer" then .status.completionTime = (now - 60 | todate) else . end)' "$D/runs.json" > "$D/x.json" && mv "$D/x.json" "$D/runs.json"
dispatch
! grep -q "unconfirmed" "$D/out.log" && ok "half-open: the probe of agy ran >120 s and has completed: confirmation stays (no new block)" || bad "half-open confirmed: $(grep -E 'LLM|unconfirmed' "$D/out.log")" || bad "half-open completed probe of agy lost confirmation: $(grep -E 'LLM|unconfirmed' "$D/out.log")"
cp "$D/runs.keep.json" "$D/runs.json"
set_blocks opencode; expired_lease agy 120; dispatch; n_other="$(n_started)"
set_blocks opencode; dispatch
[ "$n_other" = "$(n_started)" ] && ! grep -q "unconfirmed" "$D/out.log" && ok "half-open: another engine works (Claude takes the runs): an unconfirmed agy holds nothing" || bad "half-open with a working engine: $n_other vs $(n_started)"
# A block lifted by a probe (llm_block_clear: until=now plus lifted-from) is a confirmed engine: no hold
set_blocks opencode claude claude-api; expired_lease agy 120
jq '.metadata.annotations["ai-factory/lifted-from"] = "2026-12-27T21:00:00Z"' "$D/leases/llm-block-agy.json" > "$D/x.json" && mv "$D/x.json" "$D/leases/llm-block-agy.json"; dispatch
[ "$(n_started)" -gt 1 ] && ! grep -q "unconfirmed" "$D/out.log" && ok "half-open: a block lifted by a probe is not an unconfirmed engine (no hold)" || bad "half-open lifted: $(grep -E 'LLM|started' "$D/out.log")"
# agy has two pools: one pool that ran out long ago and works confirms agy; both lately = unconfirmed
set_blocks opencode claude claude-api; expired_lease agy-gemini 120; expired_lease agy-claude 5000; dispatch
[ "$(n_started)" -gt 1 ] && ! grep -q "unconfirmed" "$D/out.log" && ok "half-open: one agy pool ran out long ago (confirmed): agy is not held" || bad "half-open one pool: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude claude-api; expired_lease agy-gemini 120; expired_lease agy-claude 200; dispatch
grep -q "agy unconfirmed" "$D/out.log" && ok "half-open: both agy pools ran out lately: unconfirmed" || bad "half-open both pools: $(grep -E 'LLM|started' "$D/out.log")"
# mm#10022 (2026-12-27): agy-gemini closed until 30.12, the Claude pool is not in the usage reading (the agent wrote its own Lease "not in the usage reading", 6 h), llm-block-agy
# (12 h cut) ran out: the SECOND opening, 12 h later; at most ONE run tests agy, not the whole queue
set_blocks opencode claude claude-api
jq -n --arg u "$(now_iso 200000)" '{metadata: {name: "llm-block-agy-gemini", labels: {"ai-factory/llm-block": "agy-gemini"}, annotations: {"ai-factory/until": $u}}, spec: {}}' > "$D/leases/llm-block-agy-gemini.json"
expired_lease agy-claude 120; expired_lease agy 120; dispatch
[ "$(grep " started " "$D/out.log" | grep -vc 'via OpenCode Free egress')" = 1 ] && grep -q "agy unconfirmed" "$D/out.log" \
  && ok "half-open: agy-gemini closed until 30.12, Claude pool and llm-block-agy ran out: one probe run on the second opening" || bad "mm#10022 second opening: $(grep -E 'LLM|started' "$D/out.log")"
rm -f "$D/leases/llm-block-agy.json"; dispatch
grep -q "agy unconfirmed" "$D/out.log" && ok "half-open: only the Claude pool Lease ran out, Gemini closed: agy is unconfirmed" || bad "pool lease only: $(grep -E 'LLM|started' "$D/out.log")"
expired_lease agy-claude 5000; dispatch
! grep -q "unconfirmed" "$D/out.log" && ok "half-open: the Claude pool ran out long ago (open): agy is not held" || bad "pool open: $(grep -E 'LLM|unconfirmed' "$D/out.log")"
# the agent writes the state of a pool that is not in the usage reading (run_agy)
(
  eval "$(sed -n '/^agy_pool_unreadable() {/,/^}/p' "$repo_root/agents/agent-config/agent-run.sh")"
  pick() { eval "echo \"\${$1:-$2}\""; }
  llm_block_set() { printf '%s %s %s\n' "$1" "$2" "$3" > "$D/pool-set.log"; }
  t0=1000000; got="$(agy_pool_unreadable claude "$t0")"; read -r eng until reason < "$D/pool-set.log"
  [ "$eng" = agy-claude ] && [ "$until" = $(( t0 + 21600 )) ] && [ "$got" = "$until" ] && [ "$reason" = "agy claude pool not in the usage reading" ] \
    && AGY_POOL_UNREADABLE_SECONDS=300 agy_pool_unreadable claude "$t0" > /dev/null && read -r _ until _ < "$D/pool-set.log" && [ "$until" = $(( t0 + 300 )) ]
) && ok "agy_pool_unreadable writes llm-block-agy-<pool> for 6 h (AGY_POOL_UNREADABLE_SECONDS sets it)" || bad "agy_pool_unreadable: $(cat "$D/pool-set.log" 2>&1)"
grep -q 'agy_pool_unreadable "$p" "$now_ts"' "$repo_root/agents/agent-config/agent-run.sh" && ok "run_agy calls it for a non-gemini pool missing from the reading" || bad "run_agy does not call agy_pool_unreadable"
ho_mode observe
set_blocks opencode claude; dispatch; base_n="$(n_started)"
expired_lease agy 120; dispatch
[ "$(n_started)" = "$base_n" ] && grep -q "engine-state half-open (observe, would hold): agy unconfirmed" "$D/out.log" \
  && ok "half-open observe (the default): the same runs start, the log says what enforce would hold" || bad "half-open observe: $base_n vs $(n_started): $(grep -E 'LLM|half-open|started' "$D/out.log")"
ho_mode off; dispatch
[ "$(n_started)" = "$base_n" ] && ! grep -q "half-open" "$D/out.log" && ok "half-open off: no log, no hold" || bad "half-open off: $(grep -E 'half-open' "$D/out.log")"
ho_mode observe
# Scope (2026-12-28 00:00Z, opencode's block ran out while Claude Max was usable, 30.12 reading: 0 "would hold" lines at 7 expiries): half-open holds only the
# engine the dispatcher named for the runs (llm_engine). With Claude chosen, the expiry of opencode is not a half-open state of the runs.
set_blocks; expired_lease opencode 120; dispatch
{ ! grep -q "half-open" "$D/out.log" && grep -q "engine-state compared: blocked=\[ *\]" "$D/out.log" && [ "$(n_started)" -ge 1 ]; } && ok "half-open scope: opencode ran out 2 min ago, Claude is usable and chosen: no half-open line" || bad "scope claude chosen: $(grep -E 'LLM|half-open' "$D/out.log")"
# Known limit: with the dispatcher at "default" (no engine named, e.g. only Claude blocked and opencode just reopened) half-open is not evaluated and the agent
# chain decides at run time; the engine function of plan R (routing-council/05) is where a reopened engine in the chain is covered.

# "Everything except X" (the review of the plan asked for it by name): X is the only usable engine
for x in claude claude-api agy opencode-free; do
  bl=(); for e in "${ENGINES[@]}"; do
    case "$x:$e" in claude:claude|claude-api:claude-api|opencode-free:opencode-free|agy:agy-gemini) continue ;; agy:agy-claude) continue ;; esac
    bl+=("$e")
  done
  # all except claude-api still has opencode blocked, so the dispatcher picks claude-api; "except agy" keeps both agy pools free
  set_blocks "${bl[@]}"; dispatch
  r="$(expect_for " ${bl[*]} ")"
  [ "$r" != none ] && [ "$(n_started)" -ge 1 ] && ok "all engines but $x blocked: a run still starts ($r)" || bad "all but $x blocked: started $(n_started), expected '$r': $(grep -E 'LLM|started' "$D/out.log")"
done

# A resume after a usage limit (label failure-class quota, 2026-12-19: 29 resumes started with no usable engine and failed at once): with every engine
# used up it must wait (even with a not-before in the past), and it starts as soon as one engine can take it
cp "$D/runs.json" "$D/runs.all.json"
{
  run issue-agent-run-code-resume2 "$FREE_REPO" 11 | jq -c '.metadata.labels = {"ai-factory/failure-class": "quota", "ai-factory/resume-quota": "2", "ai-factory/resume-attempt": "2"}
    | .metadata.annotations = {"ai-factory/not-before": "2020-01-01T00:00:00Z"}'
  run pr-comment-agent-run-fix-resume1 "$FREE_REPO" 14 | jq -c '.metadata.labels = {"ai-factory/failure-class": "quota", "ai-factory/resume-quota": "1", "ai-factory/resume-attempt": "1"}
    | .metadata.annotations = {"ai-factory/not-before": "2020-01-01T00:00:00Z"}'
} | jq -s '{items: ., metadata: {}}' > "$D/runs.json"
set_blocks "${ENGINES[@]}"; dispatch
[ "$(n_started)" = 0 ] && ok "limit resumes with every engine used up (not-before already past): none starts" || bad "limit resume started with every engine blocked: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude claude-api agy-gemini agy-claude; dispatch
started pr-comment-agent-run-fix-resume1 && started issue-agent-run-code-resume2 && [ "$(n_started)" = 2 ] \
  && ok "limit resumes with only OpenCode free left: the fix resume and the issue resume of a free repository (no plan) start" || bad "limit resumes on free only: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude claude-api; dispatch
started issue-agent-run-code-resume2 && ok "limit resume starts once one engine (agy) is usable" || bad "limit resume with agy usable: $(grep -E 'LLM|started' "$D/out.log")"
cp "$D/runs.all.json" "$D/runs.json"

# One agy pool used up (#719): agy keeps working on the other pool; the dispatcher must not treat agy as blocked
set_blocks opencode claude claude-api agy-gemini; dispatch
[ "$(n_started)" = "$(ef_starts "$(slots_of AGY)" "$max_active" "$review_lane")" ] && grep -q "on agy: at most $(slots_of AGY) slots" "$D/out.log" && ok "agy: the Gemini pool used up, the Claude pool still takes runs" || bad "agy half blocked: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude claude-api agy-claude; dispatch
[ "$(n_started)" = "$(ef_starts "$(ef_conf "$D/routing.env" LLM_SLOTS_AGY_WIDE)" "$max_active" "$review_lane")" ] && grep -q "on agy: at most $(ef_conf "$D/routing.env" LLM_SLOTS_AGY_WIDE) slots" "$D/out.log" && ok "agy: the Claude pool used up, the Gemini pool still takes runs (wide cap)" || bad "agy other half blocked: $(grep -E 'LLM|started' "$D/out.log")"

# claude-api with the budget counter at 98 % and Claude Max blocked, no Lease llm-block-claude-api (2026-12-26: the probe lifted the Lease, the counter stood at
# 98.5 %, 46 reviews started on claude-api and ended rc75): claude-api counts as used up, the runs go on agy
spend() { jq -n --arg p "$1" '{metadata: {name: "claude-api-spend", labels: {"ai-factory/llm-spend": "claude-api"}, annotations: {"ai-factory/pct": $p}}, spec: {}}' > "$D/leases/claude-api-spend.json"; }
spend 98.5; set_blocks opencode claude; dispatch
read -r eng_s cap_s <<<"$(expect_for " opencode claude claude-api ")"
[ "$eng_s" = agy ] && [ "$(n_started)" = "$(ef_starts "$cap_s" "$max_active" "$review_lane")" ] && grep -q "on agy: at most $cap_s slots" "$D/out.log" \
  && ok "claude-api at 98.5 % of its budget and Claude blocked: counts as used up, the runs go on agy" || bad "claude-api spent, Claude blocked: $(grep -E 'LLM|started' "$D/out.log")"
spend 50; dispatch
grep -q "on claude-api: at most" "$D/out.log" && ok "claude-api at 50 % of its budget: takes the runs" || bad "claude-api under budget: $(grep -E 'LLM|started' "$D/out.log")"
spend 99; set_blocks opencode; dispatch
grep -q "on claude: at most" "$D/out.log" && ok "claude-api spent, Claude usable: Claude takes the runs (the subscription stands in)" || bad "claude-api spent, Claude usable: $(grep -E 'LLM|started' "$D/out.log")"
rm -f "$D/leases/claude-api-spend.json"; set_blocks opencode claude; dispatch
grep -q "on claude-api: at most" "$D/out.log" && ok "no spend Lease: claude-api stays usable" || bad "no spend Lease: $(grep -E 'LLM|started' "$D/out.log")"

# A counter that is not written any more (CronJob claude-api-budget failed): a log line (alert factory-claude-api-budget-stale in infrastructure#2485, not deployed), the routing stays as it is
spend_at() { jq -n --arg p "$1" --arg u "$2" '{metadata: {name: "claude-api-spend", labels: {"ai-factory/llm-spend": "claude-api"}, annotations: {"ai-factory/pct": $p, "ai-factory/updated": $u}}, spec: {}}' > "$D/leases/claude-api-spend.json"; }
spend_at 40 "$(date -u -d '-45 min' +%Y-%m-%dT%H:%M:%SZ)"; set_blocks opencode claude; dispatch
grep -q "claude-api-spend stale: counter updated 4[4-6] min ago" "$D/out.log" && grep -q "on claude-api: at most" "$D/out.log" \
  && ok "claude-api counter 45 min old: stale warning logged, claude-api still takes the runs (routing unchanged)" || bad "stale counter: $(grep -E 'LLM|stale' "$D/out.log")"
spend_at 40 "$(date -u -d '-5 min' +%Y-%m-%dT%H:%M:%SZ)"; dispatch
! grep -q "claude-api-spend stale" "$D/out.log" && ok "claude-api counter 5 min old: no warning" || bad "fresh counter warned: $(grep stale "$D/out.log")"
spend 50; dispatch
! grep -q "claude-api-spend stale" "$D/out.log" && ok "counter without an updated annotation: no warning" || bad "no annotation warned"
rm -f "$D/leases/claude-api-spend.json"

# claude-api reserve (agy used up too): the automatic ci-fix run starts as well as the review; a plan / implement / person's fix run waits
cp "$D/runs.json" "$D/runs.reserve.json"
{ jq -c '.items[]' "$D/runs.reserve.json"
  jq -cn --arg c "$(now_iso -900)" '{metadata: {name: "pr-ci-fix-abc", creationTimestamp: $c, resourceVersion: "rv"}, spec: {pipelineRef: {name: "pr-comment-agent"}, status: "PipelineRunPending",
    params: [{name: "repo-full-name", value: "Majowka/mesh-manager"}, {name: "pr-number", value: "7"}]}}'
} | jq -s '{items: ., metadata: {}}' > "$D/runs.json"
set_blocks opencode claude agy-gemini agy-claude; dispatch
started pr-ci-fix-abc && started pr-review-agent-run-rev && ! started issue-agent-run-code && ! started issue-agent-run-other && ! started pr-comment-agent-run-fix \
  && ok "claude-api reserve: the review and the automatic ci-fix start, the implementation and the person's fix wait" || bad "claude-api reserve ci-fix: $(grep -E 'LLM|started' "$D/out.log")"
set_blocks opencode claude agy-gemini; dispatch
started issue-agent-run-code && ok "claude-api, agy usable (Gemini pool closed only: agy is not blocked): no api_only restriction, the agent routes to agy" || bad "agy usable: $(grep -E 'LLM|started' "$D/out.log")"
# The work lane (CLAUDE_API_WORK=on, 2026-12-31): the same reserve round, but plan / implement / fix runs of the three agent pipelines start too, within the daily ceiling
# of ai-factory/work-day-<date> (claude-api-budget), and only until CLAUDE_API_WORK_UNTIL. Off, ended, over the ceiling or an unreadable counter: as the reserve above.
cp "$D/routing.env" "$D/routing.env.prod"
work_lane() { # <on|off> <until offset seconds|-> <work spent usd|-> : routing.env and the spend Lease for the work lane
  grep -v '^CLAUDE_API_WORK' "$D/routing.env.prod" > "$D/routing.env"
  printf 'CLAUDE_API_WORK=%s\nCLAUDE_API_WORK_UNTIL="%s"\nCLAUDE_API_WORK_DAY_USD=3\n' "$1" "$([ "$2" = - ] || now_iso "$2")" >> "$D/routing.env"
  if [ "$3" = - ]; then rm -f "$D/leases/claude-api-spend.json"
  elif [ "$3" = none ]; then jq -n '{metadata: {name: "claude-api-spend", labels: {"ai-factory/llm-spend": "claude-api"}, annotations: {"ai-factory/pct": "30"}}, spec: {}}' > "$D/leases/claude-api-spend.json"
  elif [ "$3" = stale ]; then jq -n --arg d "ai-factory/work-day-$(date -u +%F)" '{metadata: {name: "claude-api-spend", labels: {"ai-factory/llm-spend": "claude-api"}, annotations: {"ai-factory/pct": "30", "ai-factory/updated": ((now - 7200) | todate), ($d): "0.5"}}, spec: {}}' > "$D/leases/claude-api-spend.json"
  else jq -n --arg d "ai-factory/work-day-$(date -u +%F)" --arg v "$3" '{metadata: {name: "claude-api-spend", labels: {"ai-factory/llm-spend": "claude-api"}, annotations: {"ai-factory/pct": "30", "ai-factory/updated": (now | todate), ($d): $v}}, spec: {}}' > "$D/leases/claude-api-spend.json"; fi
}
set_blocks opencode claude agy-gemini agy-claude
work_lane on 7200 1.5; dispatch
started pr-review-agent-run-rev && started issue-agent-run-code && started pr-comment-agent-run-fix \
  && ok "work lane on, 1.5 of 3 USD spent today: the review, the issue run and the person's fix start (claude-api)" || bad "work lane open: $(grep -E 'LLM|started|work lane' "$D/out.log")"
# The limit resumes parked until the reset of agy (not-before 16:40Z, label failure-class quota, 2026-12-31: 6 `@ai fix` runs failed in the plan step when agy opened for
# 4 minutes): with the work lane open they start at once, long before their not-before, and only within the lane's ceiling
cp "$D/runs.json" "$D/runs.lane.json"
{
  run pr-comment-agent-run-fix-resume1 "$FREE_REPO" 14 | jq -c --arg nb "$(now_iso 21600)" '.metadata.labels = {"ai-factory/failure-class": "quota", "ai-factory/resume-quota": "1", "ai-factory/resume-attempt": "1"} | .metadata.annotations = {"ai-factory/not-before": $nb}'
  run issue-agent-run-code-resume2 "$FREE_REPO" 11 | jq -c --arg nb "$(now_iso 21600)" '.metadata.labels = {"ai-factory/failure-class": "quota", "ai-factory/resume-quota": "2", "ai-factory/resume-attempt": "2"} | .metadata.annotations = {"ai-factory/not-before": $nb}'
} | jq -s '{items: ., metadata: {}}' > "$D/runs.json"
work_lane off 7200 1.5; dispatch
[ "$(n_started)" = 0 ] && ok "limit resumes parked for 6 h, work lane off, every engine but claude-api used up: they wait" || bad "parked resumes with the lane off: $(grep -E 'LLM|started' "$D/out.log")"
work_lane on 7200 1.5; dispatch
started pr-comment-agent-run-fix-resume1 && started issue-agent-run-code-resume2 \
  && ok "limit resumes parked for 6 h start at once when the work lane opens (not before the reset of the one engine they waited for)" || bad "parked resumes with the lane on: $(grep -E 'LLM|started' "$D/out.log")"
work_lane on 7200 3.0; dispatch
[ "$(n_started)" = 0 ] && ok "limit resumes parked for 6 h, work lane at its ceiling: they wait" || bad "parked resumes at the ceiling: $(grep -E 'LLM|started' "$D/out.log")"
cp "$D/runs.lane.json" "$D/runs.json"
work_lane on 7200 3.0; dispatch
started pr-review-agent-run-rev && ! started issue-agent-run-code && ! started pr-comment-agent-run-fix && grep -q "work lane: shut" "$D/out.log" \
  && ok "work lane at its ceiling (3.0 of 3 USD): the review goes on, the plan / implement / fix runs wait, the log says why" || bad "work lane at ceiling: $(grep -E 'LLM|started|work lane' "$D/out.log")"
# Lane shut, OpenCode free usable (2026-12-31 22:30Z: 6 tasks queued for 3 h, free idle): every second round is a free round, the others stay the reserve round
work_lane on 7200 3.0; ROUND_START=0 dispatch
started pr-review-agent-run-rev && ! started pr-comment-agent-run-fix && ! grep -q "free_only=1" "$D/out.log" \
  && ok "work lane shut, free usable, odd round: the reserve round as before (the review starts, the fix waits)" || bad "lane shut, odd round: $(grep -E 'LLM|started|work lane' "$D/out.log")"
work_lane on 7200 3.0; ROUND_START=1 dispatch
started pr-ci-fix-abc && ! started pr-comment-agent-run-fix && ! started pr-review-agent-run-rev \
  && ok "work lane shut, free usable, even round: the automatic ci-fix starts on free; the descriptive fix (a plan step Free cannot take) and the review wait" || bad "lane shut, even round: $(grep -E 'LLM|started|work lane' "$D/out.log")"
set_blocks opencode claude agy-gemini agy-claude opencode-free; work_lane on 7200 3.0; ROUND_START=1 dispatch
! started pr-comment-agent-run-fix && ! grep -q "free_only=1" "$D/out.log" && started pr-review-agent-run-rev \
  && ok "work lane shut, free blocked, even round: no free round, the reserve round goes on" || bad "lane shut, free blocked: $(grep -E 'LLM|started|work lane' "$D/out.log")"
set_blocks opencode claude agy-gemini agy-claude
work_lane on 7200 -; dispatch
! started issue-agent-run-code && ! started pr-comment-agent-run-fix && grep -q "work lane: shut" "$D/out.log" \
  && ok "work lane, no spend Lease (counter unreadable): shut (fail closed)" || bad "work lane without a counter: $(grep -E 'LLM|started|work lane' "$D/out.log")"
work_lane on 7200 none; dispatch
! started issue-agent-run-code && ! started pr-comment-agent-run-fix && grep -q "work lane: shut" "$D/out.log" \
  && ok "work lane, Lease readable but today's work-day annotation missing (UTC midnight, an incomplete day): shut, a missing counter is not zero" || bad "work lane without today's annotation: $(grep -E 'started|work lane' "$D/out.log")"
work_lane on 7200 stale; dispatch
! started issue-agent-run-code && ! started pr-comment-agent-run-fix && grep -q "work lane: shut" "$D/out.log" \
  && ok "work lane, counter not refreshed for 2 h (budget CronJob dead): shut, a frozen counter is not a ceiling" || bad "work lane with a stale counter: $(grep -E 'LLM|started|work lane' "$D/out.log")"
work_lane on 7200 0.5; sed -i 's/^CLAUDE_API_WORK_DAY_USD=3$/CLAUDE_API_WORK_DAY_USD=3USD/' "$D/routing.env"; dispatch
! started issue-agent-run-code && grep -q "work lane: shut" "$D/out.log" \
  && ok "work lane, ceiling '3USD' (not a number): shut, the dispatcher reads the whole value as the agent does" || bad "work lane with ceiling 3USD: $(grep -E 'LLM|started|work lane' "$D/out.log")"
work_lane on -60 0; dispatch
! started issue-agent-run-code && grep -q "work lane: shut" "$D/out.log" && ok "work lane after CLAUDE_API_WORK_UNTIL: shut by itself" || bad "work lane ended: $(grep -E 'LLM|started|work lane' "$D/out.log")"
work_lane on - 0; dispatch
! started issue-agent-run-code && ok "work lane on without CLAUDE_API_WORK_UNTIL: shut" || bad "work lane without an end: $(grep -E 'started|work lane' "$D/out.log")"
work_lane off 7200 0; dispatch
! started issue-agent-run-code && ! started pr-comment-agent-run-fix && ok "work lane off (the default): the reserve rule as before" || bad "work lane off: $(grep -E 'started' "$D/out.log")"
set_blocks opencode claude agy-gemini; work_lane on 7200 1.5; dispatch
started issue-agent-run-code && ok "work lane on, agy usable: no api_only round, the agent routes to agy as before" || bad "work lane, agy usable: $(grep -E 'LLM|started' "$D/out.log")"
cp "$D/routing.env.prod" "$D/routing.env"; rm -f "$D/leases/claude-api-spend.json"
cp "$D/runs.reserve.json" "$D/runs.json"

# Start patches. OpenCode free only: the egress pinning (pod template) is added; the server refuses it ("only status updates are allowed: spec",
# #720): the run starts without it, with a status-only spec.
set_blocks opencode claude claude-api agy-gemini agy-claude; dispatch
pin="$D/patch-pr-comment-agent-run-fix.json"
[ "$(jq -r '.spec.taskRunTemplate.podTemplate.env[0].name' "$pin")" = OPENCODE_FREE_EXPECTED_EGRESS_IP ] && [ "$(jq -r '.spec.status' "$pin")" = null ] \
  && grep -q "via OpenCode Free egress 198.51.100" "$D/out.log" && ok "free: the start patch pins the egress IP when the server accepts it" || bad "free pin patch: $(cat "$pin") $(grep -E 'started' "$D/out.log")"
save_patch() { [ -z "${PATCH_OUT_DIR:-}" ] || { mkdir -p "$PATCH_OUT_DIR"; cp "$1" "$PATCH_OUT_DIR/$2.json"; }; }
save_patch "$pin" free-pinned
touch "$D/reject-spec"; dispatch; rm -f "$D/reject-spec"
[ -z "${PATCH_OUT_DIR:-}" ] || { mkdir -p "$PATCH_OUT_DIR"; cp "$D/created-pr-comment-agent-run-fix.json" "$PATCH_OUT_DIR/free-recreated.json"; }
# The server refuses the spec change of a Pending run: the dispatcher deletes it and creates it again WITH the pinning and without spec.status
for r in pr-comment-agent-run-fix; do
  c="$D/created-$r.json"
  [ -s "$c" ] && [ "$(jq -r '.spec.taskRunTemplate.podTemplate.env[0].name' "$c")" = OPENCODE_FREE_EXPECTED_EGRESS_IP ] \
    && jq -e '.spec | has("status") | not' "$c" >/dev/null && jq -e '.spec.taskRunTemplate.podTemplate.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution' "$c" >/dev/null \
    && jq -e '.metadata | (has("uid") or has("resourceVersion")) | not' "$c" >/dev/null \
    && started "$r" && grep -q "DELETE .*pipelineruns/$r" "$D/calls.log" \
    && ok "free: the Pending run $r is re-created with the egress pinning (Tekton refuses a spec patch, #720 -> asf re-create)" \
    || bad "free re-create $r: $(cat "$c" 2>/dev/null | head -c 600) $(grep -E '400|started|could not|re-creat' "$D/out.log")"
done
grep -q "cannot be changed (HTTP 400), re-creating it with Free egress pinning" "$D/out.log" && grep -q "started .* via OpenCode Free egress" "$D/out.log" \
  && ok "free: the refusal and the re-creation are logged" || bad "free refusal not logged: $(head "$D/out.log")"
# The create WITH the pinning fails (HTTP 500): the run is created again without it, never lost
rm -f "$D/gone-"* "$D/created-"*; touch "$D/reject-spec" "$D/reject-create"; dispatch; rm -f "$D/reject-spec" "$D/reject-create"
c="$D/created-pr-comment-agent-run-fix.json"
[ -s "$c" ] && ! jq -e '.spec.taskRunTemplate.podTemplate.affinity' "$c" >/dev/null 2>&1 && jq -e '.spec | has("status") | not' "$c" >/dev/null \
  && grep -q "could not create it with pinning (HTTP 500), creating it without" "$D/out.log" && started pr-comment-agent-run-fix \
  && ok "free: the pinned create failed, the run is created again without the pinning" || bad "free pinned create failed: $(cat "$c" 2>/dev/null | head -c 300) $(grep -E 'could not|started|re-creat' "$D/out.log")"
# Both creates fail after the DELETE: the object is kept for the next round, the task is released, nothing is started
rm -f "$D/gone-"* "$D/created-"*; rm -rf "$D/tmp/recreate"; touch "$D/reject-spec" "$D/reject-create" "$D/reject-create-all"; dispatch; rm -f "$D/reject-spec" "$D/reject-create" "$D/reject-create-all"
grep -q "deleted but not created (HTTP 500); kept for the next round" "$D/out.log" && [ -s "$D/tmp/recreate/pr-comment-agent-run-fix.json" ] \
  && ok "free: deleted but not created, the run is kept for the next round" || bad "free delete without create: $(grep -E 'could not|deleted|kept' "$D/out.log"); $(ls "$D/tmp/recreate" 2>&1)"
# Every Free egress IP used up: nothing starts, the reason is in the log
jq -n --arg u "$(now_iso 3600)" '{metadata: {name: "llm-block-opencode-free-198-51-100-1", labels: {"ai-factory/llm-block": "opencode-free-198-51-100-1"}, annotations: {"ai-factory/until": $u}}, spec: {}}' > "$D/leases/llm-block-opencode-free-198-51-100-1.json"
jq -n --arg u "$(now_iso 3600)" '{metadata: {name: "llm-block-opencode-free-198-51-100-2", labels: {"ai-factory/llm-block": "opencode-free-198-51-100-2"}, annotations: {"ai-factory/until": $u}}, spec: {}}' > "$D/leases/llm-block-opencode-free-198-51-100-2.json"
dispatch
[ "$(n_started)" = 0 ] && grep -q "opencode-free has no free egress route (every IP blocked)" "$D/out.log" \
  && ok "free: every egress IP used up, nothing starts and the log says why" || bad "free all IPs blocked: $(grep -E 'LLM|started' "$D/out.log")"
rm -f "$D/leases/llm-block-opencode-free-198-51-100-"*.json
# Normal path with one engine blocked at a time. Free is the DEFAULT engine of S/M code-writing steps of FREE_DEFAULT_REPOS (decided inside the pod),
# so their runs are pinned to a free egress IP too (2026-12-20: they carried no annotation and landed on used-up IPs); a repository outside
# FREE_DEFAULT_REPOS and a review keep the plain start patch that changes only the status
set_blocks claude; dispatch
save_patch "$D/patch-issue-agent-run-other.json" normal   # a run that is not pinned: the plain status-only start patch
for r in pr-comment-agent-run-fix issue-agent-run-code; do
  [ "$(jq -r '.spec.taskRunTemplate.podTemplate.env[0].name' "$D/patch-$r.json" 2>/dev/null)" = OPENCODE_FREE_EXPECTED_EGRESS_IP ] \
    && grep -q "started $r .*via OpenCode Free egress 198.51.100" "$D/out.log" \
    && ok "default free: the code-writing run $r of a FREE_DEFAULT_REPOS repository is pinned to a free egress IP" || bad "default free pin of $r: $(cat "$D/patch-$r.json" 2>/dev/null) $(grep started "$D/out.log")"
done
for r in issue-agent-run-other pr-review-agent-run-rev; do
  [ "$(jq -c '.spec' "$D/patch-$r.json" 2>/dev/null)" = '{"status":null}' ] && ok "normal start of $r changes only the status" || bad "start patch of $r: $(cat "$D/patch-$r.json" 2>/dev/null)"
done

[ "$fail" = 0 ] && echo "engine-block-matrix-test: $checks checks passed" || { echo "engine-block-matrix-test: FAILED"; exit 1; }
