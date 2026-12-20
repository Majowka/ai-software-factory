#!/usr/bin/env bash
# Test of the plan gate and the plan state machine (planning flow D2a):
#  1. the pod side (plan-spec.sh in agents/configmap-agent-config.yaml): PLAN_GATE / PLAN_GATE_REPOS, the effective size
#     (a person's size > the plan's own > triage, from the real loader's bundle), the decision (observe only logs, enforce
#     holds an L plan), the plan comment (marker, sha, comment id), the hold files;
#  2. record-run (summary: plan_comment_id, awaiting_go, plan_gate) and run_log_entry (result awaiting_go, no fail class);
#  3. reconcile: outcomes_tick writes the plan of the task (awaiting only for a gated plan, executed otherwise, a new plan
#     replaces the old one, an older run does not, a `go` run makes no plan), the mirror says it without a ping;
#  4. the two pipelines call the gate, and nothing else changed their plan step.
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

mkdir -p "$w/cfg"
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
for n in ("plan-spec.sh", "usage-footer.sh", "run-log.sh", "factory-config.env"):
    open(w + "/cfg/" + n, "w").write(open(root + "/agents/agent-config/" + n).read())
t = yaml.safe_load(open(root + "/tekton/task-record-run.yaml"))["spec"]["steps"][0]["script"]
open(w + "/record-run.sh", "w").write(t.replace("/workspace", w + "/ws").replace("$(results.summary.path)", w + "/result"))
PY
export AGENT_CONFIG_DIR="$w/cfg" PLAN_OUT="$w/ws/out" PLAN_SKIP_FILE="$w/ws/skip" REPO_FULL_NAME=o/r
export FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$w/bundle"
source "$w/cfg/plan-spec.sh"
source "$w/cfg/run-log.sh"

# ------------------------------------------------------------------------------------------------ 1. the pod side
cfg_with() { printf '%s\n' "$@" > "$w/cfg/factory-config.env"; }
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="o/r Other/Repo"'
[ "$(plan_gate_conf o/r)" = enforce ] && [ "$(plan_gate_conf O/R)" = enforce ] && [ "$(plan_gate_conf other/repo)" = enforce ] && [ "$(plan_gate_conf x/y)" = off ] \
  && ok "plan_gate_conf: PLAN_GATE_REPOS is a list of repositories (case-insensitive), off outside it" || bad "plan_gate_conf list"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="*"'; [ "$(plan_gate_conf any/thing)" = enforce ] && ok "plan_gate_conf: * = every repository" || bad "plan_gate_conf *"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS=""'; [ "$(plan_gate_conf o/r)" = off ] && ok "plan_gate_conf: empty PLAN_GATE_REPOS = none" || bad "plan_gate_conf empty"
cfg_with 'PLAN_GATE_REPOS="*"'; [ "$(plan_gate_conf o/r)" = observe ] && ok "plan_gate_conf: no PLAN_GATE line = observe (the default)" || bad "plan_gate_conf default"
cfg_with 'PLAN_GATE=banana' 'PLAN_GATE_REPOS="*"'; [ "$(plan_gate_conf o/r)" = off ] && ok "plan_gate_conf: an unknown mode = off (fail-closed to the old behaviour)" || bad "plan_gate_conf unknown"
cfg_with 'PLAN_GATE=off' 'PLAN_GATE_REPOS="*"'; [ "$(plan_gate_conf o/r)" = off ] && ok "plan_gate_conf: off" || bad "plan_gate_conf off"
python3 - "$repo_root" <<'PY' && ok "the shipped factory-config.env: PLAN_GATE=observe, PLAN_GATE_REPOS=\"*\" (collect data first)" || bad "the shipped factory-config.env has no PLAN_GATE / PLAN_GATE_REPOS"
import re, sys
t = open(sys.argv[1] + "/agents/agent-config/factory-config.env").read()
assert re.search(r'^PLAN_GATE=observe$', t, re.M) and re.search(r'^PLAN_GATE_REPOS="\*"$', t, re.M)
PY
# The same answer in reconcile (its own copy of the reader, the same file through its volume)
(
  source "$repo_root/agents/reconcile/plan-state.sh"
  for conf in 'PLAN_GATE=enforce|PLAN_GATE_REPOS="o/r"' 'PLAN_GATE=observe|PLAN_GATE_REPOS="*"' 'PLAN_GATE_REPOS="*"' 'PLAN_GATE=off|PLAN_GATE_REPOS="*"' 'PLAN_GATE=enforce|PLAN_GATE_REPOS=""' 'PLAN_GATE=x|PLAN_GATE_REPOS="*"'; do
    tr '|' '\n' <<<"$conf" > "$w/cfg/factory-config.env"
    for r in o/r x/y; do
      a="$(PLAN_GATE_ENV="$w/cfg/factory-config.env" plan_gate_conf "$r")"
      b="$( source "$w/cfg/plan-spec.sh"; plan_gate_conf "$r")"
      [ "$a" = "$b" ] || { echo "FAIL plan_gate_conf differs for [$conf] $r: reconcile $a, pod $b"; exit 1; }
    done
  done
) && ok "plan_gate_conf: reconcile and the pod read PLAN_GATE / PLAN_GATE_REPOS the same way" || fail=1

