#!/usr/bin/env bash
# Test of the fixed engine of a review (agent-run.sh with AGENT_ENGINE_FIXED and AGENT_NO_FALLBACK=1, as the review step of
# pr-review-agent sets them from the result of its prepare task): labels and routing.env do not choose the engine, and no
# other engine takes over when the chosen one has no token, hit its limit or its quota. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo" "$w/tmp"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
# routing.env says claude, the label of the PR says claude: both must lose against the fixed engine
printf 'AGENT_ENGINE_DEFAULT=claude\nAGENT_ENGINE_REVIEW=claude\nLLM_RATE_RETRIES=0\nLLM_QUOTA_FALLBACK=claude\n' > "$w/config/routing.env"
printf 'engine-review:claude\nengine:claude\n' > "$w/workspace/agent-labels"
long() { head -c 600 /dev/zero | tr '\0' x; }
stub() { printf '#!/usr/bin/env bash\necho "$0" >> "%s/calls"\n%s\n' "$w" "$2" > "$w/bin/$1"; chmod +x "$w/bin/$1"; }
run() { # <env assignments...>: runs the review task, leaves rc in $rc and the calls in $w/calls
  : > "$w/calls"; : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"; rc=0
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN= AGENT_NO_FALLBACK= AGENT_ENGINE_FIXED= "$@" bash "$w/agent-run.sh" review 60 "$w/log" prompt > /dev/null 2>&1) || rc=$?
}
called() { grep -q "/$1\$" "$w/calls"; }

stub opencode "long() { head -c 600 /dev/zero | tr '\\0' x; }; long"
stub claude 'echo "{\"type\":\"result\",\"result\":\"claude ran\"}"'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && called opencode && ! called claude || fail "fixed opencode, label and routing say claude (rc $rc): $(cat "$w/calls")"
ok "fixed engine beats labels and routing.env"
grep -q "Engine from label" "$w/log" && fail "label was read" || ok "labels are not read"

stub opencode 'echo "Error: weekly usage limit reached. It will reset in 3 hours"; exit 1'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && called opencode && ! called claude || fail "opencode quota must not fall back to claude (rc $rc): $(cat "$w/calls")"
ok "opencode quota: no fallback to claude, the task fails"
# a short quota message with exit 0 counts as a failure too
stub opencode 'echo "usage limit reached. It will reset in 3 hours"'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && ! called claude || fail "quota message with exit 0 must fail without fallback (rc $rc)"
ok "opencode quota message with exit 0: the task fails"
stub opencode 'echo "Error: weekly usage limit reached. It will reset in 3 hours"; exit 1'
# the same without the no-fallback flag still falls back (other pipelines)
run AGENT_ENGINE_FIXED=opencode CLAUDE_CODE_OAUTH_TOKEN=t
called claude || fail "without AGENT_NO_FALLBACK the quota fallback is gone"
ok "without AGENT_NO_FALLBACK the fallback still works"

stub claude 'echo "Claude AI usage limit reached"; exit 1'
stub opencode "long() { head -c 600 /dev/zero | tr '\\0' x; }; long"
run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && called claude && ! called opencode || fail "claude limit must not fall back to opencode (rc $rc): $(cat "$w/calls")"
ok "claude limit: no fallback to opencode, the task fails"

run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1
[ "$rc" != 0 ] && ! called claude && ! called opencode || fail "claude without a token must fail (rc $rc): $(cat "$w/calls")"
ok "claude without a token: fails, opencode is not called"

run AGENT_ENGINE_FIXED=gemini AGENT_NO_FALLBACK=1
[ "$rc" != 0 ] && [ ! -s "$w/calls" ] || fail "unknown fixed engine must fail"
ok "unknown fixed engine fails"

