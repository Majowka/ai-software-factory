#!/usr/bin/env bash
# Test of the CI wait of automatic reviews: review_ci_state / review_ci_required (agents/reconcile/review-ci.sh) and the start rule
# in tekton/deployment-run-dispatcher.yaml (switch REVIEW_WAIT_CI, REVIEW_CI_WAIT_SECONDS). Needs jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok: $*"; }
bad() { echo "FAIL: $*" >&2; fail=1; }
STATE="$w/state"; mkdir -p "$STATE"; BACKOFF_FILE="$STATE/backoff"
# GitHub stub: $w/runs.json (check-runs) and $w/status.json (combined status) of the commit; $w/code overrides the HTTP code
gapi_get() { # PATH ETAG OUT HEADERS
  : > "$4"; local c; c="$(cat "$w/code" 2>/dev/null || echo 200)"
  case "$1" in
    */check-runs*) cp "$w/runs.json" "$3" ;;
    */status*) cp "$w/status.json" "$3" ;;
  esac
  echo "$c"
}
backoff() { return 0; }
REVIEW_CI_CACHE_SECONDS=0
source "$repo_root/agents/reconcile/review-ci.sh"
state() { review_ci_state "$1" abc123456789; }
cr() { jq -cn --arg n "$1" --arg s "$2" --arg c "$3" '{name: $n, status: $s, conclusion: (if $c == "" then null else $c end), started_at: "2026-12-22T12:00:00Z"}'; }
mk() { jq -s '{check_runs: .}' > "$w/runs.json"; echo "${1:-{\"statuses\":[]\}}" > "$w/status.json"; }

export REVIEW_REQUIRED_CHECKS="o/req:CI%20/%20Backend o/req:Quality%20Gates"
req="$(review_ci_required o/req | paste -sd'|')"
[ "$req" = "CI / Backend|Quality Gates" ] && ok "required checks decoded" || bad "required: $req"
[ -z "$(review_ci_required o/other)" ] && ok "no required checks for another repository" || bad "required other"

{ cr "CI / Backend" completed success; cr "Quality Gates" completed success; cr "Unrelated" in_progress ""; } | mk
[ "$(state o/req)" = ok ] && ok "required checks green, an unrelated one still running: ok" || bad "req green: $(state o/req)"
{ cr "CI / Backend" in_progress ""; cr "Quality Gates" completed success; } | mk
[ "$(state o/req)" = wait ] && ok "a required check running: wait" || bad "req running"
{ cr "CI / Backend" completed failure; cr "Quality Gates" completed success; } | mk
[ "$(state o/req)" = "red:CI / Backend" ] && ok "a required check red: red:<check> (the ci-fix pushes a new commit)" || bad "req red: $(state o/req)"
{ cr "CI / Backend" completed success; } | mk
[ "$(state o/req)" = wait ] && ok "a required check not started yet: wait" || bad "req missing"
{ :; } | mk
[ "$(state o/req)" = none ] && ok "no check and no status at all: none" || bad "req none: $(state o/req)"
{ cr "build" completed success; cr "lint" completed neutral; } | mk
[ "$(state o/free)" = ok ] && ok "no required list: all checks finished: ok" || bad "free green"
{ cr "build" completed success; cr "lint" queued ""; } | mk
[ "$(state o/free)" = wait ] && ok "no required list: one check queued: wait" || bad "free queued"
{ cr "build" completed success; } | mk '{"statuses":[{"state":"pending","context":"factory/pin-matrix"}]}'
[ "$(state o/free)" = wait ] && ok "a pending commit status: wait" || bad "status pending"
{ :; } | mk '{"statuses":[{"state":"success","context":"ci"}]}'
[ "$(state o/free)" = ok ] && ok "only a green status: ok" || bad "status green"
{ :; } | mk
[ "$(state o/free)" = none ] && ok "repository without CI: none (the tick releases it after REVIEW_CI_NONE_SECONDS)" || bad "free none"
echo 403 > "$w/code"; { :; } | mk
[ "$(state o/free)" = unknown ] && ok "GitHub not readable: unknown (not green)" || bad "unknown"
rm -f "$w/code"

