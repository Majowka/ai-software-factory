#!/usr/bin/env bash
# Finds orphaned ARC runners (CronJob orphan-runners, every 30 minutes). Alerts only, deletes nothing.
# An EphemeralRunner (namespace arc-runners) can stay Running for days after its job ended and the runner was removed from
# GitHub: on 2026-12-24 k3s-arc-org-runner-tczd2 (job failed 2026-12-20 20:39Z, runnerId gone from the org) was the only
# non-DaemonSet pod on kamil-poc-gwxdz, so Karpenter (WhenEmpty) could not remove the node for 3.5 days.
# One tick: reads the EphemeralRunners (Kubernetes API) and the self-hosted runners of the organisation (GitHub API,
# installation token with organization_self_hosted_runners=read); an EphemeralRunner in phase Running for at least
# MIN_AGE_HOURS whose runnerId is not among the runners of the organisation is an orphan: log line `ALERT orphan-runner`
# and exit 1 (the Job fails, like webhook-replay). A GitHub or Kubernetes error, a refused request or an incomplete list
# never means "the runner is gone": the tick says `ERROR` and exits 2 without naming any orphan.
# Sourcing the script with ORPHAN_RUNNERS_LIB=1 only defines the functions (agents/tests/orphan-runners-test.sh).
set -uo pipefail

ORG="${ORG:-Majowka}"
RUNNERS_NS="${RUNNERS_NS:-arc-runners}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-2}"
MAX_PAGES="${MAX_PAGES:-20}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
W="${WORK_DIR:-/tmp/orphan-runners}"
mkdir -p "$W"
sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
k8s="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
log() { echo "$(date -u +%FT%TZ) $*"; }

# curl_bearer TOKEN [curl args]: the token goes in a 0600 temp file (-H @file), never in argv
curl_bearer() {
  local _t="$1" _hf _rc; shift
  _hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$_t" > "$_hf" || { rm -f "$_hf"; return 1; }
  curl -q -H @"$_hf" "$@"; _rc=$?
  rm -f "$_hf"; return "$_rc"
}