# --- engine:opencode-free: implement only, no Go key, titles on the same model, Claude Haiku when refused ---
cp "$w/workspace/agent-labels" "$w/labels.bak"; printf 'engine:opencode-free\n' > "$w/workspace/agent-labels"
runi() { : > "$w/calls"; : > "$w/log"; rm -f "$w/tmp/opencode-free-egress-ip"; rc=0; t="$1"; shift
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" TMPDIR="$w/tmp" OPENCODE_FREE_EXPECTED_EGRESS_IP=198.51.100.24 AGENT_NO_FALLBACK= AGENT_ENGINE_FIXED= "$@" bash "$w/agent-run.sh" "$t" 60 "$w/log" prompt > /dev/null 2>&1) || rc=$?; }
stub opencode 'echo "key=${OPENCODE_API_KEY:-unset} cfg=${OPENCODE_CONFIG_CONTENT:-unset} args=$*" > "'$w'/free-env"; head -c 600 /dev/zero | tr "\0" x'
stub claude 'echo "$*" > "'$w'/free-claude"; echo "{\"type\":\"result\",\"result\":\"ok\"}"'
stub curl 'printf 198.51.100.24'
m=opencode/deepseek-v4.1-flash-free
runi implement OPENCODE_API_KEY=gokey CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && grep -q "key=unset cfg={\"small_model\":\"$m\"} args=run -m $m\$" "$w/free-env" && ! called claude || fail "free implement (rc $rc): $(cat "$w/free-env" "$w/log")"
ok "free implement: free model, Go key removed, small_model pinned"
# A pod that egresses from a different IP than the dispatcher assigned must never call Free.
rm -f "$w/tmp/opencode-free-egress-ip"
stub curl 'printf 203.0.113.9'
: > "$w/free-claude"
runi implement OPENCODE_API_KEY= CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && ! called opencode && [ -s "$w/free-claude" ] || fail "egress mismatch must skip Free and use Haiku (rc $rc): $(cat "$w/log" "$w/calls")"
ok "free route mismatch skips Free and falls back to Haiku"
# A run the dispatcher did not pin (no engine label at event time) has no assignment: Free runs on the measured IP.
stub curl 'printf 198.51.100.77'
runi implement OPENCODE_API_KEY=gokey CLAUDE_CODE_OAUTH_TOKEN=t OPENCODE_FREE_EXPECTED_EGRESS_IP=
[ "$rc" = 0 ] && called opencode && grep -q "key=unset" "$w/free-env" && ! called claude || fail "unpinned free run must call Free (rc $rc): $(cat "$w/log")"
ok "free run without an assignment uses the measured IP"
# An IP that cannot be measured is unknown: no Free call.
stub curl 'exit 7'
runi implement OPENCODE_API_KEY= CLAUDE_CODE_OAUTH_TOKEN=t OPENCODE_FREE_EXPECTED_EGRESS_IP=
called claude && ! called opencode || fail "unmeasurable IP must fall back (rc $rc)"
ok "free run with an unmeasurable IP falls back"
# With a Go key and Go not used up, the refused free run goes to OpenCode Go first (not Free: key kept, no free model), Claude is not called
: > "$w/free-claude"
runi implement OPENCODE_API_KEY=gokey CLAUDE_CODE_OAUTH_TOKEN=t OPENCODE_FREE_EXPECTED_EGRESS_IP=
[ "$rc" = 0 ] && called opencode && grep -q "key=gokey" "$w/free-env" && ! grep -q "$m" "$w/free-env" && ! called claude \
  || fail "refused free run must fall back to OpenCode Go before Claude (rc $rc): $(cat "$w/free-env" "$w/log")"
ok "free run refused: OpenCode Go takes it before Claude"
stub curl 'printf 198.51.100.24'
# slower than the cap: Claude takes the task
cp "$w/config/routing.env" "$w/routing.bak" 2>/dev/null || : > "$w/routing.bak"
echo 'OPENCODE_FREE_MAX_SECONDS=2' >> "$w/config/routing.env"
stub opencode 'sleep 20'; : > "$w/free-claude"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && [ -s "$w/free-claude" ] && grep -q "falling back to Claude Code" "$w/log" || fail "slow free model (rc $rc): $(cat "$w/log")"
ok "free implement over the cap: Claude takes the task"
cp "$w/routing.bak" "$w/config/routing.env"
runi review CLAUDE_CODE_OAUTH_TOKEN=t
! grep -q "Engine from label" "$w/log" || fail "the free label must not apply to a review"
ok "free label ignored for a review"
# a manual free label on a size L task is ignored: Claude takes it, the free model is not called
mkdir -p "$w/workspace/out"; printf '{"size":"L"}\n' > "$w/workspace/out/plan.json"; echo ok > "$w/workspace/out/plan-json-status"
stub claude 'echo "$*" > "'$w'/free-claude"; echo "{\"type\":\"result\",\"result\":\"ok\"}"'
runi implement CLAUDE_CODE_OAUTH_TOKEN=t
called claude && ! called opencode && grep -q "ignored: size L" "$w/log" || fail "free label on a size L task must be ignored (rc $rc): $(cat "$w/log")"
ok "free label ignored for a size L task"
printf '{"size":"M"}\n' > "$w/workspace/out/plan.json"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t
called opencode && ! grep -q "ignored: size L" "$w/log" || fail "free label on a size M task must stay (rc $rc)"
ok "free label kept for a size M task"
rm -f "$w/workspace/out/plan.json" "$w/workspace/out/plan-json-status"
stub opencode 'echo "AI_APICallError: Free usage limit reached."; exit 1'
runi implement CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && called opencode && called claude && grep -q -- "haiku" "$w/free-claude" || fail "refused free model must go to Haiku (rc $rc): $(cat "$w/log")"
ok "free model refused: Claude Haiku does the task"
cp "$w/labels.bak" "$w/workspace/agent-labels"

# --- free model by default: implement of size S/M on FREE_DEFAULT_REPOS, bugs included, no label needed ---
: > "$w/workspace/agent-labels"
cp "$w/config/routing.env" "$w/routing.bak"
printf 'AGENT_ENGINE_DEFAULT=claude\nAGENT_ENGINE_IMPLEMENT=claude\nAGENT_ENGINE_IMPLEMENT_BUG=claude\nFREE_DEFAULT_SIZES="S M"\nFREE_DEFAULT_REPOS=Majowka/mesh-manager\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
stub opencode 'echo "args=$*" > "'$w'/free-env"; head -c 600 /dev/zero | tr "\0" x'
stub claude 'echo "{\"type\":\"result\",\"result\":\"ok\"}"'
fsize() { printf 'factory_size() { echo %s; }\nis_bug() { return %s; }\n' "$1" "$2" > "$w/config/regression-test.sh"; }
fsize S 0; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
[ "$rc" = 0 ] && called opencode && ! called claude && grep -q "by default (size S" "$w/log" || fail "bug S on mm must go to the free model (rc $rc): $(cat "$w/log")"
ok "default free: size S bug on mesh-manager"
fsize L 1; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && ! called opencode || fail "size L must stay on routing.env"
ok "default free: size L stays on Claude"
fsize S 1; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/other
called claude && ! called opencode || fail "another repository must stay on routing.env"
ok "default free: other repository stays on Claude"
fsize S 1; runi review CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
! grep -q "by default" "$w/log" || fail "review must not default to free"
ok "default free: not for a review"
printf 'engine:claude\n' > "$w/workspace/agent-labels"; fsize S 1; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && ! called opencode || fail "an explicit label must win"
ok "default free: explicit engine label wins"
# no size from the bundle: the plan's own size (plan.json, status ok) decides
fsize "" 1; printf '{"size":"M"}\n' > "$w/workspace/out/plan.json"; echo ok > "$w/workspace/out/plan-json-status"; : > "$w/workspace/agent-labels"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude && grep -q "by default (size M" "$w/log" || fail "plan.json size M must pick the free model (rc $rc): $(cat "$w/log")"
ok "default free: size from plan.json"
# size M has its own, longer cap: a 5 s attempt over the 2 s default cap still finishes on the free model
cp "$w/config/routing.env" "$w/routing.mcap"; printf 'OPENCODE_FREE_MAX_SECONDS=2\nOPENCODE_FREE_MAX_SECONDS_M=60\n' >> "$w/config/routing.env"
echo ok > "$w/workspace/out/plan-json-status"; stub opencode 'sleep 5; head -c 600 /dev/zero | tr "\0" x'; : > "$w/workspace/agent-labels"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude || fail "size M must get its own free cap (rc $rc): $(cat "$w/log")"
ok "default free: size M has its own cap"
printf '{"size":"S"}\n' > "$w/workspace/out/plan.json"; : > "$w/free-claude"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && grep -q "falling back to Claude Code" "$w/log" || fail "size S keeps the default free cap (rc $rc): $(cat "$w/log")"
ok "default free: size S keeps the default cap"
cp "$w/routing.mcap" "$w/config/routing.env"; printf '{"size":"M"}\n' > "$w/workspace/out/plan.json"
echo invalid > "$w/workspace/out/plan-json-status"; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && ! called opencode || fail "an invalid plan.json must not pick the free model"
ok "default free: invalid plan.json stays on Claude"
# dependency work stays on free but with the longer cap: a plan that touches a manifest or lock file, and a dependency PR
fsize S 1; printf '{"size":"S","files":["frontend/package.json","frontend/src/a.ts"]}\n' > "$w/workspace/out/plan.json"; echo ok > "$w/workspace/out/plan-json-status"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude && grep -q "dependency work, cap 900 s" "$w/log" || fail "a plan touching package.json must use free with cap 900 (rc $rc): $(cat "$w/log")"
ok "default free: plan with a manifest uses free with the longer cap"
printf '{"size":"S","files":["frontend/src/a.ts"]}\n' > "$w/workspace/out/plan.json"
runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude || fail "a plan without manifests must pick the free model"
ok "default free: plan without a manifest picks free"
: > "$w/workspace/dep-pr"; fsize "" 1; runi fix CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude && grep -q "dependency work, cap 900 s" "$w/log" || fail "a dependency PR fix must use free with cap 900"
rm -f "$w/workspace/dep-pr"
ok "default free: dependency PR uses free with the longer cap"
rm -f "$w/workspace/out/plan.json" "$w/workspace/out/plan-json-status"
# pr-comment-agent runs `implement` on a PR with AGENT_FREE_UNSIZED=1: no size counts as S; without the variable it stays on Claude
fsize "" 1; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager AGENT_FREE_UNSIZED=1
called opencode && ! called claude || fail "an unsized implement on a PR (AGENT_FREE_UNSIZED) must pick the free model"
ok "default free: unsized implement on a PR"
# a fix on a PR has no size at all: free by default; an unsized implement stays on Claude
fsize "" 1; runi fix CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called opencode && ! called claude && grep -q "by default (size S" "$w/log" || fail "unsized fix must pick the free model (rc $rc): $(cat "$w/log")"
ok "default free: unsized fix"
fsize L 1; runi fix CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && ! called opencode || fail "a size L fix must stay on Claude"
ok "default free: size L fix stays on Claude"
fsize "" 1; runi implement CLAUDE_CODE_OAUTH_TOKEN=t REPO_FULL_NAME=Majowka/mesh-manager
called claude && ! called opencode || fail "an unsized implement must stay on Claude"
ok "default free: unsized implement stays on Claude"
rm -f "$w/config/regression-test.sh"; cp "$w/routing.bak" "$w/config/routing.env"; cp "$w/labels.bak" "$w/workspace/agent-labels"

# --- a quota refusal of the free model blocks only the measured egress IP for one hour ---
printf 'llm_block_set() { printf "%%s %%s\\n" "$1" "$2" >> "%s/blocks"; }\n' "$w" > "$w/config/llm-slot.sh"; : > "$w/blocks"
printf 'engine:opencode-free\n' > "$w/workspace/agent-labels"
stub opencode 'echo "AI_APICallError: Free usage limit reached."; exit 1'
stub claude 'echo "{\"type\":\"result\",\"result\":\"ok\"}"'
runi implement CLAUDE_CODE_OAUTH_TOKEN=t
read -r bk bts < "$w/blocks" || true
[ "${bk:-}" = opencode-free-198-51-100-24 ] && [ "$bts" -ge "$(( $(date +%s) + 3580 ))" ] && [ "$bts" -le "$(( $(date +%s) + 3630 ))" ] || fail "free refusal must block only the assigned egress IP for ~1 h (got '${bk:-none} ${bts:-}')"
ok "free refusal: per-egress-IP block of one hour"
rm -f "$w/config/llm-slot.sh"; cp "$w/labels.bak" "$w/workspace/agent-labels"

# --- Free route selection avoids blocked IPs, balances current load, and refuses when every IP is blocked ---
source "$repo_root/agents/agent-config/free-egress-routing.sh"
cat > "$w/routes.json" <<'JSON'
{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[]},{"ip":"198.51.100.2","priority":0,"matchExpressions":[]}]}
JSON
export FREE_EGRESS_ROUTES_FILE="$w/routes.json"
printf '{"items":[]}\n' > "$w/leases.json"
printf '{"items":[]}\n' > "$w/notes.json"
printf '{"pending":false,"done":false,"egress_ip":"198.51.100.1"}\n{"pending":false,"done":false,"egress_ip":"198.51.100.1"}\n' > "$w/runs.jsonl"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "Free route selection should choose the least-loaded IP"
ok "free route selection balances active runs"
blocked_until="$(date -u -d '@2000003600' '+%Y-%m-%dT%H:%M:%SZ')"
jq -cn --arg until "$blocked_until" '{items:[{metadata:{name:"llm-block-opencode-free-198-51-100-2",annotations:{"ai-factory/until":$until}}}]}' > "$w/leases.json"
printf '{"pending":false,"done":false,"egress_ip":"198.51.100.1"}\n' > "$w/runs.jsonl"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.1 ] || fail "Free route selection should avoid an IP with an active quota block"
ok "free route selection skips quota-blocked IPs"
jq -cn --arg until "$blocked_until" '{items:[{metadata:{name:"llm-block-opencode-free",annotations:{"ai-factory/until":$until}}}]}' > "$w/leases.json"
if free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000 >/dev/null 2>&1; then fail "Free route selection must refuse when all IPs are blocked"; fi
ok "free route selection waits for an available IP"
cat > "$w/routes.json" <<'JSON'
{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["one"]}]},{"ip":"198.51.100.2","priority":0,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["a","b","c","d"]}]}]}
JSON
printf '{"items":[]}\n' > "$w/leases.json"
# a one-node group (24.12: a pod pinned to one 4-CPU worker waited 4.5 min for CPU) takes a run only when a four-node group is loaded below its own node count
for n in 0 1 2; do printf '{"pending":false,"done":false,"egress_ip":"198.51.100.2"}\n'; done > "$w/runs.jsonl"
printf '{"pending":false,"done":false,"egress_ip":"198.51.100.1"}\n' >> "$w/runs.jsonl"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "a one-node group with a run should lose to a four-node group with three"
printf '{"pending":false,"done":false,"egress_ip":"198.51.100.1"}\n' > "$w/runs.jsonl"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "an idle four-node group should win over a one-node group with a run"
printf '' > "$w/runs.jsonl"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "with every group idle the group with more nodes should win, not the lowest address"
[ "$(jq -r '[.table[] | select(.ip == "198.51.100.1")] | .[0] | "\(.nodes) \(.load) \(.blocked)"' <<<"$route")" = "1 0 false" ] || fail "the route should carry a table with the node count, load and block of every group (for the dispatcher log)"
ok "free route selection weighs the load by the group's node count"
# --- Free egress: a group whose nodes cannot take a run pod (free CPU from nodes and pods) is skipped, unless none fits or the capacity is unknown ---
cat > "$w/nodes.json" <<'JSON'
{"items":[
 {"metadata":{"name":"n-one","labels":{"kubernetes.io/hostname":"one"}},"spec":{},"status":{"allocatable":{"cpu":"4"},"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"n-big","labels":{"kubernetes.io/hostname":"big"}},"spec":{},"status":{"allocatable":{"cpu":"3920m"},"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"n-off","labels":{"kubernetes.io/hostname":"off"}},"spec":{"unschedulable":true},"status":{"allocatable":{"cpu":"8"},"conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
cat > "$w/pods.json" <<'JSON'
{"items":[
 {"spec":{"nodeName":"n-one","containers":[{"resources":{"requests":{"cpu":"2500m"}}},{"resources":{"requests":{"cpu":"500m"}}}]},"status":{"phase":"Running"}},
 {"spec":{"nodeName":"n-one","containers":[{"resources":{}}]},"status":{"phase":"Running"}},
 {"spec":{"nodeName":"n-one","containers":[{"resources":{"requests":{"cpu":"1"}}}]},"status":{"phase":"Succeeded"}},
 {"spec":{"nodeName":"n-big","containers":[{"resources":{"requests":{"cpu":"1"}}}]},"status":{"phase":"Running"}},
 {"spec":{"containers":[{"resources":{"requests":{"cpu":"1"}}}]},"status":{"phase":"Pending"}}]}
JSON
fit="$(free_egress_fit "$w/nodes.json" "$w/pods.json")"
[ "$(jq -c . <<<"$fit")" = '{"one":1000,"big":2920}' ] || fail "free_egress_fit should give the free millicpu of every Ready schedulable node, got $fit"
ok "free egress fit: allocatable minus the requests of unfinished pods, unschedulable nodes left out"
cat > "$w/pods2.json" <<'JSON'
{"items":[
 {"spec":{"nodeName":"n-one","containers":[{"resources":{"requests":{"cpu":"100m"}}}],"initContainers":[{"resources":{"requests":{"cpu":"3"}}}]},"status":{"phase":"Running"}},
 {"spec":{"nodeName":"n-big","containers":[{"resources":{"requests":{"cpu":"500m"}}}],"initContainers":[{"restartPolicy":"Always","resources":{"requests":{"cpu":"400m"}}}]},"status":{"phase":"Running"}},
 {"spec":{"overhead":{"cpu":"250m"},"nodeName":"n-big","containers":[{"resources":{"requests":{"cpu":"1"}}}]},"status":{"phase":"Running"}},
 {"spec":{"affinity":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["big"]}]}]}}},"containers":[{"resources":{"requests":{"cpu":"1100m"}}}]},"status":{"phase":"Pending"}}]}
