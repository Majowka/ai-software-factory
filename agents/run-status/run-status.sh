#!/usr/bin/env bash
# Keeps one status comment per issue / pull request up to date while the factory works on it (Deployment run-status).
# Every POLL_SECONDS: reads the PipelineRuns and TaskRuns of the namespace and the run notes of the step pods (Leases
# run-note-<pod>, written by run-note.sh: engine, fallback, what the step is doing, PR link), renders the status of
# every issue / PR with a run (render.jq) and edits the comment of the factory that carries the marker
# <!-- ai-factory:run-status -->, or creates it. Only runs whose authorize task succeeded are shown, so a comment of
# someone without write access gets no answer. The comment ends with the running token total of the issue / PR
# (usage-total.sh). Nothing is written while a run's stage and the token total do not change (a running duration alone
# does not edit the comment: GitHub's content-write limits); a finished
# run is written once more with its result and then left alone. The script restarts itself when its ConfigMap changes.
set -uo pipefail

POLL_SECONDS="${POLL_SECONDS:-20}"
PIPELINES="${STATUS_PIPELINES:-issue-agent issue-comment-agent pr-comment-agent}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${STATE_DIR:-/tmp/run-status}"
MARKER='<!-- ai-factory:run-status -->'
mkdir -p "$STATE/targets"
touch "$STATE/final.txt"

sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
k8s="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
# kapi METHOD PATH OUTFILE [curl args]: prints the HTTP code (000 = no response)
kapi() {
  local method="$1" path="$2" out="$3" code; shift 3
  code="$(curl_bearer "$(cat "$sa/token")" -sS --connect-timeout 10 --max-time 60 --cacert "$sa/ca.crt" \
    -o "$out" -w '%{http_code}' -X "$method" "${k8s}${path}" "$@" 2>/dev/null)" || true
  echo "${code:-000}"
}
# klist PATH JQ OUT: every item of a paged list, reduced by JQ (one JSON object per line). 0 when all pages came.
klist() {
  local path="$1" filter="$2" out="$3" cont="" code sep
  : > "$out"
  case "$path" in *\?*) sep='&' ;; *) sep='?' ;; esac
  while :; do
    code="$(kapi GET "${path}${sep}limit=50${cont:+&continue=$cont}" "$STATE/page.json")"
    if [ "$code" != 200 ]; then echo "could not list ${path} (HTTP ${code})" >&2; return 1; fi
    jq -c --argjson pipes "$pipes_json" "$filter" "$STATE/page.json" >> "$out" || return 1
    cont="$(jq -r '.metadata.continue // "" | @uri' "$STATE/page.json")"
    [ -n "$cont" ] || return 0
  done
}

