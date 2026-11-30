#!/usr/bin/env bash
# Test of agents/run-status/render.jq on a fixed set of runs: what the status comment says for a running run, a failed
# ci-fix run, an unauthorized run (no comment) and a waiting run (no comment). Needs jq.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
out="$(jq -f agents/run-status/render.jq agents/tests/fixtures/run-status-input.json)"
fail=0
check() { # <description> <jq expression that must be true>
  if jq -e "$2" >/dev/null <<<"$out"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi
}
body() { jq -r --arg t "$1" '.[] | select(.target == $t) | .body' <<<"$out"; }
check "only the authorized, started runs get a comment" '[.[].target] | sort == ["Majowka/x#12", "Majowka/x#15"]'
check "a target with a running run is active" '.[] | select(.target == "Majowka/x#12") | .active'
check "the finished run of an active target is listed as finished" '.[] | select(.target == "Majowka/x#12") | .finished == ["issue-agent-run-c"]'
check "every body starts with the marker" 'all(.[]; .body | startswith("<!-- ai-factory:run-status -->"))'
b12="$(body 'Majowka/x#12')"; b15="$(body 'Majowka/x#15')"
grep -q 'Running\*\*: Implementation' <<<"$b12" && echo "ok   running stage is Implementation" || { echo "FAIL running stage"; fail=1; }
grep -q 'fallback from claude' <<<"$b12" && echo "ok   fallback shown" || { echo "FAIL fallback"; fail=1; }
[ "$(grep -c 'waiting for a free opencode slot' <<<"$b12")" = 1 ] && echo "ok   activity shown once, on the current stage" || { echo "FAIL activity"; fail=1; }
grep -q 'Failed\*\* at Verify' <<<"$b15" && echo "ok   failed stage is Verify" || { echo "FAIL failed stage"; fail=1; }
grep -q 'exited with code 137' <<<"$b15" && echo "ok   failure reason shown" || { echo "FAIL failure reason"; fail=1; }
grep -q 'fix: opencode deepseek ×2' <<<"$b15" && echo "ok   fix attempts counted" || { echo "FAIL fix count"; fail=1; }
grep -q 'tkn pipelinerun logs pr-comment-agent-run-b -n ai-factory' <<<"$b15" && echo "ok   logs hint" || { echo "FAIL logs hint"; fail=1; }
# The comment is edited only on a change of stage: two minutes later the running durations differ, the stage does not
later="$(jq '.now += 120' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq)"
[ "$(jq -c '[.[] | .stage]' <<<"$later")" = "$(jq -c '[.[] | .stage]' <<<"$out")" ] && [ "$(jq -c '[.[] | .body]' <<<"$later")" != "$(jq -c '[.[] | .body]' <<<"$out")" ] \
  && echo "ok   a running duration alone does not change the stage" || { echo "FAIL stage changes with time"; fail=1; }
check "every target has a stage" 'all(.[]; .stage | length > 0)'
exit "$fail"