JSON
[ "$(free_egress_fit "$w/nodes.json" "$w/pods2.json" | jq -c .)" = '{"one":1000,"big":670}' ] || fail "free_egress_fit should count the largest init container, the pod overhead and a Pending pod pinned to one hostname, got $(free_egress_fit "$w/nodes.json" "$w/pods2.json")"
ok "free egress fit: init container, restartable init, overhead and Pending pinned pods count"
cat > "$w/routes.json" <<'JSON'
{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["one"]}]},{"ip":"198.51.100.2","priority":1,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["big","off"]}]},{"ip":"198.51.100.3","priority":8,"matchExpressions":[{"key":"pool","operator":"In","values":["p"]}]}]}
JSON
printf '' > "$w/runs.jsonl"
export FREE_EGRESS_FIT_FILE="$w/fit.json"
printf '%s' "$fit" > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "an idle one-node group with 1000 millicpu free should be skipped for the group that fits, got $route"
[ "$(jq -r '[.table[] | select(.fits | not) | .ip] | join(",")' <<<"$route")" = 198.51.100.1,198.51.100.3 ] || fail "the table should mark the groups that do not fit (the one-node group and the pool without a schedulable node)"
printf '{"one":1000,"big":900,"pool:p":8000}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.3 ] || fail "a pool group with schedulable nodes should be chosen when the pinned groups do not fit, got $route"
# every node of the pool cordoned or NotReady: no "pool:p" key, so the pool group is skipped while another group fits
printf '{"one":1000,"big":2920}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.table[] | select(.ip == "198.51.100.3") | .fits' <<<"$route")" = false ] || fail "a pool group without a schedulable node should not fit, got $route"
[ "$(jq -r '.ip' <<<"$route")" != 198.51.100.3 ] || fail "a pool group without a schedulable node must not be chosen while another group fits, got $route"
cat > "$w/nodes-pool.json" <<'JSON'
{"items":[
 {"metadata":{"name":"p1","labels":{"kubernetes.io/hostname":"p1","pool":"p"}},"spec":{"unschedulable":true},"status":{"allocatable":{"cpu":"4"},"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"p2","labels":{"kubernetes.io/hostname":"p2","pool":"p"}},"spec":{},"status":{"allocatable":{"cpu":"4"},"conditions":[{"type":"Ready","status":"False"}]}},
 {"metadata":{"name":"p3","labels":{"kubernetes.io/hostname":"p3","pool":"p"}},"spec":{},"status":{"allocatable":{"cpu":"4"},"conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
printf '{"items":[]}' > "$w/pods-pool.json"
[ "$(free_egress_fit "$w/nodes-pool.json" "$w/pods-pool.json" | jq -c .)" = '{"p3":4000,"pool:p":4000}' ] || fail "free_egress_fit should add the free millicpu of the schedulable nodes of a pool label, got $(free_egress_fit "$w/nodes-pool.json" "$w/pods-pool.json")"
printf '{}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.1 ] || fail "an unknown capacity should leave the choice to the load weighting"
cat > "$w/routes.json" <<'JSON'
{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["one"]}]},{"ip":"198.51.100.2","priority":1,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["big"]}]}]}
JSON
printf '{"one":100,"big":100}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.1 ] || fail "when no group fits the choice should fall back to the load weighting instead of stalling"
printf '{"one":1850,"big":1850}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{"198.51.100.1":1}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.2 ] || fail "a start already assigned to a group in this round should take one run pod of its free CPU, got $route"
cat > "$w/routes.json" <<'JSON'
{"groups":[{"ip":"198.51.100.1","priority":0,"matchExpressions":[{"key":"kubernetes.io/hostname","operator":"In","values":["a","b"]}]},{"ip":"198.51.100.3","priority":8,"matchExpressions":[{"key":"pool","operator":"In","values":["p"]}]}]}
JSON
printf '{"a":1850,"b":1850,"pool:p":8000}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{"198.51.100.1":1}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.1 ] || fail "two hosts with room for one run pod each leave a free slot after one start in this round, got $route"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{"198.51.100.1":2}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.3 ] || fail "a group whose slots are used up in this round should give way to the pool, got $route"
# a group without a live node is never chosen, a full group can wait; with no live group nothing is chosen (the run starts unpinned)
printf '{"a":1850,"b":1850}' > "$w/fit.json"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{"198.51.100.1":2}' 2000000000)"
[ "$(jq -r '.ip' <<<"$route")" = 198.51.100.1 ] || fail "a full group should be kept over a pool without a live node, got $route"
[ "$(jq -r '.table[] | select(.ip == "198.51.100.3") | .alive' <<<"$route")" = false ] || fail "the table should mark the pool without a live node, got $route"
printf '{"zzz":4000}' > "$w/fit.json"
if route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000 2>/dev/null)"; then fail "with no live group nothing should be chosen, got $route"; fi
printf '{}' > "$w/fit.json"
route="$(FREE_EGRESS_REQUIRE_FIT=1 free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000 2>/dev/null)" && fail "FREE_EGRESS_REQUIRE_FIT=1 without a reading should choose nothing, got $route"
route="$(free_egress_select "$w/leases.json" "$w/notes.json" "$w/runs.jsonl" '{}' 2000000000)" || fail "without FREE_EGRESS_REQUIRE_FIT an unknown capacity still leaves the choice to the load weighting"
ok "free route selection: groups without a live node are never chosen, no live group or no reading (required) means no pin"
unset FREE_EGRESS_FIT_FILE
ok "free egress choice skips groups without free CPU, keeps pools, and never stalls"
unset FREE_EGRESS_ROUTES_FILE

