#!/usr/bin/env bash
# Test of agents/webhook-replay/webhook-replay.sh (CronJob webhook-replay) with stubbed Kubernetes and GitHub APIs, and
# of the App JWT mode of gh-app-token.sh (agent-config). Needs jq, openssl and python3 (to read the YAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

export WEBHOOK_REPLAY_LIB=1 WORK_DIR="$w/work" NAMESPACE=agents FACTORY_REPO_IDS="100,200" DRY_RUN=false EL_LIVE_URL=""
source "$repo_root/agents/webhook-replay/webhook-replay.sh"
now="$(date +%s)"
iso() { date -u -d "@$(( now + $1 ))" +%FT%TZ; }

# delivery ID GUID OFFSET EVENT ACTION REPO STATUS [redelivery]
delivery() {
  jq -cn --argjson id "$1" --arg g "$2" --arg at "$(iso "$3")" --arg ev "$4" --arg ac "$5" --argjson repo "$6" --argjson st "$7" \
    --arg re "${8:-false}" '{id: $id, guid: $g, delivered_at: $at, redelivery: ($re == "true"), status: "x", status_code: $st,
      event: $ev, action: (if $ac == "" then null else $ac end), installation_id: 1, repository_id: $repo}'
}
base_deliveries() {
  delivery 1  ga  -900  issue_comment created 100 502        # lost -> replayed
  delivery 2  gb  -900  issue_comment created 100 502        # lost, but a run has it -> not replayed
  delivery 3  gc  -1200 issue_comment created 100 502        # lost, then redelivered by hand with success
  delivery 4  gc  -1100 issue_comment created 100 200 true
  delivery 5  gd  -3000 issue_comment created 100 502        # failed 3 times -> alert, no replay
  delivery 6  gd  -2400 issue_comment created 100 502 true
  delivery 7  gd  -1800 issue_comment created 100 0 true
  delivery 8  ge  -900  issue_comment created 300 502        # another repository (route of the OpenBot) -> ignored
  delivery 9  gf  -900  pull_request assigned 100 502        # an action the EventListener does not handle -> ignored
  delivery 10 gg  -900  pull_request closed 200 502          # forwarded action -> replayed
  delivery 11 gh  -900  issue_comment created 100 401        # a 4xx does not get better -> not replayed
  delivery 12 gi  -9000 issues opened 100 502                # before `since` -> alert, no replay
  delivery 13 gj  -900  issues opened 100 502                # replayed 10 minutes ago -> waits
  delivery 14 gk  -800  check_suite completed 100 200        # newest factory delivery is fine (route up)
}
state() { # SINCE LAST_TICK [replayed json]
  jq -cn --arg s "$1" --arg l "$2" --arg r "${3:-{\}}" '{metadata: {resourceVersion: "7"},
    data: {since: $s, last_tick: $l, seen: "{}", replayed: $r, alerted: "{}"}}' > "$w/cm.json"
}
runs_annotations='["gb","factory-123-1",""]'

kapi() { # METHOD PATH OUT [args]
  echo "$1 $2" >> "$w/k8s.log"
  case "$1 $2" in
    "GET /api/v1/namespaces/agents/configmaps/webhook-replay-state")
      [ -s "$w/cm.json" ] || { echo '{}' > "$3"; echo 404; return; }; cp "$w/cm.json" "$3"; echo 200 ;;
    "GET /apis/tekton.dev/v1/"*)
      jq -n --argjson a "$runs_annotations" '{metadata: {}, items: [$a[] | {metadata: {annotations: {"ai-factory/delivery": .}}}] }' > "$3"; echo 200 ;;
    "PUT "*|"POST "*)
      local data; data="$(printf '%s\n' "$@" | sed -n '/^--data$/{n;p}')"
      jq --arg rv "$((RANDOM + 8))" '.metadata.resourceVersion = $rv' <<<"$data" > "$w/cm.json"; echo '{}' > "$3"; echo 200 ;;
  esac
}
gh_jwt() { jwt=test; }
el_live() { echo "${EL_CODE:-200}"; }
gapi() { # METHOD URL OUT HEADERS
  echo "$1 $2" >> "$w/gh.log"
  case "$1" in
    GET)
      if [[ "$2" == *cursor=p2* ]]; then echo '[]' > "$3"; echo 200; return; fi
      jq -s 'sort_by(.delivered_at) | reverse' "$w/deliveries.jsonl" > "$3"
      printf 'HTTP/2 200\r\nLink: <https://api.github.com/app/hook/deliveries?per_page=100&cursor=p2>; rel="next"\r\n\r\n' > "$4"
      echo 200 ;;
    POST) echo '{}' > "$3"; echo 202 ;;
  esac
}
reset() { rm -rf "$w/work" "$w/k8s.log" "$w/gh.log"; mkdir -p "$w/work"; }
posts() { grep -c '^POST .*/attempts$' "$w/gh.log" 2>/dev/null || true; }