# Start rule of the dispatcher: the select line of the plan
d="$repo_root/tekton/deployment-run-dispatcher.yaml"
line='select($ciwait != "on" or .review == null or (.auto | not) or .afterfree or .ci_ok or ($now - (.created | fromdateiso8601)) >= (if .ci_red then $redcap else $cicap end))'
grep -qF "$line" "$d" && ok "dispatcher: start rule present" || bad "dispatcher rule missing"
grep -q 'ci_ok: ((.metadata.annotations\["ai-factory/ci-state"\] // "") == "ok")' "$d" && ok "dispatcher: ci_ok read from the annotation" || bad "ci_ok field"
grep -q -- '--arg ciwait "${REVIEW_WAIT_CI:-off}" --argjson cicap "${REVIEW_CI_WAIT_SECONDS:-1800}" --argjson redcap "${REVIEW_CI_RED_HOLD_SECONDS:-21600}"' "$d" && ok "dispatcher: switch, cap and red hold passed to jq" || bad "args"
grep -q 'ci_red: ((.metadata.annotations\["ai-factory/ci-state"\] // "") == "red")' "$d" && ok "dispatcher: ci_red read from the annotation" || bad "ci_red field"
grep -q -A1 'name: REVIEW_CI_RED_HOLD_SECONDS' "$d" && grep -q 'name: REVIEW_CI_RED_SKIP' "$d" && ok "Deployment: REVIEW_CI_RED_HOLD_SECONDS (dispatch) and REVIEW_CI_RED_SKIP (reconcile) set" || bad "env of the red hold"
now=1797940000
in='[{"name":"auto-wait","review":"o/r#1","auto":true,"created":"2026-12-22T12:00:00Z"},
{"name":"auto-ok","review":"o/r#2","auto":true,"ci_ok":true,"created":"2026-12-22T12:00:00Z"},
{"name":"manual","review":"o/r#3","auto":false,"created":"2026-12-22T12:00:00Z"},
{"name":"impl","review":null,"auto":false,"created":"2026-12-22T12:00:00Z"},
{"name":"auto-old","review":"o/r#4","auto":true,"created":"2026-12-22T11:00:00Z"},
{"name":"red-2h","review":"o/r#5","auto":true,"ci_red":true,"created":"2026-12-22T10:00:00Z"},
{"name":"red-1h","review":"o/r#6","auto":true,"ci_red":true,"created":"2026-12-22T11:05:00Z"},
{"name":"red-7h","review":"o/r#7","auto":true,"ci_red":true,"created":"2026-12-22T05:00:00Z"}]'
t="2026-12-22T12:05:00Z"; now="$(date -u -d "$t" +%s)"
sel="[.[] | $line | .name]"
got="$(jq -c --arg ciwait on --argjson cicap 1800 --argjson redcap 21600 --argjson now "$now" "$sel" <<<"$in")"
[ "$got" = '["auto-ok","manual","impl","auto-old","red-7h"]' ] && ok "on: green, manual, non-review and an over-cap review start; a fresh unmarked auto review waits; a red run starts only after the red hold (6 h), not at the 1800 s cap" || bad "on: $got"
got="$(jq -c --arg ciwait off --argjson cicap 1800 --argjson redcap 21600 --argjson now "$now" "$sel" <<<"$in")"
[ "$got" = '["auto-wait","auto-ok","manual","impl","auto-old","red-2h","red-1h","red-7h"]' ] && ok "off: everything starts as before" || bad "off: $got"
# review_ci_tick: marks the waiting automatic runs whose CI is finished; leaves manual runs, marked runs and runs with running CI
ns=ai-factory; token=x; gh_token() { return 0; }
cat > "$w/page.json" <<'JSON'
{"metadata":{},"items":[
 {"metadata":{"name":"pr-review-agent-auto-5-aaaaaaaaaaaa","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/green"}]}},
 {"metadata":{"name":"pr-review-agent-obs-1-6-bbbbbbbbbbbb","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"observe"},{"name":"repo-full-name","value":"o/running"}]}},
 {"metadata":{"name":"pr-review-agent-777","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"comment"},{"name":"repo-full-name","value":"o/green"}]}},
 {"metadata":{"name":"pr-review-agent-auto-7-cccccccccccc","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{"ai-factory/ci-state":"ok"}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/green"}]}}
]}
JSON
: > "$w/patched.txt"
kapi() { # METHOD PATH OUT [args]
  case "$1" in GET) cp "$w/page.json" "$3"; echo 200 ;; PATCH) echo "${2##*/}" >> "$w/patched.txt"; echo '{}' > "$3"; echo 200 ;; esac; }