# --- isolation: AGENT_ISOLATED=1 keeps project configuration out of the engines ---
stub opencode 'echo "OPENCODE_DISABLE_PROJECT_CONFIG=${OPENCODE_DISABLE_PROJECT_CONFIG:-unset} OPENCODE_DISABLE_EXTERNAL_SKILLS=${OPENCODE_DISABLE_EXTERNAL_SKILLS:-unset} OPENCODE_CONFIG=${OPENCODE_CONFIG}" >> "'$w'/opencode-env"; head -c 600 /dev/zero | tr "\0" x'
stub claude 'echo "$*" >> "'$w'/claude-args"; cat >> "'$w'/claude-args"; echo "{\"type\":\"result\",\"result\":\"ok\"}"'
: > "$w/opencode-env"; : > "$w/claude-args"
# Isolation is the default for every task; only AGENT_ISOLATED=0 turns it off (empty or any other value keeps it on)
iso_oc() { grep -q "OPENCODE_DISABLE_PROJECT_CONFIG=true OPENCODE_DISABLE_EXTERNAL_SKILLS=true OPENCODE_CONFIG=$w/config/opencode.json" "$w/opencode-env"; }
iso_rev() { grep -q "OPENCODE_DISABLE_PROJECT_CONFIG=true OPENCODE_DISABLE_EXTERNAL_SKILLS=true OPENCODE_CONFIG=$w/config/opencode-isolated.json" "$w/opencode-env"; }
for v in unset 1 ""; do
  : > "$w/opencode-env"; : > "$w/claude-args"
  if [ "$v" = unset ]; then run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1; else run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 AGENT_ISOLATED="$v"; fi
  if [ "$v" = 1 ]; then iso_rev; else iso_oc; fi || fail "opencode AGENT_ISOLATED=${v}: not isolated: $(cat "$w/opencode-env")"
  if [ "$v" = unset ]; then run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
  else run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ISOLATED="$v"; fi
  grep -q -- "--setting-sources user --strict-mcp-config" "$w/claude-args" || fail "claude AGENT_ISOLATED=${v}: $(cat "$w/claude-args")"