bundle() { # SIZE-LINE: a bundle with the `size` file written by the real loader; prints FACTORY_CONFIG
  python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$1" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
print("%s:%s:absent" % ("a" * 40, fc.write_bundle(sys.argv[2], {"status": "absent", "config": {}}, None, [], {"size": sys.argv[3] + "\n"} if sys.argv[3] else None)))
PY
}
new_run() { # plan.json size (empty: no plan.json) [plan text]
  rm -rf "$w/ws"; mkdir -p "$w/ws/out"; rm -f "$w/posted.md"
  printf '### Implementation plan\n\n- [ ] one\n- [ ] two\n\n\n' > "$PLAN_OUT/plan.md"
  if [ -n "$1" ]; then jq -cn --arg s "$1" '{size: $s, confidence: "high", approach: "do it", files: [], checks: []}' > "$PLAN_OUT/plan.json"; fi
  plan_json_check > /dev/null
}
gh() { # issue comment N --repo R --body-file F
  case "$1 $2" in
    "issue comment") cp "${@: -1}" "$w/posted.md"; echo "gh $*" >> "$w/gh.log"; echo "https://github.com/o/r/issues/${3}#issuecomment-${COMMENT_ID_NEXT:-4242}"; return "${GH_FAIL:-0}" ;;
  esac
}
export -f gh 2>/dev/null || true
export FACTORY_CONFIG="$(bundle "")"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="*"'

# the effective size: person > plan > triage
export FACTORY_CONFIG="$(bundle "m human")"; new_run L
[ "$(plan_effective_size)" = "m human" ] && ok "size: a person's size (@ai size m) wins over the plan's L" || bad "size human: $(plan_effective_size)"
export FACTORY_CONFIG="$(bundle "l triage")"; new_run M
[ "$(plan_effective_size)" = "m plan" ] && ok "size: the plan's own size wins over the triage's" || bad "size plan over triage: $(plan_effective_size)"
new_run ""
[ "$(plan_effective_size)" = "l triage" ] && ok "size: no plan.json -> the Lease's size (triage)" || bad "size lease: $(plan_effective_size)"
export FACTORY_CONFIG="$(bundle "")"; new_run L
[ "$(plan_effective_size)" = "l plan" ] && ok "size: no size in the Lease -> plan.json's L" || bad "size plan only: $(plan_effective_size)"
new_run ""; [ -z "$(plan_effective_size)" ] && ok "size: nothing known -> no size (never held)" || bad "size none"
export FACTORY_CONFIG="$(bundle "l human")"; new_run L; echo x >> "$FACTORY_BUNDLE_DIR/size"
[ "$(plan_effective_size)" = "l plan" ] && ok "size: a bundle that changed since it was loaded counts as no size" || bad "size changed bundle: $(plan_effective_size)"
unset FACTORY_CONFIG; new_run L; [ "$(plan_effective_size)" = "l plan" ] && ok "size: no FACTORY_CONFIG -> plan.json only" || bad "size no config"
export FACTORY_CONFIG="$(bundle "")"

# the decision
new_run L; out="$(plan_gate_check o/r)"; rc=$?
[ "$rc" = 0 ] && grep -q "plan gate (enforce)" <<<"$out" && [ "$(jq -c . "$PLAN_OUT/plan-gate.json")" = '{"mode":"enforce","size":"l","hold":true}' ] \
  && ok "gate enforce: an L plan is held (exit 0), plan-gate.json says so" || bad "gate enforce L: rc=$rc $out"
new_run M; out="$(plan_gate_check o/r)"; rc=$?
[ "$rc" = 1 ] && [ "$(jq -c . "$PLAN_OUT/plan-gate.json")" = '{"mode":"enforce","size":"m","hold":false}' ] && ok "gate enforce: an M plan goes on" || bad "gate enforce M: rc=$rc $out"
new_run S; plan_gate_check o/r > /dev/null; [ $? = 1 ] && ok "gate enforce: an S plan goes on" || bad "gate S"
cfg_with 'PLAN_GATE=observe' 'PLAN_GATE_REPOS="*"'
new_run L; out="$(plan_gate_check o/r)"; rc=$?
[ "$rc" = 1 ] && grep -q "plan gate (observe): would hold" <<<"$out" && [ "$(jq -c . "$PLAN_OUT/plan-gate.json")" = '{"mode":"observe","size":"l","hold":true}' ] \
  && ok "gate observe: only logs 'would hold', the run goes on (exit 1)" || bad "gate observe: rc=$rc $out"
