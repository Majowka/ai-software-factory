#!/usr/bin/env bash
# B1 (observe only): plan_json_check and plan_pr_approach (plan-spec.sh in agents/configmap-agent-config.yaml) and the
# plan fields of the record-run summary (tekton/task-record-run.yaml): plan_json ok|invalid|absent, size, confidence,
# approach, plan_sha, plan_engine, the 3000 B limit, and that nothing but record-run's summary carries `approach`.
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml, re
root, w = sys.argv[1], sys.argv[2]
open(w + "/plan-spec.sh", "w").write(open(root + "/agents/agent-config/plan-spec.sh").read())
t = yaml.safe_load(open(root + "/tekton/task-record-run.yaml"))["spec"]["steps"][0]["script"]
open(w + "/record-run.sh", "w").write(t.replace("/workspace", w + "/ws").replace("$(results.summary.path)", w + "/result"))
PY
source "$w/plan-spec.sh"
export PLAN_OUT="$w/ws/out"
export AUTHOR="${AUTHOR:-}" BOT_LOGIN="${BOT_LOGIN:-}"  # env of the record-run step in Tekton

new_run() { rm -rf "$w/ws"; mkdir -p "$w/ws/out"; rm -f "$w/result"; printf '### Implementation plan\n\n- [ ] Retry with backoff in `client.py`\n- [ ] Add a test\n' > "$PLAN_OUT/plan.md"; }
good='{"size":"M","confidence":"high","approach":"Retry the call with backoff instead of sleeping.","files":["src/client.py","tests/test_client.py"],"checks":["pytest tests/test_client.py"],"extra":"dropped"}'
check_json() { # <name> <json> <expected status or "none">
  new_run; printf '%s' "$2" > "$PLAN_OUT/plan.json"
  plan_json_check >/dev/null
  got="$(cat "$PLAN_OUT/plan-json-status" 2>/dev/null || echo none)"
  if [ "$got" = "$3" ]; then ok "plan.json $1 -> $3"; else fail "plan.json $1: expected $3, got $got"; fi
  if [ "$3" = invalid ] && [ -e "$PLAN_OUT/plan.json" ]; then fail "invalid plan.json is still there ($1)"; fi
}
check_json good "$good" ok
[ "$(jq -c 'keys' "$PLAN_OUT/plan.json")" = '["approach","checks","confidence","files","size"]' ] && ok "valid file rewritten to the known keys" || fail "keys not normalized"
check_json "no files and checks" '{"size":"S","confidence":"low","approach":"x"}' ok
check_json "size XL" "$(jq -c '.size="XL"' <<<"$good")" invalid
check_json "size lowercase" "$(jq -c '.size="m"' <<<"$good")" invalid
check_json "confidence medium" "$(jq -c '.confidence="medium"' <<<"$good")" invalid
check_json "approach 201 chars" "$(jq -c --arg a "$(printf 'a%.0s' $(seq 201))" '.approach=$a' <<<"$good")" invalid
check_json "approach 200 chars" "$(jq -c --arg a "$(printf 'a%.0s' $(seq 200))" '.approach=$a' <<<"$good")" ok
check_json "approach with newline" "$(jq -c '.approach="one\ntwo"' <<<"$good")" invalid
check_json "approach with backtick" "$(jq -c '.approach="run `rm`"' <<<"$good")" invalid
check_json "approach missing" "$(jq -c 'del(.approach)' <<<"$good")" invalid
check_json "absolute path" "$(jq -c '.files=["/etc/passwd"]' <<<"$good")" invalid
check_json "dotdot path" "$(jq -c '.files=["a/../../b"]' <<<"$good")" invalid
check_json "dotdot prefix" "$(jq -c '.files=["../b"]' <<<"$good")" invalid
check_json "dots in a name are fine" "$(jq -c '.files=["a..b/c.py"]' <<<"$good")" ok
check_json "11 checks" "$(jq -c '.checks=[range(11)|tostring]' <<<"$good")" invalid
check_json "check of 300 chars is cut" "$(jq -c --arg c "$(printf 'a%.0s' $(seq 300))" '.checks=[$c, "run `x`\ny"]' <<<"$good")" ok
[ "$(jq -c '[.size, (.checks[0]|length), .checks[1]]' "$PLAN_OUT/plan.json" | tr -d '\r')" = '["M",200,"run  x  y"]' ] && ok "long check cut, size kept" || fail "long check: $(cat "$PLAN_OUT/plan.json")"
check_json "10 checks" "$(jq -c '.checks=[range(10)|tostring]' <<<"$good")" ok
check_json "files not an array" "$(jq -c '.files="a"' <<<"$good")" invalid
check_json "not JSON" 'size: M' invalid
check_json "array" '[1]' invalid
new_run; plan_json_check >/dev/null; [ ! -e "$PLAN_OUT/plan-json-status" ] && ok "no plan.json -> no status (absent)" || fail "status without a file"
new_run; printf '%s' "$good" > "$PLAN_OUT/plan.json"; rm "$PLAN_OUT/plan.md"; plan_json_check >/dev/null
[ ! -e "$PLAN_OUT/plan.json" ] && [ ! -e "$PLAN_OUT/plan-json-status" ] && ok "plan.json without plan.md (questions) is dropped" || fail "plan.json kept without plan.md"

