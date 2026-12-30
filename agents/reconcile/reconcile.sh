#!/usr/bin/env bash
# Stops the work of tasks that ended on GitHub (container `reconcile` of Deployment run-dispatcher).
# Every RECONCILE_SECONDS: reads the PipelineRuns of the namespace and, for every task (issue or pull request, key
# "<repo>#<number>") with a waiting or active run, or with a failed run that auto-resume may still pick up, its state on
# GitHub (REST, conditional requests: an unchanged issue answers 304, which costs no rate limit). When the issue is
# closed or the pull request merged or closed:
#   - a waiting run is deleted (it never started: no pods, no volume),
#   - an active run is cancelled with `spec.status: CancelledRunFinally` (the finally tasks report-failure and
#     record-run still run; a cancel is never resumed),
#   - the key goes to CLOSED_FILE (shared with the `dispatch` container), so the dispatcher neither starts a waiting
#     run of it nor resumes a failed one.
# Every pull request with a run is also mapped to its task (TASK_OF_FILE, "<repo>#<pr> <repo>#<issue>"): the issue of
# its branch issue-<nr>-... or the first issue its description closes, else the pull request itself. The dispatcher
# runs one run per task at a time.
# Only runs requested before the issue / PR was closed are stopped: `@ai` on a closed issue is a deliberate request. A
# resumed run counts from its original request (annotation ai-factory/requested-at, set by the dispatcher).
# Timestamps have whole seconds: a run requested in the same second as the close counts as requested before it.
# A GitHub error leaves that task's runs as they are in this tick and writes the task as "<key> unknown" (also one
# closed before: it may have been reopened): the dispatcher starts and resumes none of its runs until GitHub
# answers for it again (the heartbeat alone does not prove that every task was read). A 404 / 410
# (or a 301 of a transferred issue) counts as closed only when the repository itself still answers 200: lost access or
# a renamed repository stops nothing. A 403 / 429 ends the tick and waits Retry-After (or the rate limit reset, at least
# 60 s) before GitHub is asked again.
# A task of a repository outside FACTORY_REPOS (when set) is not asked (the token cannot read it): its runs are neither
# stopped nor held, the task is its own.
# Heartbeats in the shared volume: ALIVE_FILE (epoch) after every loop, for the livenessProbe; OK_FILE (epoch) after a
# complete tick. The dispatcher starts and resumes nothing while OK_FILE is missing or old (fail-closed: without the
# reconcile container it cannot know which tasks are closed).
# Sourcing the script with RECONCILE_LIB=1 only defines the functions (agents/tests/reconcile-test.sh).
set -uo pipefail

RECONCILE_SECONDS="${RECONCILE_SECONDS:-60}"
# A failed run may still be resumed this long after it ended (the longest auto-resume wait is 2700 s; run-pruner keeps
# finished runs 1 h, so this outlasts every run it can still see)
RECONCILE_RESUME_WINDOW="${RECONCILE_RESUME_WINDOW:-7200}"
STATE="${STATE_DIR:-/tmp/reconcile}"
CLOSED_FILE="${CLOSED_FILE:-/shared/closed-tasks.txt}"
OK_FILE="${OK_FILE:-/shared/reconcile-ok}"
ALIVE_FILE="${ALIVE_FILE:-/shared/reconcile-alive}"
# "<repo>#<pr> <repo>#<issue>": the task of each pull request with a run (read by the dispatcher)
TASK_OF_FILE="${TASK_OF_FILE:-/shared/task-of.txt}"
mkdir -p "$STATE/cache"
BACKOFF_FILE="${BACKOFF_FILE:-$STATE/backoff}"
BUDGET_FILE="${BUDGET_FILE:-/shared/gh-writes.log}"
HEARTBEAT_LEASE="${HEARTBEAT_LEASE:-reconcile-heartbeat}"
RDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# mode NAME (live switches, ConfigMap reconcile-mode); budget_take / budget_note / budget_count (GitHub write budget)
source "$RDIR/mode.sh"
source "$RDIR/gh-budget.sh"

sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
k8s="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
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
# kapi METHOD PATH OUTFILE [curl args]: prints the HTTP code (000 = no response). A GET that gets no answer or a 502/503/504
# is retried (KAPI_TRIES attempts in all, so KAPI_TRIES-1 retries, KAPI_RETRY_SLEEP seconds apart and doubling: 3+6+12 s, about 21 s of waiting): the API server drops out for 10-30 s now and then
# (etcd snapshot / IO stall on a master) and a list that failed once would otherwise skip the whole tick. Writes are not
# retried (a repeated POST/PATCH could double-apply). An attempt that hung for more than KAPI_HANG_MAX seconds (default 20) is
# not retried: a server that accepts the connection and never answers would otherwise block one call for 4 x 60 s and starve
# the liveness heartbeat; only quick failures (refused, reset, 502/503/504) are worth another try.
kapi() {
  local method="$1" path="$2" out="$3" code try=1 wait="${KAPI_RETRY_SLEEP:-3}" tries="${KAPI_TRIES:-4}" t0; shift 3
  while :; do
    t0="$SECONDS"
    # curl prints 000 itself (-w) when it gets no answer and exits non-zero: keep its output, never append a second 000
    code="$(curl_bearer "$(cat "$sa/token")" -sS --connect-timeout 10 --max-time 60 --cacert "$sa/ca.crt" \
      -o "$out" -w '%{http_code}' -X "$method" "${k8s}${path}" "$@" 2>/dev/null)" || true
    code="${code: -3}"; [ "${#code}" = 3 ] || code=000
    case "$code" in 000|502|503|504) [ "$method" = GET ] && [ "$try" -lt "$tries" ] && [ $(( SECONDS - t0 )) -le "${KAPI_HANG_MAX:-20}" ] || break ;; *) break ;; esac
    sleep "$wait"; wait=$(( wait * 2 )); try=$(( try + 1 ))
  done
  echo "$code"
}
# GitHub: installation token from gh-app-token.sh (agent-config), renewed every 45 minutes
token="" token_at=0
gh_token() {
  if [ -z "$token" ] || [ $(( $(date +%s) - token_at )) -gt 2700 ]; then
    token="$(bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { token=""; return 1; }
    token_at="$(date +%s)"
  fi
}
# gapi_get PATH ETAG OUTFILE HEADERFILE: conditional GET (an unchanged answer is a 304, free); prints the HTTP code
gapi_get() {
  [ -n "$token" ] || { echo 000; return; }
  local code
  : > "$4"
  code="$(curl_bearer "$token" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
    ${2:+-H "If-None-Match: $2"} -D "$4" -o "$3" -w '%{http_code}' \
    "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000)"
  budget_note "$4"
  echo "$code"
}
# header FILE NAME: the value of a response header
header() { tr -d '\r' < "$1" | awk -v n="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" -F': *' 'tolower($1) == n { v = $2 } END { print v }'; }
# rate_limited HEADERFILE [BODYFILE]: a 403 / 429 is GitHub's rate limit or abuse protection only with one of its signs: HTTP 429,
# Retry-After, x-ratelimit-remaining 0, or (when the body is given) a body that says so. Any other 403 (the App lacks a permission on one
# repository, a protected branch) belongs to that one request and must not stop every GitHub call of the factory.
# Without BODYFILE the answer cannot be told apart: it counts as a rate limit (the old behaviour).
rate_limited() {
  local rem
  [ -n "${2:-}" ] || return 0
  head -1 "$1" | grep -q ' 429' && return 0
  [ -n "$(header "$1" retry-after)" ] && return 0
  rem="$(header "$1" x-ratelimit-remaining)"
  [ "$rem" = 0 ] && return 0
  grep -qiE 'rate limit|abuse|secondary' "$2" 2>/dev/null && return 0
  return 1
}
# backoff HEADERFILE [BODYFILE]: GitHub refused (403 / 429): no GitHub call before Retry-After, the rate limit reset, or 60 s.
# Returns 1 (and writes nothing) for a 403 that is not a rate limit, see rate_limited
backoff() {
  local wait reset rem
  rate_limited "$@" || { echo "GitHub answered 403 without a rate limit sign (x-ratelimit-remaining $(header "$1" x-ratelimit-remaining)): no backoff" >&2; return 1; }
  wait="$(header "$1" retry-after)"
  if [ -z "$wait" ]; then
    # Only the primary limit (remaining 0) waits for the reset. A 403 whose body was not read (callers that cannot tell) and
    # that shows no sign of the limit (remaining 4961) waited an hour for the reset and stopped the whole factory
    # (2026-12-08 17:36, commits/{sha}/status "Resource not accessible by integration"): it waits the minimum, 60 s.
    rem="$(header "$1" x-ratelimit-remaining)"
    reset="$(header "$1" x-ratelimit-reset)"
    [ -z "$reset" ] || [ "$rem" = 0 ] || reset=""
    [ -n "$reset" ] && wait=$(( reset - $(date +%s) ))
  fi
  [ "${wait:-0}" -ge 60 ] 2>/dev/null || wait=60
  echo $(( $(date +%s) + wait )) > "$BACKOFF_FILE"
  echo "GitHub refused (rate limit or abuse protection): next GitHub call in ${wait}s" >&2
}

