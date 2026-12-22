#!/usr/bin/env bash
# Replays webhook deliveries of the factory route that never arrived (CronJob webhook-replay, every 10 minutes).
# GitHub does not retry a failed delivery. When the EventListener or the tunnel is down, the relay Worker
# (github-openbot-relay in Majowka/infrastructure, route factory) answers 502 and an `@ai` command, a review, a check_suite
# or a new issue is lost. One tick:
#   1. reads its state (ConfigMap STATE_CM, created by this job): the deliveries that already have a run (`seen`), the
#      deliveries it replayed, the ones it alerted about, and `since`, the start of the time it has watched without a gap;
#   2. lists the PipelineRuns (metadata only) and adds the annotation ai-factory/delivery of every run to `seen` (the
#      TriggerBindings put the X-GitHub-Delivery header there; resumes keep it). Runs are deleted 1 h after they end
#      (run-pruner), so `seen` is what still knows them later. A gap of more than SEEN_WINDOW_MINUTES between ticks
#      (job down, state lost) restarts `since`: a run created and pruned during the gap could have been missed;
#   3. lists the App's deliveries (GET /app/hook/deliveries, App JWT, newest first, at most MAX_PAGES pages of 100) back to
#      the latest of: READ_HOURS ago, `since` minus SINCE_MARGIN_MINUTES, LOOKBACK_HOURS ago. The App's webhook also
#      serves the relay's other routes, so most of the list is not the factory's: it is read only as far as it matters.
#      The deliveries are grouped by GUID (a redelivery keeps the GUID of the original);
#   4. a delivery is lost when its event goes through the factory route (repository in FACTORY_REPO_IDS, or any repository when it is `*`, event in
#      FACTORY_EVENTS, pull_request only with an action in FACTORY_PR_ACTIONS, the same lists as the Worker) and every
#      attempt failed with 5xx or no answer (a 4xx, such as a bad signature, never gets better and is not replayed);
#   5. a lost delivery is replayed (POST /app/hook/deliveries/{id}/attempts) when it is newer than `since`, has no run
#      in `seen`, was not replayed in the last REPLAY_GAP_MINUTES, its last attempt is at least MIN_AGE_SECONDS old and
#      it failed fewer than MAX_ATTEMPTS times. At most MAX_REPLAYS per tick (GitHub: 500 content writes per hour).
#      Nothing is replayed while the route looks down: the EventListener does not answer EL_LIVE_URL, or the newest
#      factory delivery failed less than ROUTE_QUIET_SECONDS ago (it would only burn the attempts);
#   6. a lost delivery that failed MAX_ATTEMPTS times is reported once (log line ALERT, the Job fails), so is a lost
#      delivery older than `since`, which it cannot replay without the risk of a second run (manual Redeliver in the App
#      settings after checking that it has no run).
# The replayed delivery goes through the Worker again with all its filters (echo of the own bot, #2102) and through the
# EventListener (signature, CEL); the run names are fixed per comment / review / issue, so even a replay that slips past
# `seen` while the run still exists is refused by Tekton.
# DRY_RUN=true (observation): everything except the POST, which is logged as "would replay". The state is still kept,
# so `since` covers the observation time when replays are switched on.
# The App private key is only read by gh-app-token.sh and never printed.
# Sourcing the script with WEBHOOK_REPLAY_LIB=1 only defines the functions (agents/tests/webhook-replay-test.sh).
set -uo pipefail