# ------------------------------------------------------------------------------------------- tick 1: replays
reset; base_deliveries > "$w/deliveries.jsonl"
state "$(( now - 7200 ))" "$(( now - 600 ))" "{\"gj\": $(( now - 600 ))}"
tick > "$w/out1.txt" 2>&1; rc=$?
grep -q '^POST .*/app/hook/deliveries/1/attempts$' "$w/gh.log" && ok "a failed issue_comment delivery is replayed" || bad "lost delivery not replayed"
grep -q '^POST .*/app/hook/deliveries/10/attempts$' "$w/gh.log" && ok "a failed pull_request.closed of a factory repository is replayed" || bad "pull_request.closed not replayed"
[ "$(posts)" = 2 ] && ok "nothing else is replayed (has a run, redelivered, 3 failures, other repo, 4xx, old, recent replay)" \
  || { bad "expected 2 replays, got $(posts)"; cat "$w/gh.log"; }
grep -q 'lost but has a run, not replayed: issue_comment.created gb' "$w/out1.txt" && ok "a delivery whose run exists is not replayed" || bad "run not seen"
grep -q 'ALERT delivery failed 3 times.*gd' "$w/out1.txt" && ok "the third failure of a delivery is an alert" || bad "no alert for gd"
grep -q 'ALERT lost delivery older than the watch.*gi' "$w/out1.txt" && ok "a lost delivery from before the watch is reported, not replayed" || bad "no alert for gi"
grep -q 'waiting (replayed-recently).*gj' "$w/out1.txt" && ok "a delivery replayed recently waits" || bad "gj not waiting"
grep -q 'ge\|gf\|gh' "$w/out1.txt" && bad "other repo / action / 4xx mentioned" || ok "other repositories, unforwarded actions and 4xx are not lost deliveries"
[ "$rc" = 2 ] && ok "an alert fails the job" || bad "exit code $rc, expected 2"
grep -q 'cursor=p2' "$w/gh.log" && ok "the delivery list is paged" || bad "no second page"
jq -e '.data.seen | fromjson | has("gb") and (has("factory-123-1") | not)' "$w/cm.json" >/dev/null && ok "the state keeps the deliveries of the runs (in-cluster events left out)" || bad "seen not saved"
jq -e --argjson n "$now" '.data.replayed | fromjson | .ga >= $n and .gg >= $n' "$w/cm.json" >/dev/null && ok "replays are recorded" || bad "replays not recorded"

# ------------------------------------------------------------------------------------------- tick 2: no duplicates
# GitHub lists the replay of ga (now a success); the replay of gg failed again and has not created a run
cp "$w/cm.json" "$w/cm-after1.json"
rm -f "$w/gh.log" "$w/k8s.log"; rm -rf "$w/work"; mkdir -p "$w/work"
{ base_deliveries; delivery 20 ga -100 issue_comment created 100 200 true; delivery 21 gg -100 pull_request closed 200 502 true; } > "$w/deliveries.jsonl"
runs_annotations='["gb","ga"]'
tick > "$w/out2.txt" 2>&1; rc=$?
[ "$(posts)" = 0 ] && ok "second tick: no replay into a duplicate (replayed delivery has a run, the other was replayed just now)" || { bad "second tick replayed $(posts)"; cat "$w/gh.log"; }
grep -q 'ALERT' "$w/out2.txt" && bad "an alert was repeated" || ok "an alert is reported once"
[ "$rc" = 0 ] && ok "second tick succeeds" || bad "second tick exit $rc"