# GitHub: installation token from gh-app-token.sh (agent-config), renewed every 45 minutes
token="" token_at=0
gh_token() {
  if [ -z "$token" ] || [ $(( $(date +%s) - token_at )) -gt 2700 ]; then
    token="$(bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { token=""; return 1; }
    token_at="$(date +%s)"
  fi
}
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
# gapi METHOD PATH OUTFILE [curl args]: prints the HTTP code. Runs in $(...) subshells, so it only uses the token;
# the main loop renews it (gh_token) in this shell, where the renewal is kept.
gapi() {
  local method="$1" path="$2" out="$3" code; shift 3
  [ -n "$token" ] || { echo 000; return; }
  code="$(curl_bearer "$token" -sS --connect-timeout 10 --max-time 60 -H 'Accept: application/vnd.github+json' \
    -o "$out" -w '%{http_code}' -X "$method" "${GITHUB_API:-https://api.github.com}/${path}" "$@" 2>/dev/null)" || true
  echo "${code:-000}"
}
# find_comment REPO NUMBER: writes {id, body} of the newest status comment of a bot on the issue / PR to
# $STATE/found.json ({} when there is none); 1 when the comments could not be read
find_comment() {
  local page=1 code
  echo '{}' > "$STATE/found.json"
  while [ "$page" -le 30 ]; do
    code="$(gapi GET "repos/$1/issues/$2/comments?per_page=100&page=${page}" "$STATE/comments.json")"
    [ "$code" = 200 ] || return 1
    jq --arg m "$MARKER" --slurpfile f "$STATE/found.json" \
      '[.[] | select(.user.type == "Bot" and (.body // "" | startswith($m))) | {id, body}] | last // $f[0]' \
      "$STATE/comments.json" > "$STATE/found.tmp" && mv "$STATE/found.tmp" "$STATE/found.json"
    [ "$(jq length "$STATE/comments.json")" -lt 100 ] && break
    page=$((page + 1))
  done
  return 0
}

# upsert REPO NUMBER BODYFILE MAY_CREATE: edits the status comment or creates one; 0 on success
upsert() {
  local repo="$1" number="$2" body="$3" may_create="$4" key id code
  key="$(printf '%s' "${repo}#${number}" | tr '/#' '__')"
  id="$(cat "$STATE/targets/${key}.id" 2>/dev/null)"
  if [ -z "$id" ]; then
    find_comment "$repo" "$number" || { echo "could not read the comments of ${repo}#${number}" >&2; return 1; }
    id="$(jq -r '.id // empty' "$STATE/found.json")"
    if [ -n "$id" ]; then
      echo "$id" > "$STATE/targets/${key}.id"
      # After a restart: the comment may already say exactly this
      jq -j '.body' "$STATE/found.json" > "$STATE/current.md"
      if [ "$(sha256sum < "$STATE/current.md")" = "$(sha256sum < "$body")" ]; then return 0; fi
    fi
  fi
  if [ -n "$id" ]; then
    code="$(gapi PATCH "repos/${repo}/issues/comments/${id}" "$STATE/response.json" --data "$(jq -Rs '{body: .}' < "$body")")"
    [ "$code" = 200 ] && return 0
    if [ "$code" = 404 ]; then rm -f "$STATE/targets/${key}.id"; id=""; else
      echo "could not edit the status comment of ${repo}#${number} (HTTP ${code}): $(jq -r '.message // .' "$STATE/response.json" 2>/dev/null)" >&2
      return 1
    fi
  fi
  [ "$may_create" = true ] || return 0
  code="$(gapi POST "repos/${repo}/issues/${number}/comments" "$STATE/response.json" --data "$(jq -Rs '{body: .}' < "$body")")"
  if [ "$code" = 201 ]; then
    jq -r .id "$STATE/response.json" > "$STATE/targets/${key}.id"
    echo "$(date -u +%FT%TZ) status comment created on ${repo}#${number}"
    return 0
  fi
  echo "could not create the status comment on ${repo}#${number} (HTTP ${code}): $(jq -r '.message // .' "$STATE/response.json" 2>/dev/null)" >&2
  return 1
}

# What of a PipelineRun the renderer needs (a run carries its whole pipeline spec)
# All runs: those of other pipelines (pr-review-agent, requirements-agent) get no comment of their own (shown false), but a
# newer one of them on the same issue / PR makes the dispatcher skip a planned resume, which the comment has to say
reduce_runs='.items[] | select(((.spec.params // []) | any(.name == "mode" and .value == "observe")) | not)
  | (.spec.pipelineRef.name as $n | $pipes | index($n) != null) as $shown
  | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
  | {name: .metadata.name, pipeline: .spec.pipelineRef.name, shown: $shown, created: .metadata.creationTimestamp,
     pending: (.spec.status == "PipelineRunPending"), start: .status.startTime, done: .status.completionTime,
     cond: ((.status.conditions // [])[0] // {} | {status, reason, message}),
     repo: $p["repo-full-name"], number: ($p.issue // $p["pr-number"]), mode: ($p.mode // ""), comment: ($p["comment-id"] // ""),
     tasks: [(.status.pipelineSpec.tasks // [])[] | {name, steps: [(.taskSpec.steps // [])[].name]}],
     resume: {attempt: (.metadata.labels["ai-factory/resume-attempt"] // ""), class: (.metadata.labels["ai-factory/failure-class"] // ""),
       of: (.metadata.annotations["ai-factory/resume-of"] // ""), max: (.metadata.annotations["ai-factory/resume-max"] // "")}}'
# All TaskRuns, not only those of the shown pipelines: their pods keep their run notes until they are gone
reduce_taskruns='.items[] | {name: .metadata.name, run: .metadata.labels["tekton.dev/pipelineRun"], task: .metadata.labels["tekton.dev/pipelineTask"],
     pod: .status.podName, summary: ([(.status.results // [])[] | select(.name == "summary") | .value] | first),
     cond: ((.status.conditions // [])[0] // {} | {status, reason, message}),
     specSteps: [(.status.taskSpec.steps // [])[].name],
     steps: [(.status.steps // [])[] | {name, running, terminated, terminationReason}],
     resume: ((.status.results // []) | map(select(.name == "resume")) | first | .value // null)}'
reduce_notes='.items[] | {pod: (.metadata.annotations["ai-factory/pod"] // ""), name: .metadata.name,
  created: .metadata.creationTimestamp, ann: (.metadata.annotations // {})}'

source "$DIR/usage-total.sh"
pipes_json="$(printf '%s\n' $PIPELINES | jq -R . | jq -sc .)"
ns="${NAMESPACE:-$(cat "$sa/namespace")}"
self="$(cat "$DIR"/*.sh "$DIR"/*.jq 2>/dev/null | sha256sum)"
echo "run-status: ${PIPELINES} in ${ns}, every ${POLL_SECONDS}s"

while :; do
  # A new version of the ConfigMap (mounted as a volume, updated in place): start over with it
  if [ "$(cat "$DIR"/*.sh "$DIR"/*.jq 2>/dev/null | sha256sum)" != "$self" ]; then
    echo "$(date -u +%FT%TZ) configuration changed, restarting"; exec bash "$DIR/run-status.sh"
  fi
  klist "/apis/tekton.dev/v1/namespaces/${ns}/pipelineruns" "$reduce_runs" "$STATE/runs.jsonl" \
    && klist "/apis/tekton.dev/v1/namespaces/${ns}/taskruns" "$reduce_taskruns" "$STATE/taskruns.jsonl" \
    && klist "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Frun-note%3Dtrue" "$reduce_notes" "$STATE/notes.jsonl" \
    || { sleep "$POLL_SECONDS"; continue; }

  if ! jq -n --slurpfile runs "$STATE/runs.jsonl" --slurpfile taskruns "$STATE/taskruns.jsonl" --slurpfile notes "$STATE/notes.jsonl" \
       --argjson now "$(date +%s)" --arg namespace "$ns" --arg logs_url "${FACTORY_LOGS_URL:-}" \
       '{runs: $runs, taskruns: $taskruns, notes: $notes, now: $now, namespace: $namespace, logs_url: $logs_url}' \
     | jq -c -f "$DIR/render.jq" > "$STATE/targets.json"; then
    echo "could not render the status" >&2; sleep "$POLL_SECONDS"; continue
  fi

  gh_token || echo "could not mint a GitHub token" >&2
  # Targets with an active run, with a finished run whose result is not written yet, or whose comment this pod already
  # wrote and that changed since (a finished run's resume note changes when a newer run, of any pipeline, replaces it)
  while IFS= read -r t; do
    repo="$(jq -r .repo <<<"$t")"; number="$(jq -r .number <<<"$t")"
    pending_final="$(jq -r '.finished[]' <<<"$t" | grep -vxF -f "$STATE/final.txt" || true)"
    active="$(jq -r .active <<<"$t")"
    key="$(printf '%s' "${repo}#${number}" | tr '/#' '__')"
    [ "$active" = true ] || [ -n "$pending_final" ] || [ -s "$STATE/targets/${key}.hash" ] || continue
    jq -j .body <<<"$t" > "$STATE/body.md"
    # Running token total of the task, kept in the comment itself (usage-total.sh); unreadable comments: try again next round
    usage_total "$key" "$repo" "$number" "$t" || { echo "could not read the comments of ${repo}#${number} for the token total" >&2; continue; }
    # Only a change of stage or of the token total (not of a running duration) edits the comment: GitHub's content-write limits
    hash="$({ jq -c .stage <<<"$t"; grep -F '<!-- ai-factory:usage-total' "$STATE/body.md"; } | sha256sum)"
    if [ "$hash" != "$(cat "$STATE/targets/${key}.hash" 2>/dev/null)" ]; then
      # A new comment only for a run that is still going: a run that ended before this pod saw it gets none
      if upsert "$repo" "$number" "$STATE/body.md" "$active"; then
        echo "$hash" > "$STATE/targets/${key}.hash"
      else
        continue
      fi
    fi
    [ -z "$pending_final" ] || printf '%s\n' "$pending_final" >> "$STATE/final.txt"
  done < <(jq -c '.[]' "$STATE/targets.json")

  # Forget runs that are gone (pruned), and delete the notes of pods that no longer belong to a TaskRun
  jq -r '.name' "$STATE/runs.jsonl" | sort -u > "$STATE/known.txt"
  grep -xF -f "$STATE/known.txt" "$STATE/final.txt" > "$STATE/final.tmp" || true
  mv "$STATE/final.tmp" "$STATE/final.txt"
  jq -r '.pod // empty' "$STATE/taskruns.jsonl" | sort -u > "$STATE/pods.txt"
  jq -r --argjson now "$(date +%s)" 'select(((.created // "1970-01-01T00:00:00Z") | fromdateiso8601) < $now - 900 and .name != null and .name != "")
    | "\(if .pod == null or .pod == "" then "-" else .pod end)\t\(.name)"' \
    "$STATE/notes.jsonl" | while IFS=$'\t' read -r pod lease; do
    [ -n "$lease" ] || continue
    grep -qxF "$pod" "$STATE/pods.txt" && continue
    code="$(kapi DELETE "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${lease}" "$STATE/delete.json")"
    case "$code" in 200|202|404) ;; *) echo "could not delete the run note ${lease} (HTTP ${code})" >&2 ;; esac
  done
  sleep "$POLL_SECONDS"
done