cfg_with 'PLAN_GATE=off' 'PLAN_GATE_REPOS="*"'
new_run L; plan_gate_check o/r > /dev/null; [ $? = 1 ] && [ ! -e "$PLAN_OUT/plan-gate.json" ] && ok "gate off: nothing held, nothing written" || bad "gate off"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="x/y"'
new_run L; plan_gate_check o/r > /dev/null; [ $? = 1 ] && [ ! -e "$PLAN_OUT/plan-gate.json" ] && ok "gate enforce outside PLAN_GATE_REPOS: not held" || bad "gate repos"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="*"'
new_run L; rm "$PLAN_OUT/plan.md"; plan_gate_check o/r > /dev/null; [ $? = 1 ] && ok "gate: no plan (questions) -> nothing to hold" || bad "gate no plan"
new_run L; echo "l triage" > /dev/null
printf '%s' '{"size":"XL"}' > "$PLAN_OUT/plan.json"; plan_json_check > /dev/null; plan_gate_check o/r > /dev/null
[ $? = 1 ] && ok "gate: an invalid plan.json says nothing about the size (no hold)" || bad "gate invalid plan.json"
# a person's L without a plan file: held in enforce (nothing to approve), only logged in observe, nothing for other sizes
export FACTORY_CONFIG="$(bundle "l human")"; new_run L; rm "$PLAN_OUT/plan.md" "$PLAN_OUT/plan.json"; plan_json_check > /dev/null; out="$(plan_gate_check o/r)"; rc=$?
[ "$rc" = 0 ] && grep -q 'no plan to approve' <<<"$out" && [ "$(jq -c . "$PLAN_OUT/plan-gate.json")" = '{"mode":"enforce","size":"l","hold":true}' ] \
  && ok "gate enforce: a person's L (@ai size l) without plan.md is held, not silently implemented" || bad "gate human L no plan: rc=$rc $out"
rm -f "$PLAN_SKIP_FILE"; plan_gate_hold
[ -e "$PLAN_SKIP_FILE" ] && [ ! -e "$PLAN_OUT/awaiting-go" ] && [ "$(cat "$PLAN_OUT/needs-human")" = "plan nieopublikowany" ] \
  && ok "hold without plan.md: 'plan nieopublikowany', skip, no awaiting_go (nothing to approve)" || bad "hold no plan file"
export FACTORY_CONFIG="$(bundle "m human")"; new_run L; rm "$PLAN_OUT/plan.md"; plan_gate_check o/r > /dev/null; [ $? = 1 ] && ok "gate: a person's M without plan.md goes on as before" || bad "human M no plan"
export FACTORY_CONFIG="$(bundle "l triage")"; new_run L; rm "$PLAN_OUT/plan.md"; plan_gate_check o/r > /dev/null; [ $? = 1 ] && ok "gate: an L from triage (not a person) without plan.md goes on as before" || bad "triage L no plan"
export FACTORY_CONFIG="$(bundle "l human")"; cfg_with 'PLAN_GATE=observe' 'PLAN_GATE_REPOS="*"'; new_run L; rm "$PLAN_OUT/plan.md"; out="$(plan_gate_check o/r)"; rc=$?
[ "$rc" = 1 ] && grep -q 'would hold' <<<"$out" && ok "gate observe: a person's L without plan.md only logs 'would hold'" || bad "observe human L no plan: $rc $out"
cfg_with 'PLAN_GATE=enforce' 'PLAN_GATE_REPOS="*"'; export FACTORY_CONFIG="$(bundle "")"

# the plan comment: marker, sha, comment id
new_run L; : > "$w/gh.log"; COMMENT_ID_NEXT=987654321 plan_post 5 1; rc=$?
sha_file="$(cat "$PLAN_OUT/plan-sha")"
[ "$rc" = 0 ] && [ "$(cat "$PLAN_OUT/plan-comment-id")" = 987654321 ] && [ "${#sha_file}" = 16 ] && [ "$sha_file" = "$(sha256sum "$PLAN_OUT/plan.md" | cut -c1-16)" ] \
  && ok "plan_post: comment id and sha (16 hex of plan.md) written" || bad "plan_post: rc=$rc $(ls "$PLAN_OUT")"
[ "$(grep -c -F -- "$PLAN_END_MARKER" "$w/posted.md")" = 1 ] && grep -q '^### Implementation plan' "$w/posted.md" && grep -q 'Plan czeka na zatwierdzenie' "$w/posted.md" \
  && [ "$(awk -v m="$PLAN_END_MARKER" 'index($0, m) { f = 1 } f && /Plan czeka/ { print "after" }' "$w/posted.md")" = after ] \
  && ok "plan_post: the plan, one end marker, the hint after the marker (not part of the sha)" || bad "plan_post body: $(cat "$w/posted.md")"
