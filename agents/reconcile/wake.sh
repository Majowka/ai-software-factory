#!/usr/bin/env bash
# Wake-ups of the task reconciler (switch `wake`, ConfigMap reconcile-mode). The EventListener turns a webhook event that
# may change a task (issues / pull_request: closed, reopened, labeled, unlabeled, auto-merge; issue_comment: a reserved
# `@ai size` / `@ai go` command) into a ConfigMap
# wake-<delivery id> (TriggerTemplate wake) carrying only the delivery id. Every WAKE_POLL_SECONDS the reconciler reads
# them and looks every delivery up in the App's webhook deliveries (GET /app/hook/deliveries, App JWT): the
# event, the task and the actor come from GitHub only, never from the ConfigMap. A delivery GitHub does not know, or one
# of another installation, is dropped (a forged wake-up changes nothing); one GitHub did not answer for is kept and asked
# again, so no person's move is lost. The known ones go to WAKE_LOG (one JSON per
# line, the actor for the input step) and make the next tick start now instead of after RECONCILE_SECONDS.
# Wake-ups older than WAKE_MAX_AGE (600 s) are deleted whatever the switch says. observe: logs, the tick keeps its pace.
# Sourced by reconcile.sh; needs kapi, mode, ns, STATE, BACKOFF_FILE.

WAKE_POLL_SECONDS="${WAKE_POLL_SECONDS:-5}"
# A person's move is not lost for being late: a wake-up GitHub could not be asked about is kept this long
WAKE_MAX_AGE="${WAKE_MAX_AGE:-21600}"
# A delivery GitHub does not list yet is kept this long before it counts as unknown
WAKE_UNLISTED_GRACE="${WAKE_UNLISTED_GRACE:-120}"
WAKE_LOG="${WAKE_LOG:-$STATE/wakes.jsonl}"
# Deliveries kept for the next poll (not listed by GitHub yet, or no answer), one guid a line, rewritten by every wake_check:
# a person's move may be among them, so the mirror (mirror.sh) writes no person's state (backlog / triage / queued) meanwhile
WAKE_PENDING_FILE="${WAKE_PENDING_FILE:-$STATE/wake.pending}"

