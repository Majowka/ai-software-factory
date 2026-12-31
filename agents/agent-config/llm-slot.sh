#!/usr/bin/env bash
# Caps how many agent tasks talk to one engine at the same time, so the provider's rate limit is not hit (HTTP 429).
# Source it, then: llm_slot_acquire <engine> <log>; ...run the engine...; llm_slot_release.
# The limit per engine is LLM_SLOTS_<ENGINE> in routing.env (e.g. LLM_SLOTS_OPENCODE=3); 0 or unset = no limit.
# Slots and the queue are Kubernetes Leases in the run's namespace (Role llm-slots): a task takes a free slot
# llm-slot-<engine>-<i>, i < limit, or waits in the queue (ticket llm-q-<engine>-<pod>-<pid>) and gets the next free
# slot in arrival order (FIFO). A background loop renews the lease; a pod that dies without releasing it (timeout,
# eviction) frees it after LLM_SLOT_LEASE_SECONDS. Waiting does not count against the engine's timeout.
# Fail-open: when the API is not reachable or the service account may not use Leases, the task runs without a slot.
_llm_sa="${LLM_SLOT_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
_llm_api="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}"
_llm_held=""      # name of the slot lease this process holds
_llm_hb_pid=""    # heartbeat loop
_llm_cur=""       # file with the lease the heartbeat renews
_llm_out=""       # temp file for Kubernetes API responses
_llm_id=""        # lease holderIdentity
_llm_traps_saved=""
_llm_prev_exit_spec=""
_llm_prev_exit_cmd=""
_llm_prev_term_spec=""
_llm_prev_int_spec=""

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
_llm_trap_cmd() {
  local spec="$1"
  [ -n "$spec" ] || return 0
  eval "set -- $spec"
  [ "${2:-}" = "--" ] && printf '%s' "${3:-}"
}

_llm_install_traps() {
  [ -z "$_llm_traps_saved" ] || return 0
  _llm_prev_exit_spec="$(trap -p EXIT)"
  _llm_prev_exit_cmd="$(_llm_trap_cmd "$_llm_prev_exit_spec")"
  _llm_prev_term_spec="$(trap -p TERM)"
  _llm_prev_int_spec="$(trap -p INT)"
  _llm_traps_saved=1
  trap '_llm_on_exit' EXIT
  trap 'llm_slot_release; exit 143' TERM
  trap 'llm_slot_release; exit 130' INT
}

_llm_restore_traps() {
  [ -n "$_llm_traps_saved" ] || return 0
  _llm_traps_saved=""
  if [ -n "$_llm_prev_exit_spec" ]; then eval "$_llm_prev_exit_spec"; else trap - EXIT; fi
  if [ -n "$_llm_prev_term_spec" ]; then eval "$_llm_prev_term_spec"; else trap - TERM; fi
  if [ -n "$_llm_prev_int_spec" ]; then eval "$_llm_prev_int_spec"; else trap - INT; fi
  _llm_prev_exit_spec=""; _llm_prev_exit_cmd=""; _llm_prev_term_spec=""; _llm_prev_int_spec=""
}

_llm_on_exit() {
  local rc=$? prev="$_llm_prev_exit_cmd"
  llm_slot_release
  if [ -n "$prev" ]; then eval "$prev"; fi
  return "$rc"
}

_llm_now() { date -u +%Y-%m-%dT%H:%M:%S.%6NZ; }

