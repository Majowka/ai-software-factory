#!/usr/bin/env bash
# CI_LATEST of ci-failures.sh: the newest run per check name; a `skipped` run of the same name is not a re-run and must not hide a
# failed run (mm#8324: "Test Suite" skipped at 01:35 started after the red one of 01:31, ci-fix said "no failed checks").
# Needs bash, jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
line="$(grep -m1 "^CI_LATEST=" "$repo_root/agents/agent-config/ci-failures.sh")"
[ -n "$line" ] || { echo "FAIL CI_LATEST not found"; exit 1; }
eval "$line"
sline="$(awk '/^CI_SUMMARY=/{f=1} f{print} f && /\)'"'"'$/{exit}' "$repo_root/agents/agent-config/ci-failures.sh")"
[ -n "$sline" ] || { echo "FAIL CI_SUMMARY not found"; exit 1; }
eval "$sline"
sel="$(grep -m1 "^CI_FAILED_SEL=" "$repo_root/agents/agent-config/ci-failures.sh")"; eval "$sel"
failed() { jq -c --arg ok "${OK:-}" "$CI_LATEST[$CI_FAILED_SEL] | map(.name)"; }
r() { jq -cn --arg n "$1" --arg c "$2" --arg s "$3" '{name: $n, status: "completed", conclusion: $c, started_at: $s}'; }
out="$( { r "Test Suite" skipped 2026-12-19T01:35:44Z; r "Test Suite" failure 2026-12-19T01:31:38Z; } | jq -s . | failed)"
[ "$out" = '["Test Suite"]' ] && ok "a later skipped run does not hide the failed run" || fail "skipped hides failure: $out"
out="$( { r "Rerun" failure 2026-12-19T01:00:00Z; r "Rerun" success 2026-12-19T02:00:00Z; } | jq -s . | failed)"
[ "$out" = '[]' ] && ok "a passed re-run still hides the older failure" || fail "re-run: $out"
out="$( { r "Only" skipped 2026-12-19T01:00:00Z; r "Fine" success 2026-12-19T01:00:00Z; } | jq -s . | failed)"
[ "$out" = '[]' ] && ok "only skipped / success: nothing failed" || fail "skipped only: $out"
out="$( { r "A" failure 2026-12-19T01:00:00Z; r "B" cancelled 2026-12-19T01:00:00Z; } | jq -s . | failed)"
[ "$out" = '["A","B"]' ] && ok "failure and cancelled both listed" || fail "list: $out"
# the summary line (read by the review) must not come out empty
out="$( { r "Test Suite" skipped 2026-12-19T01:35:44Z; r "Test Suite" failure 2026-12-19T01:31:38Z; r "Lint" success 2026-12-19T01:00:00Z; jq -cn '{name: "Gate", status: "in_progress", conclusion: null, started_at: "2026-12-19T01:50:00Z"}'; } | jq -s . | jq -r --arg ok "" "$CI_LATEST$CI_SUMMARY" 2>&1)"
[ "$out" = "3 check(s): 1 passed, 1 failed, 1 still running (Gate)" ] && ok "summary line: counts per latest run" || fail "summary: $out"

OK='^Task-ID Collision Guard$'
out="$( { r "Task-ID Collision Guard" cancelled 2026-12-20T01:00:00Z; r "Lint" success 2026-12-20T01:00:00Z; } | jq -s . | OK="$OK" failed)"
[ "$out" = '[]' ] && ok "a cancelled check on the cancel-ok list is not a failure" || fail "cancel-ok: $out"
out="$( { r "Task-ID Collision Guard" failure 2026-12-20T01:00:00Z; r "Build" cancelled 2026-12-20T01:00:00Z; } | jq -s . | OK="$OK" failed)"
[ "$out" = '["Build","Task-ID Collision Guard"]' ] && ok "cancel-ok only covers cancelled and only the listed names" || fail "cancel-ok scope: $out"
out="$( { r "Task-ID Collision Guard" cancelled 2026-12-20T01:00:00Z; r "Lint" success 2026-12-20T01:00:00Z; } | jq -s . | jq -r --arg ok "$OK" "$CI_LATEST$CI_SUMMARY")"
[ "$out" = "1 check(s): 1 passed, 0 failed, 0 still running" ] && ok "summary does not count it" || fail "summary cancel-ok: $out"

out="$( { r "Task-ID Collision Guard" failure 2026-12-20T01:00:00Z; r "Task-ID Collision Guard" cancelled 2026-12-20T02:00:00Z; } | jq -s . | OK="$OK" failed)"
[ "$out" = '["Task-ID Collision Guard"]' ] && ok "a newer listed cancellation does not hide an earlier failure" || fail "hidden failure: $out"
out="$( { r "Build" failure 2026-12-20T01:00:00Z; r "Build" cancelled 2026-12-20T02:00:00Z; } | jq -s . | OK="$OK" failed)"
[ "$out" = '["Build"]' ] && ok "an unlisted newer cancellation still wins (old behaviour)" || fail "unlisted: $out"

[ "$fails" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