DRY_RUN="${DRY_RUN:-true}"
FACTORY_REPO_IDS="${FACTORY_REPO_IDS:-}"
FACTORY_EVENTS="${FACTORY_EVENTS:-issues issue_comment pull_request pull_request_review pull_request_review_comment check_suite}"
FACTORY_PR_ACTIONS="${FACTORY_PR_ACTIONS:-closed reopened labeled unlabeled opened ready_for_review synchronize auto_merge_enabled auto_merge_disabled}"
LOOKBACK_HOURS="${LOOKBACK_HOURS:-72}"
# Safety limit only: the list is read by time (back to the cutoff), 100 pages = 10000 deliveries, far above READ_HOURS of traffic
MAX_PAGES="${MAX_PAGES:-100}"
MAX_REPLAYS="${MAX_REPLAYS:-5}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
MIN_AGE_SECONDS="${MIN_AGE_SECONDS:-300}"
REPLAY_GAP_MINUTES="${REPLAY_GAP_MINUTES:-30}"
SEEN_WINDOW_MINUTES="${SEEN_WINDOW_MINUTES:-30}"
ROUTE_QUIET_SECONDS="${ROUTE_QUIET_SECONDS:-900}"
# Repositories whose deliveries also go through another route of the relay (infrastructure: OpenBot). A failed delivery
# there may not be the factory's: it never decides "the factory route is down", and its replays go after all others, so
# it cannot use up MAX_REPLAYS ahead of a command of another repository.
ROUTE_SHARED_REPO_IDS="${ROUTE_SHARED_REPO_IDS:-}"
EL_LIVE_URL="${EL_LIVE_URL-http://el-new-issue:8080/live}"
STATE_CM="${STATE_CM:-webhook-replay-state}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
# The list is read back to `since` minus this margin (lost deliveries just before the watch are still reported), and never
# further than LOOKBACK_HOURS
SINCE_MARGIN_MINUTES="${SINCE_MARGIN_MINUTES:-60}"
# How far back the list is read at most. A lost delivery older than READ_HOURS minus one hour that is still lost is
# reported once (ALERT "expiring") and not replayed any more: an `@ai` command hours late would surprise more than help.
READ_HOURS="${READ_HOURS:-6}"
oldest=""
W="${WORK_DIR:-/tmp/webhook-replay}"
mkdir -p "$W"

sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
k8s="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
ns="${NAMESPACE:-$(cat "$sa/namespace" 2>/dev/null)}"
log() { echo "$(date -u +%FT%TZ) $*"; }

# kapi METHOD PATH OUTFILE [curl args]: prints the HTTP code (000 = no response)
kapi() {
  local method="$1" path="$2" out="$3" code; shift 3
  code="$(curl_bearer "$(cat "$sa/token")" -sS --connect-timeout 10 --max-time 60 --cacert "$sa/ca.crt" \
    -o "$out" -w '%{http_code}' -X "$method" "${k8s}${path}" "$@" 2>/dev/null)" || true
  echo "${code:-000}"
}
# App JWT (10 minutes) from gh-app-token.sh in agent-config
jwt=""
gh_jwt() { jwt="$(GH_APP_JWT_ONLY=1 bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" && [ -n "$jwt" ]; }
# curl_bearer TOKEN [curl args]: curl with the Authorization header read from a 0600 temp file (-H @file), so the token never
# shows in the process list (argv); the file is removed right after the call. printf is a builtin: no argv either.
if ! declare -F curl_bearer >/dev/null; then
curl_bearer() {
  local _t="$1" _hf _rc; shift
  _hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$_t" > "$_hf" || { rm -f "$_hf"; return 1; }
  curl -q -H @"$_hf" "$@"; _rc=$?
  rm -f "$_hf"; return "$_rc"
}
fi
# gapi METHOD URL OUTFILE HEADERFILE: prints the HTTP code
gapi() {
  local code
  : > "$4"
  code="$(curl_bearer "$jwt" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' -X "$1" -D "$4" -o "$3" -w '%{http_code}' "$2" 2>/dev/null)" || true
  echo "${code:-000}"
}
# el_live: prints the HTTP code of the EventListener (200 when no URL is set)
el_live() {
  local code
  [ -n "$EL_LIVE_URL" ] || { echo 200; return; }
  code="$(curl -q -sS --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' "$EL_LIVE_URL" 2>/dev/null)" || true
  echo "${code:-000}"
}
# next_link HEADERFILE: the URL of rel="next" in the Link header (empty on the last page)
next_link() { tr -d '\r' < "$1" | awk 'tolower($1) == "link:"' | tr ',' '\n' | sed -nE 's/.*<([^>]+)>; *rel="next".*/\1/p' | head -1; }

