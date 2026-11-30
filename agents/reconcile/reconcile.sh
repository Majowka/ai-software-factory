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
# Only runs requested before the issue / PR was closed are stopped: `@ai` on a closed issue is a deliberate request. A
# resumed run counts from its original request (annotation ai-factory/requested-at, set by the dispatcher).
# Timestamps have whole seconds: a run requested in the same second as the close counts as requested before it.
# A GitHub error leaves that task as it was in this tick (fail-safe); the file keeps its last known state. A 404 / 410
# (or a 301 of a transferred issue) counts as closed only when the repository itself still answers 200: lost access or
# a renamed repository stops nothing. A 403 / 429 ends the tick and waits Retry-After (or the rate limit reset, at least
# 60 s) before GitHub is asked again.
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
mkdir -p "$STATE/cache"

sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
k8s="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
# kapi METHOD PATH OUTFILE [curl args]: prints the HTTP code (000 = no response)
kapi() {
  local method="$1" path="$2" out="$3"; shift 3
  curl -sS --connect-timeout 10 --max-time 60 --cacert "$sa/ca.crt" \
    -H "Authorization: Bearer $(cat "$sa/token")" -o "$out" -w '%{http_code}' -X "$method" "${k8s}${path}" "$@" 2>/dev/null || echo 000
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
  : > "$4"
  curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer ${token}" -H 'Accept: application/vnd.github+json' \
    ${2:+-H "If-None-Match: $2"} -D "$4" -o "$3" -w '%{http_code}' \
    "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000
}
# header FILE NAME: the value of a response header
header() { tr -d '\r' < "$1" | awk -v n="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" -F': *' 'tolower($1) == n { v = $2 } END { print v }'; }
# backoff HEADERFILE: GitHub refused (403 / 429): no GitHub call before Retry-After, the rate limit reset, or 60 s
backoff() {
  local wait reset
  wait="$(header "$1" retry-after)"
  if [ -z "$wait" ]; then
    reset="$(header "$1" x-ratelimit-reset)"
    [ -n "$reset" ] && wait=$(( reset - $(date +%s) ))
  fi
  [ "${wait:-0}" -ge 60 ] 2>/dev/null || wait=60
  echo $(( $(date +%s) + wait )) > "$STATE/backoff"
  echo "GitHub refused (rate limit or abuse protection): next GitHub call in ${wait}s" >&2
}