done
ok "both engines are isolated by default (variable unset, 1 or empty)"
: > "$w/opencode-env"; : > "$w/claude-args"
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 AGENT_ISOLATED=0
grep -q "OPENCODE_DISABLE_PROJECT_CONFIG=unset OPENCODE_DISABLE_EXTERNAL_SKILLS=unset" "$w/opencode-env" || fail "opencode AGENT_ISOLATED=0 must not set the variable: $(cat "$w/opencode-env")"
run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ISOLATED=0
grep -q -- "--setting-sources" "$w/claude-args" && fail "claude AGENT_ISOLATED=0 got the flags"
ok "AGENT_ISOLATED=0 is the only opt-out"
# OpenCode scans .claude/skills and .agents/skills of the checkout even with the project config disabled (checked with opencode 1.19:
# `opencode debug skill`); only OPENCODE_DISABLE_EXTERNAL_SKILLS stops it, and it also drops the skills of the home, which the
# factory's config lists again as skills.paths
python3 - "$repo_root/agents/agent-config/opencode.json" <<'PY' || fail "opencode.json skills.paths"
import sys, json
c = json.load(open(sys.argv[1]))
assert c["skills"]["paths"] == ["~/.claude/skills", "~/.config/opencode/skills"], c.get("skills")
PY
ok "isolated OpenCode: external skill scan off, the user-level skills listed in opencode.json"