# load_state: $W/state.json = {rv, since, last_tick, seen: {guid: epoch}, replayed: {guid: epoch}, alerted: {guid: epoch}}
load_state() {
  local code
  code="$(kapi GET "/api/v1/namespaces/${ns}/configmaps/${STATE_CM}" "$W/cm.json")"
  case "$code" in
    200) jq '{rv: .metadata.resourceVersion, since: ((.data.since // "0") | tonumber), last_tick: ((.data.last_tick // "0") | tonumber),
          seen: ((.data.seen // "{}") | fromjson), replayed: ((.data.replayed // "{}") | fromjson),
          alerted: ((.data.alerted // "{}") | fromjson)}' "$W/cm.json" > "$W/state.json" || return 1 ;;
    404) echo '{"rv": null, "since": 0, "last_tick": 0, "seen": {}, "replayed": {}, "alerted": {}}' > "$W/state.json" ;;
    *) log "could not read ConfigMap ${STATE_CM} (HTTP ${code})" >&2; return 1 ;;
  esac
}
# save_state: writes $W/state.json back (create or update with the resourceVersion read: a concurrent writer loses)
save_state() {
  local code body
  body="$(jq -c --arg n "$STATE_CM" --arg ns "$ns" '{apiVersion: "v1", kind: "ConfigMap",
      metadata: ({name: $n, namespace: $ns, labels: {"app.kubernetes.io/part-of": "ai-factory"}} + (if .rv then {resourceVersion: .rv} else {} end)),
      data: {since: (.since | tostring), last_tick: (.last_tick | tostring), seen: (.seen | tojson),
             replayed: (.replayed | tojson), alerted: (.alerted | tojson)}}' "$W/state.json")"
  if [ "$(jq -r '.rv // ""' "$W/state.json")" = "" ]; then
    code="$(kapi POST "/api/v1/namespaces/${ns}/configmaps" "$W/cm-out.json" -H 'Content-Type: application/json' --data "$body")"
  else
    code="$(kapi PUT "/api/v1/namespaces/${ns}/configmaps/${STATE_CM}" "$W/cm-out.json" -H 'Content-Type: application/json' --data "$body")"
  fi
  case "$code" in 200|201) return 0 ;; esac
  log "could not write ConfigMap ${STATE_CM} (HTTP ${code}): $(jq -r '.message // .' "$W/cm-out.json" 2>/dev/null)" >&2
  return 1
}
# run_deliveries OUTFILE: the ai-factory/delivery annotations of all PipelineRuns, one per line (metadata only, paged)
run_deliveries() {
  local cont="" code
  : > "$1"
  while :; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?limit=200${cont:+&continue=$cont}" "$W/runs.json" \
      -H 'Accept: application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1,application/json')"
    [ "$code" = 200 ] || { log "could not list PipelineRuns (HTTP ${code})" >&2; return 1; }
    jq -r '.items[] | .metadata.annotations["ai-factory/delivery"] // empty | select(. != "")' "$W/runs.json" >> "$1"
    cont="$(jq -r '.metadata.continue // "" | @uri' "$W/runs.json")"
    [ -n "$cont" ] || return 0
  done
}
# list_deliveries OUTFILE CUTOFF: the App's deliveries back to CUTOFF (epoch) as one JSON array; 0 = ok, 1 = failed,
# 2 = GitHub refused (403 / 429: nothing more this tick). The App's webhook serves other routes too (the relay's OpenBot
# route), so the list is much longer than the factory's share of it: it is read only as far back as it can matter.
list_deliveries() {
  local url="${GITHUB_API}/app/hook/deliveries?per_page=100" page=0 code cutoff="$2"
  : > "$W/deliveries.jsonl"
  while [ -n "$url" ] && [ "$page" -lt "$MAX_PAGES" ]; do
    page=$((page + 1))
    code="$(gapi GET "$url" "$W/page.json" "$W/page.headers")"
    case "$code" in
      200) ;;
      403|429) log "GitHub refused the delivery list (HTTP ${code}), next tick" >&2; return 2 ;;
      *) log "could not list deliveries (HTTP ${code}): $(jq -r '.message // .' "$W/page.json" 2>/dev/null)" >&2; return 1 ;;
    esac
    jq -c '.[] | . + {at: (.delivered_at | sub("\\.[0-9]+"; "") | sub("[+-]00:00$"; "Z") | fromdateiso8601)}' "$W/page.json" >> "$W/deliveries.jsonl"
    # Newest first: once the last item of the page is older than the cutoff, the rest is too
    [ "$(jq -r --argjson c "$cutoff" 'if length == 0 then "stop" elif (.[-1].delivered_at | sub("\\.[0-9]+"; "")
        | sub("[+-]00:00$"; "Z") | fromdateiso8601) < $c then "stop" else "more" end' "$W/page.json")" = more ] || { url=""; break; }
    url="$(next_link "$W/page.headers")"
  done
  log "delivery list: read ${page} request(s), back to $(date -u -d "@$cutoff" +%FT%TZ)"
  if [ -n "$url" ]; then
    oldest="$(jq -s 'map(.at) | min // 0' "$W/deliveries.jsonl")"
    log "delivery list cut at MAX_PAGES=${MAX_PAGES}: reached $(date -u -d "@$oldest" +%FT%TZ), not back to $(date -u -d "@$cutoff" +%FT%TZ)"
  fi
  jq -s --argjson c "$cutoff" '[.[] | select(.at >= $c)]' "$W/deliveries.jsonl" > "$1"
}

