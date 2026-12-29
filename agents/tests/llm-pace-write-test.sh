#!/usr/bin/env bash
# llm_pace_write (agents/reconcile/llm-block.sh, plan R step 2): the dispatcher writes the pace score of Go to Lease llm-block-pace-<engine>: no label
# ai-factory/llm-block and no until (the readers of the blocks list by that label), written when the score moved by 0.1 or the write is 10 min old.
# Kubernetes API stubbed with files. Needs bash, jq, awk.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
NAMESPACE=ns LB_DIR="$w/lb"; mkdir -p "$LB_DIR" "$w/L"; L="$w/L"; : > "$w/calls"
api() { local m="$1" p="$2" out="$3" data=""; shift 3; while [ $# -gt 0 ]; do [ "$1" = --data ] && data="$2"; shift; done
  [[ "$data" == @* ]] && data="$(cat "${data#@}")"
  echo "$m ${p##*/}" >> "$w/calls"
  [ -z "${API_FAIL:-}" ] || { echo '{}' > "$out"; echo 503; return; }
  case "$m" in
    GET) f="$L/${p##*/}.json"; if [ -f "$f" ]; then cp "$f" "$out"; echo 200; else echo '{}' > "$out"; echo 404; fi ;;
    POST) echo "$data" | jq -r .metadata.name > "$w/posted"; echo "$data" > "$L/$(jq -r .metadata.name <<<"$data").json"; echo 201 ;;
    PUT) echo "$data" > "$L/${p##*/}.json"; echo 200 ;;
  esac; }
source "$root/agents/reconcile/llm-block.sh"
f="$L/llm-block-pace-opencode.json"
ann() { jq -r --arg k "$1" '.metadata.annotations[$k] // ""' "$f"; }
llm_pace_write opencode 0.0000
check "no Lease: created as llm-block-pace-opencode with the score and the time" '[ "$(ann ai-factory/pace)" = 0.0000 ] && [[ "$(ann ai-factory/pace-at)" =~ ^[0-9]+$ ]]'
check "no label ai-factory/llm-block, no until (not a block for the readers of the blocks)" '[ "$(jq -r ".metadata.labels // {} | length" "$f")" = 0 ] && [ -z "$(ann ai-factory/until)" ]'
llm_pace_write opencode 0.3000
check "score came back from 0 to 0.3: written at once" '[ "$(ann ai-factory/pace)" = 0.3000 ]'
: > "$w/calls"; llm_pace_write opencode 0.3500
check "score moved by 0.05 within 10 min (still above 0): nothing written" '! grep -q "^PUT" "$w/calls" && [ "$(ann ai-factory/pace)" = 0.3000 ]'
llm_pace_write opencode 0.6000
check "score moved by 0.3 (still above 0): written" '[ "$(ann ai-factory/pace)" = 0.6000 ]'
llm_pace_write opencode 0.0000
check "0.6 then 0.0: the move to zero is written at once (the readers must not keep a positive score)" '[ "$(ann ai-factory/pace)" = 0.0000 ]'
llm_pace_write opencode 0.2000
jq --arg t "$(( $(date +%s) - 700 ))" '.metadata.annotations["ai-factory/pace-at"] = $t' "$f" > "$f.n" && mv "$f.n" "$f"
: > "$w/calls"; llm_pace_write opencode 0.2000
check "same score, last write 700 s old: refreshed (the readers drop 15 min)" 'grep -q "^PUT" "$w/calls" && [ "$(( $(date +%s) - $(ann ai-factory/pace-at) ))" -lt 5 ]'
API_FAIL=1; llm_pace_write opencode 1.0000 2>/dev/null; rc=$?; unset API_FAIL
check "API error: exit 1 and the Lease is unchanged" '[ "$rc" = 1 ] && [ "$(ann ai-factory/pace)" = 0.2000 ]'
[ "$failed" = 0 ] || { echo FAILED; exit 1; }
echo "all ok"
