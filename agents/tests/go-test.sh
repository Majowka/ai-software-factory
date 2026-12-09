#!/usr/bin/env bash
# Test of `@ai go` (planning flow D2b): the approval of a plan that the plan gate stopped.
#  1. the comment: who may approve (write), no plan to approve, the sha7 form (a hex word that is not the plan's sha is
#     "nieaktualny", P3), `@ai go ahead and refactor` is an instruction (one reply "this is not an approval" only for a
#     plan that waits), the plan comment is validated by its id (bot, issue, text = sha), an edited or deleted plan is stale;
#  2. the run: issue-go-<issue id>-<sha7> from the real TriggerTemplate, parameter approved-plan and no `mode` (P1),
#     201 and 409 are success, `consumed` is written after the run (a crash in between is repaired by the next try);
#  3. a go before the plan run is reconciled is deferred (ai-factory/cmd-pending), 10 minutes at most;
#  4. the plan returns consumed -> awaiting after a failed go run only when nothing was pushed and no pull request was
#     opened (P2), at most PLAN_MAX_RETURNS times, then stale; a resume of the go run counts as the go run;
#  5. the pipeline: the go mode of the agent step (the comment is not an instruction), the plan step is skipped, the
#     prepare step restores the approved plan from the plan comment (plan_go_prepare) and fails on any doubt.
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

mkdir -p "$w/cfg" "$w/gh/comments" "$w/leases" "$w/prs" "$w/runs"
python3 - "$repo_root" "$w" <<'PY'
import json, sys, yaml
root, w = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(root + "/agents/configmap-agent-config.yaml"))["data"]
for n in ("plan-spec.sh", "usage-footer.sh", "run-log.sh", "factory-config.env"):
    open(w + "/cfg/" + n, "w").write(d[n])
json.dump(yaml.safe_load(open(root + "/tekton/triggertemplate-issue-comment.yaml")), open(w + "/tt.json", "w"))
pl = yaml.safe_load(open(root + "/tekton/pipeline-issue-comment-agent.yaml"))
task = [t for t in pl["spec"]["tasks"] if t["name"] == "handle-issue-comment"][0]
steps = {s["name"]: s["script"] for s in task["taskSpec"]["steps"]}
for n in ("prepare", "plan", "agent"):
    open(w + "/step-" + n + ".sh", "w").write(steps[n].replace("/workspace", w + "/ws").replace("/config/", w + "/cfg/"))
json.dump({"pipeline_params": [p["name"] for p in pl["spec"]["params"]],
           "task_params": [p["name"] for p in task["params"]], "spec_params": [p["name"] for p in task["taskSpec"]["params"]]},
          open(w + "/pipeline-params.json", "w"))
PY

# ------------------------------------------------------------------------------------------------ reconcile side
export STATE_DIR="$w/state" CLOSED_FILE="$w/closed-tasks.txt" OK_FILE="$w/reconcile-ok" TASK_OF_FILE="$w/task-of.txt" RECONCILE_LIB=1 NAMESPACE=ai-factory
export MODE_DIR="$w/mode" BUDGET_FILE="$w/budget.log" FACTORY_REPOS="o/r" PLAN_GATE_ENV="$w/cfg/factory-config.env"
mkdir -p "$MODE_DIR"; : > "$BUDGET_FILE"
source "$repo_root/agents/reconcile/reconcile.sh"
set +e
: > "$TASK_OF_FILE"; rm -f "$BACKOFF_FILE"
echo enforce > "$MODE_DIR/commands"
BOT='klaudiuszai[bot]'; FACTORY_BOT_LOGIN="$BOT"
: > "$STATE/runs.jsonl"