# find_orphans RUNNERS_FILE ORG_RUNNER_IDS_FILE NOW: tab-separated name, age in hours, runnerId of every orphan.
# RUNNERS_FILE: the EphemeralRunnerList; ORG_RUNNER_IDS_FILE: a JSON array of the ids of the organisation's runners.
find_orphans() {
  jq -r --slurpfile ids "$2" --argjson now "$3" --argjson min "$MIN_AGE_HOURS" '
    ($ids[0] | map(tostring)) as $known
    | .items[]
    | select(.status.phase == "Running")
    | ((($now - (.metadata.creationTimestamp | fromdateiso8601)) / 3600) | floor) as $age
    | select($age >= $min)
    | select(((.status.runnerId // "") | tostring) as $id | ($id == "" or $id == "0" or (($known | index($id)) == null)))
    | [.metadata.name, $age, (.status.runnerId // "none")] | @tsv' "$1"
}

# org_runner_ids OUTFILE: a JSON array of all runner ids of the organisation; fails on any error or an incomplete list
org_runner_ids() {
  local page=1 code total=-1 first_total="" rc
  gh_token="$(GH_APP_TOKEN_PERMISSIONS=organization_self_hosted_runners=read GH_APP_TOKEN_STRICT=1 \
    timeout "${TOKEN_TIMEOUT_SECONDS:-90}" bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" && [ -n "$gh_token" ] || { log "ERROR cannot mint the GitHub token"; return 1; }
  echo '[]' > "$1"
  while [ "$page" -le "$MAX_PAGES" ]; do
    rc=0
    code="$(curl_bearer "$gh_token" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' -o "$W/page.json" -w '%{http_code}' \
      "${GITHUB_API}/orgs/${ORG}/actions/runners?per_page=100&page=${page}" 2>/dev/null)" || rc=$?
    [ "$rc" = 0 ] || { log "ERROR GitHub runners list: transfer failed (curl ${rc}, page ${page})"; return 1; }
    [ "${code:-000}" = 200 ] || { log "ERROR GitHub runners list: HTTP ${code:-000} (page ${page})"; return 1; }
    jq -e '(.total_count | type == "number") and (.runners | type == "array")' "$W/page.json" >/dev/null 2>&1 \
      || { log "ERROR GitHub runners list: unexpected answer (page ${page})"; return 1; }
    total="$(jq -r .total_count "$W/page.json")"
    # The list changed while it was read (a registration came or went between pages): the pages no longer add up
    [ -z "$first_total" ] && first_total="$total"
    [ "$total" = "$first_total" ] || { log "ERROR GitHub runners list changed while it was read (total ${first_total} -> ${total}, page ${page})"; return 1; }
    jq -c --slurpfile p "$W/page.json" '. + ($p[0].runners | map(.id))' "$1" > "$W/ids.tmp" && mv "$W/ids.tmp" "$1"
    [ "$(jq length "$1")" -ge "$total" ] && return 0
    [ "$(jq '.runners | length' "$W/page.json")" -gt 0 ] || break
    page=$((page + 1))
  done
  log "ERROR GitHub runners list incomplete: $(jq length "$1") of ${total}"
  return 1
}

# confirm_absent ID: 0 only when GitHub answers 404 for this very runner (definitive), 1 when it is registered, 2 on any other answer
confirm_absent() {
  local code rc=0
  code="$(curl_bearer "$gh_token" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
    -H 'X-GitHub-Api-Version: 2022-11-28' -o /dev/null -w '%{http_code}' "${GITHUB_API}/orgs/${ORG}/actions/runners/${1}" 2>/dev/null)" || rc=$?
  [ "$rc" = 0 ] || return 2
  case "$code" in 404) return 0 ;; 200) return 1 ;; *) return 2 ;; esac
}

main() {
  local code rc=0 orphans n confirmed="" name age id
  # The kube-apiserver answers 429/5xx when it is busy (the CronJobs on :00 start together): try 3 times, wait between tries
  local try
  for try in 1 2 3; do
    rc=0
    code="$(curl_bearer "$(cat "$sa/token")" -sS --connect-timeout 10 --max-time 60 --cacert "$sa/ca.crt" -o "$W/runners.json" \
      -w '%{http_code}' "${k8s}/apis/actions.github.com/v1alpha1/namespaces/${RUNNERS_NS}/ephemeralrunners" 2>/dev/null)" || rc=$?
    case "$rc:${code:-000}" in 0:429|0:5??) [ "$try" = 3 ] || { log "retry: list EphemeralRunners answered HTTP ${code} (try ${try} of 3)"; sleep "${RETRY_SLEEP_SECONDS:-20}"; continue; } ;; esac
    break
  done
  [ "$rc" = 0 ] || { log "ERROR cannot list EphemeralRunners (curl ${rc})"; return 2; }
  [ "${code:-000}" = 200 ] || { log "ERROR cannot list EphemeralRunners (HTTP ${code:-000})"; return 2; }
  jq -e '.items | type == "array"' "$W/runners.json" >/dev/null 2>&1 || { log "ERROR unexpected EphemeralRunner list"; return 2; }
  org_runner_ids "$W/org-ids.json" || return 2
  orphans="$(find_orphans "$W/runners.json" "$W/org-ids.json" "$(date +%s)")" || { log "ERROR cannot evaluate"; return 2; }
  n="$(jq '.items | length' "$W/runners.json")"
  if [ -z "$orphans" ]; then log "ok: ${n} EphemeralRunners, $(jq length "$W/org-ids.json") runners in ${ORG}, no orphan"; return 0; fi
  # The list is paged and changes while it is read: a candidate with an id is only an orphan when GitHub itself says 404 for that runner
  while IFS=$'\t' read -r name age id; do
    case "$id" in
      none|0) confirmed="${confirmed}${name}"$'\t'"${age}"$'\t'"${id}"$'\n' ;;
      *) confirm_absent "$id"; rc=$?
         case "$rc" in
           0) confirmed="${confirmed}${name}"$'\t'"${age}"$'\t'"${id}"$'\n' ;;
           1) log "ok: ${name} (runnerId ${id}) is registered after all (the list changed while it was read)" ;;
           *) log "ERROR cannot confirm that runner ${id} (${name}) is gone"; return 2 ;;
         esac ;;
    esac
  done <<< "$orphans"
  [ -n "$confirmed" ] || { log "ok: ${n} EphemeralRunners, no confirmed orphan"; return 0; }
  while IFS=$'\t' read -r name age id; do
    [ -n "$name" ] || continue
    log "ALERT orphan-runner name=${name} age_h=${age} runnerId=${id} (Running, GitHub answers 404 for this runner in ${ORG}; it keeps its node from being removed; kubectl -n ${RUNNERS_NS} delete ephemeralrunner ${name})"
  done <<< "$confirmed"
  return 1
}

if [ -z "${ORPHAN_RUNNERS_LIB:-}" ]; then main; exit $?; fi