gapi_get() { : > "$4"; case "$1" in
  */check-runs*) case "$1" in repos/o/green/*) echo '{"check_runs":[{"name":"b","status":"completed","conclusion":"success","started_at":"2026-12-22T12:00:00Z"}]}' > "$3" ;; *) echo '{"check_runs":[{"name":"b","status":"in_progress","started_at":"2026-12-22T12:00:00Z"}]}' > "$3" ;; esac ;;
  */status*) echo '{"statuses":[]}' > "$3" ;; esac; echo 200; }
REVIEW_WAIT_CI=off review_ci_tick
[ ! -s "$w/patched.txt" ] && ok "tick: switch off marks nothing" || bad "tick off"
REVIEW_WAIT_CI=on review_ci_tick >/dev/null
[ "$(cat "$w/patched.txt")" = "pr-review-agent-auto-5-aaaaaaaaaaaa" ] && ok "tick: only the waiting automatic run with finished CI is marked" || bad "tick: $(cat "$w/patched.txt")"
# A re-requested check run (queued, no start time) after a finished one of the same name: not green
{ cr "b" completed success; jq -cn '{name: "b", status: "queued", conclusion: null, started_at: null}'; } | mk
[ "$(state o/free)" = wait ] && ok "a queued re-run after a finished run of the same check: wait" || bad "queued rerun: $(state o/free)"
# Cache: a second call within the window asks GitHub nothing
gapi_get() { echo x >> "$w/calls"; : > "$4"; case "$1" in */check-runs*) cp "$w/runs.json" "$3" ;; */status*) cp "$w/status.json" "$3" ;; esac; echo 200; }
{ cr "build" completed success; } | mk
REVIEW_CI_CACHE_SECONDS=60; rm -rf "$STATE/ci-cache"
rm -f "$w/calls"; review_ci_state o/cached abc123456789 >/dev/null; c1="$(wc -l < "$w/calls")"
r="$(review_ci_state o/cached abc123456789)"
c2="$(wc -l < "$w/calls")"
[ "$c1" -gt 0 ] && [ "$c2" = "$c1" ] && [ "$r" = ok ] && ok "cache: the second call within 60 s asks GitHub nothing" || bad "cache: $c2 vs $c1 ($r)"
REVIEW_CI_CACHE_SECONDS=0
# With required checks the combined status is not asked (one request)
rm -f "$w/calls"; { cr "CI / Backend" completed success; cr "Quality Gates" completed success; } | mk
review_ci_fetch o/req abc123456789 >/dev/null
[ "$(wc -l < "$w/calls")" = 1 ] && ok "required checks: one request (no combined status)" || bad "requests with a required list: $(wc -l < "$w/calls")"
# review_ci_tick: resumed run name, repository outside the token, backoff
gapi_get() { : > "$4"; case "$1" in */check-runs*) echo '{"check_runs":[{"name":"b","status":"completed","conclusion":"success","started_at":"2026-12-22T12:00:00Z"}]}' > "$3" ;; */status*) echo '{"statuses":[]}' > "$3" ;; esac; echo 200; }
cat > "$w/page.json" <<'JSON'
{"metadata":{},"items":[
 {"metadata":{"name":"pr-review-agent-auto-5-aaaaaaaaaaaa-resume1","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/green"}]}},
 {"metadata":{"name":"pr-review-agent-obs-1-6-bbbbbbbbbbbb","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"observe"},{"name":"repo-full-name","value":"o/gitops"}]}}
]}
JSON
: > "$w/patched.txt"; FACTORY_REPOS="o/green" REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
grep -qx "pr-review-agent-auto-5-aaaaaaaaaaaa-resume1" "$w/patched.txt" && grep -qx "pr-review-agent-obs-1-6-bbbbbbbbbbbb" "$w/patched.txt" && grep -q "outside the token of reconcile" "$w/tick.log" \
  && ok "tick: a resumed run is matched, a repository outside the token is released at once (logged)" || bad "tick resume/outside: $(cat "$w/patched.txt") $(cat "$w/tick.log")"