# _llm_curl <method> <out file> <max time> <url> [curl args]: prints the HTTP code, 000 when there was no answer. curl prints 000
# itself (-w) and exits non-zero then: its output is kept and cut to the last 3 characters, never followed by a second 000
# (that gave "000000", which no caller matched). A GET that got no answer or a 502/503/504 is tried again (LLM_K_TRIES attempts in
# all, default 3, LLM_K_RETRY_SLEEP seconds apart and doubling: 1+2 s), the API server drops out for 10-30 s now and then; an attempt
# that hung for more than LLM_K_HANG_MAX seconds (default 5) is not repeated, so a server that never answers costs one call.
# Writes (POST/PUT/PATCH/DELETE) are never repeated: a repeated PUT could overwrite another holder's change (resourceVersion
# conflicts are handled by the callers).
_llm_curl() {
  local method="$1" out="$2" max="$3" url="$4" code try=1 wait="${LLM_K_RETRY_SLEEP:-1}" tries="${LLM_K_TRIES:-3}" t0; shift 4
  while :; do
    t0="$SECONDS"
    code="$(curl_bearer "$(cat "$_llm_sa/token")" -sS -o "$out" -w '%{http_code}' -X "$method" --max-time "$max" \
      --cacert "$_llm_sa/ca.crt" "$@" "$url" 2>/dev/null)" || true
    code="${code: -3}"; [ "${#code}" = 3 ] || code=000
    case "$code" in 000|502|503|504) [ "$method" = GET ] && [ "$try" -lt "$tries" ] && [ $(( SECONDS - t0 )) -le "${LLM_K_HANG_MAX:-5}" ] || break ;; *) break ;; esac
    sleep "$wait"; wait=$(( wait * 2 )); try=$(( try + 1 ))
  done
  echo "$code"
}

# _llm_k <method> <path below .../leases> [json body]: prints the HTTP code, the body goes to $_llm_out
_llm_k() {
  _llm_curl "$1" "$_llm_out" 20 "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/${_llm_ns}/leases$2" \
    -H 'Content-Type: application/json' ${3:+--data "$3"}
}

# _llm_lease <name> <label key> <engine>: JSON of a new lease held by this process
_llm_lease() {
  local t; t="$(_llm_now)"
  jq -cn --arg n "$1" --arg k "$2" --arg e "$3" --arg id "$_llm_id" --arg t "$t" --argjson d "$_llm_dur" \
    '{apiVersion:"coordination.k8s.io/v1",kind:"Lease",metadata:{name:$n,labels:{($k):$e}},
      spec:{holderIdentity:$id,leaseDurationSeconds:$d,acquireTime:$t,renewTime:$t}}'
}

# jq: is a lease held and not expired? (MicroTime has a fraction that fromdateiso8601 does not read)
_llm_jq_alive='def alive: (.spec.holderIdentity // "") != "" and
  (((.spec.renewTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)
   + (.spec.leaseDurationSeconds // 0) > now);'

# Renews the lease named in $_llm_cur every LLM_SLOT_RENEW_SECONDS while it is still ours.
_llm_heartbeat() {
  local name code
  _llm_hb_spid=""
  _llm_out=""
  trap 'if [ -n "${_llm_hb_spid:-}" ]; then kill "$_llm_hb_spid" 2>/dev/null || true; fi; if [ -n "${_llm_out:-}" ]; then rm -f "$_llm_out"; fi' EXIT
  trap 'exit 0' TERM INT
  _llm_out="$(mktemp)"
  while :; do
    sleep "$_llm_renew" & _llm_hb_spid=$!
    wait "$_llm_hb_spid" 2>/dev/null || break
    _llm_hb_spid=""
    name="$(cat "$_llm_cur" 2>/dev/null)"; [ -n "$name" ] || continue
    code="$(_llm_k GET "/$name")"
    [ "$code" = 200 ] || continue
    jq -e --arg id "$_llm_id" '.spec.holderIdentity == $id' "$_llm_out" >/dev/null || continue
    _llm_k PUT "/$name" "$(jq -c --arg t "$(_llm_now)" '.spec.renewTime = $t' "$_llm_out")" >/dev/null
  done
}

# _llm_take <engine> <index>: takes slot <index> if it is free or expired; 0 on success
_llm_take() {
  local name="llm-slot-$1-$2" code
  code="$(_llm_k GET "/$name")"
  if [ "$code" = 404 ]; then
    [ "$(_llm_k POST "" "$(_llm_lease "$name" ai-factory/llm-slot "$1")")" = 201 ] && { _llm_held="$name"; return 0; }
    return 1
  fi
  [ "$code" = 200 ] || return 1
  jq -e "$_llm_jq_alive"' alive' "$_llm_out" >/dev/null && return 1
  # Free or expired: take it over; a 409 means another task was faster (resourceVersion)
  code="$(_llm_k PUT "/$name" "$(jq -c --arg id "$_llm_id" --arg t "$(_llm_now)" --argjson d "$_llm_dur" \
    '.spec.holderIdentity = $id | .spec.leaseDurationSeconds = $d | .spec.acquireTime = $t | .spec.renewTime = $t' "$_llm_out")")"
  [ "$code" = 200 ] && { _llm_held="$name"; return 0; }
  return 1
}

# _llm_tidy_slots: a slot of any engine whose holder has not renewed it for an hour (its pod died without
# llm_slot_release: OOM kill, eviction, node loss) loses the holder, so it no longer shows as held. It was free to
# take already (expired); a 409 means a task took it meanwhile. Every engine, since the stale slot may be of an
# engine nobody queues for now (a used-up OpenCode while tasks run on Claude Code). Leaves $_llm_out alone.
_llm_tidy_slots() {
  local keep list o
  keep="$(cat "$_llm_out" 2>/dev/null)"
  if [ "$(_llm_k GET "?labelSelector=ai-factory%2Fllm-slot")" = 200 ]; then
    list="$(cat "$_llm_out")"
    while read -r o; do
      [ -n "$o" ] && _llm_k PUT "/$(jq -r '.metadata.name' <<<"$o")" "$o" >/dev/null
    done < <(jq -c '.items[] | select((.spec.holderIdentity // "") != "" and ((((.spec.renewTime // "1970-01-01T00:00:00Z")
      | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) + 3600) < now)) | del(.spec.holderIdentity)' <<<"$list" 2>/dev/null)
  fi
  printf '%s\n' "$keep" > "$_llm_out"
}

