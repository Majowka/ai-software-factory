#!/usr/bin/env bash
# Test of the engine switch in the prepare task of pr-review-agent: a manual review (empty review-engine) moves from OpenCode to
# Claude while OpenCode's usage limit is used up, Claude is free and LLM_QUOTA_FALLBACK=claude; an explicit engine never moves.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
mkdir -p "$w/config" "$w/workspace"
# the block of the prepare script, from its comment to the check of the engine name
awk '/# Only for an engine taken from routing.env/ {on=1} on && /case "\$ENGINE" in opencode\|claude\)/ {exit} on {sub(/^              /, ""); print}' \
  "$repo_root/tekton/pipeline-pr-review-agent.yaml" | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/block.sh"
[ -s "$w/block.sh" ] || fail "the block was not found in the pipeline"
run() { # <review-engine> <opencode-until> <claude-until> <fallback> [review-fallback]: prints the engine
  printf 'LLM_QUOTA_FALLBACK=%s\n' "$4" > "$w/config/routing.env"
  [ -z "${5:-}" ] || printf 'LLM_QUOTA_FALLBACK_REVIEW=%s\n' "$5" >> "$w/config/routing.env"
  printf 'llm_block_until() { case "$1" in opencode) echo %s ;; claude) echo %s ;; esac; }\n' "$2" "$3" > "$w/config/llm-slot.sh"
  REVIEW_ENGINE="$1" ENGINE="${1:-opencode}" bash -c "set -euo pipefail; source $w/block.sh >/dev/null; printf %s \"\$ENGINE\""
}
future=$(( $(date +%s) + 3600 ))
[ "$(run '' "$future" 0 claude)" = claude ] || fail "opencode blocked, claude free: must move to claude"
ok "blocked OpenCode -> Claude"
[ "$(run '' 0 0 claude)" = opencode ] || fail "no block: must stay on opencode"
ok "no block: stays on OpenCode"
[ "$(run '' "$future" "$future" claude)" = opencode ] || fail "both blocked: must stay (the review fails with a clear message)"
ok "both blocked: stays on OpenCode"
[ "$(run '' "$future" 0 '')" = opencode ] || fail "fallback off: must stay"
ok "fallback off: stays on OpenCode"
[ "$(run opencode "$future" 0 claude)" = opencode ] || fail "explicit engine must not move"
ok "explicit review-engine is never changed"
[ "$(run '' "$future" 0 claude none)" = opencode ] || fail "LLM_QUOTA_FALLBACK_REVIEW=none must keep opencode"
ok "per-task opt-out (LLM_QUOTA_FALLBACK_REVIEW=none) keeps OpenCode"
[ "$(run '' "$future" 0 none claude)" = claude ] || fail "LLM_QUOTA_FALLBACK_REVIEW=claude must win over global none"
ok "per-task LLM_QUOTA_FALLBACK_REVIEW=claude wins over the global value"
echo "all ok"