# pr-comment: approach line from plan.md
approach() { new_run; printf '%b' "$1" > "$PLAN_OUT/plan.md"; plan_pr_approach; cat "$PLAN_OUT/approach.txt" 2>/dev/null || true; }
[ "$(approach '### Implementation plan\n\n- [ ] Retry in `client.py`\n- [ ] second\n')" = 'Retry in  client.py' ] && ok "approach: first item, backticks removed" || fail "approach first item"
[ "$(approach '### Implementation plan\n\n- [x] Only item\n- [ ] second\n### Not doing\n- Skipped point\n')" = 'Only item' ] && ok "approach: not from 'Not doing', checkbox stripped" || fail "approach checkbox"
[ -z "$(approach '### Implementation plan\n\n_No code changes._\n\n### Not doing\n- point\n')" ] && ok "approach: none for 'No code changes'" || fail "approach for no changes"
# A3: a plan with no changes ends the run (no implementation)
nochg() { new_run; printf '%b' "$1" > "$PLAN_OUT/plan.md"; plan_no_changes; }
nochg '### Implementation plan\n\n_No code changes._\n\n### Not doing\n- point\n' && ok "no_changes: detected" || fail "no_changes not detected"
# a plan where every remark is rejected, as the planner writes it (mm#7179, run c3f3bd8f): no checklist, the reasons under 'Not doing'
nochg '### Implementation plan\n_No code changes._\n\n### Not doing\n- "Check the typescript downgrade": already done, nothing left to downgrade.\n- Downgrade of e2e-tests: a dependency bump PR, lowering the version it raises would empty the PR. Not fixable: peer conflict.\n' && ok "no_changes: every remark rejected" || fail "no_changes: every remark rejected not detected"
# rejected remarks next to a plan with steps and acceptance criteria is not a no-change plan
nochg '### Implementation plan\n- [ ] e2e-tests/package.json: change typescript back to ^5.0.0\n\n### Acceptance criteria\n- builds\n\n### Not doing\n- Downgrading frontend: already on ^5.2.2.\n' && fail "no_changes: plan with a step and rejected remarks" || ok "no_changes: steps plus rejected remarks goes on"
nochg '### Implementation plan\n\n- [ ] Fix it\n' && fail "no_changes: a plan with steps" || ok "no_changes: not for a plan with steps"
nochg '### Implementation plan\n\n_No code changes._\n- [ ] but a step\n' && fail "no_changes: mixed" || ok "no_changes: not when a step exists"
# a task that is only a workflow change (mm#10151): no checklist item, the workflow file named under 'Needs a person' -> the run ends at the plan
nochg '### Implementation plan\n\n_No code changes._\n\n### Needs a person\n- `.github/workflows/shared-security-scan.yml`: add the scan step\n' && ok "no_changes: workflow-only plan ends at the plan" || fail "no_changes: workflow-only plan not detected"
# a workflow bullet under 'Needs a person' next to real steps goes on to implementation
nochg '### Implementation plan\n\n- [ ] Fix client.py\n\n### Needs a person\n- `.github/workflows/ci.yml`: list the test\n' && fail "no_changes: partly workflow plan" || ok "no_changes: partly workflow plan is implemented"
new_run; plan_no_changes && fail "no_changes: no plan.md" || ok "no_changes: no plan.md"
new_run; export PLAN_SKIP_FILE="$w/skip"; rm -f "$PLAN_SKIP_FILE"; plan_stop_no_changes >/dev/null; [ "$(cat "$PLAN_SKIP_FILE" 2>/dev/null)" = plan-no-changes ] && ok "stop_no_changes: skip file with skip_reason" || fail "stop_no_changes: no skip file"; unset PLAN_SKIP_FILE
long="$(printf 'b%.0s' $(seq 300))"
[ "$(approach "### Implementation plan\n\n- [ ] $long\n" | wc -c)" -eq 200 ] && ok "approach: cut to 200" || fail "approach length"

# record-run summary
run_summary() { # <agents jsonl>
  printf '%s\n' "$1" > "$w/ws/out/agent-tasks.jsonl"; bash "$w/record-run.sh" >/dev/null 2>&1; cat "$w/result"; }
tasks='{"task":"plan","engine":"claude","ran":["claude opus"],"rc":0,"s":100}'$'\n''{"task":"implement","engine":"claude","ran":["claude sonnet"],"rc":0,"s":300}'
new_run; printf '%s' "$good" > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null
sum="$(run_summary "$tasks")"
exp_sha="$(sha256sum "$PLAN_OUT/plan.md" | cut -c1-16)"
[ "$(jq -c '[.plan_json,.size,.confidence,.approach,.plan_sha,.plan_engine]' <<<"$sum")" = "$(jq -cn --arg s "$exp_sha" '["ok","M","high","Retry the call with backoff instead of sleeping.",$s,"claude"]')" ] && ok "summary: ok run has all plan fields" || fail "summary ok: $sum"
[ "${#exp_sha}" -eq 16 ] && ok "plan_sha has 16 chars" || fail "plan_sha length"
new_run; sum="$(run_summary "$tasks")"
[ "$(jq -c '[.plan_json,(.size // null),(.approach // null),.plan_engine]' <<<"$sum")" = '["absent",null,null,"claude"]' ] && ok "summary: absent without plan.json (plan_sha kept)" || fail "summary absent: $sum"
[ "$(jq -r .plan_sha <<<"$sum")" = "$exp_sha" ] && ok "plan_sha also without plan.json (PR plans)" || fail "plan_sha for absent"
new_run; printf '%s' '{"size":"XL"}' > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null; sum="$(run_summary "$tasks")"
[ "$(jq -c '[.plan_json,(.size // null),(.approach // null)]' <<<"$sum")" = '["invalid",null,null]' ] && ok "summary: invalid" || fail "summary invalid: $sum"
new_run; plan_pr_approach; sum="$(run_summary "$tasks")"
[ "$(jq -c '[.plan_json,.approach]' <<<"$sum")" = '["absent","Retry with backoff in  client.py"]' ] && ok "summary: pr-comment approach from approach.txt, plan_json absent" || fail "summary pr approach: $sum"
# A tampered status file with a bad plan.json is not trusted
new_run; echo ok > "$PLAN_OUT/plan-json-status"; printf '%s' '{"size":"S","confidence":"high","approach":"a`b"}' > "$PLAN_OUT/plan.json"; sum="$(run_summary "$tasks")"
[ "$(jq -r '.approach' <<<"$sum")" = 'a b' ] && ok "summary: approach sanitized again" || fail "summary sanitize: $sum"
# No plan: no sha, no engine
new_run; rm "$PLAN_OUT/plan.md"; sum="$(run_summary '{"task":"implement","engine":"claude","ran":[],"rc":0,"s":1}')"
[ "$(jq -c '[.plan_json,(.plan_sha // null),(.plan_engine // null)]' <<<"$sum")" = '["absent",null,null]' ] && ok "summary: no plan, no sha/engine" || fail "summary no plan: $sum"

# 3000 B limit: many big agent lines are dropped from the end, the plan fields stay
big="$(jq -cn '{task:"fix",engine:"opencode",ran:["opencode model"],rc:0,s:5,fallback:("limit " + ("x" * 150))}')"
many="$tasks"; for i in $(seq 40); do many="$many"$'\n'"$big"; done
new_run; printf '%s' "$good" > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null; sum="$(run_summary "$many")"
[ "$(printf '%s' "$sum" | wc -c)" -le 3000 ] && ok "summary <= 3000 B with many agent lines ($(printf '%s' "$sum" | wc -c) B)" || fail "summary too big"
[ "$(jq -c '[.truncated, .plan_json, .plan_engine, (.approach // null)]' <<<"$sum")" = '[true,"ok","claude",null]' ] && ok "truncation keeps the closed plan fields, drops approach first" || fail "truncation lost plan fields: $sum"
# A run with many rounds and verbose agent lines (tools, tok, long fallback): every stage keeps task, engine, ran, rc, s, usd and
# the run is not `truncated`; only the verbose parts are dropped
rnd="$(jq -cn '{task:"fix",engine:"claude",ran:["claude claude-sonnet-5-5"],rc:0,s:90,usd:0.31,fallback:("limit " + ("x" * 150)),
  tok:{i:1000,o:2000,r:0,cr:90000,cw:3000,t:96000},tools:{n:60,by:{read:20,bash:30,lsp:2,edit:8},out_chars:{read:90000,bash:40000},bash_reads:4,reads:[{f:"src/a/b/c/d/e.py",n:3}]}}')"