# What of a PipelineRun is needed (a run carries its whole pipeline spec)
# Runs of mode observe (automatic review, trigger pr-auto-review) are invisible here: they write nothing to GitHub, so no label, card,
# resume decision or task outcome comes from them
reduce_runs='.items[] | select(((.spec.params // []) | any(.name == "mode" and .value == "observe")) | not)
  | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
  | select(($p["repo-full-name"] // "") != "" and (($p.issue // $p["pr-number"] // "") != ""))
  | {name: .metadata.name, key: "\($p["repo-full-name"])#\($p.issue // $p["pr-number"])",
     created: .metadata.creationTimestamp, rv: .metadata.resourceVersion,
     requested: (.metadata.annotations["ai-factory/requested-at"] // .metadata.creationTimestamp), pending: (.spec.status == "PipelineRunPending"),
     not_before: ((.metadata.annotations["ai-factory/not-before"] // "") | fromdateiso8601? // 0),
     pipe: (.spec.pipelineRef.name // ""), folded: ((.metadata.annotations["ai-factory/folded-request"] // "") != ""),
     webhook: (.spec.pipelineRef.name == "issue-agent" and ((($p["started-by"] // "webhook")) == "webhook")),
     cancelling: ((.spec.status // "") | startswith("Cancelled")), reconciled: (.metadata.annotations["ai-factory/reconciled"] // null),
     quota: (.metadata.labels["ai-factory/failure-class"] == "quota"),
     done: .status.completionTime, failed: (((.status.conditions // [])[0].status // "") == "False")}'

# list_runs OUTFILE: every run of the namespace, reduced; 0 when all pages came
list_runs() {
  local out="$1" cont="" code
  : > "$out.part"; : > "$STATE/unreconciled.part"; : > "$STATE/obs.part"
  while :; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?limit=50${cont:+&continue=$cont}" "$STATE/page.json")"
    if [ "$code" != 200 ]; then echo "could not list PipelineRuns (HTTP ${code})" >&2; return 1; fi
    jq -c "$reduce_runs" "$STATE/page.json" >> "$out.part" || return 1
    # Waiting automatic reviews (mode observe) are invisible to everything above; only obs_sweep looks at them: one that waits for a pull
    # request that has been closed or merged is not needed (2026-12-23: 36 of 76 waiting reviews belonged to merged pull requests)
    jq -c '.items[] | select(.spec.status == "PipelineRunPending" and .spec.pipelineRef.name == "pr-review-agent"
        and ((.spec.params // []) | any(.name == "mode" and .value == "observe")))
      | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
      | select(($p["repo-full-name"] // "") != "" and (($p["pr-number"] // "") != ""))
      | {name: .metadata.name, key: "\($p["repo-full-name"])#\($p["pr-number"])", rv: .metadata.resourceVersion,
         requested: (.metadata.annotations["ai-factory/requested-at"] // .metadata.creationTimestamp)}' "$STATE/page.json" >> "$STATE/obs.part"
    # Finished runs whose outcome is not recorded yet (outcomes_tick; run-pruner waits for ai-factory/reconciled)
    jq -c '.items[] | select(.status.completionTime != null and .metadata.annotations["ai-factory/reconciled"] == null)
      | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
      | {name: .metadata.name, done: .status.completionTime, pipeline: (.spec.pipelineRef.name // ""),
         key: (if ($p.mode // "") != "observe" and ($p["repo-full-name"] // "") != "" and (($p.issue // $p["pr-number"] // "") != "")
           then "\($p["repo-full-name"])#\($p.issue // $p["pr-number"])" else null end),
         status: ((.status.conditions // [])[0] | if . == null then "unknown" elif .status == "True" then "succeeded"
           elif ((.reason // "") | test("Cancel")) then "cancelled" else "failed" end)}' "$STATE/page.json" >> "$STATE/unreconciled.part"
    cont="$(jq -r '.metadata.continue // "" | @uri' "$STATE/page.json")"
    [ -n "$cont" ] || { mv "$STATE/unreconciled.part" "$STATE/unreconciled.jsonl"; mv "$STATE/obs.part" "$STATE/obs.jsonl"; mv "$out.part" "$out"; return 0; }
  done
}

# task_keys RUNS NOW: the tasks worth a look: a run waits or works, or a failed run may still be resumed
task_keys() {
  jq -r --argjson now "$2" --argjson win "$RECONCILE_RESUME_WINDOW" \
    'select(.done == null or (.failed and ($now - (.done | fromdateiso8601)) < $win)) | .key' "$1" | sort -u
}

# task_state KEY: prints "open", "closed <closed_at>" or nothing on an error. The answer is cached with its ETag
# (cache file: ETag, state, kind issue|pr, parked|- : the issue carries the opt-out `no-auto-dispatch`).
task_state() {
  local key="$1" repo="${1%#*}" number="${1##*#}" file etag code
  file="$STATE/cache/$(printf '%s' "$key" | tr '/#' '__')"
  etag="$(sed -n 1p "$file" 2>/dev/null)"
  # A cache written before the fourth field (parked|-) existed is a miss: a 304 would never repair it (hot reload keeps the cache)
  case "$(sed -n 4p "$file" 2>/dev/null)" in parked|-) ;; *) etag="" ;; esac
  code="$(gapi_get "repos/${repo}/issues/${number}" "$etag" "$STATE/issue.json" "$STATE/issue.headers")"
  case "$code" in
    200)
      etag="$(header "$STATE/issue.headers" etag)"
      jq -r '(if .state == "closed" then "closed \(.closed_at // "9999-12-31T23:59:59Z")" else "open" end),
          (if .pull_request then "pr" else "issue" end),
          (if ((.labels // []) | any(.name == "no-auto-dispatch")) then "parked" else "-" end)' "$STATE/issue.json" \
        > "$STATE/state.txt" 2>/dev/null || { echo "unreadable answer for ${key}" >&2; return; }
      { echo "$etag"; cat "$STATE/state.txt"; } > "$file"
      sed -n 1p "$STATE/state.txt" ;;
    304)
      sed -n 2p "$file" ;;
    301|404|410)
      # Deleted (404, 410) or transferred (301) issue: nothing will ever finish it here, but only if the repository
      # itself answers (lost access or a renamed repository change nothing). Closed "at the end of time": every run of it
      # counts as requested before the close, so none starts again.
      local issue_code="$code"
      code="$(gapi_get "repos/${repo}" "" "$STATE/repo.json" "$STATE/repo.headers")"
      if [ "$code" = 200 ]; then
        printf '\nclosed 9999-12-31T23:59:59Z\n' > "$file"; echo "closed 9999-12-31T23:59:59Z"
      else
        case "$code" in 403|429) backoff "$STATE/repo.headers" "$STATE/repo.json" || true ;; esac
        echo "${key} answers HTTP ${issue_code} and its repository HTTP ${code}: left as it is (a repository outside GH_APP_TOKEN_REPOSITORY_IDS? keep it in step with FACTORY_REPOS)" >&2
      fi ;;
    403|429)
      backoff "$STATE/issue.headers" "$STATE/issue.json" || true ;;
    *)
      echo "could not read ${key} (HTTP ${code})" >&2 ;;
  esac
}

# pr_task KEY: the task of a pull request: the issue of its branch (issue-<nr>-..., the factory's branches) or the first
# issue its description closes (Closes / Fixes / Resolves #<nr>), else the pull request itself. Nothing on an error.
# Only a pull request from this repository (no fork) whose author is a bot or has write access may name its task: anyone
# else would block the issue's task with their pull request. Cached with its ETag (cache file <key>.pr: ETag, task).
pr_task() {
  local key="$1" repo="${1%#*}" number="${1##*#}" file etag code task author
  file="$STATE/cache/$(printf '%s' "$key" | tr '/#' '__').pr"
  etag="$(sed -n 1p "$file" 2>/dev/null)"
  code="$(gapi_get "repos/${repo}/pulls/${number}" "$etag" "$STATE/pull.json" "$STATE/pull.headers")"
  case "$code" in
    200)
      etag="$(header "$STATE/pull.headers" etag)"
      jq -r --arg repo "$repo" --arg key "$key" '
        ((.head.ref // "") | capture("^issue-(?<n>[0-9]+)(-|$)").n // null) as $branch
        | ([(.body // "") | scan("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\\s*:?\\s+#([0-9]+)")[0]] | first) as $closes
        | (if ((.head.repo.full_name // "") | ascii_downcase) != ($repo | ascii_downcase) then $key
           elif $branch then "\($repo)#\($branch)" elif $closes then "\($repo)#\($closes)" else $key end),
          (if .user.type == "Bot" then "" else (.user.login // "") end)' "$STATE/pull.json" > "$STATE/task.txt" 2>/dev/null \
        || { echo "unreadable pull request ${key}" >&2; return; }
      task="$(sed -n 1p "$STATE/task.txt")"; author="$(sed -n 2p "$STATE/task.txt")"
      if [ "$task" != "$key" ] && [ -n "$author" ]; then
        code="$(gapi_get "repos/${repo}/collaborators/${author}/permission" "" "$STATE/perm.json" "$STATE/perm.headers")"
        case "$code" in
          200) jq -e '.permission == "admin" or .permission == "maintain" or .permission == "write"' "$STATE/perm.json" > /dev/null 2>&1 || task="$key" ;;
          403|429) backoff "$STATE/perm.headers" "$STATE/perm.json" || echo "could not read the permission of ${author} on ${repo} (HTTP ${code})" >&2; return ;;
          404) task="$key" ;;
          *) echo "could not read the permission of ${author} on ${repo} (HTTP ${code})" >&2; return ;;
        esac
      fi
      printf '%s\n%s\n' "$etag" "$task" > "$file"
      echo "$task" ;;
    304) sed -n 2p "$file" ;;
    403|429) backoff "$STATE/pull.headers" "$STATE/pull.json" || echo "could not read pull request ${key} (HTTP ${code})" >&2 ;;
    *) echo "could not read pull request ${key} (HTTP ${code})" >&2 ;;
  esac
}

# backlog_load OUT: "<task> <time>" of the tasks a person put back to ai:backlog (Lease ai-factory/human, input.sh;
# switch input enforce): runs requested up to then are stopped like those of a closed task. Empty on an error.
backlog_load() {
  : > "$1"
  [ "$(mode input)" = enforce ] || return 0
  [ "$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/bl.json")" = 200 ] || return 0
  jq -r '.items[] | .metadata.annotations as $a | (($a["ai-factory/human"] // "") | split(" ")) as $h
    | select($h[0] == "ai:backlog" and ($a["ai-factory/task"] // "") != "" and (($h[1] // "") | test("^[0-9]+$")))
    | "\($a["ai-factory/task"]) \($h[1] | tonumber | todate)"' "$STATE/bl.json" > "$1" 2>/dev/null || : > "$1"
}

# obs_sweep: deletes the waiting automatic reviews (mode observe) of pull requests that are closed or merged (requested before the close).
# Same switch as the runs of closed tasks (cancel): observe only says what it would delete, off does nothing. A run the dispatcher started
# in the meantime changed (409) and is left alone. The state of a pull request comes from task_state (ETag cache).
obs_sweep() {
  local cancel key name rv requested st closed_at code lines n start i reads t0
  cancel="$(mode cancel)"
  [ "$cancel" != off ] || return 0
  [ -s "$STATE/obs.jsonl" ] || return 0
  mapfile -t lines < <(jq -r '"\(.key) \(.name) \(.rv) \(.requested)"' "$STATE/obs.jsonl" 2>/dev/null)
  n="${#lines[@]}"
  [ "$n" -gt 0 ] || return 0
  # Bounded per tick (OBS_SWEEP_MAX pull requests read, OBS_SWEEP_SECONDS): the rest follows next tick from the saved position,
  # so a slow GitHub cannot hold back the heartbeat of the regular reconcile
  start="$(cat "$STATE/obs.offset" 2>/dev/null || echo 0)"
  [[ "$start" =~ ^[0-9]+$ ]] || start=0
  start=$(( start % n )); reads=0; t0="$(date +%s)"
  for (( i = 0; i < n; i++ )); do
    if [ "$reads" -ge "${OBS_SWEEP_MAX:-30}" ] || [ $(( $(date +%s) - t0 )) -ge "${OBS_SWEEP_SECONDS:-90}" ]; then break; fi
    read -r key name rv requested <<< "${lines[$(( (start + i) % n ))]}"
    [ -n "$name" ] || continue
    if [ -n "${FACTORY_REPOS:-}" ] && [[ " $FACTORY_REPOS " != *" ${key%#*} "* ]]; then continue; fi
    reads=$(( reads + 1 ))
    st="$(task_state "$key")"
    # A rate limit ended the sweep: the tick is not complete (no heartbeat), like every other read that hits it
    if [ -s "$BACKOFF_FILE" ] && [ "$(cat "$BACKOFF_FILE")" -gt "$(date +%s)" ]; then return 1; fi
    [ "${st%% *}" = closed ] || continue
    closed_at="${st#closed }"
    [[ "$requested" > "$closed_at" ]] && continue
    if [ "$cancel" = observe ]; then
      echo "$(date -u +%FT%TZ) observe: would delete ${name}: ${key} was closed or merged at ${closed_at}"
      continue
    fi
    code="$(kapi DELETE "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
      -H 'Content-Type: application/json' --data "{\"preconditions\":{\"resourceVersion\":\"${rv}\"}}")"
    case "$code" in
      200|202) echo "$(date -u +%FT%TZ) deleted waiting run ${name}: ${key} was closed or merged at ${closed_at} (automatic review, nobody needs it)" ;;
      404) ;;
      409) echo "$(date -u +%FT%TZ) ${name} changed (started?) before it could be deleted: next round" ;;
      *) echo "could not delete ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
    esac
  done
  echo $(( (start + i) % n )) > "$STATE/obs.offset"
  return 0
}

# reconcile_tick: one round. Writes CLOSED_FILE and TASK_OF_FILE and stops the runs of closed tasks.
reconcile_tick() {
  local now key st closed_at name pending cancelling code task cancel
  now="$(date +%s)"; cancel="$(mode cancel)"
  if [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$now" ]; then return 1; fi
  list_runs "$STATE/runs.jsonl" || return 1
  gh_token || { echo "could not mint a GitHub token" >&2; return 1; }
  touch "$CLOSED_FILE" "$TASK_OF_FILE"
  : > "$STATE/closed.new"; : > "$STATE/taskof.new"
  backlog_load "$STATE/backlog.txt"
  while read -r key; do
    [ -n "$key" ] || continue
    task=""
    # A task of a repository outside FACTORY_REPOS (a FACTORY_ALL_REPOS run): the reconcile token cannot read it (HTTP
    # 404), so its state is not asked. It is not "unknown" either (that would hold its runs forever, as PipelineRunPending
    # that nothing counts): it is its own task, and the run itself needs the full App token for that repository (agent-config:
    # no access fails the run at once, with report-failure). Said once every 6 hours per repository.
    if [ -n "${FACTORY_REPOS:-}" ] && [[ " $FACTORY_REPOS " != *" ${key%#*} "* ]]; then
      echo "${key} ${key}" >> "$STATE/taskof.new"
      f="$STATE/outside_$(printf '%s' "${key%#*}" | tr '/' '_')"
      [ -n "$(find "$f" -mmin -360 2>/dev/null)" ] || { echo "$(date -u +%FT%TZ) reconcile: ${key%#*} is outside FACTORY_REPOS: its closed state is not checked, its runs are not held (said once in 6 hours)"; : > "$f"; }
      continue
    fi
    st="$(task_state "$key")"
    # Refused by GitHub: stop here, keep the files as they were
    [ -s "$BACKOFF_FILE" ] && [ "$(cat "$BACKOFF_FILE")" -gt "$(date +%s)" ] && return 1
    if [ -z "$st" ]; then
      # Error: the task becomes "unknown", also when it was closed before (it may have been reopened): the dispatcher
      # starts and resumes none of its runs until GitHub answers again
      echo "${key} unknown" >> "$STATE/closed.new"
      awk -v k="$key" '$1 == k' "$TASK_OF_FILE" >> "$STATE/taskof.new"
      continue
    fi
    # A pull request belongs to the task of its issue (one run per task at a time, run-dispatcher)
    if [ "$(sed -n 3p "$STATE/cache/$(printf '%s' "$key" | tr '/#' '__')" 2>/dev/null)" = pr ]; then
      task="$(pr_task "$key")"
      [ -s "$BACKOFF_FILE" ] && [ "$(cat "$BACKOFF_FILE")" -gt "$(date +%s)" ] && return 1
      if [ -n "$task" ]; then echo "${key} ${task}" >> "$STATE/taskof.new"
      else awk -v k="$key" '$1 == k' "$TASK_OF_FILE" >> "$STATE/taskof.new"; fi
    fi
    # Hard rule: an issue with the opt-out `no-auto-dispatch` starts no run on its own. The label can come ~1 s after
    # `opened` (a person's tooling), when the run is already waiting: such a waiting webhook run is deleted at once and
    # silently (authorize-author would only refuse it after it started, and the run name issue-agent-<id> stayed taken).
    # A person's `ai:queued` (started-by person) and `@ai` runs are not touched; lifting the label starts a new run.
    if [ "${st%% *}" = open ] && [ "$(sed -n 4p "$STATE/cache/$(printf '%s' "$key" | tr '/#' '__')" 2>/dev/null)" = parked ] && [ "$cancel" != off ]; then
      # A person's `@ai` comment run of the same issue (pending or active) may be the request the dispatcher folds into this
      # webhook run: leave the run alone then (authorize-author refuses it anyway if the label still holds)
      if jq -e --arg k "$key" 'select(.key == $k and .pipe == "issue-comment-agent" and .done == null and (.cancelling | not))' "$STATE/runs.jsonl" >/dev/null 2>&1; then
        echo "$(date -u +%FT%TZ) ${key} carries no-auto-dispatch but a person's @ai comment run exists: waiting webhook run kept"
      else
      jq -r --arg k "$key" 'select(.key == $k and .done == null and .pending and .webhook and (.folded | not) and (.cancelling | not)) | "\(.name) \(.rv)"' "$STATE/runs.jsonl" \
        | while read -r name rv; do
          if [ "$cancel" = observe ]; then
            echo "$(date -u +%FT%TZ) observe: would delete waiting run ${name}: ${key} carries no-auto-dispatch"; continue
          fi
          # Read the labels again, uncached, right before the delete: the label may have been lifted since the cached read
          # (the listener's replacement run would then find the name taken and be refused)
          if [ "$(gapi_get "repos/${key%#*}/issues/${key##*#}" "" "$STATE/live.json" "$STATE/live.headers")" != 200 ] \
            || ! jq -e '(.state == "open") and ((.labels // []) | any(.name == "no-auto-dispatch"))' "$STATE/live.json" >/dev/null 2>&1; then
            echo "$(date -u +%FT%TZ) ${name}: ${key} no longer carries no-auto-dispatch (or could not be read): kept"; continue
          fi
          # The run as it is, to put it back if the label is lifted during the delete (the listener's create of the same name
          # is refused while the old run exists, and its delivery is not retried)
          kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/run-copy.json" >/dev/null 2>&1 || : > "$STATE/run-copy.json"
          code="$(kapi DELETE "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
            -H 'Content-Type: application/json' --data "{\"preconditions\":{\"resourceVersion\":\"${rv}\"}}")"
          case "$code" in
            200|202) echo "$(date -u +%FT%TZ) deleted waiting run ${name}: ${key} carries no-auto-dispatch (label came after the run was created)"
              if [ "$(gapi_get "repos/${key%#*}/issues/${key##*#}" "" "$STATE/live.json" "$STATE/live.headers")" = 200 ] \
                && ! jq -e '(.labels // []) | any(.name == "no-auto-dispatch")' "$STATE/live.json" >/dev/null 2>&1 \
                && jq -e '.spec' "$STATE/run-copy.json" >/dev/null 2>&1; then
                jq -c '{apiVersion, kind, metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: (.metadata.labels // {}),
                  annotations: ((.metadata.annotations // {}) | with_entries(select(.key | startswith("ai-factory/")))) }, spec: .spec}' "$STATE/run-copy.json" > "$STATE/run-new.json"
                code="$(kapi POST "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns" "$STATE/out.json" -H 'Content-Type: application/json' --data "$(cat "$STATE/run-new.json")")"
                echo "$(date -u +%FT%TZ) ${key}: the label was lifted during the delete: ${name} created again (HTTP ${code})"
              else
                # Countable trace (Loki): one line per skipped run (not for a run created again), same prefix as authorize-author
                printf 'factory-skip %s\n' "$(jq -cn --arg k "$key" --arg r "$name" '{reason: "no-auto-dispatch", how: "deleted-waiting-run", key: $k, run: $r}')"
              fi ;;
            404) ;;
            409) echo "$(date -u +%FT%TZ) ${name} changed (started?) before it could be deleted: next round" ;;
            *) echo "could not delete ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
          esac
        done
      fi
    fi
    if [ "${st%% *}" = closed ]; then closed_at="${st#closed }"
    else
      # Put back to ai:backlog by a person (input.sh): stopped like a close at that moment
      closed_at="$(awk -v k="${task:-$key}" '$1 == k { print $2 }' "$STATE/backlog.txt")"
      [ -n "$closed_at" ] || continue
    fi
    echo "${key} ${closed_at}" >> "$STATE/closed.new"
    # Runs of this task requested before it was closed and still waiting or working
    jq -r --arg k "$key" --arg c "$closed_at" \
      'select(.key == $k and .done == null and .requested <= $c) | "\(.name) \(.pending) \(.cancelling) \(.rv)"' "$STATE/runs.jsonl" \
      | while read -r name pending cancelling rv; do
        [ "$cancelling" = true ] && continue
        [ "$cancel" = off ] && continue
        if [ "$cancel" = observe ]; then
          echo "$(date -u +%FT%TZ) observe: would $([ "$pending" = true ] && echo delete || echo cancel) ${name}: ${key} was closed at ${closed_at}"
          continue
        fi
        if [ "$pending" = true ]; then
          # Only if it is still the waiting run that was listed: started by the dispatcher in the meantime, it changed
          # (409) and is cancelled in the next round instead
          code="$(kapi DELETE "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
            -H 'Content-Type: application/json' --data "{\"preconditions\":{\"resourceVersion\":\"${rv}\"}}")"
          case "$code" in
            200|202) echo "$(date -u +%FT%TZ) deleted waiting run ${name}: ${key} was closed (or put to backlog) at ${closed_at}" ;;
            404) ;;
            409) echo "$(date -u +%FT%TZ) ${name} changed (started?) before it could be deleted: next round" ;;
            *) echo "could not delete ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
          esac
        else
          code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
            -H 'Content-Type: application/merge-patch+json' --data '{"spec":{"status":"CancelledRunFinally"}}')"
          case "$code" in
            200) echo "$(date -u +%FT%TZ) cancelled run ${name}: ${key} was closed (or put to backlog) at ${closed_at}" ;;
            404) ;;
            *) echo "could not cancel ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
          esac
        fi
      done
  done < <(task_keys "$STATE/runs.jsonl" "$now")
  obs_sweep || return 1
  sort -u "$STATE/closed.new" > "$STATE/closed.sorted"
  mv "$STATE/closed.sorted" "$CLOSED_FILE"
  # A finished run whose outcome is not written yet keeps its pull request -> task line: task_keys no longer lists it,
  # but outcomes_tick needs the task to write the outcome to (and the pull request into it), also on a later tick
  jq -r '.key // empty' "$STATE/unreconciled.jsonl" 2>/dev/null | sort -u | while IFS= read -r key; do
    awk -v k="$key" '$1 == k { f = 1 } END { exit !f }' "$STATE/taskof.new" || awk -v k="$key" '$1 == k' "$TASK_OF_FILE" >> "$STATE/taskof.new"
  done
  sort -u "$STATE/taskof.new" > "$STATE/taskof.sorted"
  mv "$STATE/taskof.sorted" "$TASK_OF_FILE"
  date +%s > "$OK_FILE.tmp" && mv "$OK_FILE.tmp" "$OK_FILE"
  # Forget the cache of tasks without runs (pruned)
  { jq -r '.key' "$STATE/runs.jsonl"; jq -r '.key' "$STATE/obs.jsonl" 2>/dev/null; } | tr '/#' '__' | sort -u > "$STATE/known.txt"
  for f in "$STATE"/cache/*; do
    [ -e "$f" ] || continue
    grep -qxF "$(basename "$f" .pr)" "$STATE/known.txt" || rm -f "$f"
  done
}

# map_waiting: writes the task of every waiting pull request run that TASK_OF_FILE does not know yet. A tick rebuilds the
# map only at its start and takes minutes (mirror, sync: 196 s measured 2026-12-08), so a new PR run waited out the
# dispatcher's TASK_MAP_WAIT (180 s) and then started under its PR number instead of its issue. A tick that replaces the
# file may drop a line added here: the next call adds it again.
map_waiting() {
  local key task
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 0
  list_runs "$STATE/runs.jsonl" || return 1
  while read -r key; do
    awk -v k="$key" '$1 == k { f = 1 } END { exit !f }' "$TASK_OF_FILE" 2>/dev/null && continue
    if [ -n "${FACTORY_REPOS:-}" ] && [[ " $FACTORY_REPOS " != *" ${key%#*} "* ]]; then task="$key"
    else
      gh_token || return 1
      task="$(pr_task "$key")"
    fi
    [ -z "$task" ] || echo "${key} ${task}" >> "$TASK_OF_FILE"
  done < <(jq -r 'select(.pending and .done == null and (.name | startswith("pr-"))) | .key' "$STATE/runs.jsonl" | sort -u)
}

# api: the name task-lease.sh calls the Kubernetes API by
api() { kapi "$@"; }
NAMESPACE="${NAMESPACE:-$(cat "$sa/namespace" 2>/dev/null)}"
TL_DIR="${TL_DIR:-$STATE/task-lease}"
# task_acquire / task_release / tl_write ... (the task Leases, shared with the dispatcher)
source "$RDIR/task-lease.sh"
# The plan of a task and its states (plan_jq, plan_fact_jq, plan_gate_conf, plan_body_sha)
source "$RDIR/plan-state.sh"
OUTCOMES_PER_TICK="${OUTCOMES_PER_TICK:-20}"

# task_budget TASK FIELD: the budget of a task's repository, field 1 opus plans, field 2 Claude seconds (TASK_BUDGETS
# "<repo>=<plans>:<seconds> ...", else TASK_MAX_OPUS_PLANS 3 and TASK_MAX_CLAUDE_SECONDS 7200)
task_budget() {
  local v
  v="$(tr ' ' '\n' <<<"${TASK_BUDGETS:-}" | awk -F= -v r="${1%#*}" '$1 == r { print $2 }' | tail -n1)"
  if [ -n "$v" ]; then cut -d: -f"$2" <<<"$v" | grep -E '^[0-9]+$' || echo 0; return; fi
  if [ "$2" = 1 ]; then echo "${TASK_MAX_OPUS_PLANS:-3}"; else echo "${TASK_MAX_CLAUDE_SECONDS:-7200}"; fi
}
# The outcome and the budget of a task Lease, in one write: ai-factory/budget {plans, secs, runs: [counted runs]},
# ai-factory/budget-over "true" once over it (the dispatcher resumes nothing then), and the outcome (needs_human
# "budżet" when over)
budget_jq='((.metadata.annotations["ai-factory/budget"] // "{}") | fromjson? // {}) as $b
  | (($b.runs // []) | index($run) != null) as $seen
  | ($b | .plans = ((.plans // 0) + (if $seen then 0 else $use.plans end)) | .secs = ((.secs // 0) + (if $seen then 0 else $use.secs end))
      | .runs = (((.runs // []) + (if $seen then [] else [$run] end)) | .[-30:])) as $nb
  | ($nb.plans > $maxp or $nb.secs > $maxs) as $over
  | .metadata.annotations["ai-factory/budget"] = ($nb | tojson)
  | .metadata.annotations["ai-factory/budget-over"] = (if $over then "true" else "false" end)
  | .metadata.annotations["ai-factory/outcome"] = (if $over and (($o | fromjson).needs_human // "") == ""
      then ($o | fromjson | .needs_human = "budżet" | tojson)
      # A refused run (author without write, e.g. a stranger commenting @ai) does not replace the outcome of a real run
      elif (($o | fromjson).rejected // false) and (.metadata.annotations["ai-factory/outcome"] // "") != "" then .metadata.annotations["ai-factory/outcome"]
      else $o end)'

# The history of a task (planning flow, A2): annotation ai-factory/history of its Lease = JSON [{run, cls, gate?, exit?,
# plan_sha?}], the last HISTORY_ENTRIES (8) runs, at most HISTORY_MAX_BYTES (1024: the oldest go first). Only enums and short
# hashes from the fields the record-run summary and the outcome already have (class: oom | failure class | verify | the
# run's status; gate; exit code of the last agent task; plan_sha when the summary has it): no free text, no approach. The
# plan of the next run reads it through the prepare step. A run is in it once (a repeated tick does not add it again).
HISTORY_ENTRIES="${HISTORY_ENTRIES:-8}"
HISTORY_MAX_BYTES="${HISTORY_MAX_BYTES:-1024}"
history_jq='(.metadata.annotations["ai-factory/history"] // "[]" | fromjson? // []) as $old
  | ([$old[]? | select(type == "object" and (.run | type) == "string")]) as $h
  | ((if ($h | map(.run) | index($he.run)) != null then $h else $h + [$he] end)
     | .[-($maxn | tonumber):] | until((tojson | length) <= ($maxb | tonumber) or length <= 1; .[1:])) as $new
  | .metadata.annotations["ai-factory/history"] = ($new | tojson)'

# outcomes_tick: the outcome of every finished run (status, pull request, questions, failure class, resume) goes to the
# Lease of its task (annotation ai-factory/outcome, unless the switch lease is off), then the run is marked
# ai-factory/reconciled; run-pruner deletes a run only after that. At most OUTCOMES_PER_TICK runs a tick, oldest first.
outcomes_tick() {
  local name key done pipeline status code summary resume outcome task
  [ -s "$STATE/unreconciled.jsonl" ] || return 0
  jq -sc "sort_by(.done) | .[:${OUTCOMES_PER_TICK}][]" "$STATE/unreconciled.jsonl" | while IFS= read -r run; do
    name="$(jq -r .name <<<"$run")"; key="$(jq -r '.key // ""' <<<"$run")"
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/taskruns?labelSelector=tekton.dev%2FpipelineRun%3D${name}" "$STATE/taskruns.json")"
    if [ "$code" != 200 ]; then echo "could not list the TaskRuns of ${name} (HTTP ${code})" >&2; continue; fi
    outcome="$(jq -c --argjson r "$run" '
      def result($task; $res): [.items[] | select(.metadata.labels["tekton.dev/pipelineTask"] == $task
          or ($task == "record-run" and .metadata.labels["tekton.dev/pipelineTask"] == "review" and any(.status.steps[]?; .name == "record-summary" and .terminated.exitCode == 0)))
        | .status.results[]? | select(.name == $res) | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {};
      result("record-run"; "summary") as $s | result("report-failure"; "resume") as $f
      | {run: $r.name, pipeline: $r.pipeline, status: $r.status, done: $r.done}
        + (if $s.pr_url then {pr_url: $s.pr_url} else {} end)
        + (if $s.pushed then {pushed: $s.pushed} else {} end)
        + (if $s.questions then {questions: true} else {} end)
        + (if $s.skipped then {skipped: true} else {} end)
        + (if $s.verify_failed then {verify_failed: true} else {} end)
        + (if ($s.needs_human // "") != "" then {needs_human: $s.needs_human} else {} end)
        + (if $s.ci_rerun then {ci_rerun: true} else {} end)
        # The plan gate stopped the run: a plan waits for @ai go. Not a failure, and the mirror says it without a ping (quiet)
        + (if $s.awaiting_go then {awaiting_go: true, quiet: true} else {} end)
        # Etap and Silnik of the board (sync.sh): the last agent task of the run and the engines of THAT task (a fallback
        # adds one); "none started" when its engine never ran (the task died before the model, e.g. on a usage limit).
        # Not the engines of the whole run: the plan on Opus would show as the engine of a failed implementation.
        # A step killed for lack of memory never wrote its agent entry (record-run runs after it), so the last entry is an EARLIER
        # task (a plan that ended well): the stage is then the OOMKilled step (agent = implement), its engine unknown (2026-12-21, mm#8840).
        + (([.items[]? | select((.metadata.labels["tekton.dev/pipelineTask"] // "") != "record-run")
              | .status.steps[]? | select((.terminated.reason // "") == "OOMKilled") | (.name // "" | sub("^step-"; ""))
              | if . == "agent" then "implement" else . end] | first // "") as $oomt
           | if $oomt != "" then {stage: $oomt, engines: "killed (oom)"}
             elif (($s.agents // []) | length) > 0 then {stage: ($s.agents | last | .task // ""),
              engines: (($s.agents | last | .ran // []) | unique | join(", ") | if . == "" then "none started" else .[0:100] end)} else {} end)
        # Porażka of the board: the transient class of report-failure, else why a failed run failed (oom, verify, timeout,
        # cancelled, agent exit, the failed task); only for a failed run. Display only: resuming reads $f, not this.
        + ((if ($f.class // "") != "" then $f.class
            elif $r.status != "failed" then ""
            else ([.items[]? | select((.metadata.labels["tekton.dev/pipelineTask"] // "") as $t | $t != "report-failure" and $t != "record-run")
                    | select(any(.status.conditions[]?; .type == "Succeeded" and .status == "False"))
                    | {t: (.metadata.labels["tekton.dev/pipelineTask"] // ""), r: ((.status.conditions // [])[0].reason // "")}]) as $bad
              | (($s.agents // []) | last | .rc) as $rc
              | if ($s.oom // false) then "oom"
                elif $s.verify_failed then "verify"
                elif any($bad[]; .r | test("Timeout"; "i")) then "timeout"
                elif any($bad[]; .r | test("Cancel"; "i")) then "cancelled"
                elif ($rc | type) == "number" and $rc != 0 then "agent"
                elif ($bad | length) > 0 then ("task-" + ($bad[0].t | ascii_downcase | gsub("[^a-z0-9]+"; "-")) | .[0:20] | sub("-$"; ""))
                else "unknown" end end) as $cl
           | if $cl != "" then {failure_class: $cl} else {} end)
        # authorize-author failed: the author (or commenter) has no write on the repository (N8)
        # (not when the failure has a transient class: an eviction or a GitHub error is no refusal)
        + (if ($f.class // "") == "" and any(.items[]; .metadata.labels["tekton.dev/pipelineTask"] == "authorize"
            and any(.status.conditions[]?; .type == "Succeeded" and .status == "False")) then {rejected: true} else {} end)
        + (if ($f.after // "") != "" then {resume_after: $f.after, resume_attempt: $f.attempt} else {} end)
        # An engine limit longer than the resume wait (resume.sh resumes it at once, waiting until then): ai:queued
        + (if ($f.too_long // false) and (($f.class // "") | IN("quota", "rate-limit")) and (($f.retry_after_s // 0) > 0) and (($f.attempt // 0) < ($f.max // 0))
            then {limit_until: ((($r.done // "") | fromdateiso8601? // now) + ($f.retry_after_s // 0) | floor)} else {} end)' "$STATE/taskruns.json" 2>/dev/null)"
    [ -n "$outcome" ] || { echo "could not read the outcome of ${name}" >&2; continue; }
    # The history entry of the run (null: none, e.g. a refused run)
    hentry="$(jq -c --argjson o "$outcome" '
      def result($task; $res): [.items[] | select(.metadata.labels["tekton.dev/pipelineTask"] == $task
          or ($task == "record-run" and .metadata.labels["tekton.dev/pipelineTask"] == "review" and any(.status.steps[]?; .name == "record-summary" and .terminated.exitCode == 0)))
        | .status.results[]? | select(.name == $res) | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {};
      result("record-run"; "summary") as $s
      | (if $o.rejected // false then null
         else (if ($s.oom // false) then "oom" elif ($o.failure_class // "") != "" then $o.failure_class
               elif $o.verify_failed then "verify" else ($o.status // "") end) as $cls
           | ($s.agents // [] | last | .rc) as $rc
           | {run: ($o.run | tostring | .[0:63]), cls: $cls}
             + (if ($s.gate // "" | test("^[a-z0-9][a-z0-9._-]{0,39}$")) then {gate: $s.gate} else {} end)
             + (if ($rc | type) == "number" and $rc >= 0 and $rc <= 255 then {exit: ($rc | floor)} else {} end)
             + (if ($s.plan_sha // "" | tostring | test("^[0-9a-f]{7,64}$")) then {plan_sha: ($s.plan_sha | .[0:12])} else {} end)
           | select(.cls | test("^[a-z0-9-]{1,20}$")) end)' "$STATE/taskruns.json" 2>/dev/null)"
    [ -n "$hentry" ] || hentry=null
    # The plan the run posted (null: none): awaiting when the gate stopped it, else executed (plan-state.sh)
    plan_in="$(jq -c --arg run "$name" --argjson o "$outcome" --arg gm "$(plan_gate_conf "${key%#*}")" "$plan_fact_jq" "$STATE/taskruns.json" 2>/dev/null)"
    [ -n "$plan_in" ] || plan_in=null
    # A failed `go` run that left nothing behind (no pull request, nothing pushed): its plan returns to awaiting (P2)
    go_in="$(jq -cn --argjson o "$outcome" "$plan_go_fact_jq" 2>/dev/null)"; [ -n "$go_in" ] || go_in=null
    # A run held by the gate without a plan comment: the plan that waited before it is stale
    hold_in=null
    if [ "$plan_in" = null ]; then
      hold_in="$(jq -c --arg run "$name" --argjson o "$outcome" "$plan_hold_fact_jq" "$STATE/taskruns.json" 2>/dev/null)"; [ -n "$hold_in" ] || hold_in=null
    fi
    if [ -n "$key" ] && [ "$(mode lease)" != off ]; then
      task="$(awk -v k="$key" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null)"; task="${task:-$key}"
      # A run of a pull request that belongs to another task (a review or fix of the PR of an issue): its outcome names
      # that pull request. The mapping (TASK_OF_FILE) lists only pull requests with a live run, so without the link the
      # mirror would lose the task's pull request once this run is gone, and leave the issue at ai:working for good.
      if [ "$task" != "$key" ]; then
        outcome="$(jq -c --arg k "$key" 'if (.pr_url // "") == "" and ($k | test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$"))
          then .pr_url = "https://github.com/\($k | split("#")[0])/pull/\($k | split("#")[1])" else . end' <<<"$outcome")"
      fi
      # The task's budget (counted once per run): opus plans and Claude seconds; over it the task waits for a person
      if ! tl_write "$task" "${budget_jq}
        | (if \$he == null then . else (${history_jq}) end)
        | (if \$pl == null then . else (${plan_jq}) end)
        | (if \$hf == null then . else (${plan_stale_jq}) end)
        | (if \$gf == null then . else (${plan_return_jq}) end)" --argjson pl "$plan_in" --argjson hf "$hold_in" --argjson gf "$go_in" --arg maxr "$PLAN_MAX_RETURNS" --argjson he "$hentry" --arg maxn "$HISTORY_ENTRIES" --arg maxb "$HISTORY_MAX_BYTES" --arg o "$outcome" --argjson use "$(jq -c '
          def result($task; $res): [.items[] | select(.metadata.labels["tekton.dev/pipelineTask"] == $task
              or ($task == "record-run" and .metadata.labels["tekton.dev/pipelineTask"] == "review" and any(.status.steps[]?; .name == "record-summary" and .terminated.exitCode == 0)))
            | .status.results[]? | select(.name == $res) | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {};
          (result("record-run"; "summary").agents // []) as $a
          | {plans: [$a[] | select(.task == "plan" and any(.ran[]?; test("^claude .*opus"; "i")))] | length,
             secs: ([$a[] | select(any(.ran[]?; startswith("claude ") and (test("usage threshold") | not))) | .s // 0] | add // 0)}' \
          "$STATE/taskruns.json" 2>/dev/null || echo '{"plans":0,"secs":0}')" --arg run "$name" \
          --argjson maxp "$(task_budget "$task" 1)" --argjson maxs "$(task_budget "$task" 2)"; then
        echo "could not write the outcome of ${name} to the Lease of ${task}: next tick" >&2; continue
      fi
    fi
    code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
      -H 'Content-Type: application/merge-patch+json' \
      --data "$(jq -cn --arg t "$(date -u +%FT%TZ)" '{metadata: {annotations: {"ai-factory/reconciled": $t}}}')")"
    case "$code" in
      200) echo "$(date -u +%FT%TZ) outcome of ${name}${key:+ (${task:-$key})}: ${outcome}" ;;
      404) ;;
      *) echo "could not mark ${name} reconciled (HTTP ${code})" >&2 ;;
    esac
  done
}

# quota_tick: a used-up usage limit reported by an agent (annotation ai-factory/quota-<engine> = "<until epoch> <reason>"
# on its run-note Lease; agents do not write llm-block-*) becomes Lease llm-block-<engine> (annotation ai-factory/until),
# through the shared writer llm-block.sh (also used by the dispatcher's OpenCode Go gate), when it reaches further. A reported time in the past is ignored; one more than 8 days ahead (no usage window is longer than a week) is cut to 8 days (claude-api: 35, its monthly budget limit), so a bogus report cannot block an engine for long.
quota_tick() {
  local code engine until reason pod cur
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Frun-note%3Dtrue" "$STATE/notes.json")"
  [ "$code" = 200 ] || { echo "could not list the run notes (HTTP ${code})" >&2; return 1; }
  jq -r --argjson now "$(date +%s)" '[.items[] | .metadata.annotations as $a | ($a["ai-factory/pod"] // .metadata.name) as $pod
      | $a | to_entries[] | select(.key | test("^ai-factory/quota-[a-z0-9-]{1,30}$"))
      | (.value | split(" ")) as $v | ($v[0] | tonumber? // 0) as $u
      # Cut to 8 days, rounded down to the hour: the cut is the same in every tick of that hour, so the block is not
      # rewritten (pushed on by a minute) every tick
      | select($u > $now) | (if (.key == "ai-factory/quota-claude-api" and $u <= $now + 35 * 86400) then $u elif $u > $now + 8 * 86400 then (($now + 8 * 86400) / 3600 | floor) * 3600 else $u end) as $u
      # Flatten CR/LF in reason/pod: otherwise while read splits the record and feeds junk as engine.
      # Replace whitespace in pod with '-' so `while read -r engine until pod reason` never splits pod into reason.
      | {engine: (.key | ltrimstr("ai-factory/quota-")),
         until: $u,
         reason: ($v[1:] | join(" ") | gsub("[\\r\\n]+"; " ") | .[0:200]),
         pod: ($pod | tostring | gsub("[\\r\\n\\t ]+"; "-") | .[0:200])}]
    | group_by(.engine)[] | max_by(.until) | "\(.engine) \(.until) \(.pod) \(.reason)"' "$STATE/notes.json" 2>/dev/null \
  | while read -r engine until pod reason; do
    llm_block_write "$engine" "$until" "${reason:-usage limit used up}" "reconcile (reported by ${pod})" \
      && echo "$(date -u +%FT%TZ) ${engine} usage limit used up until $(date -u -d "@${until}" +%FT%TZ) (reported by ${pod})"
  done
}

# llm_block_write: Lease llm-block-<engine>, one format, never shortened (shared with the dispatcher)
LB_DIR="${LB_DIR:-$STATE/llm-block}"
source "$RDIR/llm-block.sh"

# claude_unblock_tick: early end of a Claude Max block by the reading of the claude-max-probe CronJob (switch claude_unblock)
source "$RDIR/llm-unblock.sh"

# mirror_tick: state labels ai:* as a mirror of the task state (switch mirror)
source "$RDIR/mirror.sh"

# wake_check / wake_sleep: wake-ups from webhook events (switch wake)
source "$RDIR/wake.sh"
# input_tick: ai:queued / ai:triage / ai:backlog set by people (switch input)
source "$RDIR/input.sh"
# commands.sh: `@ai size` in comments (scan, size, reactions; switch commands)
source "$RDIR/commands.sh"
# resume_tick: auto-resume after a transient failure (moved here from the dispatch container)
source "$RDIR/resume.sh"
# stranded_tick: a run whose volume node is gone (its pod can never be scheduled) is created again and the old one cancelled
source "$RDIR/stranded.sh"
# conflict_handle: conflicts of the factory's pull requests with their base (from mirror_tick)
source "$RDIR/conflict.sh"
# sync_tick: the project board "Fabryka" (switch sync)
source "$RDIR/sync.sh"
# Reviews dropped at the daily limit: a note on the pull request (review-drop.sh)
source "$RDIR/review-drop.sh"
# Runs that wait in the queue: a note with the reason on the pull request (queue-note.sh)
source "$RDIR/queue-note.sh"
# Automatic reviews wait for the finished CI of their commit (review-ci.sh; switch REVIEW_WAIT_CI)
source "$RDIR/review-ci.sh"
# `@ai review` of a person: eyes and the queue note within seconds, on its own clock (review-seen.sh)
source "$RDIR/review-seen.sh"

# tick_sleep: the pause before the next tick. RECONCILE_BUSY_SECONDS (15) while a task has a waiting or working run or one that
# finished in the last 5 minutes (its outcome and the next label are due), otherwise RECONCILE_SECONDS: a transition of the
# state labels was 2-4 minutes late with a tick of 60 s plus its own duration.
RECONCILE_BUSY_SECONDS="${RECONCILE_BUSY_SECONDS:-15}"
tick_sleep() {
  if jq -se --argjson now "$(date +%s)" 'any(.[]; .done == null
      or ((.done | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0) > $now - 300))' "$STATE/runs.jsonl" >/dev/null 2>&1
  then echo "$RECONCILE_BUSY_SECONDS"; else echo "$RECONCILE_SECONDS"; fi
}
# heartbeat OK TICK_SECONDS: Lease HEARTBEAT_LEASE with the last tick, the last complete one (OK = 0), the remaining
# GitHub rate limit, the writes of the last hour, the tick's duration and the switches (read by monitoring)
heartbeat() {
  local ok="$1" secs="$2" t patch code m modes=""
  t="$(date -u +%FT%TZ)"
  for m in cancel lease mirror input sync wake; do modes="${modes}${m}=$(mode "$m") "; done
  patch="$(jq -cn --arg t "$t" --arg ok "$([ "$ok" = 0 ] && echo "$t" || echo "")" --arg rem "$(awk '{ print $1 }' "$BUDGET_REMAINING_FILE" 2>/dev/null)" \
    --arg w "$(budget_count 3600)" --arg s "$secs" --arg m "${modes% }" '
    {metadata: {labels: {"ai-factory/heartbeat": "true"}, annotations: ({"ai-factory/last-tick": $t, "ai-factory/rate-remaining": $rem,
      "ai-factory/writes-last-hour": $w, "ai-factory/tick-seconds": $s, "ai-factory/modes": $m}
      + (if $ok != "" then {"ai-factory/last-ok": $ok} else {} end))},
     spec: {holderIdentity: "reconcile", renewTime: ($t | sub("Z$"; ".000000Z"))}}')"
  code="$(kapi PATCH "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${HEARTBEAT_LEASE}" "$STATE/hb.json" \
    -H 'Content-Type: application/merge-patch+json' --data "$patch")"
  if [ "$code" = 404 ]; then
    code="$(kapi POST "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases" "$STATE/hb.json" -H 'Content-Type: application/json' \
      --data "$(jq -c --arg n "$HEARTBEAT_LEASE" '. + {apiVersion: "coordination.k8s.io/v1", kind: "Lease"} | .metadata.name = $n' <<<"$patch")")"
  fi
  case "$code" in 200|201) ;; *) echo "could not write the heartbeat Lease (HTTP ${code})" >&2 ;; esac
}

ns="${NAMESPACE:-$(cat "$sa/namespace" 2>/dev/null)}"
[ -z "${RECONCILE_LIB:-}" ] || return 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
self="$(cat "$DIR"/*.sh 2>/dev/null | sha256sum)"
echo "reconcile: runs of closed issues / pull requests in ${ns}, every ${RECONCILE_SECONDS}s"
# map_waiting on its own clock, next to the tick, with its own state directory (scratch files, ETag cache)
( STATE="$STATE/map"; mkdir -p "$STATE/cache"
  while kill -0 "$$" 2>/dev/null; do sleep "${MAP_POLL_SECONDS:-10}"; map_waiting; done ) &
map_pid=$!
# The `@ai review` requests of people: eyes within seconds (review-seen.sh), next to the tick, with its own state directory
( review_seen_loop ) &
seen_pid=$!
# The long phases (mirror, sync) take webhook deliveries and people's moves in between their items (wake.sh, pulse)
PULSE=1
# lap NAME: the seconds since the last lap, for the log of a slow tick
lap() { local t; t="$(date +%s)"; laps="${laps} $1=$(( t - lap_at ))s"; lap_at="$t"; date +%s > "$ALIVE_FILE"; }  # a finished stage is progress: a tick of 6+ min with many tasks must not trip the 600 s liveness (2026-12-26: restarts 14:5xZ, 15:04Z)
while :; do
  # A new version of the ConfigMap (mounted as a volume, updated in place): start over with it
  if [ "$(cat "$DIR"/*.sh 2>/dev/null | sha256sum)" != "$self" ]; then
    echo "$(date -u +%FT%TZ) configuration changed, restarting"; kill "$map_pid" "$seen_pid" 2>/dev/null; exec bash "$DIR/reconcile.sh"
  fi
  start="$(date +%s)"; laps=""; lap_at="$start"
  # People first: a backlog stops in the reconcile round right after it
  input_tick; lap input
  reconcile_tick; rc=$?; lap reconcile
  # The comment commands: after reconcile_tick, which refreshes the pull request -> task map they use
  cmd_scan
  # Kubernetes only, also while GitHub asks to wait
  quota_tick
  claude_unblock_tick
  claude_api_unblock_tick
  # RUNS_OK: the run listing of this tick is complete (the idle label sweep removes labels only on a complete one)
  if [ "$rc" = 0 ]; then RUNS_OK=1; elif list_runs "$STATE/runs.jsonl"; then RUNS_OK=1; else RUNS_OK=0; fi
  outcomes_tick
  # The `@ai go` commands that waited for a run of their task (commands.sh): after the outcomes are in the Leases
  go_tick
  # Only after a complete tick: the closed tasks are known (fail-closed, as the dispatcher did)
  [ "$rc" = 0 ] && { resume_tick; stranded_tick; }
  # The runs listed earlier do not include the ones go_tick / resume_tick just created: list again for the mirror (its idle
  # sweep needs a complete, current listing, RUNS_OK)
  # A failed listing leaves the earlier (complete) one in place
  if list_runs "$STATE/runs.jsonl"; then RUNS_OK=1; else RUNS_OK=0; fi
  lap outcomes
  mirror_tick; lap mirror
  sync_tick
  sync_stage_tick; lap sync
  review_drop_tick
  review_replaced_tick
  review_ci_tick
  queue_note_tick
  date +%s > "$ALIVE_FILE"
  heartbeat "$rc" $(( $(date +%s) - start ))
  [ $(( $(date +%s) - start )) -lt "${SLOW_TICK_SECONDS:-45}" ] || echo "$(date -u +%FT%TZ) slow tick $(( $(date +%s) - start ))s:${laps}"
  wake_sleep "$(tick_sleep)"
done