# --- stubs: the Kubernetes API (task Leases as files, the TriggerTemplate, PipelineRuns), GitHub
kapi() { # METHOD PATH OUT [args]
  local m="$1" p="$2" o="$3" f name body; shift 3
  echo "$m $p" >> "$w/k8s.log"
  case "$m $p" in
    "GET "*taskruns*) name="${p##*pipelineRun%3D}"
      if [ -f "$w/runs/$name.json" ]; then jq -n --slurpfile s "$w/runs/$name.json" '{items: ([{metadata: {labels: {"tekton.dev/pipelineTask": "record-run"}},
        status: {results: [{name: "summary", value: ($s[0] | tojson)}]}}]
        + (if ($f | length) > 0 then [{metadata: {labels: {"tekton.dev/pipelineTask": "report-failure"}}, status: {results: [{name: "resume", value: ($f[0] | tojson)}]}}] else [] end))}' \
        --slurpfile f <(cat "$w/runs/$name.resume.json" 2>/dev/null) > "$o"; else echo '{"items":[]}' > "$o"; fi; echo 200 ;;
    "GET "*/triggertemplates/issue-comment) cp "$w/tt.json" "$o"; echo 200 ;;
    "POST "*/pipelineruns) body="${*: -1}"; body="${body#@}"; name="$(jq -r .metadata.name "$body")"
      if [ -e "$w/prs/$name.json" ]; then echo '{"message":"exists"}' > "$o"; echo 409; else cp "$body" "$w/prs/$name.json"; echo '{}' > "$o"; echo 201; fi ;;
    "GET "*/leases\?*) jq -s '{items: .}' "$w"/leases/task-* > "$o" 2>/dev/null || echo '{"items":[]}' > "$o"; echo 200 ;;
    "GET "*/leases/*) name="${p##*/}"; f="$w/leases/$name"; if [ -f "$f" ]; then cp "$f" "$o"; echo 200; else echo '{}' > "$o"; echo 404; fi ;;
    "PUT "*/leases/*) name="${p##*/}"; [ -e "$w/put-fails" ] && { rm -f "$w/put-fails"; echo '{}' > "$o"; echo 500; return; }
      body="${*: -1}"; cp "${body#@}" "$w/leases/$name"; echo '{}' > "$o"; echo 200 ;;
    "POST "*/leases) body="${*: -1}"; body="${body#@}"; cp "$body" "$w/leases/$(jq -r .metadata.name "$body")"; echo '{}' > "$o"; echo 201 ;;
    *) echo '{}' > "$o"; echo 200 ;;
  esac
}
api() { kapi "$@"; }
ann() { jq -r --arg a "ai-factory/$2" '.metadata.annotations[$a] // ""' "$w/leases/$(task_lease_name "$1")" 2>/dev/null; }
declare -A perm=([kamil]=write [eve]=read)
gapi_get() { # PATH ETAG OUT HEADERS
  : > "$4"
  case "$1" in
    */collaborators/*/permission) p="${1%/permission}"; jq -cn --arg p "${perm[${p##*/}]:-none}" '{permission: $p}' > "$3"; echo 200 ;;
    repos/o/r/issues/comments/*) f="$w/gh/comments/${1##*/}.json"; if [ -f "$f" ]; then cp "$f" "$3"; echo 200; else echo '{}' > "$3"; echo 404; fi ;;
    repos/o/r/issues/*/comments\?*) echo '[]' > "$3"; echo 200 ;;
    repos/o/r/issues/5) [ -e "$w/gh/issue-closed" ] && echo '{"id":5000,"number":5,"title":"T","state":"closed"}' > "$3" || echo '{"id":5000,"number":5,"title":"T","state":"open"}' > "$3"; echo 200 ;;
    repos/o/r) echo '{"default_branch":"main"}' > "$3"; echo 200 ;;
    *) echo '{}' > "$3"; echo 404 ;;
  esac
}
gapi_post() { printf 'post %s %s\n' "$1" "$2" >> "$w/gh.log"; echo '{}' > "$3"; echo 201; }
gapi_req() { printf 'req %s %s\n' "$1" "$2" >> "$w/gh.log"; echo '{}' > "$4"; echo 200; }
gh_token() { token=x; }
: > "$w/gh.log"; : > "$w/k8s.log"

# --- the plan and its comment
MARKER='<!-- ai-factory:plan-end -->'
PLAN_TEXT=$'## Plan\n\n- step one\n- step two'
plan_comment() { # id login issue body [created_at]
  jq -cn --argjson id "$1" --arg l "$2" --arg i "$3" --arg b "$4" --arg ca "${5:-2026-12-01T09:00:00Z}" '{id: $id, created_at: $ca, body: $b, user: {login: $l, type: "Bot"}, issue_url: "https://api.github.com/repos/o/r/issues/\($i)"}' > "$w/gh/comments/$1.json"; }
PLAN_BODY="${PLAN_TEXT}"$'\n\n'"${MARKER}"$'\n\n---\nfooter'
SHA="$(printf '%s' "$PLAN_BODY" | plan_body_sha)"; S7="${SHA:0:7}"
[[ "$SHA" =~ ^[0-9a-f]{16}$ ]] && ok "plan_body_sha of the plan comment: 16 hex" || bad "plan_body_sha: '$SHA'"
setplan() { # STATE [SHA] [COMMENT_ID] [RETURNS] [BY]
  local j; j="$(jq -cn --arg s "${2:-$SHA}" --argjson c "${3:-2001}" --argjson r "${4:-0}" --arg st "$1" --arg by "${5:-}" \
    '{sha: $s, comment_id: $c, at: "2026-11-30T10:00:00Z", state: $st, returns: $r, gate_mode: "enforce", run: "issue-agent-r1"} + (if $by != "" then {by: $by} else {} end)')"
  tl_write o/r#5 '.metadata.annotations["ai-factory/plan"] = $p' --arg p "$j" >/dev/null
}
plan_field() { ann o/r#5 plan | jq -r ".$1 // empty"; }
reset() { : > "$w/gh.log"; rm -f "$STATE"/cmd-help-* "$w/put-fails" "$w/gh/issue-closed"; rm -f "$w"/prs/*; : > "$BUDGET_FILE"; : > "$STATE/runs.jsonl"
  plan_comment 2001 "$BOT" 5 "$PLAN_BODY"; cmd_handled=""; }
cid=3000
handle() { # LOGIN BODY -> the return status of cmd_handle for a new comment
  cid=$((cid + 1))
  jq -cn --argjson id "$cid" --arg l "$1" --arg b "$2" --arg ca "${GO_AT:-2026-12-01T10:00:00Z}" '{id: $id, updated_at: "2026-12-01T10:00:00Z", created_at: $ca, login: $l, body: $b, issue_url: "https://api.github.com/repos/o/r/issues/5"}' > "$w/rec.json"
  cmd_handled=""; cmd_handle "$(cat "$w/rec.json")"
}
nprs() { ls "$w/prs" 2>/dev/null | wc -l; }
replied() { grep -q "post repos/o/r/issues/5/comments .*cmd-reply ${cid} -->.*$1" "$w/gh.log"; }
reacted() { grep -q "post repos/o/r/issues/comments/${cid}/reactions {\"content\":\"$1\"}" "$w/gh.log"; }

# 1. no plan to approve
reset
handle kamil '@ai go'
[ "$(nprs)" = 0 ] && replied 'Brak planu' && ok "go without a plan: one reply 'no plan to approve', no run" || bad "go none: $(cat "$w/gh.log")"
setplan executed; reset; setplan executed
handle kamil '@ai go'
[ "$(nprs)" = 0 ] && replied 'Brak planu' && ok "go for an executed plan (S/M, no gate) is no approval: 'no plan to approve'" || bad "go executed: $(cat "$w/gh.log")"
reset; setplan stale; handle kamil '@ai go'; [ "$(nprs)" = 0 ] && replied 'Brak planu' && ok "go for a stale plan: 'no plan to approve'" || bad "go stale"
reset; setplan consumed "$SHA" 2001 0 issue-go-5000-$S7; handle kamil '@ai go'; [ "$(nprs)" = 0 ] && replied 'Brak planu' && [ "$(plan_field state)" = consumed ] \
  && ok "go for a consumed plan (a run has it): 'no plan to approve', nothing changes" || bad "go consumed"

# 2. authorization
reset; setplan awaiting
handle eve '@ai go'
[ "$(nprs)" = 0 ] && reacted -1 && [ "$(plan_field state)" = awaiting ] && ! grep -q 'post repos/o/r/issues/5/comments' "$w/gh.log" && ok "go by a person without write: -1 only, the plan still awaits" || bad "go eve: $(cat "$w/gh.log")"

# 3. go: the run and the consumed plan
reset; setplan awaiting
handle kamil '@ai go'; rc=$?
run="issue-go-5000-$S7"
[ "$rc" = 0 ] && [ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = consumed ] && [ "$(plan_field by)" = "$run" ] && reacted +1 \
  && ok "go: run $run created, the plan is consumed {by: the run's name}, reaction +1" || bad "go: rc=$rc $(ls "$w/prs") $(ann o/r#5 plan)"
pr="$w/prs/$run.json"
jq -e '[.spec.params[] | select(.name == "approved-plan")] | length == 1 and .[0].value == "'"$S7"'"' "$pr" >/dev/null && ! jq -e '.spec.params[] | select(.name == "mode")' "$pr" >/dev/null \
  && ok "go run: parameter approved-plan = sha7 of the plan and no parameter 'mode' (P1: the run log's mode is not touched)" || bad "go params: $(jq -c .spec.params "$pr")"
[ "$(jq -r '.spec.params[] | select(.name == "base-branch") | .value' "$pr")" = main ] && [ "$(jq -r '.spec.params[] | select(.name == "comment-body") | .value' "$pr")" = "@ai go" ] \
  && [ "$(jq -r '.spec.pipelineRef.name' "$pr")" = issue-comment-agent ] && ok "go run: pipeline issue-comment-agent, the repository's default branch" || bad "go run spec: $(jq -c .spec "$pr")"
[ "$(jq -r '.metadata.annotations["ai-factory/started-by"]' "$pr")" = "@ai go" ] && ok "go run: annotated as started by @ai go" || bad "go annotations"
jq -e '[.spec.resourcetemplates[0].spec.params[].name] | index("mode") == null' "$w/tt.json" >/dev/null \
  && ok "TriggerTemplate issue-comment passes no mode either (webhook runs keep their event type as the mode)" || bad "TT mode"
python3 - "$w" <<'PY' && ok "TriggerTemplate and pipeline: approved-plan declared (default empty) and passed to the task and its steps" || bad "approved-plan not wired"
import json, sys, yaml
w = sys.argv[1]
tt = json.load(open(w + "/tt.json"))
p = [x for x in tt["spec"]["params"] if x["name"] == "approved-plan"]
assert p and p[0].get("default", None) == "", p
rt = tt["spec"]["resourcetemplates"][0]["spec"]["params"]
assert {"name": "approved-plan", "value": "$(tt.params.approved-plan)"} in rt
pp = json.load(open(w + "/pipeline-params.json"))
assert "approved-plan" in pp["pipeline_params"] and "approved-plan" in pp["task_params"] and "approved-plan" in pp["spec_params"]
for s in ("prepare", "plan", "agent"):
    assert "APPROVED_PLAN" in open(w + "/step-" + s + ".sh").read(), s
PY

# 4. the sha7 form
reset; setplan awaiting
handle kamil "@ai go $S7"; [ -f "$w/prs/issue-go-5000-$S7.json" ] && [ "$(plan_field state)" = consumed ] && ok "go <sha7> of the plan: approved" || bad "go sha7: $(cat "$w/gh.log")"
reset; setplan awaiting
handle kamil "@ai GO ${S7^^}"; [ -f "$w/prs/issue-go-5000-$S7.json" ] && ok "go <SHA7>: the hex is case-insensitive" || bad "go SHA7 upper"
reset; setplan awaiting
handle kamil '@ai go defaced'
[ "$(nprs)" = 0 ] && replied 'nieaktualny' && replied "$S7" && [ "$(plan_field state)" = awaiting ] && ok "go defaced (a hex7 word that is not the plan's sha): 'nieaktualny' with the current sha7, no run (P3)" || bad "go defaced: $(cat "$w/gh.log")"

# 5. `go` followed by an instruction is an instruction
reset; setplan awaiting
handle kamil '@ai go ahead and refactor'
[ "$(nprs)" = 0 ] && replied 'To nie jest zatwierdzenie' && [ "$(plan_field state)" = awaiting ] && ok "@ai go ahead and refactor: no approval, one reply 'this is not an approval' (the instruction starts its own run, new plan)" || bad "goinstr: $(cat "$w/gh.log")"
handle kamil '@ai go through the logs'; [ "$(grep -c 'post repos/o/r/issues/5/comments' "$w/gh.log")" = 1 ] && ok "go instruction: the reply once (one per task and author in the help window)" || bad "goinstr twice: $(cat "$w/gh.log")"
reset; setplan executed; handle kamil '@ai go ahead and refactor'
! grep -q 'post repos/o/r/issues/5/comments' "$w/gh.log" && ok "go instruction for a task with no waiting plan: no reply (an ordinary instruction)" || bad "goinstr no plan"
reset; setplan awaiting; handle eve '@ai go ahead and refactor'
! grep -q 'post repos/o/r/issues/5/comments' "$w/gh.log" && ! reacted -1 && ok "go instruction of a person without write: nothing (authorize-author refuses its run)" || bad "goinstr eve"

# 6. the plan comment is checked by its id
reset; setplan awaiting; plan_comment 2001 someone-else 5 "$PLAN_BODY"
handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = stale ] && ok "plan comment by another user: stale, no run" || bad "foreign plan: $(ann o/r#5 plan)"
reset; setplan awaiting; plan_comment 2001 "$BOT" 6 "$PLAN_BODY"
handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = stale ] && ok "plan comment of another issue: stale, no run" || bad "other issue"
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "${PLAN_TEXT}"$'\n- sneaky step\n\n'"${MARKER}"
handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = stale ] && replied 'usunięty albo zmieniony' && ok "plan comment edited after posting (another sha): stale, reply, no run" || bad "edited plan: $(ann o/r#5 plan)"
reset; setplan awaiting; rm -f "$w/gh/comments/2001.json"
handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = stale ] && ok "plan comment deleted (404): stale, no run" || bad "deleted plan"
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "${PLAN_BODY//$'\n'/$'\r\n'}"
handle kamil '@ai go'; [ -f "$w/prs/$run.json" ] && ok "plan comment with CRLF line ends (as GitHub may return it) has the same sha" || bad "crlf plan"
reset; setplan awaiting; touch "$w/gh/issue-closed"; handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = awaiting ] && ok "go on a closed issue: nothing" || bad "closed"

# 7. idempotency and a crash between the run and `consumed`
reset; setplan awaiting
handle kamil '@ai go'; first="$(plan_field by)"; setplan awaiting   # the same plan awaits again (a lost write), the run exists
handle kamil '@ai go'; rc=$?
[ "$rc" = 0 ] && [ "$(nprs)" = 1 ] && [ "$(plan_field state)" = consumed ] && [ "$(plan_field by)" = "$first" ] && ok "409 (the run exists already) is success: consumed is written, one run" || bad "409: rc=$rc $(ann o/r#5 plan)"
reset; setplan awaiting; touch "$w/put-fails"
handle kamil '@ai go'; rc=$?
[ "$rc" = 2 ] && [ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = awaiting ] && ok "crash between the run and consumed (the write fails): the run exists, the plan still awaits, tried again" || bad "crash: rc=$rc $(ann o/r#5 plan)"
handle kamil '@ai go'; rc=$?
[ "$rc" = 0 ] && [ "$(nprs)" = 1 ] && [ "$(plan_field state)" = consumed ] && [ "$(plan_field by)" = "$run" ] && ok "next try: 409 and consumed {by: run} written" || bad "crash repair: rc=$rc $(ann o/r#5 plan)"
handle kamil '@ai go'; [ "$(nprs)" = 1 ] && replied 'Brak planu' && ok "a second go after consumed: 'no plan to approve', still one run" || bad "double go"
# fail-closed: the Lease cannot be read
reset; setplan awaiting
kapi_orig="$(declare -f kapi)"; kapi() { case "$1 $2" in "GET "*/leases/task-*) echo '{}' > "$3"; echo 500 ;; *) echo '{}' > "$3"; echo 200 ;; esac; }
handle kamil '@ai go'; rc=$?; [ "$rc" = 2 ] && [ "$(nprs)" = 0 ] && ok "Lease unreadable: nothing is approved, tried again (fail-closed)" || bad "lease 500: rc=$rc"
eval "$kapi_orig"
gapi_get_orig="$(declare -f gapi_get)"; reset; setplan awaiting
gapi_get() { case "$1" in repos/o/r/issues/comments/2001) : > "$4"; echo '{}' > "$3"; echo 502 ;; */collaborators/*) echo '{"permission":"write"}' > "$3"; : > "$4"; echo 200 ;; *) echo '{}' > "$3"; echo 404 ;; esac; }
handle kamil '@ai go'; rc=$?; [ "$rc" = 2 ] && [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = awaiting ] && ok "GitHub error on the plan comment: nothing is approved, the plan stays awaiting (fail-closed)" || bad "gh 502: rc=$rc"
eval "$gapi_get_orig"

# 7b. the plan comment must not be newer than the go (the person approves what they saw)
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "$PLAN_BODY" 2026-12-01T10:00:05Z
GO_AT=2026-12-01T10:00:00Z handle kamil '@ai go'
[ "$(nprs)" = 0 ] && [ "$(plan_field state)" = awaiting ] && replied 'Plan zmienił się' && ok "go older than the plan comment: 'plan zmienił się', no run, no consumed" || bad "go older: $(cat "$w/gh.log") $(ann o/r#5 plan)"
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "$PLAN_BODY" 2026-12-01T09:59:59Z
GO_AT=2026-12-01T10:00:00Z handle kamil '@ai go'
[ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = consumed ] && ok "go younger than the plan comment: approved" || bad "go younger: $(cat "$w/gh.log")"
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "$PLAN_BODY" 2026-12-01T10:00:00Z
GO_AT=2026-12-01T10:00:00Z handle kamil '@ai go'
[ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = consumed ] && ok "go and plan comment created in the same second: approved (plan <= go)" || bad "go equal: $(cat "$w/gh.log")"
reset; setplan awaiting; plan_comment 2001 "$BOT" 5 "$PLAN_BODY"; jq -c "del(.created_at)" "$w/gh/comments/2001.json" > "$w/x.json" && mv "$w/x.json" "$w/gh/comments/2001.json"
handle kamil '@ai go'; [ "$(nprs)" = 0 ] && [ "$(plan_field state)" = awaiting ] && ok "plan comment without created_at: not approved (fail-closed)" || bad "no created_at"

# 7c. consumed cannot be written after the run was created: go_tick finishes it (409 is success), the plan does not hang
reset; setplan awaiting; touch "$w/put-fails"
handle kamil '@ai go'; rc=$?; fcid="$cid"
[ "$rc" = 2 ] && [ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = awaiting ] && ok "consumed write fails after the run exists: the plan still awaits" || bad "finish 1: rc=$rc"
[ -z "$(ann o/r#5 cmd-pending)" ] || [ "$(ann o/r#5 cmd-pending | jq -r .finish.run)" = "$run" ] && ok "(the failed write may also have lost the note: the scan retries the comment)" || bad "finish note"
go_tick
[ "$(plan_field state)" = consumed ] && [ "$(plan_field by)" = "$run" ] && ok "go_tick after a lost consumed write: consumed {by: run} written without waiting for the (unfinished) go run" || bad "finish 2: $(ann o/r#5 plan) $(ann o/r#5 cmd-pending)"
# the note itself survives: the write of consumed and the note both fail once each, the scan retries (409) and writes consumed
reset; setplan awaiting; tl_write o/r#5 '.metadata.annotations["ai-factory/cmd-pending"] = ({comment_id: 4444, at: $t, finish: {run: $run, sha: $sha}} | tojson)' --arg run "$run" --arg sha "$SHA" >/dev/null
jq -cn '{key: "o/r#5", name: "x", done: null, reconciled: null}' > "$STATE/runs.jsonl"
go_tick
[ "$(plan_field state)" = consumed ] && [ -z "$(ann o/r#5 cmd-pending)" ] && ok "go_tick finishes consumed even while a run of the task works (the finish note skips the busy check), then clears the note" || bad "finish busy: $(ann o/r#5 plan)"
: > "$STATE/runs.jsonl"
reset; setplan awaiting; touch "$w/put-fails"; handle kamil '@ai go' >/dev/null; rm -f "$w/put-fails"; handle kamil '@ai go' >/dev/null
[ "$(nprs)" = 1 ] && [ "$(plan_field state)" = consumed ] && ok "retry by the scan: 409 on the run, consumed written, one run" || bad "retry scan: $(ann o/r#5 plan)"
: > "$STATE/runs.jsonl"; tl_write o/r#5 'del(.metadata.annotations["ai-factory/cmd-pending"])' >/dev/null

# 8. a go before the plan run is reconciled: deferred
reset; setplan awaiting
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: "2026-12-01T09:59:00Z", reconciled: null}' > "$STATE/runs.jsonl"
handle kamil '@ai go'; rc=$?
[ "$rc" = 0 ] && [ "$(nprs)" = 0 ] && [ "$(ann o/r#5 cmd-pending | jq -r .comment_id)" = "$cid" ] && [ "$(plan_field state)" = awaiting ] \
  && ok "go while the plan run is not reconciled: deferred (ai-factory/cmd-pending {comment_id, at}), no run, no reply yet" || bad "defer: rc=$rc $(ann o/r#5 cmd-pending)"
dcid="$cid"; plan_comment "$dcid" kamil 5 '@ai go' 2026-12-01T10:00:00Z
go_tick; [ "$(nprs)" = 0 ] && [ -n "$(ann o/r#5 cmd-pending)" ] && ok "go_tick: still not reconciled, the deferral waits" || bad "go_tick busy"
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: "2026-12-01T09:59:00Z", reconciled: "2026-12-01T10:00:00Z"}' > "$STATE/runs.jsonl"
go_tick
[ -f "$w/prs/$run.json" ] && [ "$(plan_field state)" = consumed ] && [ -z "$(ann o/r#5 cmd-pending)" ] && grep -q "post repos/o/r/issues/comments/${dcid}/reactions {\"content\":\"+1\"}" "$w/gh.log" \
  && ok "go_tick: the plan run is reconciled: the deferred go runs (run created, consumed, deferral cleared)" || bad "go_tick done: $(ls "$w/prs") $(ann o/r#5 plan) $(ann o/r#5 cmd-pending)"
# the deferral is bound to the comment: an edited comment is dropped; the limit ends it with 'try again'
reset; setplan awaiting
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: "2026-12-01T09:59:00Z", reconciled: null}' > "$STATE/runs.jsonl"
handle kamil '@ai go'; dcid="$cid"; plan_comment "$dcid" kamil 5 '@ai go' 2026-12-01T10:00:00Z
old="$(date -u -d '-11 minutes' +%FT%TZ)"
tl_write o/r#5 '.metadata.annotations["ai-factory/cmd-pending"] = ({comment_id: ($id | tonumber), at: $at} | tojson)' --arg id "$dcid" --arg at "$old" >/dev/null
go_tick
[ "$(nprs)" = 0 ] && [ -z "$(ann o/r#5 cmd-pending)" ] && grep -q "cmd-reply ${dcid} -->.*Spróbuj ponownie" "$w/gh.log" && [ "$(plan_field state)" = awaiting ] \
  && ok "deferral older than 10 minutes: the person gets 'try again', the deferral ends, the plan still awaits" || bad "defer timeout: $(cat "$w/gh.log") $(ann o/r#5 cmd-pending)"
reset; setplan awaiting
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: "2026-12-01T09:59:00Z", reconciled: null}' > "$STATE/runs.jsonl"
handle kamil '@ai go'; dcid="$cid"; plan_comment "$dcid" kamil 5 '@ai please do something else'
: > "$STATE/runs.jsonl"; go_tick
[ "$(nprs)" = 0 ] && [ -z "$(ann o/r#5 cmd-pending)" ] && ok "deferred go whose comment was edited into something else: dropped, no run" || bad "defer edited"
reset; setplan awaiting
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: "2026-12-01T09:59:00Z", reconciled: null}' > "$STATE/runs.jsonl"
handle kamil '@ai go'; dcid="$cid"; rm -f "$w/gh/comments/$dcid.json"; : > "$STATE/runs.jsonl"; go_tick
[ "$(nprs)" = 0 ] && [ -z "$(ann o/r#5 cmd-pending)" ] && ok "deferred go whose comment was deleted: dropped" || bad "defer deleted"
reset; setplan awaiting; rm -f "$STATE/runs.jsonl"; handle kamil '@ai go'; rc=$?
[ "$rc" = 2 ] && [ "$(nprs)" = 0 ] && ok "the runs of the task unknown (no runs list): not approved, tried again (fail-closed)" || bad "runs unknown: rc=$rc"
: > "$STATE/runs.jsonl"
reset; plan_comment 2001 "$BOT" 5 "$PLAN_BODY"; setplan awaiting
jq -cn '{key: "o/r#5", name: "issue-agent-r1", done: null, reconciled: null}' > "$STATE/runs.jsonl"
handle kamil '@ai go'; [ -n "$(ann o/r#5 cmd-pending)" ] && ok "a run of the task that still works also defers the go" || bad "defer working"
: > "$STATE/runs.jsonl"; tl_write o/r#5 'del(.metadata.annotations["ai-factory/cmd-pending"])' >/dev/null

# 9. a go on a pull request is about the task's plan
reset; setplan awaiting
jq -cn --argjson id 9001 '{id: $id, updated_at: "2026-12-01T10:00:00Z", created_at: "2026-12-01T10:00:00Z", login: "kamil", body: "@ai go", issue_url: "https://api.github.com/repos/o/r/issues/30"}' > "$w/rec.json"
echo "o/r#30 o/r#5" > "$TASK_OF_FILE"; cid=9001; cmd_handled=""; cmd_handle "$(cat "$w/rec.json")"
[ "$(nprs)" = 0 ] && grep -q 'post repos/o/r/issues/30/comments .*cmd-reply 9001 -->.*zadania' "$w/gh.log" && ok "go on a pull request: 'go is about the plan of the task', no run" || bad "go pr: $(cat "$w/gh.log")"
: > "$TASK_OF_FILE"

# ------------------------------------------------------------------------------------------------ 4. returns (outcomes_tick)
unrec() { jq -cn --arg n "$1" --arg d "$2" --arg st "$3" '{name: $n, done: $d, pipeline: "issue-comment-agent", key: "o/r#5", status: $st}'; }
tick() { OUTCOMES_PER_TICK=20 outcomes_tick > "$w/tick.out" 2>&1; }
summary_of() { echo "$2" > "$w/runs/$1.json"; }
GO="issue-go-5000-$S7"
reset; setplan consumed "$SHA" 2001 0 "$GO"
summary_of "$GO" '{"agents":[]}'; unrec "$GO" 2026-12-01T10:30:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = awaiting ] && [ "$(plan_field returns)" = 1 ] && [ -z "$(plan_field by)" ] && ok "a failed go run with no pull request and nothing pushed: consumed -> awaiting, returns 1 (P2)" || bad "return 1: $(ann o/r#5 plan) $(cat "$w/tick.out")"
[ "$(ann o/r#5 outcome | jq -c '[.needs_human, .awaiting_go, .quiet]')" = '["plan do zatwierdzenia",true,true]' ] && ok "the outcome of the task: needs-human 'plan do zatwierdzenia', quiet (no ping)" || bad "return outcome: $(ann o/r#5 outcome)"
unrec "$GO" 2026-12-01T10:30:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field returns)" = 1 ] && [ "$(plan_field state)" = awaiting ] && ok "the same run reconciled again changes nothing (the counter counts once)" || bad "return twice: $(ann o/r#5 plan)"
# the new go run (after a return) has its own name: no 409 with the failed earlier run
reset; setplan awaiting "$SHA" 2001 1
handle kamil '@ai go'; [ -f "$w/prs/$run-r1.json" ] && [ "$(plan_field by)" = "$run-r1" ] && ok "go after a return: the run is named ...-r<returns> (the failed run of the first go does not collide)" || bad "go r1: $(ls "$w/prs")"
# P2: a pull request or a pushed branch blocks the return
for extra in '"pr_url":"https://github.com/o/r/pull/9"' '"pushed":"agent/issue-5"'; do
  reset; setplan consumed "$SHA" 2001 0 "$GO"; summary_of "$GO" "{\"agents\":[],${extra}}"
  unrec "$GO" 2026-12-01T10:30:00Z failed > "$STATE/unreconciled.jsonl"; tick
  [ "$(plan_field state)" = consumed ] && [ "$(plan_field returns)" = 0 ] && ok "a failed go run with ${extra%%:*}: the plan stays consumed (the change has started, P2)" || bad "P2 ${extra}: $(ann o/r#5 plan) $(cat "$w/tick.out")"
done
reset; setplan consumed "$SHA" 2001 0 "$GO"; summary_of "$GO" '{"agents":[]}'; unrec "$GO" 2026-12-01T10:30:00Z succeeded > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = consumed ] && ok "a go run that succeeded: the plan stays consumed" || bad "go ok"
# a run that waits for its resume does not return the plan; its resume does count as the go run
reset; setplan consumed "$SHA" 2001 0 "$GO"
summary_of "$GO" '{"agents":[]}'; echo '{"class":"quota","after":"2099-01-01T00:00:00Z","attempt":1,"max":3}' > "$w/runs/$GO.resume.json"
unrec "$GO" 2026-12-01T10:30:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = consumed ] && ok "a failed go run that waits for its resume: the plan stays consumed (the resume is the same run)" || bad "go waiting for resume: $(ann o/r#5 plan)"
rm -f "$w/runs/$GO.resume.json"
reset; setplan consumed "$SHA" 2001 0 "$GO"
RES="$GO-resume1"; summary_of "$RES" '{"agents":[]}'; unrec "$RES" 2026-12-01T10:40:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = awaiting ] && [ "$(plan_field returns)" = 1 ] && ok "a failed resume of the go run (name ...-resume1) returns the plan consumed by the go run (prefix match)" || bad "resume return: $(ann o/r#5 plan) $(cat "$w/tick.out")"
reset; setplan consumed "$SHA" 2001 0 "$GO"; summary_of "issue-go-5000-ffffff0" '{"agents":[]}'; unrec "issue-go-5000-ffffff0" 2026-12-01T10:40:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = consumed ] && ok "a failed go run that did not consume this plan (another name): the plan is not touched" || bad "foreign go run: $(ann o/r#5 plan)"
reset; setplan consumed "$SHA" 2001 0 "$GO"; summary_of issue-agent-r9 '{"agents":[]}'; unrec issue-agent-r9 2026-12-01T10:40:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = consumed ] && ok "a failed ordinary run does not return a consumed plan" || bad "ordinary failed run"
# the counter: PLAN_MAX_RETURNS = 2 returns, then stale
reset; setplan consumed "$SHA" 2001 1 "$GO-r1"
summary_of "$GO-r1" '{"agents":[]}'; unrec "$GO-r1" 2026-12-01T11:00:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = awaiting ] && [ "$(plan_field returns)" = 2 ] && ok "second return: awaiting, returns 2" || bad "return 2: $(ann o/r#5 plan)"
setplan consumed "$SHA" 2001 2 "$GO-r2"
summary_of "$GO-r2" '{"agents":[]}'; unrec "$GO-r2" 2026-12-01T12:00:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = stale ] && [ "$(ann o/r#5 outcome | jq -c '[.needs_human, .quiet, has("awaiting_go")]')" = '["plan wymaga nowego planowania",true,false]' ] \
  && ok "returns used up (2): the plan goes stale, the task needs new planning (needs-human, no ping, not awaiting_go)" || bad "exhausted: $(ann o/r#5 plan) $(ann o/r#5 outcome)"
reset; handle kamil '@ai go'; [ "$(nprs)" = 0 ] && replied 'Brak planu' && ok "go for the exhausted plan: 'no plan to approve'" || bad "go after stale"
# a new plan after a return resets the counter and replaces the plan (P8)
reset; setplan awaiting "$SHA" 2001 2
summary_of issue-agent-r20 '{"agents":[],"skipped":true,"awaiting_go":true,"needs_human":"plan do zatwierdzenia","plan_sha":"dddddddddddddddd","plan_comment_id":"2050"}'
jq -cn '{name: "issue-agent-r20", done: "2026-12-02T10:00:00Z", pipeline: "issue-agent", key: "o/r#5", status: "succeeded"}' > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field returns)" = 0 ] && [ "$(plan_field sha)" = dddddddddddddddd ] && [ "$(plan_field state)" = awaiting ] && ok "a new plan after returns: counter 0, the old plan is replaced (P8)" || bad "new plan: $(ann o/r#5 plan)"
handle kamil "@ai go $S7"; [ "$(nprs)" = 0 ] && replied 'nieaktualny' && ok "go <old sha7> after a new plan: 'nieaktualny', nothing runs" || bad "old sha: $(cat "$w/gh.log")"
# a go run of an older plan that ends after a newer plan exists does not touch it
reset; setplan awaiting dddddddddddddddd 2050 0
summary_of "$GO" '{"agents":[]}'; unrec "$GO" 2026-12-02T11:00:00Z failed > "$STATE/unreconciled.jsonl"; tick
[ "$(plan_field state)" = awaiting ] && [ "$(plan_field returns)" = 0 ] && ok "a late failed go run of an old plan does not return anything (the plan is another one)" || bad "late go run: $(ann o/r#5 plan)"

# ------------------------------------------------------------------------------------------------ 5. the pipeline
export AGENT_CONFIG_DIR="$w/cfg" PLAN_OUT="$w/ws/out" REPO_FULL_NAME=o/r
mkdir -p "$w/ws/repo" "$w/ws/out" "$w/bin"
# the agent step: go mode has no instruction text
printf '%s\n' '#!/usr/bin/env bash' 'if [ "$4" = - ]; then cat; else printf "%s" "$4"; fi > "'"$w"'/prompt.txt"' > "$w/cfg/agent-run.sh"
printf '%s\n' 'is_bug() { return 1; }' 'REGRESSION_TEST_RULES=""' > "$w/cfg/regression-test.sh"
echo "issue conversation" > "$w/ws/issue-conversation.md"; echo "agent/issue-5" > "$w/ws/branch"; rm -f "$w/ws/skip"
printf '%s' "$PLAN_TEXT" > "$w/ws/out/plan.md"
run_agent() { (cd "$w/ws/repo" && env -i PATH="$PATH" HOME="$w" APPROVED_PLAN="$1" EVENT_TYPE=issue_comment COMMENT_AUTHOR=kamil COMMENT_BODY="$2" BASE_BRANCH=main bash "$w/step-agent.sh" > "$w/agent.out" 2>&1); }
rm -f "$w/prompt.txt"; run_agent "" "@ai please add a flag"
grep -q 'Act on THIS comment' "$w/prompt.txt" && grep -q '@ai please add a flag' "$w/prompt.txt" && ok "agent step, ordinary run: the comment is the instruction ('Act on THIS comment')" || bad "agent ordinary: $(cat "$w/agent.out")"
rm -f "$w/prompt.txt"; run_agent "$S7" "@ai go"
[ -s "$w/prompt.txt" ] && ! grep -q 'Act on THIS comment' "$w/prompt.txt" && ! grep -q 'NEW COMMENT' "$w/prompt.txt" && ! grep -q '@ai go' "$w/prompt.txt" && grep -q 'approved the implementation plan' "$w/prompt.txt" \
  && grep -q 'Follow this plan' "$w/prompt.txt" && grep -q 'step one' "$w/prompt.txt" && ok "agent step, go run: no 'Act on THIS comment', the go comment is not in the prompt, the approved plan is" || bad "agent go: $(cat "$w/prompt.txt") $(cat "$w/agent.out")"
# the plan step: skipped in go mode (the agent is never called, the token is removed)
printf '%s\n' '#!/usr/bin/env bash' 'echo called >> "'"$w"'/plan-agent.log"' > "$w/cfg/agent-run.sh"
plan_step() { echo tok > "$w/ws/gh-token"; rm -f "$w/plan-agent.log"; (cd "$w/ws/repo" && env -i PATH="$PATH" HOME="$w" APPROVED_PLAN="$1" EVENT_TYPE=issue_comment COMMENT_AUTHOR=kamil COMMENT_BODY="@ai go" REPO_FULL_NAME=o/r ISSUE_NUMBER=5 BASE_BRANCH=main FACTORY_CONFIG='' bash "$w/step-plan.sh" > "$w/plan.out" 2>&1); echo $?; }
rc="$(plan_step "$S7")"
[ "$rc" = 0 ] && [ ! -e "$w/plan-agent.log" ] && [ ! -e "$w/ws/gh-token" ] && grep -q 'no plan step' "$w/plan.out" && ok "plan step in go mode: exits at once (no planning agent), the token is removed" || bad "plan step go: rc=$rc $(cat "$w/plan.out")"
grep -q 'APPROVED_PLAN' "$w/step-prepare.sh" && grep -q 'plan_go_prepare' "$w/step-prepare.sh" && ok "prepare step: calls plan_go_prepare in go mode" || bad "prepare go"

# plan_go_prepare (the prepare step): the Lease says consumed by this run, the comment says the same plan
export FACTORY_CONFIG_PY="$w/fc.sh" PLAN_GO_WAIT=0
printf '#!/usr/bin/env bash\ncat "%s/gh/comments/$(basename "${2:-x}").json"\n' "$w" > "$w/bin/gh"; chmod +x "$w/bin/gh"
# the helper is run with python3 "$FACTORY_CONFIG_PY": a python stub
py_stub() { printf 'import sys\n%s\n' "$1" > "$w/fc.sh"; }
prep() { ( PATH="$w/bin:$PATH"; source "$w/cfg/plan-spec.sh"; rm -rf "$w/ws/out"; plan_go_prepare 5 "$S7" "$1" ) > "$w/prep.out" 2>&1; }
plan_comment 2001 "$BOT" 5 "$PLAN_BODY"
py_stub "print('{\"sha\": \"$SHA\", \"comment_id\": 2001, \"by\": \"$GO\"}')"
prep "$GO"
[ $? = 0 ] && [ "$(cat "$w/ws/out/plan.md")" = "$PLAN_TEXT" ] && [ "$(cat "$w/ws/out/plan-comment-id")" = 2001 ] && [ "$(cat "$w/ws/out/approved-plan")" = "$S7" ] \
  && [ "$(sha256sum < "$w/ws/out/plan.md" | cut -c1-16)" = "$(printf '%s\n' "$PLAN_TEXT" | sha256sum | cut -c1-16)" ] \
  && ok "plan_go_prepare: plan.md restored from the plan comment (the text before the marker), comment id and sha7 written" || bad "prepare ok: $(cat "$w/prep.out")"
[ "$(printf '%s' "$PLAN_BODY" | plan_body_sha)" = "$(sha256sum < "$w/ws/out/plan.md" | cut -c1-16)" ] && ok "plan_body_text (pod) and plan_body_sha (reconcile) agree: the restored plan.md has the sha of the Lease" || bad "sha parity"
py_stub "sys.exit(3)"; prep "$GO"; [ $? != 0 ] && [ ! -e "$w/ws/out/plan.md" ] && ok "plan_go_prepare: the Lease does not say consumed by this run (exit 3): fails, no plan restored" || bad "prepare refused"
py_stub "sys.exit(4)"; prep "$GO"; [ $? != 0 ] && ok "plan_go_prepare: the Lease cannot be read (exit 4): fails (fail-closed)" || bad "prepare lease error"
py_stub "print('{\"sha\": \"$SHA\", \"comment_id\": 2001, \"by\": \"$GO\"}')"
plan_comment 2001 "$BOT" 5 "${PLAN_TEXT}"$'\n- edited\n\n'"${MARKER}"; prep "$GO"; [ $? != 0 ] && [ ! -e "$w/ws/out/plan.md" ] && ok "plan_go_prepare: the plan comment was edited since the approval: fails" || bad "prepare edited"
plan_comment 2001 someone-else 5 "$PLAN_BODY"; prep "$GO"; [ $? != 0 ] && ok "plan_go_prepare: the comment is not the bot's: fails" || bad "prepare other author"
plan_comment 2001 "$BOT" 6 "$PLAN_BODY"; prep "$GO"; [ $? != 0 ] && ok "plan_go_prepare: the comment belongs to another issue: fails" || bad "prepare other issue"
plan_comment 2001 "$BOT" 5 "$PLAN_TEXT"; prep "$GO"; [ $? != 0 ] && ok "plan_go_prepare: no end marker in the comment: fails" || bad "prepare no marker"
rm -f "$w/gh/comments/2001.json"; prep "$GO"; [ $? != 0 ] && ok "plan_go_prepare: the comment cannot be read: fails" || bad "prepare no comment"
plan_comment 2001 "$BOT" 5 "$PLAN_BODY"
( PATH="$w/bin:$PATH"; source "$w/cfg/plan-spec.sh"; plan_go_prepare 5 "zzzzzzz" "$GO" >/dev/null 2>&1 ) && bad "prepare: a sha7 that is not hex was accepted" || ok "plan_go_prepare: approved-plan that is not a sha7: fails"

[ "$fail" = 0 ] && echo "go-test: all ok" || echo "go-test: FAILED"
exit "$fail"
