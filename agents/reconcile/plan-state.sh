#!/usr/bin/env bash
# The plan of a task and its state machine (planning flow D2). Sourced by reconcile.sh (outcomes_tick writes the state,
# commands.sh approves a plan); the pod side of the same rules is plan-spec.sh in agents/configmap-agent-config.yaml.
#
# The plan of a task is the annotation ai-factory/plan of its Lease (written only by reconcile, the lease-guard policy lets
# nobody else): {sha, comment_id, at, state, returns, gate_mode, run, by?}.
#   sha          first 16 hex of sha256 of the plan text (plan_body_sha: the comment before PLAN_END_MARKER, normalised)
#   comment_id   the plan comment of the bot on the issue
#   at           when the run that posted it ended (ISO, UTC)
#   state        awaiting  the plan gate stopped the run (result awaiting_go); `@ai go` may approve it
#                consumed  a `go` run was created for it (by = its name); only that run (or its resumes) may implement it
#                executed  the run went on with the plan without the gate (size S or M, gate off or observe): nothing to approve
#                stale     the approval failed twice or the plan is gone: it needs new planning
#   returns      how many times a failed `go` run returned consumed -> awaiting (at most PLAN_MAX_RETURNS)
#   gate_mode    off|observe|enforce of the plan step that posted it
# Only a run whose result is awaiting_go sets `awaiting`; every other run that posted a plan writes `executed`. A new plan
# replaces the old one (the counter starts again, the old sha is no plan any more: `@ai go <old sha>` is "nieaktualny").
# Needs jq. Constants are overridable for tests.

PLAN_END_MARKER='<!-- ai-factory:plan-end -->'
PLAN_MAX_RETURNS="${PLAN_MAX_RETURNS:-2}"

# plan_gate_conf <owner/repo>: off, observe or enforce for the repository, from PLAN_GATE and PLAN_GATE_REPOS of
# factory-config.env (the ConfigMap agent-config through the volume of the container; the same rules as plan-spec.sh in
# the pod: PLAN_GATE default observe, PLAN_GATE_REPOS the format of FACTORY_AUTO_RUN_REPOS, off outside it)
plan_gate_conf() {
  local f="${PLAN_GATE_ENV:-/config/factory-config.env}" mode repos
  mode="$(sed -n 's/^[[:space:]]*PLAN_GATE=["'"'"']\{0,1\}\([A-Za-z]*\).*/\1/p' "$f" 2>/dev/null | tail -n 1)"
  case "${mode:-observe}" in off|observe|enforce) mode="${mode:-observe}" ;; *) mode=off ;; esac
  [ "$mode" != off ] || { echo off; return 0; }
  repos="$(sed -n 's/^[[:space:]]*PLAN_GATE_REPOS=["'"'"']\{0,1\}\([^"'"'"']*\).*/\1/p' "$f" 2>/dev/null | tail -n 1 | tr ',' ' ')"
  if printf ' %s ' "$repos" | tr 'A-Z' 'a-z' | grep -qE " (\*|$(printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's/[][\.*^$/]/\\&/g')) "; then echo "$mode"; else echo off; fi
}

# plan_body_sha: stdin = the body of a plan comment; prints the sha (16 hex) of its text before PLAN_END_MARKER, normalised
# the way plan_normalize of the pod does (no carriage returns, no trailing blank lines, one final newline). Nothing and
# status 1 when the body has no marker.
plan_body_sha() {
  local body; body="$(cat; printf x)"; body="${body%x}"
  case "$body" in *"$PLAN_END_MARKER"*) ;; *) return 1 ;; esac
  printf '%s' "$body" | awk -v m="$PLAN_END_MARKER" 'index($0, m) { exit } { print }' | tr -d '\r' \
    | awk '{ l[NR] = $0 } END { n = NR; while (n > 0 && l[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print l[i] }' | sha256sum | cut -c1-16
}

# plan_fact_jq: jq program for the TaskRuns list ($run: name, $o: the outcome of the run). Prints the plan fact of the run,
# {sha, comment_id, awaiting, gate_mode, at, run}, or null when the run posted no plan comment (no plan, questions only, a pull
# request plan) or is a `go` run (it executes a plan, it does not make one)
plan_fact_jq='def result($task; $res): [.items[] | select(.metadata.labels["tekton.dev/pipelineTask"] == $task)
    | .status.results[]? | select(.name == $res) | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {};
  result("record-run"; "summary") as $s
  | if ($run | test("^issue-go-")) then null
    elif (($s.plan_sha // "") | tostring | test("^[0-9a-f]{16}$")) and (($s.plan_comment_id // "") | tostring | test("^[0-9]{1,20}$"))
    then {sha: $s.plan_sha, comment_id: ($s.plan_comment_id | tonumber), awaiting: (($s.awaiting_go // false) == true),
          gate_mode: (($s.plan_gate.mode // $gm) | if IN("off", "observe", "enforce") then . else "off" end), at: ($o.done // ""), run: $run}
    else null end'

# plan_jq: jq program for tl_write (arguments: $pl, the plan fact). A run that planned replaces the plan of the task: awaiting
# when it stopped at the gate, executed otherwise; the counter starts again. An older fact (a run that ended before the plan
# the Lease has now) changes nothing.
plan_jq='((.metadata.annotations["ai-factory/plan"] // "") | (try fromjson catch null) | if type == "object" then . else null end) as $cur
  | if $cur != null and ($cur.at // "") > $pl.at then .
    else .metadata.annotations["ai-factory/plan"] = ({sha: $pl.sha, comment_id: $pl.comment_id, at: $pl.at,
        state: (if $pl.awaiting then "awaiting" else "executed" end), returns: 0, gate_mode: $pl.gate_mode, run: $pl.run} | tojson) end'

# plan_hold_fact_jq: jq program for the TaskRuns list ($run, $o). Prints {at} when the run was held by the plan gate (enforce)
# without publishing a plan comment ("plan nieopublikowany": no awaiting_go), else null. A `go` run makes none.
plan_hold_fact_jq='def result($task; $res): [.items[] | select(.metadata.labels["tekton.dev/pipelineTask"] == $task)
    | .status.results[]? | select(.name == $res) | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {};
  result("record-run"; "summary") as $s
  | if ($run | test("^issue-go-")) then null
    elif (($s.plan_gate.hold // false) == true) and (($s.plan_gate.mode // "") == "enforce") and (($s.awaiting_go // false) | not)
    then {at: ($o.done // "")} else null end'

# plan_stale_jq: jq program for tl_write ($hf: the fact above). The plan that awaited approval before that run is no longer
# the plan of the task: the run that held it published none, so `@ai go` must not approve the old one (stale).
plan_stale_jq='((.metadata.annotations["ai-factory/plan"] // "") | (try fromjson catch null) | if type == "object" then . else null end) as $cur
  | if $cur == null or $cur.state != "awaiting" or ($cur.at // "") > $hf.at then .
    else .metadata.annotations["ai-factory/plan"] = ($cur + {state: "stale"} | tojson) end'

# TODO (before PLAN_GATE=enforce is switched on): staleness by the issue description. The plan should also go stale when the title
# or the description of the issue changed after the plan was written: keep desc_sha (sha of title + description) in
# ai-factory/plan when the plan is recorded, and let `@ai go` (commands.sh go_apply) compare it with the issue it reads anyway
# (go-issue.json); a mismatch = stale + "plan zmienił się". Not implemented yet: today an edited or deleted plan comment, a newer
# plan, a hold without a plan comment and failed approvals are the only ways a plan goes stale.