: > "$w/patched.txt"; echo $(( $(date +%s) + 600 )) > "$STATE/backoff"; FACTORY_REPOS="o/green" REVIEW_WAIT_CI=on review_ci_tick >/dev/null
[ ! -s "$w/patched.txt" ] && ok "tick: nothing is asked or marked while the GitHub backoff runs" || bad "backoff"
rm -f "$STATE/backoff"
# A repository without CI: marked only after REVIEW_CI_NONE_SECONDS
gapi_get() { : > "$4"; case "$1" in */check-runs*) echo '{"check_runs":[]}' > "$3" ;; */status*) echo '{"statuses":[]}' > "$3" ;; esac; echo 200; }
cat > "$w/page.json" <<'JSON'
{"metadata":{},"items":[
 {"metadata":{"name":"pr-review-agent-auto-5-dddddddddddd","creationTimestamp":"2099-01-01T00:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/none"}]}},
 {"metadata":{"name":"pr-review-agent-auto-6-eeeeeeeeeeee","creationTimestamp":"2020-01-01T00:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/none"}]}}
]}
JSON
: > "$w/patched.txt"; FACTORY_REPOS="o/none" REVIEW_WAIT_CI=on review_ci_tick >/dev/null
[ "$(cat "$w/patched.txt")" = "pr-review-agent-auto-6-eeeeeeeeeeee" ] && ok "tick: no CI at all: released only after REVIEW_CI_NONE_SECONDS" || bad "none release: $(cat "$w/patched.txt")"
# Red CI (a required check failed): REVIEW_WAIT_CHECKS is a quick subset; a red required check skips the review; a re-run that turns green releases it
gapi_get() { : > "$4"; case "$1" in */check-runs*) cp "$w/runs.json" "$3" ;; */status*) cp "$w/status.json" "$3" ;; esac; echo 200; }
export REVIEW_REQUIRED_CHECKS="o/mm:Detect o/mm:Smoke o/mm:Backend o/mm:Gates" REVIEW_WAIT_CHECKS="o/mm:Detect o/mm:Smoke"
[ "$(review_ci_wait_list o/mm | paste -sd'|')" = "Detect|Smoke" ] && ok "wait list: the quick subset" || bad "wait list"
{ cr Detect completed success; cr Smoke completed success; cr Backend in_progress ""; cr Gates queued ""; } | mk
[ "$(state o/mm)" = ok ] && ok "the quick checks are green, Backend still running: ok (the review does not wait for the long ones)" || bad "quick green: $(state o/mm)"
{ cr Detect completed success; cr Smoke in_progress ""; cr Backend completed failure; } | mk
[ "$(state o/mm)" = "red:Backend" ] && ok "a long required check failed before the quick ones ended: red" || bad "long red: $(state o/mm)"
{ cr Detect completed success; cr Smoke completed success; cr Backend completed cancelled; cr Gates completed skipped; } | mk
[ "$(state o/mm)" = ok ] && ok "cancelled / skipped is not red" || bad "cancelled: $(state o/mm)"
unset REVIEW_WAIT_CHECKS
{ cr Detect completed success; cr Smoke completed success; cr Backend in_progress ""; cr Gates queued ""; } | mk
[ "$(state o/mm)" = wait ] && ok "no wait list: the required ones count (as before)" || bad "no wait list: $(state o/mm)"
export REVIEW_WAIT_CHECKS="o/mm:Detect o/mm:Smoke"
# tick: red marks the run red once (log line with the cause), a re-run that turns green marks it ok, switch off leaves it as before
cat > "$w/page.json" <<'JSON'
{"metadata":{},"items":[
 {"metadata":{"name":"pr-review-agent-auto-9-ffffffffffff","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/mm"}]}},
 {"metadata":{"name":"pr-review-agent-auto-10-aaaaaaaaaaaa","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{"ai-factory/ci-state":"red"}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/mm"}]}},
 {"metadata":{"name":"pr-review-agent-auto-11-bbbbbbbbbbbb","creationTimestamp":"2026-12-22T12:00:00Z","annotations":{"ai-factory/ci-state":"ok"}},"spec":{"status":"PipelineRunPending","pipelineRef":{"name":"pr-review-agent"},"params":[{"name":"mode","value":"auto"},{"name":"repo-full-name","value":"o/mm"}]}}
]}
JSON
kapi() { case "$1" in GET) cp "$w/page.json" "$3"; echo 200 ;; PATCH) echo "${2##*/} $(jq -r '.metadata.annotations["ai-factory/ci-state"]' <<<"${@: -1}")" >> "$w/patched.txt"; echo '{}' > "$3"; echo 200 ;; esac; }
gapi_get() { : > "$4"; case "$1" in */check-runs*) cp "$w/runs.json" "$3" ;; */status*) cp "$w/status.json" "$3" ;; esac; echo 200; }
{ cr Detect completed success; cr Smoke completed success; cr Backend completed failure; } | mk
: > "$w/patched.txt"; FACTORY_REPOS="o/mm" REVIEW_CI_RED_SKIP=on REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
grep -qx "pr-review-agent-auto-9-ffffffffffff red" "$w/patched.txt" && grep -qx "pr-review-agent-auto-11-bbbbbbbbbbbb red" "$w/patched.txt" && [ "$(wc -l < "$w/patched.txt")" = 2 ] && grep -q "review-ci: pr-review-agent-auto-9-ffffffffffff: CI of ffffffffffff is red (Backend), the review is skipped" "$w/tick.log" \
  && ok "tick: red CI: an unmarked run and a run that got an early ok are marked red once (a run already red is not patched again), the skip is logged with the cause" || bad "tick red: $(cat "$w/patched.txt") $(cat "$w/tick.log")"