# ------------------------------------------------------------------------------------------- the run of a replay
# The replay of ga started a run that has since been pruned: `seen` still knows it, the delivery is not replayed again
rm -f "$w/gh.log"; rm -rf "$w/work"; mkdir -p "$w/work"
runs_annotations='[]'
{ base_deliveries | grep -v '"id":1,'; delivery 1 ga -900 issue_comment created 100 502; } > "$w/deliveries.jsonl"
state "$(( now - 7200 ))" "$(( now - 600 ))"; jq --argjson n "$now" '.data.seen = ({ga: $n} | tojson)' "$w/cm.json" > "$w/cm2" && mv "$w/cm2" "$w/cm.json"
tick > "$w/out3.txt" 2>&1
grep -q '/deliveries/1/attempts' "$w/gh.log" && bad "a delivery whose run was pruned was replayed" || ok "a delivery whose run was pruned is not replayed (state)"

# ------------------------------------------------------------------------------------------- route down, dry run, gap
std_state() { state "$(( now - 7200 ))" "$(( now - ${1:-600} ))" "{\"gj\": $(( now - 600 ))}"; }
runs_annotations='["gb"]'
reset; { base_deliveries; delivery 30 gz -60 issue_comment created 100 502; } > "$w/deliveries.jsonl"
std_state
tick > "$w/out4.txt" 2>&1
[ "$(posts)" = 0 ] && grep -q 'not replayed now (the newest factory delivery failed' "$w/out4.txt" \
  && ok "nothing is replayed while the newest factory delivery has just failed" || bad "replayed while the route is down"

reset; base_deliveries > "$w/deliveries.jsonl"; std_state
EL_CODE=503 tick > "$w/out5.txt" 2>&1
[ "$(posts)" = 0 ] && grep -q 'the EventListener does not answer (HTTP 503)' "$w/out5.txt" \
  && ok "nothing is replayed while the EventListener does not answer" || bad "replayed with the EventListener down"

reset; base_deliveries > "$w/deliveries.jsonl"; std_state
DRY_RUN=true tick > "$w/out6.txt" 2>&1
[ "$(posts)" = 0 ] && [ "$(grep -c 'would replay' "$w/out6.txt")" = 2 ] && ok "DRY_RUN only logs the replays" || bad "dry run posted or logged wrong"
grep -q '"dry_run":true' "$w/out6.txt" && ok "summary line with counts" || bad "no summary"

reset; base_deliveries > "$w/deliveries.jsonl"; std_state 4000
tick > "$w/out7.txt" 2>&1
[ "$(posts)" = 0 ] && grep -q 'watching from now on' "$w/out7.txt" && ok "after a gap longer than SEEN_WINDOW nothing older is replayed" || bad "replayed after a gap"

reset; base_deliveries > "$w/deliveries.jsonl"; rm -f "$w/cm.json"
tick > "$w/out8.txt" 2>&1
[ "$(posts)" = 0 ] && grep -q '^POST /api/v1/namespaces/agents/configmaps$' "$w/k8s.log" && ok "first tick: creates its state, replays nothing" || bad "first tick wrong"

reset; base_deliveries > "$w/deliveries.jsonl"; std_state
MAX_REPLAYS=1 tick > "$w/out9.txt" 2>&1
[ "$(posts)" = 1 ] && grep -q 'over MAX_REPLAYS=1' "$w/out9.txt" && ok "MAX_REPLAYS caps the replays of a tick" || bad "MAX_REPLAYS not applied"

# A long watch: the list is read only READ_HOURS back; a lost delivery about to leave that window is reported, not replayed
reset; { base_deliveries | grep -v '"guid":"gi"'; delivery 40 gx -19000 issues opened 100 502; delivery 41 gy -30000 issues opened 100 502; } > "$w/deliveries.jsonl"
state "$(( now - 86400 ))" "$(( now - 600 ))" "{\"gj\": $(( now - 600 ))}"
tick > "$w/out10.txt" 2>&1
grep -q 'ALERT lost delivery older than 5 h, no more replays: issues.opened gx' "$w/out10.txt" && ! grep -q '/deliveries/40/attempts' "$w/gh.log" \
  && ok "a lost delivery near the end of READ_HOURS is reported once, not replayed" || bad "expiring delivery: $(cat "$w/out10.txt")"
