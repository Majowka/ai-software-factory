#!/usr/bin/env bash
# Test of agents/run-status/render.jq on a fixed set of runs: what the status comment says for a running run, a failed
# ci-fix run, an unauthorized run (no comment) and a waiting run (no comment). Needs jq.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
out="$(jq -f agents/run-status/render.jq agents/tests/fixtures/run-status-input.json)"
unlabeled="$(jq '.taskruns += [(.taskruns[0] | .name = "unlabeled" | .task = null | .pod = null)]' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq)"
[ "$unlabeled" = "$out" ] || { echo "FAIL a TaskRun without pipelineTask must not affect status comments"; exit 1; }
fallback="$(jq '.runs[0].tasks = []' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq)"
fallback_unlabeled="$(jq '.runs[0].tasks = [] | .taskruns += [(.taskruns[0] | .name = "unlabeled" | .task = null | .pod = null)]' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq)"
[ "$fallback_unlabeled" = "$fallback" ] || { echo "FAIL an unlabeled TaskRun must not affect the task-spec fallback"; exit 1; }
fail=0
check() { # <description> <jq expression that must be true>
  if jq -e "$2" >/dev/null <<<"$out"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi
}
body() { jq -r --arg t "$1" '.[] | select(.target == $t) | .body' <<<"$out"; }
check "only the authorized, started runs get a comment" '[.[].target] | sort == ["Majowka/x#12", "Majowka/x#15", "Majowka/x#30", "Majowka/x#31", "Majowka/x#32", "Majowka/x#33", "Majowka/x#34", "Majowka/x#35"]'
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
grep -q 'fix: 41 tool calls · lsp 3 · bash file reads 7' <<<"$b15" && echo "ok   lsp and bash reads counts shown" || { echo "FAIL tools counts"; fail=1; }
grep -q 'tkn pipelinerun logs pr-comment-agent-run-b -n ai-factory' <<<"$b15" && echo "ok   logs hint" || { echo "FAIL logs hint"; fail=1; }
b15g="$(jq '.logs_url = "https://example.grafana.net"' agents/tests/fixtures/run-status-input.json | jq -r -f agents/run-status/render.jq | jq -r '.[] | select(.target == "Majowka/x#15") | .body')"
grep -q 'Logs (kept in Loki): \[pod logs in Grafana\](https://example.grafana.net/explore?' <<<"$b15g" && echo "ok   durable logs link when FACTORY_LOGS_URL is set" || { echo "FAIL durable logs link"; fail=1; }
python3 -c 'import sys,urllib.parse as u,re; t=sys.stdin.read(); m=re.search(r"panes=([^)\s]+)", t); d=u.unquote(m.group(1)); sys.exit(0 if "eg89ftrit4su8b" in d and "grafanacloud-logs" not in d else 1)' <<<"$b15g" && echo "ok   logs link points at loki-sysclay" || { echo "FAIL logs link datasource"; fail=1; }
grep -q 'Logs (kept in Loki)' <<<"$b15" && { echo "FAIL logs link without FACTORY_LOGS_URL"; fail=1; } || echo "ok   no Grafana link when FACTORY_LOGS_URL is unset"
b30="$(body 'Majowka/x#30')"; b31="$(body 'Majowka/x#31')"; b32="$(body 'Majowka/x#32')"
grep -q 'resumes this run by itself (resume 1 of 2) at about 21:25 UTC: the pod was evicted' <<<"$b30" && echo "ok   planned resume shown" || { echo "FAIL planned resume"; fail=1; }
grep -q 'Resume 1 of 2: the agent produced no output .* (run `issue-agent-run-g` failed)' <<<"$b31" && echo "ok   resumed run says which resume" || { echo "FAIL resumed run"; fail=1; }
grep -q "Not resumed automatically: the model provider's usage limit was used up, and it resets only at about 2025-11-28 22:51 UTC" <<<"$b32" && echo "ok   quota too long to wait" || { echo "FAIL quota too long"; fail=1; }
grep -q 'Resume\|resume' <<<"$b12$b15" && { echo "FAIL resume text on runs without resume"; fail=1; } || echo "ok   no resume text without a resume"
b33="$(body 'Majowka/x#33')"; b34="$(body 'Majowka/x#34')"
grep -q 'Resumed as `issue-agent-run-i-resume1` (resume 1 of 2)' <<<"$b33" && ! grep -q 'resumes this run by itself' <<<"$b33" \
  && echo "ok   a resumed run is linked, no promise" || { echo "FAIL resumed as"; fail=1; }