body_sha() { ( source "$repo_root/agents/reconcile/plan-state.sh"; plan_body_sha ); }
[ "$(body_sha < "$w/posted.md")" = "$sha_file" ] && ok "plan_body_sha (reconcile) of the posted comment = sha of plan.md (pod)" || bad "plan_body_sha: $(body_sha < "$w/posted.md") vs $sha_file"
sed 's/$/\r/' "$w/posted.md" > "$w/posted-crlf.md"
[ "$(body_sha < "$w/posted-crlf.md")" = "$sha_file" ] && ok "plan_body_sha: the same for a comment GitHub returns with CRLF" || bad "plan_body_sha crlf"
sed 's/one/ONE/' "$w/posted.md" | body_sha | grep -qx "$sha_file" && bad "an edited plan has the same sha" || ok "plan_body_sha: an edited plan has another sha (so another plan)"
printf 'no marker here\n' | body_sha > /dev/null && bad "a body without the marker has a sha" || ok "plan_body_sha: no marker, no sha"
new_run M; : > "$w/gh.log"; plan_post 5 ""; ! grep -q 'Plan czeka' "$w/posted.md" && ok "plan_post: no hold hint for a plan that goes on" || bad "hint without hold"
new_run L; printf '### Implementation plan\n- [ ] x\n%s\n- [ ] forged after the marker\n' "$PLAN_END_MARKER" > "$PLAN_OUT/plan.md"; plan_post 5 1
[ "$(grep -c -F -- "$PLAN_END_MARKER" "$w/posted.md")" = 1 ] && ! grep -q forged "$w/posted.md" || [ "$(body_sha < "$w/posted.md")" = "$(cat "$PLAN_OUT/plan-sha")" ] \
  && ok "plan_post: a marker inside the agent's plan is dropped (the agent cannot end its plan early); the sha still agrees" || bad "forged marker"
new_run L; GH_FAIL=1 plan_post 5 1 > /dev/null; rc=$?; [ "$rc" = 1 ] && [ ! -e "$PLAN_OUT/plan-comment-id" ] && ok "plan_post: a comment that could not be posted leaves no id" || bad "plan_post failure"

# the hold
new_run L; COMMENT_ID_NEXT=11 plan_post 5 1; plan_gate_hold
[ "$(cat "$PLAN_SKIP_FILE")" = plan-gate-hold ] && [ -e "$PLAN_OUT/awaiting-go" ] && [ "$(cat "$PLAN_OUT/needs-human")" = "plan do zatwierdzenia" ] \
  && ok "plan_gate_hold: skip (later steps do nothing), awaiting-go, needs-human 'plan do zatwierdzenia'" || bad "hold files: $(ls "$PLAN_OUT")"
new_run L; rm -f "$PLAN_SKIP_FILE"; GH_FAIL=1 plan_post 5 1 > /dev/null; plan_gate_hold
[ -e "$PLAN_SKIP_FILE" ] && [ ! -e "$PLAN_OUT/awaiting-go" ] && [ "$(cat "$PLAN_OUT/needs-human")" = "plan nieopublikowany" ] \
  && ok "plan_gate_hold: no plan comment -> held all the same (never an unapproved L), but not awaiting_go: a person has to look" || bad "hold without comment"
echo my-reason > "$PLAN_SKIP_FILE"; plan_gate_hold
[ "$(cat "$PLAN_SKIP_FILE")" = my-reason ] && ok "plan_gate_hold keeps a skip reason that is already there" || bad "skip reason overwritten"

# ------------------------------------------------------------------------------------------------ 2. record-run, run log
run_record() { rm -f "$w/result"; bash "$w/record-run.sh" > /dev/null 2>&1; cat "$w/result"; }
new_run L; COMMENT_ID_NEXT=777 plan_post 5 1; plan_gate_check o/r >/dev/null; plan_gate_hold
sum="$(run_record)"
[ "$(jq -c '[.awaiting_go, .plan_comment_id, .needs_human, .skipped, .plan_gate, (.plan_sha | length)]' <<<"$sum")" = '[true,"777","plan do zatwierdzenia",true,{"mode":"enforce","size":"l","hold":true},16]' ] \
  && ok "record-run: awaiting_go, plan_comment_id, needs_human and plan_gate in the summary" || bad "summary: $sum"
new_run M; COMMENT_ID_NEXT=778 plan_post 5 ""; plan_gate_check o/r >/dev/null; sum="$(run_record)"
[ "$(jq -c '[.awaiting_go // false, .plan_comment_id, .plan_gate]' <<<"$sum")" = '[false,"778",{"mode":"enforce","size":"m","hold":false}]' ] \
  && ok "record-run: an M plan has the comment id and no awaiting_go (it is executed, not awaiting)" || bad "summary M: $sum"
new_run L; COMMENT_ID_NEXT=779 plan_post 5 1; echo 1 > "$PLAN_OUT/awaiting-go"; echo 0123456789abcdef > "$PLAN_OUT/plan-sha"; sum="$(run_record)"
[ "$(jq -r '.awaiting_go // false' <<<"$sum")" = false ] && [ "$(jq -r '.plan_comment_id // "none"' <<<"$sum")" = none ] \
  && ok "record-run: a plan-sha that is not the sha of plan.md (changed after the post) gives no comment id, no awaiting_go" || bad "summary tampered sha: $sum"