# --- CLAUDE.md and AGENTS.md come from the default branch, not from the pull request branch ---
stub opencode 'echo "$*" >> "'$w'/opencode-args"; cat >> "'$w'/opencode-args"; head -c 600 /dev/zero | tr "\0" x'
remote="$w/remote.git"; git init -q --bare -b main "$remote"
git clone -q "$remote" "$w/seed" 2>/dev/null
( cd "$w/seed" && git config user.email t@t && git config user.name t && git checkout -q -b main \
  && echo "RULES-FROM-DEFAULT" > CLAUDE.md && echo "AGENTS-FROM-DEFAULT" > AGENTS.md && git add -A && git commit -qm base && git push -q origin main \
  && git checkout -q -b pr && echo "RULES-FROM-PR-BRANCH" > CLAUDE.md && echo "AGENTS-FROM-PR-BRANCH" > AGENTS.md && git add -A && git commit -qm pr && git push -q origin pr )
git --git-dir="$remote" symbolic-ref HEAD refs/heads/main
rm -rf "$w/repo"; git clone -q --branch pr "$remote" "$w/repo" 2>/dev/null
: > "$w/claude-args"; : > "$w/opencode-args"
run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
for x in RULES-FROM-DEFAULT AGENTS-FROM-DEFAULT; do grep -q "$x" "$w/claude-args" || fail "claude prompt lacks $x"; done
grep -q "FROM-PR-BRANCH" "$w/claude-args" && fail "claude prompt has text of the PR branch"
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1
grep -q "RULES-FROM-DEFAULT" "$w/opencode-args" && ! grep -q "FROM-PR-BRANCH" "$w/opencode-args" || fail "opencode prompt: $(cat "$w/opencode-args")"
: > "$w/claude-args"; run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ISOLATED=0
grep -q "RULES-FROM" "$w/claude-args" && fail "AGENT_ISOLATED=0 must not inject (the engine reads the project itself)"
# a shallow single-branch clone of the base branch (triage, requirements) has no origin/HEAD: origin/<checked-out branch> is used
rm -rf "$w/repo"; git clone -q --depth 1 --branch main "file://$remote" "$w/repo" 2>/dev/null
git -C "$w/repo" symbolic-ref -q refs/remotes/origin/HEAD >/dev/null && git -C "$w/repo" remote set-head origin -d >/dev/null
: > "$w/claude-args"; run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
grep -q "RULES-FROM-DEFAULT" "$w/claude-args" || fail "shallow clone without origin/HEAD: no instructions: $(cat "$w/claude-args")"
# single-branch clone of the base branch with `git remote set-head origin main` + local feature branch (issue-agent / issue-comment-agent)
git -C "$w/repo" remote set-head origin main >/dev/null
git -C "$w/repo" checkout -q -b issue-1
: > "$w/claude-args"; run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
grep -q "RULES-FROM-DEFAULT" "$w/claude-args" && grep -q "AGENTS-FROM-DEFAULT" "$w/claude-args" \
  || fail "single-branch clone on feature branch with origin/HEAD: no instructions: $(cat "$w/claude-args")"
