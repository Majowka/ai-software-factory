#!/usr/bin/env bash
# agy_no_pool_block (agent-run.sh): when no agy pool can take a task, Lease llm-block-agy is written (through llm_block_set) until the nearest
# pool reopens, at most AGY_NO_POOL_BLOCK_SECONDS ahead; the dispatcher and the review router then stop choosing agy.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
eval "$(sed -n '/^agy_no_pool_block() {/,/^}/p' "$repo_root/agents/agent-config/agent-run.sh")"
set_log="$(mktemp)"; trap 'rm -f "$set_log"' EXIT
llm_block_set() { printf '%s %s %s\n' "$1" "$2" "$3" > "$set_log"; }
now="$(date +%s)"
# pools close in 5 hours (gemini 22:44): the block is capped at an hour, so one run tests agy again
got="$(agy_no_pool_block $(( now + 18000 )))"
read -r eng until reason < "$set_log"
[ "$eng" = agy ] && [ "$until" -ge $(( now + 3590 )) ] && [ "$until" -le $(( now + 3610 )) ] && [ "$got" = "$until" ] && ok "pools closed for 5 h: agy blocked for an hour" || fail "cap: $(cat "$set_log")"
# nearest pool reopens in 10 minutes: agy blocked just until then
got="$(agy_no_pool_block $(( now + 600 )))"; read -r eng until reason < "$set_log"
[ "$eng" = agy ] && [ "$until" -ge $(( now + 590 )) ] && [ "$until" -le $(( now + 610 )) ] && ok "a pool reopens in 10 min: blocked until then" || fail "near: $(cat "$set_log")"
# no usable closing time (0, a past time, junk): an hour
for v in 0 "$(( now - 5 ))" "" abc; do
  : > "$set_log"; agy_no_pool_block "$v" >/dev/null; read -r eng until reason < "$set_log"
  [ "$eng" = agy ] && [ "$until" -ge $(( now + 3590 )) ] && [ "$until" -le $(( now + 3610 )) ] || fail "unknown until '$v': $(cat "$set_log")"
done
ok "unknown or past closing time: an hour"
AGY_NO_POOL_BLOCK_SECONDS=120 agy_no_pool_block $(( now + 18000 )) >/dev/null; read -r eng until reason < "$set_log"
[ "$until" -le $(( now + 130 )) ] && ok "AGY_NO_POOL_BLOCK_SECONDS sets the cap" || fail "env cap: $until"
echo "agy-no-pool-block-test: passed"