grep -q 'Not resumed: a newer run for this issue replaces it' <<<"$b34" && ! grep -q 'resumes this run by itself' <<<"$b34" \
  && echo "ok   a superseded resume is not promised" || { echo "FAIL superseded"; fail=1; }
b35="$(body 'Majowka/x#35')"
grep -q 'Not resumed: a newer run' <<<"$b35" && ! grep -q 'pr-review-agent-run-n' <<<"$b35" \
  && echo "ok   a newer run of another pipeline cancels the promise, and gets no section" || { echo "FAIL other pipeline"; fail=1; }
check "a run of another pipeline is not listed" 'all(.[]; .runs | index("pr-review-agent-run-n") | not)'
# A fix that changed nothing (note no-change of publish): not a plain "Finished"
nc="$(jq '(.taskruns[] | select(.run == "issue-agent-run-c" and .pod != null) | .pod) as $p
  | .notes += [{pod: $p, ann: {"ai-factory/no-change": "CI, code: a person is needed"}}]' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq | jq -r '.[] | select(.target == "Majowka/x#12") | .body')"
grep -q 'Finished without changes\*\* in .*CI, code: a person is needed' <<<"$nc" && ! grep -q 'Finished\*\* in' <<<"$nc" \
  && echo "ok   a finished run without changes says so, not Finished" || { echo "FAIL no-change run: $nc"; fail=1; }
grep -q 'Finished\*\* in 29 min (working 1 min · waiting 28 min)' <<<"$(body 'Majowka/x#12')" && grep -q 'waited 28 min for a pod or slot' <<<"$(body 'Majowka/x#12')" \
  && echo "ok   the wait before a stage is shown and the heading adds up (working + waiting = total)" || { echo "FAIL wait shown"; fail=1; }
grep -q 'waiting .* so far' <<<"$b12" && { echo "FAIL a stage behind a running one shows waiting"; fail=1; } || echo "ok   no waiting shown for a stage behind a running one"
# The comment is edited only on a change of stage: two minutes later the running durations differ, the stage does not
later="$(jq '.now += 120' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq)"
[ "$(jq -c '[.[] | .stage]' <<<"$later")" = "$(jq -c '[.[] | .stage]' <<<"$out")" ] && [ "$(jq -c '[.[] | .body]' <<<"$later")" != "$(jq -c '[.[] | .body]' <<<"$out")" ] \
  && echo "ok   a running duration alone does not change the stage" || { echo "FAIL stage changes with time"; fail=1; }
# The verify task succeeds also with a red build: the comment must not show it as passed
for note in "build red after 1 fix attempt(s): draft pull request" "build killed by OOM (gate go) after 1 fix attempt(s): no pull request" "the agent was refused an edit (x): no fix rounds, a person decides" "build green; the last self-review still asks for changes" "build green; self-review did not finish" "build green; no valid regression test" "build green"; do
  case "$note" in "build red"*|"build killed"*|"the agent was refused"*) want='Finished, build red';; "build green;"*) want='Finished, self-review has remarks';; *) want="";; esac
  red="$(jq --arg n "$note" '(.taskruns[] | select(.run == "issue-agent-run-c" and .pod != null) | .pod) as $p
    | .notes += [{pod: $p, ann: {"ai-factory/verify": $n}}]' agents/tests/fixtures/run-status-input.json | jq -f agents/run-status/render.jq | jq -r '.[] | select(.target == "Majowka/x#12") | .body')"
  if [ "$note" = "build green" ]; then
    grep -q ':white_check_mark: \*\*Finished\*\* in' <<<"$red" && ! grep -q ':warning:' <<<"$red" && echo "ok   a green build is Finished" || { echo "FAIL green build: $red"; fail=1; }
  else
    grep -q ":warning: \*\*$want\*\* in" <<<"$red" && ! grep -q 'Finished\*\* in' <<<"$red" && echo "ok   $want: $note" || { echo "FAIL $note: $red"; fail=1; }
  fi
done
check "every target has a stage" 'all(.[]; .stage | length > 0)'
exit "$fail"