git -C "$w/repo" remote set-head origin -d >/dev/null
# no ref at all (a detached, unnamed checkout): said in the log, nothing injected
git -C "$w/repo" checkout -q --detach; : > "$w/claude-args"; run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
grep -q "RULES-FROM" "$w/claude-args" && fail "detached checkout: nothing may be injected"
grep -q "No default branch ref" "$w/log" || fail "the missing ref must be said in the log"
# a huge file is cut, so the prompt stays far below the 128 KiB limit of one argument
rm -rf "$w/seed2" "$w/repo"; git clone -q "$remote" "$w/seed2" 2>/dev/null
( cd "$w/seed2" && git config user.email t@t && git config user.name t && git checkout -q main && head -c 150000 /dev/zero | tr '\0' 'x' > CLAUDE.md && git add -A && git commit -qm big && git push -q origin main )
git clone -q --branch main "$remote" "$w/repo" 2>/dev/null
: > "$w/claude-args"; run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$(wc -c < "$w/claude-args")" -lt 60000 ] && [ "$(wc -c < "$w/claude-args")" -gt 20000 ] || fail "oversized CLAUDE.md not cut to 20000 bytes: $(wc -c < "$w/claude-args")"
rm -rf "$w/repo"; mkdir -p "$w/repo"; : > "$w/claude-args"
run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
grep -q "Instructions of the repository" "$w/claude-args" && fail "no repository: nothing must be injected"
ok "CLAUDE.md and AGENTS.md are injected from the default branch (both engines); none from the PR branch, none without isolation or repository"

# The strip step of prepare removes agent configuration at any depth, and nothing else
python3 - "$repo_root/tekton/pipeline-pr-review-agent.yaml" > "$w/strip.sh" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
t = {x["name"]: x for x in d["spec"]["tasks"]}["prepare"]["taskSpec"]["steps"][0]["script"]
i = t.index("find /workspace/repo"); j = t.index("# Working directory of the agent")
print(t[i:j])
PY
sed -i "s#/workspace/repo#$w/tree#g" "$w/strip.sh"
mkdir -p "$w/tree/.git/hooks" "$w/tree/.claude/skills" "$w/tree/sub/deep/.opencode" "$w/tree/sub/.agents" "$w/tree/src"
touch "$w/tree/CLAUDE.md" "$w/tree/sub/AGENTS.md" "$w/tree/sub/deep/CLAUDE.md" "$w/tree/opencode.json" "$w/tree/sub/.mcp.json" "$w/tree/.windsurf"   "$w/tree/src/main.py" "$w/tree/.git/hooks/pre-commit" "$w/tree/README.md" "$w/tree/sub/claude.md.txt"
bash -euo pipefail "$w/strip.sh" || fail "strip script failed"
left="$(cd "$w/tree" && find . -mindepth 1 -not -path './.git/*' | sort | tr '\n' ' ')"
[ "$left" = "./.git ./README.md ./src ./src/main.py ./sub ./sub/claude.md.txt ./sub/deep " ] || fail "strip left: $left"
[ -f "$w/tree/.git/hooks/pre-commit" ] || fail ".git was touched"
ok "prepare strips agent configuration at any depth and keeps the rest"

