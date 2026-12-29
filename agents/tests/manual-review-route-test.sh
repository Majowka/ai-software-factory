#!/usr/bin/env bash
# `@ai review` by a person (REVIEW_ENGINE empty) goes through review_engine_route, as the automatic reviews do (pr-review-agent, prepare step):
# not always to routing.env's AGENT_ENGINE_REVIEW (OpenCode Go). Runs the block between the markers with stubs. Needs bash, awk.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
for f in tekton/pipeline-pr-review-agent.yaml tekton/components/stateless-review/pipeline.yaml; do
  case "$f" in *stateless*) n=stateless ;; *) n=pipeline ;; esac
  awk '/manual-review-route:begin/ { on = 1; next } /manual-review-route:end/ { on = 0 } on { sub(/^ */, ""); print }' "$root/$f" > "$w/block-$n.sh"
  check "$f: block present" '[ -s "$w/block-$n.sh" ]'
done
mkdir -p "$w/cfg"
run() { # <REVIEW_ENGINE> <route result or ->  [file]: prints the engine after the block
  local f="${3:-$w/block-pipeline.sh}"
  cat > "$w/cfg/review-gate.sh" <<G
review_engine_route() { [ "\$1" = "" ] || return 1; [ "\${ROUTE:-}" = fail ] && return 1; printf '%s' "\${ROUTE:-}"; }
G
  : > "$w/cfg/llm-slot.sh"; printf 'ROUTER=%s\nROUTER_REVIEW=%s\n' "${RT:-on}" "${RTR:-on}" > "$w/cfg/routing.env"
  ( REVIEW_ENGINE="$1" ROUTE="$2" ENGINE=opencode; sed "s#/config/#$w/cfg/#g; s#AGENT_CONFIG_DIR=$w/cfg#AGENT_CONFIG_DIR=$w/cfg#" "$f" > "$w/b.sh"; source "$w/b.sh" >/dev/null; printf '%s' "$ENGINE" )
}
check "manual review, router says claude-api: claude-api" '[ "$(run "" claude-api)" = claude-api ]'
check "manual review, router says agy: agy" '[ "$(run "" agy)" = agy ]'
check "manual review, router says opencode: opencode" '[ "$(run "" opencode)" = opencode ]'
check "manual review, router prints nothing (off, nobody scores): the default stays" '[ "$(run "" "")" = opencode ]'
check "manual review, router fails: the default stays" '[ "$(run "" fail)" = opencode ]'
check "manual review, router prints junk: the default stays" '[ "$(run "" "rm -rf")" = opencode ]'
check "router off (ROUTER=off): the default stays, the helper is not asked" '[ "$(RT=off; run "" claude-api)" = opencode ]'
check "review router off (ROUTER_REVIEW=off): the default stays" '[ "$(RTR=off; run "" claude-api)" = opencode ]'
check "the helper is called with an empty implementation family (a stub that rejects another one)" '[ "$(run "" agy)" = agy ]'
check "automatic review (REVIEW_ENGINE set): not routed again" '[ "$(run claude agy)" = opencode ]'
check "stateless copy behaves the same" '[ "$(run "" claude-api "$w/block-stateless.sh")" = claude-api ]'
[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "all ok"
