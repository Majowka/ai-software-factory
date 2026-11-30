#!/usr/bin/env bash
# Wake-ups of the task reconciler (switch `wake`, ConfigMap reconcile-mode). The EventListener turns a webhook event that
# may change a task (issues / pull_request: closed, reopened, labeled, unlabeled, auto-merge) into a ConfigMap
# wake-<delivery id> (TriggerTemplate wake) carrying only the delivery id. Every WAKE_POLL_SECONDS the reconciler reads
# them and looks every delivery up in the App's webhook deliveries (GET /app/hook/deliveries, App JWT): the
# event, the task and the actor come from GitHub only, never from the ConfigMap. A delivery GitHub does not know, or one
# of another installation, is dropped (a forged wake-up changes nothing); one GitHub did not answer for is kept and asked
# again, so no person's move is lost. The known ones go to WAKE_LOG (one JSON per
# line, the actor for the input step) and make the next tick start now instead of after RECONCILE_SECONDS.
# Wake-ups older than WAKE_MAX_AGE (600 s) are deleted whatever the switch says. observe: logs, the tick keeps its pace.
# Sourced by reconcile.sh; needs kapi, mode, ns, STATE, BACKOFF_FILE.

WAKE_POLL_SECONDS="${WAKE_POLL_SECONDS:-5}"
WAKE_MAX_AGE="${WAKE_MAX_AGE:-600}"
# A delivery GitHub does not list yet is kept this long before it counts as unknown
WAKE_UNLISTED_GRACE="${WAKE_UNLISTED_GRACE:-120}"
WAKE_LOG="${WAKE_LOG:-$STATE/wakes.jsonl}"

# app_jwt: the App's JWT (GH_APP_JWT_ONLY=1 gh-app-token.sh), renewed every 8 minutes
jwt="" jwt_at=0
app_jwt() {
  if [ -z "$jwt" ] || [ $(( $(date +%s) - jwt_at )) -gt 480 ]; then
    jwt="$(GH_APP_JWT_ONLY=1 bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { jwt=""; return 1; }
    jwt_at="$(date +%s)"
  fi
}
# app_get PATH OUT: GET with the App JWT; prints the HTTP code
app_get() {
  [ -n "$jwt" ] || { echo 000; return; }
  curl -sS --connect-timeout 10 --max-time 30 -H "Authorization: Bearer ${jwt}" -H 'Accept: application/vnd.github+json' \
    -o "$2" -w '%{http_code}' "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000
}