# app_jwt: the App's JWT (GH_APP_JWT_ONLY=1 gh-app-token.sh), renewed every 8 minutes
jwt="" jwt_at=0
app_jwt() {
  if [ -z "$jwt" ] || [ $(( $(date +%s) - jwt_at )) -gt 480 ]; then
    jwt="$(GH_APP_JWT_ONLY=1 bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { jwt=""; return 1; }
    jwt_at="$(date +%s)"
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
# app_get PATH OUT [HEADERS]: GET with the App JWT; prints the HTTP code
app_get() {
  [ -n "$jwt" ] || { echo 000; return; }
  curl_bearer "$jwt" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
    ${3:+-D "$3"} -o "$2" -w '%{http_code}' "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000
}
# The App's deliveries are listed newest first, 100 a page, for every installation and repository together: in a busy
# hour a delivery leaves the first page within seconds. A delivery not on the pages read so far is looked for on the next
# ones (cursor), at most WAKE_DELIVERY_PAGES, until the page reaches back before the wake-up was created.
WAKE_DELIVERY_PAGES="${WAKE_DELIVERY_PAGES:-40}"

# wake_delivery GUID [CREATED]: prints the delivery as {event, action, task, actor, actor_type, at, label} (issue_comment:
# also comment_id, comment_created_at, comment_head) and returns 0. Returns 1
# when GitHub's answer says it is not ours (not listed back to CREATED - 60 s, or another installation), 2 when there was
# no answer (no JWT, an HTTP error): the wake-up then stays for the next poll, so a person's label or card move is not lost
# on a GitHub hiccup. Pages read are kept for 4 s ($STATE/deliveries.json since deliveries.at, the next cursor in
# deliveries.next).
wake_delivery() {
  local guid="$1" created="${2:-0}" id code pages next oldest
  [ -n "$jwt" ] || return 2
  if [ ! -s "$STATE/deliveries.json" ] || [ $(( $(date +%s) - $(cat "$STATE/deliveries.at" 2>/dev/null || echo 0) )) -gt 4 ]; then
    code="$(app_get "app/hook/deliveries?per_page=100" "$STATE/deliveries.json" "$STATE/deliveries.headers")"
    [ "$code" = 200 ] || { echo "wake: could not list the webhook deliveries (HTTP ${code})" >&2; rm -f "$STATE/deliveries.json"; return 2; }
    wake_next_cursor > "$STATE/deliveries.next"; echo 1 > "$STATE/deliveries.pages"; date +%s > "$STATE/deliveries.at"
  fi
  while :; do
    id="$(jq -r --arg g "$guid" '[.[] | select(.guid == $g) | .id] | first // empty' "$STATE/deliveries.json" 2>/dev/null)"
    [ -z "$id" ] || break
    # Not on the pages read so far: the next page, while the oldest read is younger than the wake-up (with a minute's slack)
    pages="$(cat "$STATE/deliveries.pages" 2>/dev/null || echo 1)"; next="$(cat "$STATE/deliveries.next" 2>/dev/null)"
    oldest="$(jq -r '[.[].delivered_at | fromdateiso8601? // empty] | min // 0' "$STATE/deliveries.json" 2>/dev/null || echo 0)"
    [ -n "$next" ] && [ "$pages" -lt "$WAKE_DELIVERY_PAGES" ] && [ "$created" -gt 0 ] && [ "${oldest:-0}" -ge $(( created - 60 )) ] || return 1
    code="$(app_get "app/hook/deliveries?per_page=100&cursor=${next}" "$STATE/deliveries.page" "$STATE/deliveries.headers")"
    [ "$code" = 200 ] || { echo "wake: could not list the webhook deliveries, page $((pages + 1)) (HTTP ${code})" >&2; return 2; }
    jq -s '.[0] + .[1]' "$STATE/deliveries.json" "$STATE/deliveries.page" > "$STATE/deliveries.tmp" && mv "$STATE/deliveries.tmp" "$STATE/deliveries.json"
    wake_next_cursor > "$STATE/deliveries.next"; echo $((pages + 1)) > "$STATE/deliveries.pages"
  done
  code="$(app_get "app/hook/deliveries/${id}" "$STATE/delivery.json")"
  [ "$code" = 200 ] || { echo "wake: could not read delivery ${id} (HTTP ${code})" >&2; return 2; }
  jq -ce --arg inst "${GITHUB_APP_INSTALLATION_ID:-}" '.request.payload as $p
    | select($inst == "" or (($p.installation.id // "") | tostring) == $inst)
    | {delivery: .guid, event: .event, action: (.action // $p.action), at: .delivered_at,
       task: (if $p.repository.full_name and ($p.issue.number // $p.pull_request.number) then "\($p.repository.full_name)#\($p.issue.number // $p.pull_request.number)" else null end),
       actor: ($p.sender.login // null), actor_type: ($p.sender.type // null),
       label: ($p.label.name // null)}
      # A comment with the reserved `@ai size` / `@ai go` prefix (issue_comment created): its id, creation time and the first
      # 80 characters (for the log only; commands.sh reads the whole comment from GitHub)
      + (if .event == "issue_comment" and $p.comment then {comment_id: ($p.comment.id // null), comment_created_at: ($p.comment.created_at // null),
          comment_head: (($p.comment.body // "")[0:80])} else {} end)
      # A card of the project board (projects_v2_item): the project, the issue node, the field and its new value
      + (if $p.projects_v2_item then {project: ($p.projects_v2_item.project_node_id // null), content: ($p.projects_v2_item.content_node_id // null),
          field: ($p.changes.field_value.field_name // null), to: ($p.changes.field_value.to.name // $p.changes.field_value.to // null)} else {} end)' "$STATE/delivery.json" 2>/dev/null \
    || return 1
}

# wake_next_cursor: the cursor of the next page from the Link header of the last listing (empty on the last page)
wake_next_cursor() {
  grep -i '^link:' "$STATE/deliveries.headers" 2>/dev/null | tr ',' '\n' | grep 'rel="next"' | sed -n 's/.*[?&]cursor=\([^&>]*\).*/\1/p' | head -n 1
}

# wake_check: 0 when a known delivery asks for a tick now (switch wake enforce)
wake_check() {
  local m code name guid created woke=1 rec what age rc
  m="$(mode wake)"
  code="$(kapi GET "/api/v1/namespaces/${ns}/configmaps?labelSelector=ai-factory%2Fwake%3Dtrue" "$STATE/wakes.json")"
  [ "$code" = 200 ] || return 1
  jq -r '.items[] | "\(.metadata.name) \(.data.delivery // "-") \(.metadata.creationTimestamp | fromdateiso8601)"' "$STATE/wakes.json" 2>/dev/null \
    > "$STATE/wakes.txt" || return 1
  [ -s "$STATE/wakes.txt" ] || { : > "$WAKE_PENDING_FILE"; return 1; }
  : > "$WAKE_PENDING_FILE.new"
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
    rec="$(wake_delivery "$guid" "$created")"; rc=$?
    # No answer from GitHub, or not listed yet (GitHub lists a delivery a moment after sending it): kept for the next
    # poll, at most WAKE_MAX_AGE
    if [ "$rc" != 0 ] && { [ "$rc" = 2 ] || [ "$age" -lt "$WAKE_UNLISTED_GRACE" ]; } && [ "$age" -le "$WAKE_MAX_AGE" ]; then
      [ "$rc" = 2 ] || echo "$(date -u +%FT%TZ) wake: delivery ${guid} not listed by GitHub yet, kept" >&2
      echo "$guid" >> "$WAKE_PENDING_FILE.new"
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
  mv "$WAKE_PENDING_FILE.new" "$WAKE_PENDING_FILE"
  wake_log_trim

  return "$woke"
}

# wake_log_trim: keeps WAKE_LOG short (over 1000 lines: down to 500), cutting only lines the input step already read
# (STATE/input.offset), and moves that offset back by as many lines: a backlog of unread moves is never cut (I8)
wake_log_trim() {
  local lines off drop
  # No wake-up logged yet (a fresh pod): nothing to cut. `2>/dev/null` after `< FILE` does not hide a missing FILE
  [ -f "$WAKE_LOG" ] || return 0
  lines="$(wc -l < "$WAKE_LOG")"
  [ "$lines" -gt 1000 ] || return 0
  off="$(cat "$STATE/input.offset" 2>/dev/null || echo 0)"; [[ "$off" =~ ^[0-9]+$ ]] && [ "$off" -le "$lines" ] || off=0
  drop=$(( lines - 500 )); [ "$drop" -le "$off" ] || drop="$off"
  [ "$drop" -gt 0 ] || return 0
  tail -n +"$((drop + 1))" "$WAKE_LOG" > "$WAKE_LOG.tmp" && mv "$WAKE_LOG.tmp" "$WAKE_LOG" && echo $(( off - drop )) > "$STATE/input.offset"
}

# pulse: for the long loops of a tick (mirror, sync), between two items: every PULSE_SECONDS the wake-ups are read and the
# people's moves applied, so a label or card move does not wait for the end of the tick. On only with PULSE=1 (main loop).
# The mirror and the sync leave a task alone that input.sh touched in this round (STATE/input.touched).
PULSE_SECONDS="${PULSE_SECONDS:-15}"
pulse_at=0 pulse_woke=0
pulse() {
  [ "${PULSE:-}" = 1 ] && [ $(( $(date +%s) - pulse_at )) -ge "$PULSE_SECONDS" ] || return 0
  wake_check && pulse_woke=1
  input_tick || true
  pulse_at="$(date +%s)"
}

# wake_sleep SECONDS: sleeps up to SECONDS, in WAKE_POLL_SECONDS steps; returns early when wake_check asks for a tick (at
# once when a pulse of the last tick saw one), or when the dispatcher asks for one (file TASK_OF_FILE.now, removed here):
# a new pull request run waits for its task in TASK_OF_FILE. Independent of the switch wake: it concerns no webhook
# delivery. wake_check runs first in every step: a tick request is there after almost every long tick and must not keep
# the wake-ups from being read.
wake_sleep() {
  local end=$(( $(date +%s) + $1 )) woke
  if [ "$pulse_woke" = 1 ]; then pulse_woke=0; return 0; fi
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep "$WAKE_POLL_SECONDS"
    woke=0; wake_check && woke=1
    if [ -e "${TASK_OF_FILE}.now" ]; then rm -f "${TASK_OF_FILE}.now"; return 0; fi
    [ "$woke" = 0 ] || return 0
  done
  return 0
}