grep -q 'gy' "$w/out10.txt" && bad "a delivery older than READ_HOURS was looked at" || ok "the list is read only READ_HOURS back"
grep -q '"factory_deliveries":' "$w/out10.txt" && grep -q '"watch_fully_read":true' "$w/out10.txt" && ok "summary counts factory deliveries and whether the watch was read" || bad "summary fields missing"

# MAX_PAGES reached before `since`: logged with the time reached, and the summary says the watch was not fully read
reset; base_deliveries > "$w/deliveries.jsonl"; state "$(( now - 14400 ))" "$(( now - 600 ))"
MAX_PAGES=1 tick > "$w/out11.txt" 2>&1
grep -q 'delivery list cut at MAX_PAGES=1: reached ' "$w/out11.txt" && grep -q '"watch_fully_read":false' "$w/out11.txt" \
  && ok "a cut list says how far it reached" || bad "cut list: $(cat "$w/out11.txt")"

# ------------------------------------------------------------------------------------------- App JWT
cm="$repo_root/agents/configmap-agent-config.yaml"
python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["data"]["gh-app-token.sh"], end="")' "$cm" > "$w/gh-app-token.sh"
openssl genrsa -traditional -out "$w/key.pem" 2048 2>/dev/null
out="$(GH_APP_JWT_ONLY=1 GITHUB_APP_ID=42 GITHUB_APP_PRIVATE_KEY="$(cat "$w/key.pem")" bash "$w/gh-app-token.sh" 2>&1)"
if [[ "$out" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] \
  && [ "$(cut -d. -f2 <<<"$out" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -r .iss)" = 42 ]; then ok "GH_APP_JWT_ONLY prints a signed App JWT"
else bad "GH_APP_JWT_ONLY output: $out"; fi
key_line="$(sed -n 2p "$w/key.pem")"
grep -qF "$key_line" <<<"$out" && bad "the private key leaks into the output" || ok "the private key is not printed"
cat "$w"/out*.txt | grep -qF "$key_line" && bad "the private key is in the job log" || ok "the private key is not in the job log"

# FACTORY_REPO_IDS="*": every repository of the installation (fan-out of `@ai` commands, infrastructure#2126)
{ base_deliveries; } > "$w/star.jsonl"; jq -s . "$w/star.jsonl" > "$w/star.json"
echo '{"seen":{}}' > "$w/star-state.json"
n_listed="$(FACTORY_REPO_IDS="100,200" classify "$w/star.json" "$w/star-state.json" "$now" "$(( now - 100000 ))" | jq -s 'map(select(.repo == 300)) | length')"
n_star="$(FACTORY_REPO_IDS="*" classify "$w/star.json" "$w/star-state.json" "$now" "$(( now - 100000 ))" | jq -s 'map(select(.repo == 300)) | length')"
[ "$n_listed" = 0 ] && [ "$n_star" = 1 ] && ok "* takes in a repository outside the list" || bad "repo 300: listed $n_listed, * $n_star"

# ROUTE_SHARED_REPO_IDS: a failed delivery of a repository that also has another route (OpenBot) never marks the factory route
# down and is replayed after the others
{ delivery 31 sa -400 issue_comment created 100 502; delivery 32 sb -500 issue_comment created 300 502; } | jq -s "map(. + {at: (.delivered_at | fromdateiso8601)})" > "$w/shared.json"
[ -n "$(FACTORY_REPO_IDS='*' ROUTE_SHARED_REPO_IDS='' route_down "$w/shared.json" "$now" && echo down)" ] && ok "without shared repos a recent failure marks the route down" || bad "route_down baseline"
FACTORY_REPO_IDS='100' ROUTE_SHARED_REPO_IDS='100' route_down "$w/shared.json" "$now" && bad "shared repo failure marked the route down" || ok "a shared repository does not mark the route down"
first="$(FACTORY_REPO_IDS='*' ROUTE_SHARED_REPO_IDS='300' classify "$w/shared.json" "$w/star-state.json" "$now" "$(( now - 100000 ))" | head -1 | jq -r .repo)"
[ "$first" = 100 ] && ok "shared repository replays come last" || bad "order: first repo $first"

# FACTORY_PR_ACTIONS default covers every pull_request action handled by eventlistener-new-issue.yaml
{
  delivery 50 p1 -900 pull_request opened 100 502
  delivery 51 p2 -900 pull_request ready_for_review 100 502
  delivery 52 p3 -900 pull_request synchronize 100 502
  delivery 53 p4 -900 pull_request auto_merge_enabled 100 502
  delivery 54 p5 -900 pull_request auto_merge_disabled 100 502
  delivery 55 p6 -900 pull_request assigned 100 502
  delivery 56 p7 -900 pull_request edited 100 502
} | jq -s "map(. + {at: (.delivered_at | fromdateiso8601)})" > "$w/pr-actions.json"
replayed_pr="$(FACTORY_REPO_IDS='100' classify "$w/pr-actions.json" "$w/star-state.json" "$now" "$(( now - 100000 ))" | jq -r '[.action, .verdict] | join(":")' | tr -d '\r' | sort | tr '\n' ' ')"
want_pr="auto_merge_disabled:replay auto_merge_enabled:replay opened:replay ready_for_review:replay synchronize:replay "
[ "$replayed_pr" = "$want_pr" ] && ok "FACTORY_PR_ACTIONS replays opened, ready_for_review, synchronize and auto_merge actions" || bad "pr actions: $replayed_pr"
# route_down must use the same FACTORY_PR_ACTIONS filter as classify (#319): a failed unhandled PR action
# must not quiet the route for ROUTE_QUIET_SECONDS
{
  delivery 60 ua -100 pull_request assigned 100 502
  delivery 61 ue -200 pull_request edited 100 502
} | jq -s "map(. + {at: (.delivered_at | fromdateiso8601)})" > "$w/pr-unhandled.json"
FACTORY_REPO_IDS='100' route_down "$w/pr-unhandled.json" "$now" && bad "unhandled PR action marked the route down" || ok "unhandled pull_request actions do not mark the route down"
{
  delivery 62 so -100 pull_request synchronize 100 502
} | jq -s "map(. + {at: (.delivered_at | fromdateiso8601)})" > "$w/pr-handled.json"
[ -n "$(FACTORY_REPO_IDS='100' route_down "$w/pr-handled.json" "$now" && echo down)" ] && ok "handled pull_request action still marks the route down" || bad "handled PR action did not mark the route down"
missing_el="$(python3 - "$repo_root/tekton/eventlistener-new-issue.yaml" "$FACTORY_PR_ACTIONS" <<'PY'
import re, sys, yaml
el = yaml.safe_load(open(sys.argv[1]))
have = set(sys.argv[2].split())
need = set()
for t in el.get("spec", {}).get("triggers", []):
    ev_types = []
    filters = []
    for ic in t.get("interceptors", []):
        for p in ic.get("params", []):
            if p.get("name") == "eventTypes" and isinstance(p.get("value"), list):
                ev_types.extend(p["value"])
            if p.get("name") == "filter" and isinstance(p.get("value"), str):
                filters.append(p["value"])
    if "pull_request" in ev_types:
        for f in filters:
            for m in re.finditer(r"body\.action\s+in\s+\[([^\]]+)\]", f):
                need.update(re.findall(r"'([^']+)'", m.group(1)))
print(" ".join(sorted(need - have)))
PY
)"
missing_el="$(tr -d '\r' <<<"$missing_el")"
[ -z "$missing_el" ] && ok "FACTORY_PR_ACTIONS covers all pull_request actions in eventlistener-new-issue.yaml" || bad "missing EventListener PR actions: $missing_el"

# An empty action must keep its column; otherwise the repository ID becomes the action and the replay ID shifts.
reset; delivery 15 gz -900 issues "" 100 502 > "$w/deliveries.jsonl"
state "$(( now - 7200 ))" "$(( now - 600 ))"
tick > "$w/empty-action.txt" 2>&1
grep -q '^POST .*/app/hook/deliveries/15/attempts$' "$w/gh.log" \
  && grep -q 'replayed: issues gz (repository 100, 1 attempt(s), last HTTP 502' "$w/empty-action.txt" \
  && ok "an empty action keeps the repository and replay ID in their columns" || bad "empty action: $(cat "$w/empty-action.txt")"

exit $fail