llm_slot_acquire() { # <engine> <log>
  local engine="$1" log="$2" var max ticket code list pos free busy i tried waited=0 last_note=0 start
  var="LLM_SLOTS_$(printf '%s' "$engine" | tr '[:lower:]-' '[:upper:]_')"; max="${!var:-0}"
  [ "$max" -gt 0 ] 2>/dev/null || return 0
  _llm_dur="${LLM_SLOT_LEASE_SECONDS:-90}"; _llm_renew="${LLM_SLOT_RENEW_SECONDS:-20}"
  if [ ! -r "$_llm_sa/token" ] || ! command -v jq >/dev/null; then
    echo "LLM slots: no service account token or jq, running ${engine} without a slot" | tee -a "$log"; return 0
  fi
  _llm_ns="$(cat "$_llm_sa/namespace")"; _llm_id="${HOSTNAME:-$(hostname)}-$$"; _llm_out="$(mktemp)"
  _llm_cur="$(mktemp)"
  ticket="llm-q-${engine}-${_llm_id}"
  code="$(_llm_k POST "" "$(_llm_lease "$ticket" ai-factory/llm-queue "$engine")")"
  if [ "$code" != 201 ]; then
    echo "LLM slots: cannot create a queue ticket (HTTP ${code}), running ${engine} without a slot" | tee -a "$log"
    rm -f "$_llm_out" "$_llm_cur"; _llm_out=""; _llm_cur=""
    return 0
  fi
  echo "$ticket" > "$_llm_cur"
  # Short tasks (review, fix, ci-fix) go ahead of plan / implement in the queue (2026-12-07: reviews waited behind them)
  case "${t_note:-}" in
    *review*|*fix*) _llm_k PUT "/$ticket" "$(jq -c '.metadata.labels["ai-factory/llm-prio"] = "0"' "$_llm_out")" >/dev/null ;;
  esac
  _llm_tidy_slots
  _llm_heartbeat & _llm_hb_pid=$!
  _llm_install_traps
  start="$(date +%s)"
  while :; do
    # Live tickets of this engine in arrival order; stale ones (dead pods) are skipped and deleted after an hour
    code="$(_llm_k GET "?labelSelector=ai-factory%2Fllm-queue%3D${engine}")"
    if [ "$code" = 200 ]; then
      pos="$(jq -r --arg me "$ticket" "$_llm_jq_alive"' [.items[] | select(alive)] | sort_by(.metadata.labels["ai-factory/llm-prio"] // "1", .spec.acquireTime, .metadata.name)
        | map(.metadata.name) | index($me) // 0' "$_llm_out")"
      for t in $(jq -r '.items[] | select((((.spec.renewTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z")
          | fromdateiso8601) + 3600) < now) | .metadata.name' "$_llm_out"); do _llm_k DELETE "/$t" >/dev/null; done
      code="$(_llm_k GET "?labelSelector=ai-factory%2Fllm-slot%3D${engine}")"
    fi
    if [ "$code" != 200 ]; then
      echo "LLM slots: Kubernetes API answered HTTP ${code}, running ${engine} without a slot" | tee -a "$log"
      llm_slot_release; return 0
    fi
    busy="$(jq -r --argjson max "$max" "$_llm_jq_alive"' [.items[] | select(alive)
      | (.metadata.name | split("-") | last | tonumber? // 999) | select(. < $max)] | join(" ")' "$_llm_out")"
    free=""; for ((i = 0; i < max; i++)); do [[ " $busy " == *" $i "* ]] || free="$free $i"; done
    # Only the first <free slots> tasks in the queue may take one, so nobody overtakes an earlier task
    if [ -n "$free" ] && [ "$pos" -lt "$(wc -w <<< "$free")" ]; then
      tried=0
      for i in $free; do _llm_take "$engine" "$i" && { tried=1; break; }; done
      if [ "$tried" = 1 ]; then
        echo "$_llm_held" > "$_llm_cur"
        _llm_k DELETE "/$ticket" >/dev/null
        waited=$(( $(date +%s) - start ))
        echo "LLM slots: ${engine} slot ${_llm_held##*-} of ${max} taken after ${waited}s in the queue" | tee -a "$log"
        return 0
      fi
    fi
    if [ $(( $(date +%s) - last_note )) -ge 60 ]; then
      last_note="$(date +%s)"
      echo "LLM slots: waiting for ${engine} ($(wc -w <<< "$busy")/${max} busy, ${pos} ahead in the queue, $(( last_note - start ))s so far)" | tee -a "$log"
      if declare -F run_note >/dev/null; then
        run_note activity "${t_note:-agent}: waiting for a free ${engine} slot ($(wc -w <<< "$busy")/${max} busy, ${pos} ahead)"
      fi
    fi
    # The task's deadline passed while waiting: stop queueing; the caller's out_of_time check then fails the engine call with 124
    if [[ "${AGENT_DEADLINE:-}" =~ ^[0-9]+$ ]] && [ $(( AGENT_DEADLINE - $(date +%s) )) -lt 60 ]; then
      echo "LLM slots: no time left before the task's deadline while waiting for ${engine}, leaving the queue" | tee -a "$log"
      llm_slot_release; return 0
    fi
    sleep $(( 4 + RANDOM % 4 )) & wait $! 2>/dev/null || true
  done
}