# classify DELIVERIES STATE NOW SINCE: one JSON object per lost factory delivery:
#   {guid, id (of the attempt to replay), event, action, repo, first, last, attempts, verdict}
#   verdict: has-run | before-since | expiring | gave-up | replayed-recently | too-recent | replay
classify() {
  jq -c --slurpfile st "$2" --argjson now "$3" --argjson since "$4" \
    --arg repos "$FACTORY_REPO_IDS" --arg events "$FACTORY_EVENTS" --arg pr_actions "$FACTORY_PR_ACTIONS" \
    --argjson max_attempts "$MAX_ATTEMPTS" --argjson min_age "$MIN_AGE_SECONDS" --argjson gap "$((REPLAY_GAP_MINUTES * 60))" \
    --argjson expire "$(( (READ_HOURS - 1) * 3600 ))" '
    ($repos == "*") as $all
    | ($repos | split(",") | map(select(. != "" and . != "*") | tonumber)) as $repos
    | ($events | split(" ") | map(select(. != ""))) as $events
    | ($pr_actions | split(" ") | map(select(. != ""))) as $pr_actions
    | $st[0] as $st
    | def failed: (.status_code // 0) as $c | $c == 0 or $c >= 500;
    group_by(.guid)[]
    | sort_by(.at) as $a
    | ($a | map(select(.redelivery | not)) | first) as $orig
    # The original attempt must be in the window: without it the number of attempts is not known
    | select($orig != null)
    | select(($all or ($repos | index($orig.repository_id)) != null) and ($events | index($orig.event)) != null
        and ($orig.event != "pull_request" or ($pr_actions | index($orig.action // "")) != null))
    | select(all($a[]; failed))
    | {guid: $orig.guid, id: $a[-1].id, event: $orig.event, action: ($orig.action // ""), repo: $orig.repository_id,
       first: $orig.at, last: $a[-1].at, attempts: ($a | length), status: ($a[-1].status_code // 0)}
    | .verdict = (if $st.seen[.guid] != null then "has-run"
        elif .first < $since then "before-since"
        elif .first < $now - $expire then "expiring"
        elif .attempts >= $max_attempts then "gave-up"
        elif ($st.replayed[.guid] // 0) > $now - $gap then "replayed-recently"
        elif .last > $now - $min_age then "too-recent"
        else "replay" end)' "$1" \
    | jq -c -s --arg shared "$ROUTE_SHARED_REPO_IDS" '
        ($shared | split(",") | map(select(. != ""))) as $shared
        | sort_by(.repo as $r | if ($shared | index($r | tostring)) != null then 1 else 0 end)[]'
}
# route_down DELIVERIES NOW: true when the newest factory delivery failed less than ROUTE_QUIET_SECONDS ago
route_down() {
  jq -e --argjson now "$2" --argjson quiet "$ROUTE_QUIET_SECONDS" --arg repos "$FACTORY_REPO_IDS" --arg events "$FACTORY_EVENTS" --arg pr_actions "$FACTORY_PR_ACTIONS" --arg shared "$ROUTE_SHARED_REPO_IDS" '
    ($shared | split(",") | map(select(. != ""))) as $shared | ($repos == "*") as $all | ($repos | split(",") | map(select(. != "" and . != "*") | tonumber)) as $repos | ($events | split(" ")) as $events | ($pr_actions | split(" ") | map(select(. != ""))) as $pr_actions
    | [.[] | select(.repository_id as $r | .event as $e | .action as $a | ($shared | index($r | tostring)) == null and ($all or ($repos | index($r)) != null) and ($events | index($e)) != null and ($e != "pull_request" or ($pr_actions | index($a // "")) != null))]
    | max_by(.at) // null
    | . != null and ((.status_code // 0) == 0 or .status_code >= 500) and .at > $now - $quiet' "$1" >/dev/null
}

# tick: one pass; exit code 0 = fine, 1 = an error (the Job fails), 2 = an alert (the Job fails)
tick() {
  local now code since rc=0 replayed=0 alert=0 n verdict guid id event action repo attempts status first
  now="$(date +%s)"
  load_state || return 1
  # A gap (job down, state lost): runs may have been created and pruned unseen, so the watch starts again
  since="$(jq -r --argjson now "$now" --argjson w "$((SEEN_WINDOW_MINUTES * 60))" \
    'if .since == 0 or .last_tick == 0 or $now - .last_tick > $w then $now else .since end' "$W/state.json")"
  [ "$since" = "$now" ] && log "watching from now on (first tick or a gap since the last one)"
  run_deliveries "$W/run-deliveries.txt" || return 1
  # Add the deliveries of the current runs to `seen` (the first time a delivery was seen is kept); forget what is older
  # than the delivery list can reach
  jq --argjson now "$now" --argjson since "$since" --rawfile d "$W/run-deliveries.txt" --argjson keep "$(( (LOOKBACK_HOURS + 1) * 3600 ))" '
    .since = $since | .last_tick = $now
    | .seen = (([$d | split("\n")[] | select(. != "" and (startswith("factory-") | not)) | {key: ., value: $now}] | from_entries) + .seen)
    | .seen |= with_entries(select(.value > $now - $keep))
    | .replayed |= with_entries(select(.value > $now - $keep))
    | .alerted |= with_entries(select(.value > $now - $keep))' "$W/state.json" > "$W/state.new" && mv "$W/state.new" "$W/state.json" || return 1

  if ! gh_jwt; then log "could not sign an App JWT" >&2; save_state; return 1; fi
  local cutoff=$(( since - SINCE_MARGIN_MINUTES * 60 ))
  [ "$cutoff" -ge $(( now - LOOKBACK_HOURS * 3600 )) ] || cutoff=$(( now - LOOKBACK_HOURS * 3600 ))
  [ "$cutoff" -ge $(( now - READ_HOURS * 3600 )) ] || cutoff=$(( now - READ_HOURS * 3600 ))
  oldest=""
  list_deliveries "$W/deliveries.json" "$cutoff"; code=$?
  if [ "$code" != 0 ]; then save_state || true; return 1; fi
  classify "$W/deliveries.json" "$W/state.json" "$now" "$since" > "$W/lost.jsonl"

  local down=""
  if route_down "$W/deliveries.json" "$now"; then down="the newest factory delivery failed less than ${ROUTE_QUIET_SECONDS}s ago"
  else
    # Any answer below 500 means the EventListener is up (the path may differ between Tekton Triggers versions)
    code="$(el_live)"; case "$code" in 000|5??) down="the EventListener does not answer (HTTP ${code})" ;; esac
  fi

  while IFS= read -r d; do
    IFS=$'\x1f' read -r verdict guid id event action repo attempts status first < <(jq -r \
      '[.verdict, .guid, .id, .event, .action, .repo, .attempts, .status, (.first | todate)] | join("\u001f")' <<<"$d")
    local what="${event}${action:+.$action} ${guid} (repository ${repo}, ${attempts} attempt(s), last HTTP ${status}, first ${first})"
    case "$verdict" in
      has-run) log "lost but has a run, not replayed: ${what}" ;;
      before-since|expiring|gave-up)
        if [ "$(jq -r --arg g "$guid" '.alerted[$g] // ""' "$W/state.json")" = "" ]; then
          if [ "$verdict" = gave-up ]; then log "ALERT delivery failed ${attempts} times, no more replays: ${what}"
          elif [ "$verdict" = expiring ]; then log "ALERT lost delivery older than $((READ_HOURS - 1)) h, no more replays: ${what}; redeliver it by hand if still wanted"
          else log "ALERT lost delivery older than the watch (since $(date -u -d "@$since" +%FT%TZ)), not replayed: ${what}; redeliver it by hand if it has no run"; fi
          alert=1
          jq --arg g "$guid" --argjson now "$now" '.alerted[$g] = $now' "$W/state.json" > "$W/state.new" && mv "$W/state.new" "$W/state.json"
        fi ;;
      replayed-recently|too-recent) log "lost, waiting (${verdict}): ${what}" ;;
      replay)
        if [ -n "$down" ]; then log "lost, not replayed now (${down}): ${what}"; continue; fi
        if [ "$replayed" -ge "$MAX_REPLAYS" ]; then log "lost, over MAX_REPLAYS=${MAX_REPLAYS} this tick: ${what}"; continue; fi
        replayed=$((replayed + 1))
        if [ "$DRY_RUN" = true ]; then log "would replay: ${what}"; continue; fi
        code="$(gapi POST "${GITHUB_API}/app/hook/deliveries/${id}/attempts" "$W/post.json" "$W/post.headers")"
        case "$code" in
          202|200|201)
            log "replayed: ${what}"
            jq --arg g "$guid" --argjson now "$now" '.replayed[$g] = $now' "$W/state.json" > "$W/state.new" && mv "$W/state.new" "$W/state.json" ;;
          403|429) log "GitHub refused the replay (HTTP ${code}), next tick: ${what}" >&2; rc=1; break ;;
          *) log "could not replay (HTTP ${code}): ${what}: $(jq -r '.message // .' "$W/post.json" 2>/dev/null)" >&2; rc=1 ;;
        esac ;;
    esac
  done < "$W/lost.jsonl"

  n="$(jq -s 'group_by(.verdict) | map({key: .[0].verdict, value: length}) | from_entries' "$W/lost.jsonl")"
  log "summary: $(jq -c --argjson d "$(jq length "$W/deliveries.json")" --argjson s "$(jq '.seen | length' "$W/state.json")" \
    --argjson r "$replayed" --arg dry "$DRY_RUN" --arg down "$down" --arg cut "$oldest" --argjson since "$since" \
    --argjson factory "$(jq --arg repos "$FACTORY_REPO_IDS" '($repos == "*") as $all | ($repos | split(",") | map(select(. != "*") | tonumber)) as $r
      | [.[] | .repository_id as $x | select($all or ($r | index($x)))] | length' "$W/deliveries.json")" \
    '{deliveries: $d, factory_deliveries: $factory, runs_seen: $s, lost: ., replayed: $r, dry_run: ($dry == "true"),
      route_down: ($down != ""), watch_fully_read: ($cut == "" or ($cut | tonumber) <= $since)}' <<<"$n")"
  save_state || return 1
  [ "$alert" = 0 ] || return 2
  return "$rc"
}

[ -z "${WEBHOOK_REPLAY_LIB:-}" ] || return 0
log "webhook-replay: factory repositories ${FACTORY_REPO_IDS:-none}, dry run ${DRY_RUN}"
[ -n "$FACTORY_REPO_IDS" ] || { log "FACTORY_REPO_IDS is empty: nothing to do" >&2; exit 1; }
tick
exit $?