new_run L; echo 1 > "$PLAN_OUT/awaiting-go"; sum="$(run_record)"
[ "$(jq -r '.awaiting_go // false' <<<"$sum")" = false ] && ok "record-run: awaiting-go without a posted plan comment is not awaiting_go" || bad "summary no comment: $sum"
new_run L; COMMENT_ID_NEXT=779 plan_post 5 1; printf '%s' '{"mode":"banana","size":"xl","hold":"yes"}' > "$PLAN_OUT/plan-gate.json"
[ "$(run_record | jq -c 'has("plan_gate")')" = false ] && ok "record-run: plan_gate outside the closed set is dropped" || bad "plan_gate closed set"
printf '%s' '{"mode":"observe","size":"xl","hold":"yes"}' > "$PLAN_OUT/plan-gate.json"
[ "$(run_record | jq -c '.plan_gate')" = '{"mode":"observe","size":null,"hold":false}' ] && ok "record-run: plan_gate values are reduced to enums" || bad "plan_gate reduce"

rl_entry() { # summary json, pipeline-run condition status
  jq -n --arg s "$1" '{items: [{metadata: {name: "t2", labels: {"tekton.dev/pipelineTask": "record-run"}},
    status: {conditions: [{status: "True", reason: "Succeeded"}], results: [{name: "summary", type: "string", value: $s}]}}]}' > "$w/tr.json"
  jq -n --arg st "${2:-True}" '{metadata: {name: "issue-agent-run-abc", uid: "u-1", creationTimestamp: "2026-11-28T20:00:00Z"},
    spec: {pipelineRef: {name: "issue-agent"}, params: [{name: "repo-full-name", value: "o/r"}, {name: "issue", value: "12"}, {name: "issue-author", value: "someone"}]},
    status: {startTime: "2026-11-28T20:05:00Z", completionTime: "2026-11-28T20:35:10Z", conditions: [{status: $st, reason: "Succeeded"}]}}' > "$w/pr.json"
  run_log_entry "$w/pr.json" "$w/tr.json"
}
e="$(rl_entry "$sum")"
new_run L; COMMENT_ID_NEXT=777 plan_post 5 1; plan_gate_check o/r >/dev/null; plan_gate_hold; sum="$(run_record)"; e="$(rl_entry "$sum")"
[ "$(jq -c '[.result, (.fail // "none"), .plan_gate]' <<<"$e")" = '["awaiting_go","none",{"mode":"enforce","size":"l","hold":true}]' ] \
  && ok "run log: result awaiting_go, no fail class (needs_human 'plan do zatwierdzenia' is not a hold), plan_gate in the entry" || bad "run log awaiting: $e"
e="$(rl_entry '{"agents":[],"needs_human":"CI"}')"
[ "$(jq -c '[.result, .fail.cls]' <<<"$e")" = '["succeeded","ci"]' ] && ok "run log: other needs_human reasons keep their class" || bad "run log ci: $e"
e="$(rl_entry '{"agents":[],"needs_human":"plan nieopublikowany","skipped":true}')"
[ "$(jq -c '[.result, .fail.cls]' <<<"$e")" = '["skipped","hold"]' ] && ok "run log: a held plan without a comment (not awaiting_go) is a hold: a person has to look" || bad "run log hold: $e"
e="$(rl_entry '{"agents":[],"skipped":true,"awaiting_go":true,"needs_human":"x"}' False)"
[ "$(jq -r .result <<<"$e")" = failed ] && ok "run log: awaiting_go does not hide a failed pipeline" || bad "run log failed: $e"
e="$(rl_entry '{"agents":[],"plan_gate":{"mode":"enforce","size":"l","hold":true,"free":"text"}}')"
[ "$(jq -c '.plan_gate' <<<"$e")" = '{"mode":"enforce","size":"l","hold":true}' ] && [ "$(rl_entry '{"agents":[],"plan_gate":"x"}' | jq 'has("plan_gate")')" = false ] \
  && ok "run log: plan_gate reduced to the closed set, a malformed one dropped" || bad "run log plan_gate"