llm_slot_release() {
  local name
  if [ -n "$_llm_hb_pid" ]; then
    kill "$_llm_hb_pid" 2>/dev/null || true
    wait "$_llm_hb_pid" 2>/dev/null || true
    _llm_hb_pid=""
  fi
  name="$( [ -n "$_llm_cur" ] && cat "$_llm_cur" 2>/dev/null || true )"
  if [ -n "$name" ] && [ "$(_llm_k GET "/$name")" = 200 ] \
     && jq -e --arg id "$_llm_id" '.spec.holderIdentity == $id' "$_llm_out" >/dev/null 2>&1; then
    if [ "$name" = "$_llm_held" ]; then
      # Keep the slot object, only drop the holder (a 409 means it expired and someone took it: nothing to do)
      _llm_k PUT "/$name" "$(jq -c 'del(.spec.holderIdentity)' "$_llm_out")" >/dev/null
    else
      _llm_k DELETE "/$name" >/dev/null
    fi
  fi
  _llm_held=""
  if [ -n "$_llm_cur" ]; then rm -f "$_llm_cur"; _llm_cur=""; fi
  if [ -n "$_llm_out" ]; then rm -f "$_llm_out"; _llm_out=""; fi
  _llm_restore_traps
  return 0
}

# llm_block_until <engine>: epoch seconds until which the engine's usage limit is used up (Lease llm-block-<engine>,
# annotation ai-factory/until), 0 when it is not or the API cannot be read (fail-open)
# agy has two independent usage pools, each with its own Lease (llm-block-agy-gemini, llm-block-agy-claude, agent-run.sh run_agy):
# "agy" is blocked when its own Lease is (no login) or when BOTH pool Leases are (later of the earliest ends).
llm_block_until() {
  local a g c m
  if [ "$1" = agy ]; then
    a="$(_llm_block_until_lease agy)"; g="$(_llm_block_until_lease agy-gemini)"; c="$(_llm_block_until_lease agy-claude)"
    m="$g"; [ "${c:-0}" -lt "${m:-0}" ] && m="$c"
    [ "${m:-0}" -gt "${a:-0}" ] && a="$m"
    echo "${a:-0}"
  else
    _llm_block_until_lease "$1"
  fi
}
_llm_block_until_lease() {
  local out code u=0 l n notes_out ns
  [ -r "$_llm_sa/token" ] && command -v jq >/dev/null || { cat "${TMPDIR:-/tmp}/llm-block-$1" 2>/dev/null || echo 0; return 0; }
  ns="$(cat "$_llm_sa/namespace" 2>/dev/null || true)"
  [ -n "$ns" ] || { cat "${TMPDIR:-/tmp}/llm-block-$1" 2>/dev/null || echo 0; return 0; }
  out="$(mktemp)"
  # claude-api is paid by the request: a Lease that cannot be read (API hiccup, 5xx, timeout) must not read as "no block"
  # (mm#8653, 2026-12-20: a plan step called claude-api while the Lease said blocked until 2027-01-01). 3 tries, then it is
  # blocked for LLM_BLOCK_UNREADABLE_SECONDS (600) - not a missing Lease (404), which is "no block".
  for _llm_try in 1 2 3; do
    code="$(_llm_curl GET "$out" 10 "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/llm-block-$1")"
    case "$code" in 200|404) break ;; esac
    [ "$1" = claude-api ] || break
    [ "$_llm_try" -ge 3 ] || sleep "${LLM_BLOCK_RETRY_SLEEP:-1}"
  done
  [ "$code" = 200 ] && u="$(jq -r '.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0' "$out" 2>/dev/null || echo 0)"
  if [ "$1" = claude-api ] && [ "$code" != 200 ] && [ "$code" != 404 ] && [ "${LLM_BLOCK_UNREADABLE_SECONDS:-600}" -gt 0 ]; then
    u=$(( $(date +%s) + ${LLM_BLOCK_UNREADABLE_SECONDS:-600} ))
    echo "llm-block-claude-api unreadable (HTTP ${code}): claude-api counts as blocked for ${LLM_BLOCK_UNREADABLE_SECONDS:-600} s" >&2
  fi
  rm -f "$out"
  # Quota reports reach run-note Leases immediately; reconcile mirrors them into llm-block Leases on its next tick.
  # Read the report too so a task starting during that interval already avoids the just-exhausted egress IP.
  if [[ "$1" = opencode-free || "$1" =~ ^opencode-free-[0-9]+-[0-9]+-[0-9]+-[0-9]+$ ]]; then
    notes_out="$(mktemp)"
    code="$(_llm_curl GET "$notes_out" 10 "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Frun-note%3Dtrue")"
    if [ "$code" = 200 ]; then
      n="$(jq -r --arg k "ai-factory/quota-$1" '[.items[]? | .metadata.annotations[$k] // empty
        | split(" ")[0] | tonumber? // 0] | max // 0' "$notes_out" 2>/dev/null || echo 0)"
      [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt "${u:-0}" ] && u="$n"
    fi
    rm -f "$notes_out"
  fi
  # Reported by this container and not written to the Lease yet (llm_block_set)
  l="$(cat "${TMPDIR:-/tmp}/llm-block-$1" 2>/dev/null || echo 0)"
  [[ "$l" =~ ^[0-9]+$ ]] && [ "$l" -gt "${u:-0}" ] && u="$l"
  echo "${u:-0}"
}
# llm_spend_pct: share (0-100, integer part) of the monthly claude-api budget spent, from Lease claude-api-spend (annotation ai-factory/pct, written by the
# CronJob claude-api-budget, asf#618); 0 when the Lease or the API is not readable (fails open: no soft mark).
llm_spend_pct() {
  local out code p=0
  [ -r "$_llm_sa/token" ] && command -v jq >/dev/null || { echo 0; return 0; }
  out="$(mktemp)"
  code="$(_llm_curl GET "$out" 10 "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/$(cat "$_llm_sa/namespace")/leases/claude-api-spend")"
  [ "$code" = 200 ] && p="$(jq -r '(.metadata.annotations["ai-factory/pct"] // "0") | tonumber? // 0 | floor' "$out" 2>/dev/null || echo 0)"
  rm -f "$out"
  [[ "$p" =~ ^[0-9]+$ ]] || p=0
  echo "$p"
}
# llm_pace_score <engine>: the one pace rule (engine_pace.py, plan R step 2) as a number 0..1 (1 = room, 0 = over the pace). opencode (Go): the score that
# the dispatcher writes to Lease llm-block-pace-opencode (annotations ai-factory/pace, ai-factory/pace-at; older than 15 min = unknown). claude-api: today's
# spend (UTC, annotation ai-factory/day-<date> of Lease claude-api-spend) against the credit left / the days to CLAUDE_API_PACE_END (routing.env), the same
# function. Prints 1 and returns 1 when the score is unknown (Go: ENGINE_PACE not on; Lease or file unreadable; no end date): the caller fails open.
llm_pace_score() {
  local lease eng="$1" cfg="${AGENT_CONFIG_DIR:-/config}" out code v at end today lim spent day ru rc re
  [ -r "$_llm_sa/token" ] && command -v jq >/dev/null && [ -r "$cfg/engine_pace.py" ] || { echo 1; return 1; }
  case "$eng" in
    opencode) lease=llm-block-pace-opencode
      # the score of Go exists only while the dispatcher writes it (ENGINE_PACE=on); claude-api is computed here and does not depend on that switch
      [ "$(sed -n 's/^[[:space:]]*ENGINE_PACE=["'"'"']\{0,1\}\([a-z]*\).*/\1/p' "$cfg/routing.env" 2>/dev/null | tail -n 1)" = on ] || { echo 1; return 1; } ;;
    claude-api) lease=claude-api-spend
      end="$(sed -n 's/^[[:space:]]*CLAUDE_API_PACE_END=["'"'"']\{0,1\}\([0-9-]*\).*/\1/p' "$cfg/routing.env" 2>/dev/null | tail -n 1)"; [ -n "$end" ] || { echo 1; return 1; } ;;
    *) echo 1; return 1 ;;
  esac
  out="$(mktemp)"
  code="$(_llm_curl GET "$out" 10 "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/$(cat "$_llm_sa/namespace")/leases/$lease")"
  if [ "$code" != 200 ]; then rm -f "$out"; echo 1; return 1; fi
  if [ "$eng" = opencode ]; then
    read -r v at <<<"$(jq -r '[(.metadata.annotations["ai-factory/pace"] // ""), (.metadata.annotations["ai-factory/pace-at"] // "0")] | join(" ")' "$out" 2>/dev/null)"
    rm -f "$out"
    [[ "$v" =~ ^[01](\.[0-9]+)?$ ]] && [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -le 900 ] || { echo 1; return 1; }
  else
    today="$(date -u +%F)"
    [[ "$end" < "$today" ]] && { rm -f "$out"; echo 1; return 1; }  # the cycle is over and routing.env was not updated: unknown, not zero
    read -r lim spent day <<<"$(jq -r --arg d "ai-factory/day-${today}" '[(.metadata.annotations["ai-factory/limit-usd"] // "0"), (.metadata.annotations["ai-factory/spent-usd"] // "0"), (.metadata.annotations[$d] // "0")] | map(if type == "string" and test("^[0-9.]+$") then . else "0" end) | join(" ")' "$out" 2>/dev/null)"
    rm -f "$out"
    v="$(python3 -I "$cfg/engine_pace.py" api --limit "${lim:-0}" --spent "${spent:-0}" --today "${day:-0}" --end "$end" 2>/dev/null)" || { echo 1; return 1; }
    [[ "$v" =~ ^[01](\.[0-9]+)?$ ]] || { echo 1; return 1; }
    # Review extra (31.12, until CLAUDE_API_REVIEW_UNTIL): Max is used up until 2027-01-03 and a review needs an engine other than the implementation, so the pace that
    # reaches 0 at twice the daily pace would leave the reviews waiting. Until that date, and while today's TOTAL claude-api spend (annotation day-<date>) is under
    # CLAUDE_API_REVIEW_DAY_USD (the point where the pace reaches 0, about 5.5 USD, plus the 5 USD of the extra), the score stays above 0 (0.05, a reserve, never ahead of
    # an engine with room). Unset, ended or at the ceiling: the pace as before; an unreadable day counter does not open it. The 98 % brake is a separate stop.
    if awk -v v="$v" 'BEGIN{exit !(v + 0 == 0)}'; then
      ru="$(sed -n 's/^[[:space:]]*CLAUDE_API_REVIEW_UNTIL=["'"'"']\{0,1\}\([^"'"'"'[:space:]#]*\).*/\1/p' "$cfg/routing.env" 2>/dev/null | tail -n 1)"
      rc="$(sed -n 's/^[[:space:]]*CLAUDE_API_REVIEW_DAY_USD=["'"'"']\{0,1\}\([^"'"'"'[:space:]#]*\).*/\1/p' "$cfg/routing.env" 2>/dev/null | tail -n 1)"
      re="$([ -z "$ru" ] || date -u -d "$ru" +%s 2>/dev/null || true)"
      if [[ "$re" =~ ^[0-9]+$ ]] && [ "$(date +%s)" -lt "$re" ] && [[ "$rc" =~ ^[0-9]+(\.[0-9]+)?$ ]] && [[ "$day" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
        && awk -v d="$day" -v c="$rc" 'BEGIN{exit !(d + 0 < c + 0)}'; then v=0.05; fi
    fi
  fi
  echo "$v"
}
# llm_work_day_usd: plan / implement / fix spend of today (UTC) on claude-api, annotation ai-factory/work-day-<date> of Lease claude-api-spend (claude-api-budget).
# Prints it and returns 0; returns 1 (prints nothing) when the Lease or the annotation is missing or unreadable: the caller treats that as closed.
llm_work_day_usd() {
  local out code v upd
  [ -r "$_llm_sa/token" ] && command -v jq >/dev/null || return 1
  out="$(mktemp)"
  code="$(curl_bearer "$(cat "$_llm_sa/token")" -sS -o "$out" -w '%{http_code}' --max-time 10 --cacert "$_llm_sa/ca.crt" \
    "${_llm_api}/apis/coordination.k8s.io/v1/namespaces/$(cat "$_llm_sa/namespace")/leases/claude-api-spend" 2>/dev/null || echo 000)"
  [ "$code" = 200 ] || { rm -f "$out"; return 1; }
  v="$(jq -r --arg d "ai-factory/work-day-$(date -u +%F)" '.metadata.annotations[$d] // empty' "$out" 2>/dev/null)"
  # a counter that the CronJob no longer refreshes (ai-factory/updated older than CLAUDE_API_SPEND_STALE_SECONDS, 1800) is not a ceiling: closed
  upd="$(jq -r '.metadata.annotations["ai-factory/updated"] // empty | fromdateiso8601? // empty' "$out" 2>/dev/null)"
  rm -f "$out"
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
  [[ "$upd" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - upd )) -le "${CLAUDE_API_SPEND_STALE_SECONDS:-1800}" ] || return 1
  echo "$v"
}
# llm_pace_zero <engine>: exit 0 when the score is known and 0 (over the pace); a score that is unknown or above 0 is not zero
llm_pace_zero() { local v; v="$(llm_pace_score "$1")" || return 1; awk -v v="$v" 'BEGIN{exit !(v + 0 == 0)}'; }
# llm_engine_score <opencode|claude-api|claude|agy>: how much of the engine may be used now, 0..1 (the one place of the blocks and the pace; the review
# router and the router of the tasks both read it). 0 = closed (a block, or over its pace), claude with the soft block 0.4. Go without a readable score
# (stale Lease, ENGINE_PACE not on) is not proven to have room: 0.5. claude-api needs its budget (claude_api_budget_spent) and a readable pace, else 0.
llm_engine_score() {
  local e="$1" b v
  b="$(llm_block_until "$e" 2>/dev/null || true)"; case "$b" in ''|*[!0-9]*) b=0 ;; esac
  [ "$b" -le "$(date +%s)" ] || { echo 0; return; }
  case "$e" in
    opencode) v="$(llm_pace_score opencode 2>/dev/null)" && echo "$v" || echo 0.5 ;;
    claude-api) if claude_api_budget_spent 2>/dev/null; then echo 0; else v="$(llm_pace_score claude-api 2>/dev/null)" && echo "$v" || echo 0; fi ;;
    claude) [ "$(llm_block_until claude-soft 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && echo 0.4 || echo 1 ;;
    *) echo 1 ;;
  esac
}
# claude_api_budget_spent: the monthly claude-api budget is used up (CLAUDE_API_SPENT_PCT, default 98 %: the Console cut claude-api off at 98.4 % by our count on 2026-12-17; in Lease claude-api-spend, written only by a live
# claude-api-budget job, never with its DRY_RUN=true) and routing.env lets the subscription take over (CLAUDE_API_SPENT_ENGINE=claude;
# empty = off). It also holds while Lease llm-block-claude-api is active: the provider itself refused claude-api ("You have reached your
# specified API usage limits"), which can come before our counter reaches 100 % (2026-12-17: 98.4 % by our count, the Anthropic
# limit was reached; every task then went claude-api -> OpenCode -> agy, both used up, and never to the subscription).
claude_api_budget_spent() {
  grep -qE '^CLAUDE_API_SPENT_ENGINE=claude[[:space:]]*$' "${AGENT_CONFIG_DIR:-/config}/routing.env" 2>/dev/null || return 1
  # An unreadable Lease is NOT "budget spent" here (LLM_BLOCK_UNREADABLE_SECONDS=0): that would hand tasks to the subscription
  # (and override a fixed engine) on a mere API hiccup. Calling claude-api itself is stopped by run_claude / the router.
  [ "$(llm_spend_pct)" -ge "${CLAUDE_API_SPENT_PCT:-98}" ] || [ "$(LLM_BLOCK_UNREADABLE_SECONDS=0 llm_block_until claude-api)" -gt "$(date +%s)" ]
}
# llm_block_set <engine> <until epoch> <reason>: reports the engine's usage limit used up until then. Agents do not
# write Lease llm-block-<engine>: the report goes to the run note of the pod (annotation ai-factory/quota-<engine> =
# "<until> <reason>", run-note.sh) and the reconcile container of run-dispatcher writes the block from it within a
# minute. Until then this container remembers it itself (llm_block_until).
llm_block_set() {
  echo "$2" > "${TMPDIR:-/tmp}/llm-block-$1" 2>/dev/null || true
  if ! declare -F run_note >/dev/null; then [ -f /config/run-note.sh ] && source /config/run-note.sh; fi
  declare -F run_note >/dev/null && run_note "quota-$1" "$2 $3"
  return 0
}
