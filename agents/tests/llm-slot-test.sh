#!/usr/bin/env bash
# Test of llm-slot.sh: a slot left by a dead pod (not renewed for an hour) loses its holder; a live or freshly expired
# slot, and a free one, stay as they are. The Kubernetes API is a stub (_llm_k). Needs jq.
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
_llm_k() { echo "$1 $2 $(jq -c '{h: .spec.holderIdentity, rv: .metadata.resourceVersion}' <<<"${3:-null}")" >> "$w/k.log"; echo '{}' > "$_llm_out"; echo 200; }
at() { date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.000000Z; }
slot() { jq -cn --arg n "llm-slot-opencode-$1" --arg h "$2" --arg t "$(at "$3")" \
  '{metadata: {name: $n, resourceVersion: "7"}, spec: ({renewTime: $t, leaseDurationSeconds: 90} + (if $h == "" then {} else {holderIdentity: $h} end))}'; }
_llm_out="$w/out.json"; : > "$w/k.log"
jq -cn --argjson a "$(slot 0 pod-a -10)" --argjson b "$(slot 1 pod-b -600)" --argjson c "$(slot 3 pod-old -345600)" \
  --argjson d "$(slot 4 "" -345600)" '{items: [$a, $b, $c, $d]}' > "$_llm_out"
cp "$_llm_out" "$w/list.json"
_llm_tidy_slots
[ "$(cat "$w/k.log")" = 'PUT /llm-slot-opencode-3 {"h":null,"rv":"7"}' ] || fail "PUTs: $(cat "$w/k.log")"
cmp -s <(jq -c . "$_llm_out") <(jq -c . "$w/list.json") || fail "the slot list in _llm_out changed"
ok "a slot not renewed for 4 days loses its holder (at its resourceVersion); live, just expired and free ones stay"

: > "$w/k.log"; jq -cn --argjson a "$(slot 0 pod-a -10)" '{items: [$a]}' > "$_llm_out"; _llm_tidy_slots
[ ! -s "$w/k.log" ] || fail "nothing stale, still: $(cat "$w/k.log")"
ok "nothing stale: no write"