# ------------------------------------------------------------------------------------------------ 3. reconcile
export STATE_DIR="$w/state" CLOSED_FILE="$w/closed-tasks.txt" OK_FILE="$w/reconcile-ok" TASK_OF_FILE="$w/task-of.txt" RECONCILE_LIB=1 NAMESPACE=ai-factory
export MODE_DIR="$w/mode" BUDGET_FILE="$w/budget.log"; mkdir -p "$MODE_DIR" "$w/o"; : > "$BUDGET_FILE"; : > "$TASK_OF_FILE"
source "$repo_root/agents/reconcile/reconcile.sh"
set +e
export PLAN_GATE_ENV="$w/cfg/factory-config.env"
mkdir -p "$w/runs"
summary_of() { echo "$2" > "$w/runs/$1.json"; }
kapi() { # METHOD PATH OUT [args]
  local a="${2##*/}" body=""
  case "$1 $2" in
    "GET "*taskruns*) n="${2##*pipelineRun%3D}"
      if [ -f "$w/runs/$n.json" ]; then jq -n --slurpfile s "$w/runs/$n.json" '{items: [{metadata: {labels: {"tekton.dev/pipelineTask": "record-run"}},
        status: {results: [{name: "summary", value: ($s[0] | tojson)}]}}]}' > "$3"; else echo '{"items":[]}' > "$3"; fi; echo 200 ;;
    "GET "*/leases/*) [ -f "$w/o/$a.json" ] || { echo '{}' > "$3"; echo 404; return; }; cp "$w/o/$a.json" "$3"; echo 200 ;;
    "POST "*/leases) body="${*: -1}"; body="${body#@}"; a="$(jq -r .metadata.name "$body")"; jq '.metadata.resourceVersion = "1"' "$body" > "$w/o/$a.json"; echo '{}' > "$3"; echo 201 ;;
    "PUT "*/leases/*) body="${*: -1}"; body="${body#@}"; cp "$body" "$w/o/$a.json"; echo '{}' > "$3"; echo 200 ;;
    "PATCH "*) echo '{}' > "$3"; echo 200 ;;
  esac
}
api() { kapi "$@"; }
lease() { jq -r --arg a "ai-factory/$2" '.metadata.annotations[$a] // ""' "$w/o/$(task_lease_name "$1").json" 2>/dev/null; }
unrec() { jq -cn --arg n "$1" --arg d "$2" --arg k "${3:-o/r#80}" --arg st "${4:-succeeded}" '{name: $n, done: $d, pipeline: "issue-agent", key: $k, status: $st}'; }
tick() { OUTCOMES_PER_TICK=20 outcomes_tick > "$w/tick.out" 2>&1; }
SHA1=aaaaaaaaaaaaaaaa; SHA2=bbbbbbbbbbbbbbbb; SHA3=cccccccccccccccc
summary_of issue-agent-r1 "{\"agents\":[],\"skipped\":true,\"awaiting_go\":true,\"needs_human\":\"plan do zatwierdzenia\",\"plan_sha\":\"$SHA1\",\"plan_comment_id\":\"1001\",\"plan_gate\":{\"mode\":\"enforce\",\"size\":\"l\",\"hold\":true}}"
unrec issue-agent-r1 2026-11-30T10:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -c '[.state, .sha, .comment_id, .returns, .gate_mode, .run, .at]')" = '["awaiting","aaaaaaaaaaaaaaaa",1001,0,"enforce","issue-agent-r1","2026-11-30T10:00:00Z"]' ] \
  && ok "outcomes: a run that stopped at the gate (awaiting_go) writes the plan as awaiting {sha, comment_id, at, returns 0, gate_mode, run}" || bad "plan awaiting: $(lease o/r#80 plan) $(cat "$w/tick.out")"
[ "$(lease o/r#80 outcome | jq -c '[.awaiting_go, .quiet, .needs_human, .status]')" = '[true,true,"plan do zatwierdzenia","succeeded"]' ] \
  && ok "outcomes: the outcome says awaiting_go and quiet (not a failure, no ping)" || bad "outcome awaiting: $(lease o/r#80 outcome)"
# a plan that went on (S/M, gate off or observe): executed, never awaiting
summary_of issue-comment-agent-r2 "{\"agents\":[],\"plan_sha\":\"$SHA2\",\"plan_comment_id\":\"1002\",\"pr_url\":\"https://github.com/o/r/pull/9\",\"plan_gate\":{\"mode\":\"observe\",\"size\":\"l\",\"hold\":true}}"
unrec issue-comment-agent-r2 2026-11-30T11:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -c '[.state, .sha, .comment_id, .returns, .gate_mode]')" = '["executed","bbbbbbbbbbbbbbbb",1002,0,"observe"]' ] \
  && ok "outcomes: a plan executed without the gate (observe: 'would hold' only) is executed, not awaiting; the new plan replaced the old one (P3, P8)" || bad "plan executed: $(lease o/r#80 plan)"
[ "$(lease o/r#80 outcome | jq -c 'has("awaiting_go")')" = false ] && ok "outcomes: a normal run's outcome has no awaiting_go" || bad "outcome normal"
# only a gated plan is awaiting: a run with plan_sha and comment id but without awaiting_go, even with hold true, is executed
summary_of issue-comment-agent-r3 "{\"agents\":[],\"plan_sha\":\"$SHA3\",\"plan_comment_id\":\"1003\",\"plan_gate\":{\"mode\":\"enforce\",\"size\":\"l\",\"hold\":true}}"
unrec issue-comment-agent-r3 2026-11-30T12:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -r .state)" = executed ] && ok "outcomes: awaiting comes only from the result awaiting_go, not from the size or the gate's own flag" || bad "awaiting from hold flag: $(lease o/r#80 plan)"
# an older run (ended before the plan the Lease has) changes nothing
summary_of issue-agent-r4 "{\"agents\":[],\"skipped\":true,\"awaiting_go\":true,\"plan_sha\":\"$SHA1\",\"plan_comment_id\":\"1001\"}"
unrec issue-agent-r4 2026-11-30T09:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -r '"\(.state) \(.sha)"')" = "executed cccccccccccccccc" ] && ok "outcomes: a run that ended before the plan in the Lease does not bring the old plan back as awaiting" || bad "older run: $(lease o/r#80 plan)"
# a new awaiting plan after an executed one, the counter starts again
summary_of issue-agent-r5 "{\"agents\":[],\"skipped\":true,\"awaiting_go\":true,\"needs_human\":\"plan do zatwierdzenia\",\"plan_sha\":\"$SHA1\",\"plan_comment_id\":\"1005\"}"
tl_write o/r#80 '(.metadata.annotations["ai-factory/plan"] | fromjson | .returns = 2 | tojson) as $p | .metadata.annotations["ai-factory/plan"] = $p'
unrec issue-agent-r5 2026-11-30T13:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -c '[.state, .comment_id, .returns]')" = '["awaiting",1005,0]' ] && ok "outcomes: a new plan resets the returns counter and replaces the old plan (P8)" || bad "new plan: $(lease o/r#80 plan)"
# no plan comment (a pull request plan, questions only, a run without a plan): the plan of the task is not touched
summary_of pr-comment-agent-r6 "{\"agents\":[],\"plan_sha\":\"$SHA2\"}"; summary_of issue-agent-r7 '{"agents":[],"questions":true}'
{ unrec pr-comment-agent-r6 2026-11-30T14:00:00Z; unrec issue-agent-r7 2026-11-30T14:01:00Z; } > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -r '"\(.state) \(.comment_id)"')" = "awaiting 1005" ] && ok "outcomes: a run without a plan comment (pull request plan, questions) leaves the plan as it is" || bad "no plan comment: $(lease o/r#80 plan)"
# a go run makes no plan
summary_of issue-go-5000-aaaaaaa "{\"agents\":[],\"plan_sha\":\"$SHA1\",\"plan_comment_id\":\"1005\",\"pr_url\":\"https://github.com/o/r/pull/10\"}"
unrec issue-go-5000-aaaaaaa 2026-11-30T15:00:00Z > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#80 plan | jq -r '"\(.state) \(.run)"')" = "awaiting issue-agent-r5" ] && ok "outcomes: a go run executes a plan, it does not make one (the plan fact is not taken from it)" || bad "go run plan: $(lease o/r#80 plan)"
# an unrelated task and a failing Lease write
summary_of issue-agent-r8 "{\"agents\":[],\"plan_sha\":\"$SHA2\",\"plan_comment_id\":\"1008\"}"
unrec issue-agent-r8 2026-11-30T16:00:00Z o/r#81 > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#81 plan | jq -r .state)" = executed ] && [ "$(lease o/r#80 plan | jq -r .comment_id)" = 1005 ] && ok "outcomes: the plan is per task" || bad "per task"
# the state pattern keeps the Lease with the plan
grep -q 'size|plan|history|cmd-pending' "$repo_root/agents/reconcile/task-lease.sh" && ok "task-lease.sh: plan, size, history and cmd-pending count as task state" || bad "task-lease state pattern"
# a run held without a plan comment: the plan that waited before it is stale (P8: no approvable plan without a newer one)
summary_of issue-agent-r30 '{"agents":[],"skipped":true,"needs_human":"plan nieopublikowany","plan_gate":{"mode":"enforce","size":"l","hold":true}}'
tl_write o/r#85 '.metadata.annotations["ai-factory/plan"] = $p' --arg p '{"sha":"aaaaaaaaaaaaaaaa","comment_id":3001,"at":"2026-11-30T10:00:00Z","state":"awaiting","returns":0,"gate_mode":"enforce","run":"issue-agent-r1"}' > /dev/null
unrec issue-agent-r30 2026-11-30T18:00:00Z o/r#85 > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#85 plan | jq -r .state)" = stale ] && [ "$(lease o/r#85 outcome | jq -r .needs_human)" = "plan nieopublikowany" ] \
  && ok "outcomes: an enforce hold without a plan comment makes the earlier awaiting plan stale (it cannot be approved any more)" || bad "hold stales: $(lease o/r#85 plan) $(cat "$w/tick.out")"
tl_write o/r#85 '.metadata.annotations["ai-factory/plan"] = $p' --arg p '{"sha":"bbbbbbbbbbbbbbbb","comment_id":3002,"at":"2026-11-30T19:00:00Z","state":"awaiting","returns":0,"gate_mode":"enforce","run":"issue-agent-r2"}' > /dev/null
unrec issue-agent-r30 2026-11-30T18:00:00Z o/r#85 > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#85 plan | jq -r .state)" = awaiting ] && ok "outcomes: a hold that ended before the plan in the Lease does not stale it" || bad "old hold"
summary_of issue-agent-r31 '{"agents":[],"plan_gate":{"mode":"observe","size":"l","hold":true}}'
unrec issue-agent-r31 2026-11-30T20:00:00Z o/r#85 > "$STATE_DIR/unreconciled.jsonl"; tick
[ "$(lease o/r#85 plan | jq -r .state)" = awaiting ] && ok "outcomes: an observe 'would hold' touches no plan" || bad "observe stales"

# the mirror
mwant() { mirror_want "$(jq -cn "$1")" | tr '\t' '|'; }
now=$(date +%s)
[ "$(mwant "{issue: {state: \"open\", is_pr: false}, pr: null, active: false, pending: false, now: $now, outcome: {status: \"succeeded\", skipped: true, awaiting_go: true, quiet: true, needs_human: \"plan do zatwierdzenia\"}}" )" = 'ai:needs-human|plan do zatwierdzenia' ] \
  && ok "mirror_want: an awaiting plan is ai:needs-human with the reason 'plan do zatwierdzenia'" || bad "mirror_want awaiting"
[ "$(mwant "{issue: {state: \"open\", is_pr: false}, pr: null, active: false, pending: false, now: $now, outcome: {status: \"failed\", quiet: true, awaiting_go: true, needs_human: \"plan do zatwierdzenia\"}}")" = 'ai:needs-human|plan do zatwierdzenia' ] \
  && ok "mirror_want: a failed go run that returned the plan to awaiting shows the plan, not 'błąd'" || bad "mirror_want quiet failed"
[ "$(mwant "{issue: {state: \"open\", is_pr: false}, pr: null, active: false, pending: false, now: $now, outcome: {status: \"failed\", needs_human: \"plan do zatwierdzenia\"}}")" = 'ai:needs-human|błąd' ] \
  && ok "mirror_want: without quiet a failure stays 'błąd' (the quiet flag comes from reconcile only)" || bad "mirror_want not quiet"
[ "$(mwant "{issue: {state: \"open\", is_pr: false}, pr: null, active: true, pending: false, now: $now, outcome: {quiet: true, needs_human: \"plan do zatwierdzenia\"}}")" = 'ai:working|' ] \
  && ok "mirror_want: a working run wins over the waiting plan" || bad "mirror_want working"
: > "$w/gh.log"; : > "$BUDGET_FILE"; rm -f "$BACKOFF_FILE"; NEEDS_HUMAN_ASSIGNEE=kamcio2603
gapi_post() { printf 'post %s %s\n' "$1" "$2" >> "$w/gh.log"; echo 201; }
gapi_get() { echo '[]' > "$3"; : > "$4"; echo 200; }
echo '{"assignees":[]}' > "$w/i.json"
mirror_needs_human o/r#80 "plan do zatwierdzenia" "$w/i.json"
grep -q 'post repos/o/r/issues/80/comments .*<!-- ai-factory:needs-human [0-9]* -->' "$w/gh.log" && grep -q '@ai go' "$w/gh.log" && ! grep -q '@kamcio2603' "$w/gh.log" && ! grep -q assignees "$w/gh.log" \
  && ok "mirror_needs_human: 'plan do zatwierdzenia' has its own text, no @who and no assignment" || bad "mirror text: $(cat "$w/gh.log")"
: > "$w/gh.log"; mirror_needs_human o/r#80 "plan wymaga nowego planowania" "$w/i.json"
grep -q 'nowego planowania' "$w/gh.log" && ! grep -q '@kamcio2603' "$w/gh.log" && ! grep -q assignees "$w/gh.log" && ok "mirror_needs_human: 'plan wymaga nowego planowania' also without a ping" || bad "mirror text 2: $(cat "$w/gh.log")"
: > "$w/gh.log"; mirror_needs_human o/r#80 "błąd: quota" "$w/i.json"
grep -q '@kamcio2603 Zadanie potrzebuje człowieka' "$w/gh.log" && grep -q assignees "$w/gh.log" && ok "mirror_needs_human: other reasons still ping and assign" || bad "mirror other reasons"

# ------------------------------------------------------------------------------------------------ 4. the pipelines
python3 - "$repo_root" <<'PY' || fail=1
import sys, yaml
root, bad = sys.argv[1], 0
for name in ("issue-agent", "issue-comment-agent"):
    p = yaml.safe_load(open(f"{root}/tekton/pipeline-{name}.yaml"))
    task = next(t for t in p["spec"]["tasks"] if t.get("taskSpec") and any(s["name"] == "plan" for s in t["taskSpec"]["steps"]))
    plan = next(s for s in task["taskSpec"]["steps"] if s["name"] == "plan")["script"]
    agent = next(s for s in task["taskSpec"]["steps"] if s["name"] == "agent")["script"]
    ok = ('plan_gate_check "$REPO_FULL_NAME"' in plan and 'plan_post "$ISSUE_NUMBER" "$PLAN_HOLD"' in plan and "plan_gate_hold" in plan
          and plan.index("plan_json_check") < plan.index("plan_gate_check") < plan.index("plan_post_questions") < plan.index('plan_post "$ISSUE_NUMBER"')
          and "gh issue comment" not in plan and "/workspace/skip" in agent)
    print(("ok   " if ok else "FAIL ") + f"{name}: the plan step checks plan.json, then the gate, then posts through plan_post; the agent step stops on /workspace/skip")
    bad += 0 if ok else 1
sys.exit(1 if bad else 0)
PY

[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