# wake_delivery GUID: prints the delivery as {event, action, task, actor, actor_type, at} and returns 0. Returns 1 when
# GitHub's answer says it is not ours (not listed, or another installation), 2 when there was no answer (no JWT, an HTTP
# error): the wake-up then stays for the next poll, so a person's label or card move is not lost on a GitHub hiccup.
wake_delivery() {
  local guid="$1" id code
  [ -n "$jwt" ] || return 2
  if [ ! -s "$STATE/deliveries.json" ] || [ $(( $(date +%s) - $(stat -c %Y "$STATE/deliveries.json") )) -gt 4 ]; then
    code="$(app_get "app/hook/deliveries?per_page=100" "$STATE/deliveries.json")"
    [ "$code" = 200 ] || { echo "wake: could not list the webhook deliveries (HTTP ${code})" >&2; rm -f "$STATE/deliveries.json"; return 2; }
  fi
  id="$(jq -r --arg g "$guid" '[.[] | select(.guid == $g) | .id] | first // empty' "$STATE/deliveries.json" 2>/dev/null)"
  [ -n "$id" ] || return 1
  code="$(app_get "app/hook/deliveries/${id}" "$STATE/delivery.json")"
  [ "$code" = 200 ] || { echo "wake: could not read delivery ${id} (HTTP ${code})" >&2; return 2; }
  jq -ce --arg inst "${GITHUB_APP_INSTALLATION_ID:-}" '.request.payload as $p
    | select($inst == "" or (($p.installation.id // "") | tostring) == $inst)
    | {delivery: .guid, event: .event, action: (.action // $p.action), at: .delivered_at,
       task: (if $p.repository.full_name and ($p.issue.number // $p.pull_request.number) then "\($p.repository.full_name)#\($p.issue.number // $p.pull_request.number)" else null end),
       actor: ($p.sender.login // null), actor_type: ($p.sender.type // null),
       label: ($p.label.name // null)}
      # A card of the project board (projects_v2_item): the project, the issue node, the field and its new value
      + (if $p.projects_v2_item then {project: ($p.projects_v2_item.project_node_id // null), content: ($p.projects_v2_item.content_node_id // null),
          field: ($p.changes.field_value.field_name // null), to: ($p.changes.field_value.to.name // $p.changes.field_value.to // null)} else {} end)' "$STATE/delivery.json" 2>/dev/null \
    || return 1
}

# wake_check: 0 when a known delivery asks for a tick now (switch wake enforce)
wake_check() {
  local m code name guid created woke=1 rec what age rc
  m="$(mode wake)"
  code="$(kapi GET "/api/v1/namespaces/${ns}/configmaps?labelSelector=ai-factory%2Fwake%3Dtrue" "$STATE/wakes.json")"
  [ "$code" = 200 ] || return 1
  jq -r '.items[] | "\(.metadata.name) \(.data.delivery // "-") \(.metadata.creationTimestamp | fromdateiso8601)"' "$STATE/wakes.json" 2>/dev/null \
    > "$STATE/wakes.txt" || return 1
  [ -s "$STATE/wakes.txt" ] || return 1
  [ "$m" = off ] || app_jwt || echo "wake: could not mint the App JWT" >&2
  while read -r name guid created; do
    if [ "$m" = off ]; then
      # Off: only the old ones go
      [ $(( $(date +%s) - created )) -gt "$WAKE_MAX_AGE" ] && kapi DELETE "/api/v1/namespaces/${ns}/configmaps/${name}" "$STATE/out.json" >/dev/null
      continue
    fi
    if ! [[ "$guid" =~ ^[0-9a-f-]{36}$ ]]; then
      kapi DELETE "/api/v1/namespaces/${ns}/configmaps/${name}" "$STATE/out.json" >/dev/null
      echo "wake: ${name} without a valid delivery id, dropped" >&2; continue
    fi
    age=$(( $(date +%s) - created ))
    rec="$(wake_delivery "$guid")"; rc=$?
    # No answer from GitHub, or not listed yet (GitHub lists a delivery a moment after sending it): kept for the next
    # poll, at most WAKE_MAX_AGE
    if [ "$rc" != 0 ] && { [ "$rc" = 2 ] || [ "$age" -lt "$WAKE_UNLISTED_GRACE" ]; } && [ "$age" -le "$WAKE_MAX_AGE" ]; then
      [ "$rc" = 2 ] || echo "$(date -u +%FT%TZ) wake: delivery ${guid} not listed by GitHub yet, kept" >&2
      continue
    fi
    kapi DELETE "/api/v1/namespaces/${ns}/configmaps/${name}" "$STATE/out.json" >/dev/null
    if [ "$rc" = 2 ]; then echo "$(date -u +%FT%TZ) wake: delivery ${guid} could not be read for ${WAKE_MAX_AGE} s, dropped"; continue; fi
    if [ "$rc" != 0 ]; then echo "$(date -u +%FT%TZ) wake: delivery ${guid} unknown to GitHub (or another installation), ignored"; continue; fi
    printf '%s\n' "$rec" >> "$WAKE_LOG"
    what="$(jq -r '"\(.event)/\(.action) \(.task // "-") by \(.actor // "?")"' <<<"$rec")"
    if [ "$m" = enforce ]; then echo "$(date -u +%FT%TZ) wake: ${what}"; woke=0
    else echo "$(date -u +%FT%TZ) observe: wake ${what} (the tick keeps its pace)"; fi
  done < "$STATE/wakes.txt"
  # Keep the log short
  [ "$(wc -l < "$WAKE_LOG" 2>/dev/null || echo 0)" -le 1000 ] || { tail -n 500 "$WAKE_LOG" > "$WAKE_LOG.tmp" && mv "$WAKE_LOG.tmp" "$WAKE_LOG"; }
  return "$woke"
}

# wake_sleep SECONDS: sleeps up to SECONDS, in WAKE_POLL_SECONDS steps; returns early when wake_check asks for a tick
wake_sleep() {
  local end=$(( $(date +%s) + $1 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep "$WAKE_POLL_SECONDS"
    wake_check && return 0
  done
  return 0
}