rounds="$tasks"; for i in $(seq 7); do rounds="$rounds"$'\n'"$rnd"; done
new_run; printf '%s' "$good" > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null; sum="$(run_summary "$rounds")"
[ "$(printf '%s' "$sum" | wc -c)" -le 3000 ] && ok "rounds: summary <= 3000 B ($(printf '%s' "$sum" | wc -c) B)" || fail "rounds: too big"
[ "$(jq -c '[(.truncated // false), (.agents | length), ([.agents[] | select(.s != null and .ran != null and .rc != null)] | length), ([.agents[] | select(.task == "fix" and .usd == 0.31)] | length)]' <<<"$sum")" = '[false,9,9,7]' ] \
  && ok "rounds: all 9 stages kept with time, model and cost, not truncated" || fail "rounds: stage lost: $sum"
# Worst case of the plan fields alone
new_run; jq -cn --arg a "$(printf 'é%.0s' $(seq 200))" '{size:"L",confidence:"low",approach:$a,files:[],checks:[]}' > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null
sum="$(run_summary "$tasks")"; extra=$(( $(printf '%s' "$sum" | wc -c) - $(jq -c 'del(.plan_json,.size,.confidence,.approach,.plan_sha,.plan_engine)' <<<"$sum" | wc -c) ))
[ "$extra" -le 600 ] && ok "plan fields add $extra B (<= 600)" || fail "plan fields add $extra B"

