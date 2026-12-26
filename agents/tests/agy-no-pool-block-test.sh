#!/usr/bin/env bash
# agy_no_pool_block (agent-run.sh): when no agy pool can take a task, Lease llm-block-agy is written (through llm_block_set) until the nearest
# pool reopens when that time is read (at most AGY_NO_POOL_BLOCK_MAX_SECONDS, 12 h), and AGY_NO_POOL_BLOCK_SECONDS (6 h) when it is unknown;
# the dispatcher and the review router then stop choosing agy.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
eval "$(sed -n '/^agy_earlier() {/,/^}/p;/^agy_no_pool_block() {/,/^}/p' "$repo_root/agents/agent-config/agent-run.sh")"
set_log="$(mktemp)"; trap 'rm -f "$set_log"' EXIT
llm_block_set() { printf '%s %s %s\n' "$1" "$2" "$3" > "$set_log"; }
now="$(date +%s)"
# pools close in 9 hours (gemini 22:44, read from its Lease): the block lasts until then, not 6 h (2026-12-26: a 6 h block ended at 19:41Z)
got="$(agy_no_pool_block $(( now + 32400 )))"
read -r eng until reason < "$set_log"
[ "$eng" = agy ] && [ "$until" -ge $(( now + 32390 )) ] && [ "$until" -le $(( now + 32410 )) ] && [ "$got" = "$until" ] && ok "known reopening in 9 h: agy blocked until then" || fail "known: $(cat "$set_log")"
# a far date (3 days) is cut to 12 h: an unreadable pool is tried again, a bogus date cannot hold agy
agy_no_pool_block $(( now + 259200 )) >/dev/null; read -r eng until reason < "$set_log"
[ "$until" -ge $(( now + 43190 )) ] && [ "$until" -le $(( now + 43210 )) ] && ok "a far reopening time is cut to 12 h" || fail "max: $until"
AGY_NO_POOL_BLOCK_MAX_SECONDS=1000 agy_no_pool_block $(( now + 36000 )) >/dev/null; read -r eng until reason < "$set_log"
[ "$until" -le $(( now + 1010 )) ] && ok "AGY_NO_POOL_BLOCK_MAX_SECONDS sets the cut" || fail "env max: $until"
# nearest pool reopens in 10 minutes: agy blocked just until then
got="$(agy_no_pool_block $(( now + 600 )))"; read -r eng until reason < "$set_log"
[ "$eng" = agy ] && [ "$until" -ge $(( now + 590 )) ] && [ "$until" -le $(( now + 610 )) ] && ok "a pool reopens in 10 min: blocked until then" || fail "near: $(cat "$set_log")"
# no known closing time (0, a past time, junk): the 6 h of AGY_NO_POOL_BLOCK_SECONDS, then one run tests agy again
for v in 0 "$(( now - 5 ))" "" abc; do
  : > "$set_log"; agy_no_pool_block "$v" >/dev/null; read -r eng until reason < "$set_log"
  [ "$eng" = agy ] && [ "$until" -ge $(( now + 21590 )) ] && [ "$until" -le $(( now + 21610 )) ] || fail "unknown until '$v': $(cat "$set_log")"
done
ok "unknown or past closing time: 6 h"
AGY_NO_POOL_BLOCK_SECONDS=120 agy_no_pool_block 0 >/dev/null; read -r eng until reason < "$set_log"
[ "$until" -le $(( now + 130 )) ] && ok "AGY_NO_POOL_BLOCK_SECONDS sets the block when no time is known" || fail "env cap: $until"
# agy_earlier: the earlier known reopening time; 0 or junk = unknown (a pool that ran out in the same call must not be lost, and 0 must not win)
[ "$(agy_earlier 0 500)" = 500 ] && [ "$(agy_earlier 500 0)" = 500 ] && [ "$(agy_earlier 300 500)" = 300 ] && [ "$(agy_earlier 500 300)" = 300 ] \
  && [ "$(agy_earlier 0 0)" = 0 ] && [ "$(agy_earlier abc 700)" = 700 ] && [ "$(agy_earlier '' '')" = 0 ] && ok "agy_earlier: the earlier known time, unknown loses" || fail "agy_earlier"
# the review case: Claude blocked for 2 h (min_until), Gemini ran out with a reset in 10 min (tried_until): block ends with the nearest
got="$(agy_no_pool_block "$(agy_earlier $(( now + 7200 )) $(( now + 600 )))")"
[ "$got" -ge $(( now + 590 )) ] && [ "$got" -le $(( now + 610 )) ] && ok "a pool tried in the same call keeps its earlier reopening time" || fail "tried pool: $got"
# an observe run kept out only by its stricter reserve must not close agy for ordinary tasks (asf#868 review): the call is guarded by obs_skip
src="$repo_root/agents/agent-config/agent-run.sh"
grep -q 'known_until="$min_until"' "$src" && grep -q 'agy_no_pool_block "$known_until"' "$src" \
  && ok "run_agy passes the time that was read, not the 1 h probe fallback" || fail "known_until missing"
grep -q 'obs_skip=1' "$src" && grep -q '\[ "\$obs_skip" = 1 \] || agy_no_pool_block' "$src" \
  && ok "run_agy: the observe reserve alone does not publish the agy block" || fail "obs_skip guard missing"
echo "agy-no-pool-block-test: passed"