: > "$w/patched.txt"; FACTORY_REPOS="o/mm" REVIEW_CI_RED_SKIP=off REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
[ "$(cat "$w/patched.txt")" = "pr-review-agent-auto-10-aaaaaaaaaaaa null" ] && grep -q "the red mark is removed (REVIEW_CI_RED_SKIP is off)" "$w/tick.log" \
  && ok "tick: REVIEW_CI_RED_SKIP=off: an existing red mark is removed (ordinary cap again), a red CI marks nothing new" || bad "red skip off: $(cat "$w/patched.txt")"
# a repository without a required list: a failed check is not red (wait, the ordinary cap)
{ cr build completed failure; } | mk
[ "$(state o/free)" = wait ] && ok "no required list: a failed check is wait, never red" || bad "free failed: $(state o/free)"
# the failed check is re-run (queued, with the quick check also queued): not red, not finished: the red mark is removed, the ordinary cap applies
{ cr Detect completed success; jq -cn '{name: "Smoke", status: "queued", conclusion: null, started_at: null}'; jq -cn '{name: "Backend", status: "queued", conclusion: null, started_at: null}'; } | mk
: > "$w/patched.txt"; FACTORY_REPOS="o/mm" REVIEW_CI_RED_SKIP=on REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
[ "$(cat "$w/patched.txt")" = "pr-review-agent-auto-10-aaaaaaaaaaaa null" ] && grep -q "the failed check of bbbbbbbbbbbb is re-run\|is re-run" "$w/tick.log" \
  && ok "tick: a re-run in progress: the red mark is removed (ordinary cap), the early-ok run is left alone" || bad "rerun running: $(cat "$w/patched.txt")"
# the sweep re-runs the failed check on the same commit: queued (no longer red), then green
{ cr Detect completed success; cr Smoke completed success; cr Backend completed failure; jq -cn '{name: "Backend", status: "queued", conclusion: null, started_at: null}'; } | mk
: > "$w/patched.txt"; FACTORY_REPOS="o/mm" REVIEW_CI_RED_SKIP=on REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
grep -qx "pr-review-agent-auto-10-aaaaaaaaaaaa ok" "$w/patched.txt" \
  && ok "tick: the failed check is re-run (queued, no longer red) and the quick checks are green: the skipped review is released" || bad "rerun queued: $(cat "$w/patched.txt")"
{ cr Detect completed success; cr Smoke completed success; cr Backend completed failure; jq -cn '{name: "Backend", status: "completed", conclusion: "success", started_at: "2026-12-22T12:30:00Z"}'; } | mk
: > "$w/patched.txt"; FACTORY_REPOS="o/mm" REVIEW_CI_RED_SKIP=on REVIEW_WAIT_CI=on review_ci_tick > "$w/tick.log"
grep -qx "pr-review-agent-auto-10-aaaaaaaaaaaa ok" "$w/patched.txt" && grep -qx "pr-review-agent-auto-9-ffffffffffff ok" "$w/patched.txt" \
  && ok "tick: the re-run turned green: the skipped (red) review is marked ok and starts" || bad "rerun green: $(cat "$w/patched.txt")"
exit $fail
