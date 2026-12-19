#!/usr/bin/env bash
# Shared functions of the standing agents (docs/standing-agents.md): deterministic detectors that run as CronJobs, never
# call an LLM and, at the levels `issue` and below, never start a PipelineRun. Sourced by the detector scripts; needs jq,
# curl and openssl-free helpers only. Switch per agent: ConfigMap standing-mode (one file per agent, read on every use).
#   off      the detector does nothing (still writes its heartbeat, with mode=off)
#   observe  reads its source and logs what it would create (line `observe: ...`), writes nothing to GitHub
#   issue    (not implemented yet) creates / updates issues
#   triage / run  (not implemented yet)
# A missing file or another value means `off`, so a typo never widens what a detector does.

SA_DIR="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}"
K8S="${K8S:-https://kubernetes.default.svc}"
STANDING_MODE_DIR="${STANDING_MODE_DIR:-/mode}"
STANDING_CONFIG_DIR="${STANDING_CONFIG_DIR:-/standing-config}"

# standing_kapi METHOD PATH OUTFILE [curl args]: the Kubernetes API with the service account token; prints the HTTP code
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
standing_kapi() {
  local method="$1" path="$2" out="$3" code; shift 3
  code="$(curl_bearer "$(cat "$SA_DIR/token")" -sS --connect-timeout 10 --max-time 60 --cacert "$SA_DIR/ca.crt" \
    -o "$out" -w '%{http_code}' -X "$method" "${K8S}${path}" "$@" 2>/dev/null)" || true
  echo "${code:-000}"
}

# standing_mode AGENT: off | observe | issue | triage | run (anything else: off)
standing_mode() {
  local v
  v="$(tr -d '[:space:]' 2>/dev/null < "${STANDING_MODE_DIR}/$1")"
  case "$v" in observe|issue|triage|run) echo "$v" ;; *) echo off ;; esac
}

# standing_mode_rank MODE: 0 off, 1 observe, 2 issue, 3 triage, 4 run (for "at least this level" tests)
standing_mode_rank() {
  case "$1" in observe) echo 1 ;; issue) echo 2 ;; triage) echo 3 ;; run) echo 4 ;; *) echo 0 ;; esac
}

# standing_key AGENT REPO NATURAL_KEY: the 16 hex characters that identify one finding (marker in the issue)
standing_key() {
  printf '%s|%s|%s' "$1" "$2" "$3" | sha256sum | cut -c1-16
}

# standing_config AGENT: the JSON config of an agent (ConfigMap standing-config, key <agent>.json); {} when missing
standing_config() {
  local f="${STANDING_CONFIG_DIR}/$1.json"
  if [ -s "$f" ] && jq -e . "$f" >/dev/null 2>&1; then jq -c . "$f"; else echo '{}'; fi
}

# standing_repos AGENT: the repositories the operator allowed for the agent (owner/name, one per line)
standing_repos() {
  standing_config "$1" | jq -r '.repos // {} | keys[] | select(test("^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$"))'
}

# standing_heartbeat AGENT OK SECONDS MODE [key=value ...]: Lease standing-heartbeat-<agent>. OK = 0 renews
# `ai-factory/last-ok`; a failed pass only moves `last-tick`, so monitoring alerts on a stale last-ok.
standing_heartbeat() {
  local agent="$1" ok="$2" secs="$3" md="$4" t patch code out name extra=() kv
  shift 4
  t="$(date -u +%FT%TZ)"; name="standing-heartbeat-${agent}"; out="$(mktemp)"
  for kv in "$@"; do extra+=("$kv"); done
  patch="$(jq -cn --arg t "$t" --arg ok "$([ "$ok" = 0 ] && echo "$t" || echo "")" --arg s "$secs" --arg m "$md" --arg a "$agent" \
    --args '
    {metadata: {labels: {"ai-factory/heartbeat": "true", "ai-factory/standing": $a},
      annotations: ({"ai-factory/last-tick": $t, "ai-factory/tick-seconds": $s, "ai-factory/mode": $m}
        + (if $ok != "" then {"ai-factory/last-ok": $ok} else {} end)
        + ($ARGS.positional | map(select(test("^[a-z0-9_-]+=[0-9]+$")) | split("=") | {key: ("ai-factory/" + (.[0] | gsub("_"; "-"))), value: .[1]}) | from_entries))},
     spec: {holderIdentity: ("standing-" + $a), renewTime: ($t | sub("Z$"; ".000000Z"))}}' "${extra[@]}")"
  code="$(standing_kapi PATCH "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases/${name}" "$out" \
    -H 'Content-Type: application/merge-patch+json' --data "$patch")"
  if [ "$code" = 404 ]; then
    code="$(standing_kapi POST "/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases" "$out" -H 'Content-Type: application/json' \
      --data "$(jq -c --arg n "$name" '. + {apiVersion: "coordination.k8s.io/v1", kind: "Lease"} | .metadata.name = $n' <<<"$patch")")"
  fi
  rm -f "$out"
  case "$code" in 200|201) return 0 ;; *) echo "could not write the heartbeat Lease ${name} (HTTP ${code})" >&2; return 1 ;; esac
}
