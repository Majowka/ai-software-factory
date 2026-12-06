#!/usr/bin/env bash
# Test of llm-slot.sh: a slot left by a dead pod (not renewed for an hour) loses its holder, whatever its engine; a live
# or freshly expired slot, and a free one, stay as they are. The Kubernetes API is a stub (_llm_k). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml"; }

key llm-slot.sh > "$w/llm-slot.sh"
# shellcheck disable=SC1091
source "$w/llm-slot.sh"
_llm_k() {
  if [ "$1" = GET ]; then echo "$1 $2" >> "$w/get.log"; cp "$w/slots.json" "$_llm_out"; echo 200; return; fi
  echo "$1 $2 $(jq -c '{h: .spec.holderIdentity, rv: .metadata.resourceVersion}' <<<"${3:-null}")" >> "$w/k.log"; echo '{}' > "$_llm_out"; echo 200
}
at() { date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.000000Z; }
slot() { jq -cn --arg n "llm-slot-${e:-opencode}-$1" --arg h "$2" --arg t "$(at "$3")" \
  '{metadata: {name: $n, resourceVersion: "7"}, spec: ({renewTime: $t, leaseDurationSeconds: 90} + (if $h == "" then {} else {holderIdentity: $h} end))}'; }
_llm_out="$w/out.json"; : > "$w/k.log"
jq -cn --argjson a "$(slot 0 pod-a -10)" --argjson b "$(slot 1 pod-b -600)" --argjson c "$(slot 3 pod-old -345600)" \
  --argjson d "$(slot 4 "" -345600)" --argjson f "$(e=claude slot 2 pod-c -7200)" '{items: [$a, $b, $c, $d, $f]}' > "$w/slots.json"
echo '{"items":["the caller list"]}' > "$_llm_out"
_llm_tidy_slots
[ "$(cat "$w/get.log")" = 'GET ?labelSelector=ai-factory%2Fllm-slot' ] || fail "GET: $(cat "$w/get.log")"
[ "$(cat "$w/k.log")" = 'PUT /llm-slot-opencode-3 {"h":null,"rv":"7"}
PUT /llm-slot-claude-2 {"h":null,"rv":"7"}' ] || fail "PUTs: $(cat "$w/k.log")"
[ "$(jq -c . "$_llm_out")" = '{"items":["the caller list"]}' ] || fail "_llm_out changed: $(cat "$_llm_out")"
ok "slots of every engine not renewed for an hour lose their holder (at their resourceVersion); live, just expired and free ones stay"

: > "$w/k.log"; jq -cn --argjson a "$(slot 0 pod-a -10)" '{items: [$a]}' > "$w/slots.json"; _llm_tidy_slots
[ ! -s "$w/k.log" ] || fail "nothing stale, still: $(cat "$w/k.log")"
ok "nothing stale: no write"