# What of a PipelineRun is needed (a run carries its whole pipeline spec)
reduce_runs='.items[] | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
  | select(($p["repo-full-name"] // "") != "" and (($p.issue // $p["pr-number"] // "") != ""))
  | {name: .metadata.name, key: "\($p["repo-full-name"])#\($p.issue // $p["pr-number"])",
     created: .metadata.creationTimestamp, rv: .metadata.resourceVersion,
     requested: (.metadata.annotations["ai-factory/requested-at"] // .metadata.creationTimestamp), pending: (.spec.status == "PipelineRunPending"),
     cancelling: ((.spec.status // "") | startswith("Cancelled")),
     done: .status.completionTime, failed: (((.status.conditions // [])[0].status // "") == "False")}'

# list_runs OUTFILE: every run of the namespace, reduced; 0 when all pages came
list_runs() {
  local out="$1" cont="" code
  : > "$out"
  while :; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns?limit=50${cont:+&continue=$cont}" "$STATE/page.json")"
    if [ "$code" != 200 ]; then echo "could not list PipelineRuns (HTTP ${code})" >&2; return 1; fi
    jq -c "$reduce_runs" "$STATE/page.json" >> "$out" || return 1
    cont="$(jq -r '.metadata.continue // "" | @uri' "$STATE/page.json")"
    [ -n "$cont" ] || return 0
  done
}

# task_keys RUNS NOW: the tasks worth a look: a run waits or works, or a failed run may still be resumed
task_keys() {
  jq -r --argjson now "$2" --argjson win "$RECONCILE_RESUME_WINDOW" \
    'select(.done == null or (.failed and ($now - (.done | fromdateiso8601)) < $win)) | .key' "$1" | sort -u
}

# task_state KEY: prints "open", "closed <closed_at>" or nothing on an error. The answer is cached with its ETag.
task_state() {
  local key="$1" repo="${1%#*}" number="${1##*#}" file etag code
  file="$STATE/cache/$(printf '%s' "$key" | tr '/#' '__')"
  etag="$(sed -n 1p "$file" 2>/dev/null)"
  code="$(gapi_get "repos/${repo}/issues/${number}" "$etag" "$STATE/issue.json" "$STATE/issue.headers")"
  case "$code" in
    200)
      etag="$(header "$STATE/issue.headers" etag)"
      jq -r 'if .state == "closed" then "closed \(.closed_at // "9999-12-31T23:59:59Z")" else "open" end' "$STATE/issue.json" \
        > "$STATE/state.txt" 2>/dev/null || { echo "unreadable answer for ${key}" >&2; return; }
      printf '%s\n%s\n' "$etag" "$(cat "$STATE/state.txt")" > "$file"
      cat "$STATE/state.txt" ;;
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
        case "$code" in 403|429) backoff "$STATE/repo.headers" ;; esac
        echo "${key} answers HTTP ${issue_code} and its repository HTTP ${code}: left as it is" >&2
      fi ;;
    403|429)
      backoff "$STATE/issue.headers" ;;
    *)
      echo "could not read ${key} (HTTP ${code})" >&2 ;;
  esac
}

# reconcile_tick: one round. Writes CLOSED_FILE and stops the runs of closed tasks.
reconcile_tick() {
  local now key st closed_at name pending cancelling code
  now="$(date +%s)"
  if [ "$(cat "$STATE/backoff" 2>/dev/null || echo 0)" -gt "$now" ]; then return 1; fi
  list_runs "$STATE/runs.jsonl" || return 1
  gh_token || { echo "could not mint a GitHub token" >&2; return 1; }
  touch "$CLOSED_FILE"
  : > "$STATE/closed.new"
  while read -r key; do
    [ -n "$key" ] || continue
    st="$(task_state "$key")"
    # Refused by GitHub: stop here, keep the files as they were
    [ -s "$STATE/backoff" ] && [ "$(cat "$STATE/backoff")" -gt "$(date +%s)" ] && return 1
    if [ -z "$st" ]; then
      # Error: keep what the file said about this task
      grep -F "${key} " "$CLOSED_FILE" | awk -v k="$key" '$1 == k' >> "$STATE/closed.new"
      continue
    fi
    [ "${st%% *}" = closed ] || continue
    closed_at="${st#closed }"
    echo "${key} ${closed_at}" >> "$STATE/closed.new"
    # Runs of this task requested before it was closed and still waiting or working
    jq -r --arg k "$key" --arg c "$closed_at" \
      'select(.key == $k and .done == null and .requested <= $c) | "\(.name) \(.pending) \(.cancelling) \(.rv)"' "$STATE/runs.jsonl" \
      | while read -r name pending cancelling rv; do
        [ "$cancelling" = true ] && continue
        if [ "$pending" = true ]; then
          # Only if it is still the waiting run that was listed: started by the dispatcher in the meantime, it changed
          # (409) and is cancelled in the next round instead
          code="$(kapi DELETE "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
            -H 'Content-Type: application/json' --data "{\"preconditions\":{\"resourceVersion\":\"${rv}\"}}")"
          case "$code" in
            200|202) echo "$(date -u +%FT%TZ) deleted waiting run ${name}: ${key} was closed at ${closed_at}" ;;
            404) ;;
            409) echo "$(date -u +%FT%TZ) ${name} changed (started?) before it could be deleted: next round" ;;
            *) echo "could not delete ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
          esac
        else
          code="$(kapi PATCH "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns/${name}" "$STATE/out.json" \
            -H 'Content-Type: application/merge-patch+json' --data '{"spec":{"status":"CancelledRunFinally"}}')"
          case "$code" in
            200) echo "$(date -u +%FT%TZ) cancelled run ${name}: ${key} was closed at ${closed_at}" ;;
            404) ;;
            *) echo "could not cancel ${name} (HTTP ${code}): $(jq -r '.message // .' "$STATE/out.json" 2>/dev/null)" >&2 ;;
          esac
        fi
      done
  done < <(task_keys "$STATE/runs.jsonl" "$now")
  sort -u "$STATE/closed.new" > "$STATE/closed.sorted"
  mv "$STATE/closed.sorted" "$CLOSED_FILE"
  date +%s > "$OK_FILE.tmp" && mv "$OK_FILE.tmp" "$OK_FILE"
  # Forget the cache of tasks without runs (pruned)
  jq -r '.key' "$STATE/runs.jsonl" | tr '/#' '__' | sort -u > "$STATE/known.txt"
  for f in "$STATE"/cache/*; do
    [ -e "$f" ] || continue
    grep -qxF "$(basename "$f")" "$STATE/known.txt" || rm -f "$f"
  done
}

ns="${NAMESPACE:-$(cat "$sa/namespace" 2>/dev/null)}"
[ -z "${RECONCILE_LIB:-}" ] || return 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
self="$(cat "$DIR"/*.sh 2>/dev/null | sha256sum)"
echo "reconcile: runs of closed issues / pull requests in ${ns}, every ${RECONCILE_SECONDS}s"
while :; do
  # A new version of the ConfigMap (mounted as a volume, updated in place): start over with it
  if [ "$(cat "$DIR"/*.sh 2>/dev/null | sha256sum)" != "$self" ]; then
    echo "$(date -u +%FT%TZ) configuration changed, restarting"; exec bash "$DIR/reconcile.sh"
  fi
  reconcile_tick
  date +%s > "$ALIVE_FILE"
  sleep "$RECONCILE_SECONDS"
done