# Agent lines without `ran` or with a non-string fallback: a shrink step must not wipe the summary
odd='{"task":"fix","engine":"claude","rc":0,"s":7,"fallback":5,"tok":{"t":1}}'
oddmany="$tasks"; for i in $(seq 40); do oddmany="$oddmany"$'\n'"$odd"; done
new_run; printf '%s' "$good" > "$PLAN_OUT/plan.json"; plan_json_check >/dev/null; sum="$(run_summary "$oddmany")"
[ "$(printf '%s' "$sum" | wc -c)" -le 3000 ] && [ "$(jq '.agents | length' <<<"$sum")" -gt 10 ] && ok "odd agent lines: shrink keeps the stages ($(jq '.agents | length' <<<"$sum"))" || fail "odd lines: $sum"

# approach stays in the record-run summary: not in the outcome of reconcile nor in the run log entry
if grep -n 'approach' "$repo_root"/agents/reconcile/*.sh | grep -v '^\S*:[0-9]*:\s*#' | grep -q .; then fail "approach appears in reconcile (outcome Lease)"; else ok "reconcile does not copy approach to the outcome"; fi
grep -q 'approach' "$repo_root/agents/agent-config/run-log.sh" && fail "approach in run-log.sh" || ok "run log entry does not copy approach"

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