# --- pipeline pr-review-agent: the trust boundary between its tasks ---
python3 - "$repo_root/tekton/pipeline-pr-review-agent.yaml" <<'PY' || fail "pipeline structure"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
tasks = {t["name"]: t for t in d["spec"]["tasks"]}
assert [t for t in tasks if t in ("prepare", "review", "publish")] == ["prepare", "review", "publish"], list(tasks)
assert tasks["review"]["runAfter"] == ["prepare", "load-factory-config"] and tasks["publish"]["runAfter"] == ["review", "load-factory-config"]
# every task is its own pod with its own steps; prepare is the only one with a clone step
for n in ("prepare", "review", "publish"):
    assert len(tasks[n]["taskSpec"]["steps"]) == 1, n
pp = {p["name"]: p["value"] for p in tasks["publish"]["params"]}
for k in ("head-sha", "skip"):
    assert pp[k] == f"$(tasks.prepare.results.{k})", (k, pp[k])
# the engine that really posted the review (it may differ from prepare's choice after a retry) comes from the review task
assert pp["engine"] == "$(tasks.review.results.engine)", pp["engine"]
rp = {p["name"]: p["value"] for p in tasks["review"]["params"]}
for k in ("skip", "engine"):
    assert rp[k] == f"$(tasks.prepare.results.{k})", (k, rp[k])
# the review gets only the load task's result (bundle checked by digest), nothing the pull request controls
assert rp["factory-config"] == "$(tasks.load-factory-config.results.factory-config)", rp
pub = tasks["publish"]["taskSpec"]["steps"][0]["script"]
for bad in ("/workspace/head-sha", "/workspace/skip", "/workspace/review-engine", "/workspace/pr.diff", "/workspace/ci-failures", "/workspace/repo"):
    assert bad not in pub, f"publish reads {bad}"
rev = tasks["review"]["taskSpec"]["steps"][0]
env = {e["name"]: e.get("value") for e in rev["env"]}
assert env["AGENT_NO_FALLBACK"] == "1" and env["AGENT_ENGINE_FIXED"] == "$(params.engine)"
assert not any(e["name"].startswith("GITHUB_APP") for e in rev["env"]), "the review step must not hold the App key"
assert env["AGENT_ISOLATED"] == "1"  # explicit in the review; it is also the default of agent-run.sh
spec_ws = {w["name"]: w for w in tasks["review"]["taskSpec"]["workspaces"]}
assert spec_ws["repo"]["readOnly"] is True and spec_ws["repo"]["mountPath"] == "/workspace/repo", "checkout must be read-only"
bind = {w["name"]: w for w in tasks["review"]["workspaces"]}
assert bind["repo"]["subPath"] == "repo"
assert "cd /workspace/review" in rev["script"] and "cd /workspace/repo" not in rev["script"], "agent cwd must be outside the repo"
prep = tasks["prepare"]["taskSpec"]["steps"][0]["script"]
assert "agent-labels" not in prep, "labels must not feed the engine"
assert ".head.sha" in prep and "^[0-9a-f]{40}$" in prep
print("ok: pipeline: prepare / review / publish are separate pods, publish takes head SHA, skip and engine from prepare")
PY
echo "all review-engine tests passed"

# A network/TLS error of the provider is a transient class (provider), so the run is resumed: mm#8519 review failed on EPROTO with class none (2026-12-19)
re="$(sed -n "s/^provider_re='\(.*\)'\$/\1/p" "$repo_root/agents/agent-config/agent-run.sh")"
for m in 'EPROTO: The TLS handshake failed' 'write EPIPE' 'ECONNABORTED' 'UND_ERR_SOCKET: other side closed'; do
  printf '%s\n' "$m" | grep -qiE "$re" || fail "provider_re does not match: $m"
done
ok "TLS and socket errors are the transient class provider"


# The namespaces the dispatcher reads pods of are split on spaces: a quote inside ${VAR:-"a b"} made one name "ai-factory arc-runners" (403 on every round, 2026-12-24)
nsline="$(grep -E '^[[:space:]]*_nss=' "$repo_root/tekton/deployment-run-dispatcher.yaml" | head -1 | sed 's/^[[:space:]]*//; s/[[:space:]]*#.*$//')"
[ -n "$nsline" ] || fail "the dispatcher has no _nss namespace list"
got="$(NAMESPACE=ai-factory bash -c "$nsline"'; for _ns in $_nss; do printf "[%s]" "$_ns"; done')"
[ "$got" = "[ai-factory][arc-runners]" ] || fail "pod namespaces should split into two, got $got"
ok "the pod namespaces of the free egress read split into ai-factory and arc-runners"
