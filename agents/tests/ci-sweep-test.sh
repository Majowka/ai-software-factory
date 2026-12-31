#!/usr/bin/env bash
# Test of agents/ci-sweep/ci-sweep.sh: rendering of the TriggerTemplate ci-fix, red detection, "the factory has answered".
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
export CI_SWEEP_LIB=1
source "$repo_root/agents/ci-sweep/ci-sweep.sh"
STALL_RUN_STATES=on

tpl="$(python3 - "$repo_root/tekton/triggertemplate-ci-fix.yaml" <<'PY'
import sys, yaml, json
print(json.dumps(yaml.safe_load(open(sys.argv[1]))))
PY
)"
sha=0123456789abcdef0123456789abcdef01234567
run="$(render_template "$tpl" "head-sha=$sha" "event-type=check_suite" "repo-url=https://github.com/Majowka/mesh-manager.git" \
  "repo-full-name=Majowka/mesh-manager" "pr-number=7197" "branch=renovate/react-error-boundary-6.x" "check-app=ci-sweep" "base-branch=develop" "delivery=sweep-0123456789ab")"
[ "$(jq -r .metadata.name <<<"$run")" = "pr-ci-fix-$sha" ] && ok "run name pr-ci-fix-<sha> (the same as the trigger: no second run)" || bad "run name"
[ "$(jq -r '.spec.params[] | select(.name=="pr-number").value' <<<"$run")" = 7197 ] && ok "pr-number rendered" || bad "pr-number"
[ "$(jq -r '.spec.params[] | select(.name=="branch").value' <<<"$run")" = "renovate/react-error-boundary-6.x" ] && ok "branch rendered" || bad "branch"
[ "$(jq -r '.spec.params[] | select(.name=="mode").value' <<<"$run")" = ci-fix ] && ok "mode ci-fix" || bad "mode"
[ "$(jq -r '.metadata.annotations["ai-factory/delivery"]' <<<"$run")" = sweep-0123456789ab ] && ok "delivery annotation" || bad "delivery"
grep -q 'tt\.params' <<<"$run" && bad "parameter left in the run" || ok "no parameter left in the run"
render_template "$tpl" "head-sha=$sha" >/dev/null 2>&1 && bad "a missing parameter must fail" || ok "a missing parameter fails"

cr() { jq -cn --argjson c "$1" '{check_runs: $c}'; }
[ "$(red_since "$(cr '[{"status":"completed","conclusion":"success","completed_at":"2026-12-08T10:00:00Z"},{"status":"completed","conclusion":"failure","completed_at":"2026-12-08T11:00:00Z"}]')")" = 2026-12-08T11:00:00Z ] && ok "red since the newest completed check" || bad "red_since"
[ -z "$(red_since "$(cr '[{"status":"completed","conclusion":"failure","completed_at":"2026-12-08T11:00:00Z"},{"status":"in_progress","conclusion":null,"completed_at":null}]')")" ] && ok "a running check: not red yet" || bad "running"
[ -z "$(red_since "$(cr '[{"status":"completed","conclusion":"success","completed_at":"2026-12-08T11:00:00Z"}]')")" ] && ok "green: nothing" || bad "green"
[ -z "$(red_since "$(cr '[]')")" ] && ok "no checks: nothing" || bad "no checks"

[ "$(first_red_since "$(cr '[{"status":"completed","conclusion":"failure","completed_at":"2026-12-08T11:00:00Z"},{"status":"completed","conclusion":"failure","completed_at":"2026-12-08T11:20:00Z"},{"status":"in_progress","conclusion":null,"completed_at":null}]')")" = 2026-12-08T11:00:00Z ] && ok "first red: oldest failure while other checks still run" || bad "first_red_since"
[ -z "$(first_red_since "$(cr '[{"status":"completed","conclusion":"success","completed_at":"2026-12-08T11:00:00Z"}]')")" ] && ok "first red: green is empty" || bad "first_red_since green"

c='[{"user":{"login":"somebody"},"created_at":"2026-12-08T12:00:00Z"},{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-08T10:30:00Z"}]'
factory_spoke "$c" 2026-12-08T11:00:00Z && bad "a bot comment before the red must not count" || ok "an older bot comment does not count"
c2='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-08T11:30:00Z"}]'
factory_spoke "$c2" 2026-12-08T11:00:00Z && ok "a bot comment after the red counts" || bad "bot comment after"

c3='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-08T11:30:00Z","body":"### Implementation plan"}]'
factory_spoke "$c3" 2026-12-08T11:00:00Z "<!-- factory:ci-" && bad "a plan comment is not a ci-fix answer" || ok "factory PR: a plan comment does not count as an answer"
c4='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-08T11:30:00Z","body":"<!-- factory:ci-fix -->\nattempt 1"}]'
factory_spoke "$c4" 2026-12-08T11:00:00Z "<!-- factory:ci-" && ok "factory PR: a ci-fix comment counts" || bad "ci-fix comment"
factory_spoke "$c3" 2026-12-08T11:00:00Z && ok "dependency PR: any bot comment still counts" || bad "any bot comment"

# red again after the re-run: one more run per commit, once
S=3b65ef4cf6930080ebcb53202788c58e020309db
cr1='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:24:36Z","body":"<!-- factory:ci-rerun '$S' -->\nrerun"}]'
rerun_followup "$cr1" $S 2026-12-19T00:41:14Z && ok "follow-up: red again after the re-run comment" || bad "followup after rerun"
rerun_followup "$cr1" $S 2026-12-19T00:10:00Z && bad "red before the re-run is not a follow-up" || ok "follow-up: red before the re-run comment does not count"
rerun_followup '[]' $S 2026-12-19T00:41:14Z && bad "no re-run comment" || ok "follow-up: no re-run comment, none"
cr2="$(jq -c '. + [{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:45:00Z","body":"<!-- factory:ci-sweep-rerun '$S' -->"}]' <<<"$cr1")"
rerun_followup "$cr2" $S 2026-12-19T00:41:14Z && bad "follow-up queued twice" || ok "follow-up: once per commit (marker)"
rerun_followup "$cr1" 0000000000000000000000000000000000000000 2026-12-19T00:41:14Z && bad "other sha" || ok "follow-up: re-run of another commit does not count"

# sweep_repo wiring (DRY_RUN, stubbed gh): the sweep marker of the commit does not block the follow-up, which starts the -r2 run
gh() {
  case "$*" in
    *"/pulls?state=open"*) echo '[{"number":8278,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:38Z"}]}';;
    *comments*) echo "$SIM_COMMENTS";;
  esac
}
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","body":"<!-- factory:ci-sweep '$S' -->"},{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:24:36Z","body":"<!-- factory:ci-rerun '$S' -->"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start pr-ci-fix-${S}-r2" <<<"$out" && ok "sweep_repo: follow-up starts the -r2 run although the sweep marker exists" || bad "sweep_repo follow-up: $out"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","body":"<!-- factory:ci-sweep '$S' -->"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start" <<<"$out" && bad "sweep marker without a re-run must block: $out" || ok "sweep_repo: sweep marker without a re-run still blocks (once per commit)"
# a run of the factory is working on the pull request: the fix run is not queued behind it (mm#9224); when that run ended (no push, CI still red) the next tick queues it
NOWT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","updated_at":"'$NOWT'","body":"<!-- ai-factory:run-status -->\n### status\n:hourglass_flowing_sand: **Running**: Implementation"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start" <<<"$out" && bad "a running factory run must defer the fix run: $out" || ok "sweep_repo: a running factory run defers the fix run (no queue behind it)"
grep -q "waits for the next tick" <<<"$out" && ok "sweep_repo: the deferral is logged" || bad "deferral log: $out"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","updated_at":"'$NOWT'","body":"<!-- ai-factory:run-status -->\n### status\n:white_check_mark: **Finished** in 3 min"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start pr-ci-fix-${S}" <<<"$out" && ok "sweep_repo: the run ended without a push, CI still red: the fix run is queued (not stuck)" || bad "after the run ended: $out"
# a draft pull request whose failed checks are all draft gates gets no fix run (mm#10133); a real failure on a draft, or a repository without the list, keeps it
SIM_COMMENTS='[]'
orig_gh="$(declare -f gh)"
dgcfg="$(mktemp -d)"; printf '%s\n' '# draft gates' '^CI / (Backend|Frontend)$' '^📊 Quality Gates$' > "$dgcfg/ci-draft-gates--r.txt"
DG_CHECKS='{"check_runs":[{"name":"CI / Backend","status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:38Z"},{"name":"📊 Quality Gates","status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:40Z"}]}'
gh() {
  case "$*" in
    *"/pulls?state=open"*) echo '[{"number":10133,"user":{"login":"klaudiuszai[bot]"},"draft":true,"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo "$DG_CHECKS";;
    *comments*) echo "$SIM_COMMENTS";;
  esac
}
out="$(CI_CONFIG_DIR="$dgcfg" DRY_RUN=true sweep_repo R 2>&1)"
{ ! grep -q "would start" <<<"$out" && grep -q "draft gates only" <<<"$out"; } && ok "sweep_repo: a draft whose failed checks are all draft gates gets no fix run" || bad "draft gates: $out"
DG_CHECKS='{"check_runs":[{"name":"CI / Backend","status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:38Z"},{"name":"test-suite unit-core","status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:40Z"}]}'
out="$(CI_CONFIG_DIR="$dgcfg" DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start" <<<"$out" && grep -q "WARN draft pull request gets a fix run, failed checks outside the draft-gate list: test-suite unit-core" <<<"$out" && ok "sweep_repo: a real failure on a draft keeps the fix run and the log names the unlisted check" || bad "draft real failure: $out"
DG_CHECKS='{"check_runs":[{"name":"CI / Backend","status":"completed","conclusion":"failure","completed_at":"2026-12-19T00:37:38Z"}]}'
out="$(CI_CONFIG_DIR="$(mktemp -d)" DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start" <<<"$out" && ok "sweep_repo: a repository without a draft-gates list keeps the fix run on drafts" || bad "draft no list: $out"
# the shipped list covers all ten checks that failed on the draft mm#10225 (the first version of the list missed three of them)
rl="$(mktemp -d)"; cp agents/agent-config/ci-draft-gates--majowka--mesh-manager.txt "$rl/ci-draft-gates--r.txt"
ten='{"check_runs":[]}'; for n in '📢 CI Status Report' '📊 Quality Gates' 'CI / Smoke' 'CI / Backend' 'CI / Release' 'CI / Artifacts' 'CI / Frontend' '🌉 Bridge Platform Gate' 'CI / Detect Contract' '🐍 Bridge Pipeline Gate'; do ten="$(jq -c --arg n "$n" '.check_runs+=[{name:$n,conclusion:"failure"}]' <<<"$ten")"; done
CI_CONFIG_DIR="$rl" draft_only_gates r "$ten" && ok "draft_only_gates: the shipped mesh-manager list covers the ten checks of mm#10225" || bad "shipped draft gate list misses a check"
eval "$orig_gh"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","updated_at":"2026-12-19T00:10:00Z","body":"<!-- ai-factory:run-status -->\n:hourglass_flowing_sand: **Running**: Implementation"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "would start pr-ci-fix-${S}" <<<"$out" && ok "sweep_repo: a Running status not updated for 4 days (the run cannot be alive) does not defer forever" || bad "stale running status: $out"
# a quiet stage of a live run (status edited 150 min ago) still defers; so does the follow-up run after a re-run
OLD150="$(date -u -d '-150 min' +%Y-%m-%dT%H:%M:%SZ)"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","updated_at":"'$OLD150'","body":"<!-- ai-factory:run-status -->\n:hourglass_flowing_sand: **Running**: Verify"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
grep -q "waits for the next tick" <<<"$out" && ok "sweep_repo: a stage that is quiet for 150 min (a run waiting for an engine or quota) still defers" || bad "quiet stage: $out"
SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","body":"<!-- factory:ci-sweep '$S' -->"},{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:24:36Z","body":"<!-- factory:ci-rerun '$S' -->"},{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:30:00Z","updated_at":"'$NOWT'","body":"<!-- ai-factory:run-status -->\n:hourglass_flowing_sand: **Running**: Implementation"}]'
out="$(DRY_RUN=true sweep_repo R 2>&1)"
{ grep -q "would start" <<<"$out" && bad "the follow-up must defer too: $out"; } || { grep -q "waits for the next tick" <<<"$out" && ok "sweep_repo: the follow-up run is deferred while a factory run is running" || bad "follow-up deferral log: $out"; }
# the boundary of the window (195 min = the pipeline timeout), relative to now
for m in 190 200; do
  T="$(date -u -d "-$m min" +%Y-%m-%dT%H:%M:%SZ)"
  SIM_COMMENTS='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-19T00:05:31Z","updated_at":"'$T'","body":"<!-- ai-factory:run-status -->\n:hourglass_flowing_sand: **Running**: Verify"}]'
  out="$(DRY_RUN=true sweep_repo R 2>&1)"
  if [ "$m" = 190 ]; then grep -q "waits for the next tick" <<<"$out" && ok "sweep_repo: status edited 190 min ago still defers" || bad "190 min: $out"
  else grep -q "would start pr-ci-fix-${S}" <<<"$out" && ok "sweep_repo: status edited 200 min ago queues the run" || bad "200 min: $out"; fi
done
# a marker quoted by a person does not stop the follow-up; a settled startup_failure counts for the follow-up
cp2="$(jq -c '. + [{"user":{"login":"somebody"},"created_at":"2026-12-19T00:30:00Z","body":"<!-- factory:ci-sweep-rerun '$S' -->"}]' <<<"$cr1")"
rerun_followup "$cp2" $S 2026-12-19T00:41:14Z && ok "follow-up: a marker by a non-bot does not count" || bad "non-bot marker"
[ "$(red_settled "$(cr '[{"status":"completed","conclusion":"startup_failure","completed_at":"2026-12-19T00:40:00Z"}]')")" = 2026-12-19T00:40:00Z ] && ok "red_settled counts startup_failure" || bad "red_settled"
[ -z "$(red_since "$(cr '[{"status":"completed","conclusion":"startup_failure","completed_at":"2026-12-19T00:40:00Z"}]')")" ] && ok "red_since (ordinary sweep) unchanged" || bad "red_since changed"
unset -f gh

# the pending re-run (ci-fix run ended while CI was still running): once, after the CI has ended, a person only when it fails or expires
PEND='[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-22T01:01:00Z","body":"<!-- factory:ci-rerun-pending '$S' -->\nCI still running"}]'
[ "$(rerun_pending "$PEND" $S)" = 2026-12-22T01:01:00Z ] && ok "pending re-run: the pending comment is found" || bad "rerun_pending"
rerun_pending "$PEND" 0000000000000000000000000000000000000000 >/dev/null && bad "pending of another sha" || ok "pending re-run: another commit does not count"
for m in ci-rerun ci-rerun-failed ci-rerun-expired; do
  d="$(jq -c --arg m "$m" --arg s $S '. + [{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-22T01:40:00Z","body":("<!-- factory:" + $m + " " + $s + " -->")}]' <<<"$PEND")"
  rerun_pending "$d" $S >/dev/null && bad "settled by $m" || ok "pending re-run: settled by the $m marker, once"
done
d="$(jq -c '. + [{"user":{"login":"somebody"},"created_at":"2026-12-22T01:40:00Z","body":"<!-- factory:ci-rerun '$S' -->"}]' <<<"$PEND")"
rerun_pending "$d" $S >/dev/null && ok "pending re-run: a marker by a non-bot does not settle it" || bad "non-bot settles"
swp="$(mktemp -d)"; : > "$swp/log"; RECENT="$(date -u -d '-10 min' +%Y-%m-%dT%H:%M:%SZ)"
gh() {
  echo "$*" >> "$swp/log"
  case "$*" in
    *check-runs*--jq*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}';;
    *rerun-failed-jobs*) [ "${RERUN_RC:-0}" = 0 ] || return 1;;
  esac
  return 0
}
# cancelled workflows are re-run too, except the checks of the repository's ci-cancel-ok list
cfg="$(mktemp -d)"; printf '%s\n' '^Task-ID Collision Guard$' > "$cfg/ci-cancel-ok--r--r.txt"
[ "$(CI_CONFIG_DIR=$cfg cancel_ok_regex R/R)" = '^Task-ID Collision Guard$' ] && [ -z "$(CI_CONFIG_DIR=$cfg cancel_ok_regex o/none)" ] && ok "cancel_ok_regex reads the repository list" || bad "cancel_ok_regex"
printf '%s\n' '([' > "$cfg/ci-cancel-ok--r--bad.txt"
[ -z "$(CI_CONFIG_DIR=$cfg cancel_ok_regex R/bad)" ] && ok "cancel_ok_regex: an invalid regex hides nothing" || bad "cancel_ok_regex invalid"
: > "$swp/log"
gh() { echo "$*" >> "$swp/log"; case "$*" in
  *check-runs*--jq*) printf '%s\n' '{"name":"Task-ID Collision Guard","app":{"slug":"github-actions"},"status":"completed","conclusion":"cancelled","details_url":"https://github.com/R/R/actions/runs/777/job/1"}' '{"name":"Build","app":{"slug":"github-actions"},"status":"completed","conclusion":"cancelled","details_url":"https://github.com/R/R/actions/runs/778/job/1"}';; esac; return 0; }
CI_CONFIG_DIR="$cfg" rerun_pending_run R/R 9079 $S 1 "$RECENT"
{ ! grep -q "runs/777/rerun-failed-jobs" "$swp/log" && grep -q "runs/778/rerun-failed-jobs" "$swp/log" && grep -q "factory:ci-rerun $S" "$swp/log"; } && ok "pending re-run: a cancelled run is re-run, an allowlisted cancelled check is not" || bad "cancelled re-run: $(cat "$swp/log")"
# only an allowlisted cancelled check is left after the pending re-run: settled like green, no comment, no label
: > "$swp/log"
gh() { echo "$*" >> "$swp/log"; case "$*" in
  *check-runs*--jq*) echo '{"name":"Task-ID Collision Guard","app":{"slug":"github-actions"},"status":"completed","conclusion":"cancelled","details_url":"https://github.com/R/R/actions/runs/777/job/1"}';; esac; return 0; }
CI_CONFIG_DIR="$cfg" rerun_pending_run R/R 9079 $S 1 "$RECENT"
{ ! grep -q "ci-rerun-failed\|ai:needs-human\|rerun-failed-jobs" "$swp/log"; } && ok "pending re-run: only an allowlisted cancelled check left settles silently" || bad "allowlisted cancelled only: $(cat "$swp/log")"
# a run that already has a second attempt (re-run by the factory before the wait ended) is not re-run again
: > "$swp/log"
gh() { echo "$*" >> "$swp/log"; case "$*" in
  *check-runs*--jq*) printf '%s\n' '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}' '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/556/job/1"}';;
  *"actions/runs/555"*--jq*) echo 2;; *"actions/runs/556"*--jq*) echo 1;; esac; return 0; }
MARKER_RETRY_SLEEP=0
rerun_pending_run R 9079 $S 1 "$RECENT"
{ ! grep -q "runs/555/rerun-failed-jobs" "$swp/log" && grep -q "runs/556/rerun-failed-jobs" "$swp/log" && grep -q "factory:ci-rerun $S" "$swp/log"; } && ok "pending re-run: a run with a second attempt is skipped, the rest re-run" || bad "attempt skip: $(cat "$swp/log")"
gh() { echo "$*" >> "$swp/log"; case "$*" in
  *check-runs*--jq*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}';;
  *"actions/runs/555"*--jq*) return 1;; esac; return 0; }
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$RECENT"
{ ! grep -q "runs/555/rerun-failed-jobs" "$swp/log" && grep -q "ci-rerun-failed" "$swp/log" && grep -q "ai:needs-human" "$swp/log"; } && ok "pending re-run: an unreadable run attempt is not re-run blind, a person is asked" || bad "attempt unreadable: $(cat "$swp/log")"
: > "$swp/log"
gh() {
  echo "$*" >> "$swp/log"
  case "$*" in
    *check-runs*--jq*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}';;
    *rerun-failed-jobs*) [ "${RERUN_RC:-0}" = 0 ] || return 1;;
  esac
  return 0
}
MARKER_RETRY_SLEEP=0
rerun_pending_run R 9079 $S 1 "$RECENT"
grep -q "POST repos/R/actions/runs/555/rerun-failed-jobs" "$swp/log" && grep -q "factory:ci-rerun $S" "$swp/log" && ! grep -q "ai:needs-human" "$swp/log" \
  && ok "pending re-run: CI ended: one re-run and the ci-rerun marker, no person" || bad "pending rerun: $(cat "$swp/log")"
: > "$swp/log"; RERUN_RC=1 rerun_pending_run R 9079 $S 1 "$RECENT"
grep -q "factory:ci-rerun-failed $S" "$swp/log" && grep -q "labels\[\]=ai:needs-human" "$swp/log" && ! grep -q "factory:ci-rerun $S" "$swp/log" \
  && ok "pending re-run: refused re-run asks a person once (comment + ai:needs-human)" || bad "pending rerun refused: $(cat "$swp/log")"
: > "$swp/log"; rerun_pending_run R 9079 $S 0 "$(date -u -d '-30 min' +%Y-%m-%dT%H:%M:%SZ)"
[ ! -s "$swp/log" ] && ok "pending re-run: CI still running, within 2 h: nothing" || bad "pending waits: $(cat "$swp/log")"
: > "$swp/log"; rerun_pending_run R 9079 $S 0 "$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)"
grep -q "factory:ci-rerun-expired $S" "$swp/log" && grep -q "ai:needs-human" "$swp/log" && ok "pending re-run: CI not ended after 2 h asks a person" || bad "pending expired: $(cat "$swp/log")"
: > "$swp/log"; DRY_RUN=true rerun_pending_run R 9079 $S 1 "$RECENT"
! grep -qE "POST|pr comment" "$swp/log" && ok "pending re-run: DRY_RUN writes nothing" || bad "dry run wrote: $(cat "$swp/log")"
# nothing failed any more (re-run by hand and green): no comment, no label
gh() { echo "$*" >> "$swp/log"; case "$*" in *check-runs*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"success","details_url":"https://github.com/R/actions/runs/555/job/1"}';; esac; return 0; }
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$RECENT"
! grep -qE "pr comment|labels" "$swp/log" && ok "pending re-run: a green PR gets no comment and no label" || bad "pending green: $(cat "$swp/log")"
# every tick leaves a line per pending marker, also on the silent paths (mm#9278: no trace why the re-run did not start)
out="$(rerun_pending_run R 9079 $S 1 "$RECENT" 2>&1)"
{ grep -q "pending re-run of ${S:0:7}: ci_ended=1" <<<"$out" && grep -q "nothing failed any more" <<<"$out"; } && ok "pending re-run: the settled path leaves a log line" || bad "settled log: $out"
out="$(rerun_pending_run R 9079 $S 0 "$RECENT" 2>&1)"
{ grep -q "ci_ended=0" <<<"$out" && grep -q "CI still running, waits" <<<"$out"; } && ok "pending re-run: waiting for the CI leaves a log line" || bad "waiting log: $out"
# a green PR beyond the 2 h limit is left alone too
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)"
! grep -qE "pr comment|labels" "$swp/log" && ok "pending re-run: a green PR after 2 h gets no expiry comment" || bad "pending green late: $(cat "$swp/log")"
gh() { echo "$*" >> "$swp/log"; case "$*" in *check-runs*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}';; esac; return 0; }
# the CI ended in time (done_at 5 min after the pending comment) and the sweep tick came after the limit: still re-run
P3="$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)"; E3="$(date -u -d '-175 min' +%Y-%m-%dT%H:%M:%SZ)"
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$P3" develop "$E3" false "$E3"
grep -q "rerun-failed-jobs" "$swp/log" && ! grep -q "expired" "$swp/log" && ok "pending re-run: CI ended in time, a late sweep tick still re-runs" || bad "pending ended in time: $(cat "$swp/log")"
# one of two runs refused: a person is asked, no success marker
gh() { echo "$*" >> "$swp/log"; case "$*" in
  *check-runs*) printf '%s\n%s\n' '{"app":{"slug":"github-actions"},"conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}' '{"app":{"slug":"github-actions"},"conclusion":"failure","details_url":"https://github.com/R/actions/runs/556/job/1"}';;
  *runs/556/rerun-failed-jobs*) return 1;; esac; return 0; }
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$RECENT"
grep -q "factory:ci-rerun-failed $S" "$swp/log" && ! grep -q "factory:ci-rerun $S" "$swp/log" && ok "pending re-run: one refused run asks a person, no success marker" || bad "pending partial refusal: $(cat "$swp/log")"
# CI ended red only after the 2 h limit: a person is asked, no re-run
: > "$swp/log"; rerun_pending_run R 9079 $S 1 "$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)"
grep -q "factory:ci-rerun-expired $S" "$swp/log" && ! grep -q "rerun-failed-jobs" "$swp/log" && ok "pending re-run: CI ended after 2 h asks a person, no re-run" || bad "pending late end: $(cat "$swp/log")"
# the base moved after the red: the branch is updated, no re-run
: > "$swp/log"; refresh_stale_branch() { echo "update-branch $*" >> "$swp/log"; return 0; }
rerun_pending_run R 9079 $S 1 "$RECENT" develop 2026-12-22T01:00:00Z true
grep -q "update-branch" "$swp/log" && ! grep -q "rerun-failed-jobs" "$swp/log" && ok "pending re-run: moved base updates the branch instead of re-running" || bad "pending refresh: $(cat "$swp/log")"
unset -f refresh_stale_branch; source "$repo_root/agents/ci-sweep/ci-sweep.sh"
PEND_NOW="$(jq -c --arg t "$RECENT" '.[0].created_at = $t' <<<"$PEND")"
# sweep_repo order: the pending comment is handled before the "factory has answered" check (it carries a factory:ci- marker)
gh() {
  echo "$*" >> "$swp/log"
  case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*--jq*) echo '{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":"https://github.com/R/actions/runs/555/job/1"}';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","completed_at":"2026-12-22T01:25:00Z","details_url":"https://github.com/R/actions/runs/555/job/1"}]}';;
    *comments*) echo "$PEND_NOW";;
  esac
  return 0
}
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
grep -q "POST repos/R/actions/runs/555/rerun-failed-jobs" "$swp/log" && ok "sweep_repo: a pending re-run is started once the CI ended" || bad "sweep_repo pending: $(cat "$swp/log")"
# mm#9788: the second read of the check runs (gh --paginate --jq) came back empty in the container while the tick's own read showed the failure: the re-run must go by the tick's read
gh() {
  echo "$*" >> "$swp/log"
  case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*--jq*) : ;;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","completed_at":"2026-12-22T01:25:00Z","details_url":"https://github.com/R/actions/runs/555/job/1"}]}';;
    *comments*) echo "$PEND_NOW";;
  esac
  return 0
}
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
grep -q "POST repos/R/actions/runs/555/rerun-failed-jobs" "$swp/log" && ok "sweep_repo: the pending re-run goes by the check runs of the tick, not by a second read" || bad "second read: $(cat "$swp/log")"
# the CI ended long ago and the pending marker is still there after the tick (here the stub never settles it): one diagnostic comment, none when it exists or the CI ended just now
! grep -q "rerun-stuck" "$swp/log" && ok "sweep_repo: a re-run that the tick started leaves no diagnostic comment" || bad "stuck after a started re-run: $(cat "$swp/log")"
gh() { echo "$*" >> "$swp/log"; case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"other-app"},"status":"completed","conclusion":"failure","completed_at":"2026-12-22T01:25:00Z","details_url":"https://example.com/x"}]}';;
    *comments*) echo "$PEND_NOW";; esac; return 0; }
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
grep -q "rerun-stuck $S" "$swp/log" && ok "sweep_repo: a pending marker still open 10 min after the CI ended (nothing the tick could re-run) leaves a diagnostic comment" || bad "stuck comment missing: $(cat "$swp/log")"
PEND_STUCK="$(jq -c --arg s "$S" '. + [{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-22T02:00:00Z","body":("<!-- factory-diag:rerun-stuck " + $s + " -->")}]' <<<"$PEND_NOW")"
gh() { echo "$*" >> "$swp/log"; case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","completed_at":"2026-12-22T01:25:00Z","details_url":"https://github.com/R/actions/runs/555/job/1"}]}';;
    *comments*) echo "$PEND_STUCK";; esac; return 0; }
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
! grep -q "pr comment .*rerun-stuck" "$swp/log" && ok "sweep_repo: the diagnostic comment is posted once per commit" || bad "stuck twice: $(cat "$swp/log")"
# green CI (nothing failed any more): no diagnostic although the marker stays
gh() { echo "$*" >> "$swp/log"; case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"success","completed_at":"2026-12-22T01:25:00Z","details_url":"https://github.com/R/actions/runs/555/job/1"}]}';;
    *comments*) echo "$PEND_NOW";; esac; return 0; }
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
! grep -q "rerun-stuck" "$swp/log" && ok "sweep_repo: a green CI with a leftover pending marker gets no diagnostic comment" || bad "stuck on green: $(cat "$swp/log")"
NOWC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
gh() { echo "$*" >> "$swp/log"; case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9079,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-1-x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","completed_at":"'$NOWC'","details_url":"https://github.com/R/actions/runs/555/job/1"}]}';;
    *comments*) echo "$PEND_NOW";; esac; return 0; }
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
! grep -q "rerun-stuck" "$swp/log" && ok "sweep_repo: no diagnostic comment while the CI ended less than 10 min ago" || bad "stuck too early: $(cat "$swp/log")"
# a dependency PR whose check still runs (red_since empty) and a pending older than 2 h: the person is asked
gh() {
  echo "$*" >> "$swp/log"
  case "$*" in
    *"/pulls?state=open"*) echo '[{"number":9100,"user":{"login":"renovate[bot]"},"head":{"ref":"renovate/x","sha":"'$S'","repo":{"full_name":"R"}},"base":{"ref":"develop"}}]';;
    *check-runs*) echo '{"check_runs":[{"app":{"slug":"github-actions"},"status":"in_progress","conclusion":null,"completed_at":null}]}';;
    *comments*) echo '[{"user":{"login":"klaudiuszai[bot]"},"created_at":"2020-01-01T00:00:00Z","body":"<!-- factory:ci-rerun-pending '$S' -->"}]';;
  esac
  return 0
}
: > "$swp/log"; sweep_repo R >/dev/null 2>&1
grep -q "factory:ci-rerun-expired $S" "$swp/log" && ok "sweep_repo: a dependency PR with a running CI still gets the 2 h limit" || bad "sweep_repo dependency pending: $(cat "$swp/log")"
unset -f gh; unset MARKER_RETRY_SLEEP; rm -rf "$swp"

# the real PR filter: factory branches (issue-*, bot author) are swept, issue-* of a person is not
prs='[{"number":1,"user":{"login":"klaudiuszai[bot]"},"head":{"ref":"issue-5-x","repo":{"full_name":"R"}}},{"number":2,"user":{"login":"person"},"head":{"ref":"issue-6-x","repo":{"full_name":"R"}}},{"number":3,"user":{"login":"renovate[bot]"},"head":{"ref":"renovate/a","repo":{"full_name":"R"}}}]'
[ "$(filter_prs R <<<"$prs" | jq -c '[.[].n]')" = "[1,3]" ] && ok "swept: factory issue-* and renovate; a person's issue-* is not" || bad "pr filter"

# refresh_stale_branch: the base moved after the red -> update-branch (expected_head_sha), otherwise nothing
sw="$(mktemp -d)"; mkdir -p "$sw/bin"; : > "$sw/puts"
cat > "$sw/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"-X PUT"*update-branch*) echo "$*" >> "$PUTS" ;;
  *commits/develop*) echo "$BASE_DATE" ;;
esac
STUB
chmod +x "$sw/bin/gh"
PATH="$sw/bin:$PATH" PUTS="$sw/puts" BASE_DATE=2026-12-21T09:30:00Z refresh_stale_branch o/r 7 abc develop 2026-12-21T09:00:00Z && grep -q 'pulls/7/update-branch.*expected_head_sha=abc' "$sw/puts" && ok "base newer than the red: branch updated" || bad "refresh newer"
: > "$sw/puts"
PATH="$sw/bin:$PATH" PUTS="$sw/puts" BASE_DATE=2026-12-21T08:00:00Z refresh_stale_branch o/r 7 abc develop 2026-12-21T09:00:00Z && bad "old base must not update" || { [ ! -s "$sw/puts" ] && ok "base older than the red: no update"; }
# the failed check time, not the newest check: a slow passing check that ends after the base moved must not hide a stale branch
[ "$(last_failed_at "$(cr '[{"conclusion":"failure","completed_at":"2026-12-21T09:00:00Z"},{"conclusion":"success","completed_at":"2026-12-21T09:40:00Z"}]')")" = 2026-12-21T09:00:00Z ] && ok "last_failed_at ignores passing checks" || bad "last_failed_at"
[ -z "$(last_failed_at "$(cr '[{"conclusion":"success","completed_at":"2026-12-21T09:40:00Z"}]')")" ] && ok "last_failed_at: green is empty" || bad "last_failed_at green"
PATH="$sw/bin:$PATH" BASE_DATE=2026-12-21T09:30:00Z refresh_stale_branch_dry o/r develop 2026-12-21T09:00:00Z && ok "dry check: base newer" || bad "dry newer"
PATH="$sw/bin:$PATH" BASE_DATE=2026-12-21T08:00:00Z refresh_stale_branch_dry o/r develop 2026-12-21T09:00:00Z && bad "dry check: base older must not match" || ok "dry check: base older"
rm -rf "$sw"

# sweep_repo wiring: a stale base updates the branch and queues no fix run; switch-off, a refused update and a refresh comment (never an answer) queue it
sw="$(mktemp -d)"; export SW="$sw"
REPO=o/r; BASEDATE=2026-12-21T09:30:00Z
gh() {
  local a="$*"
  case "$a" in
    *"-X PUT"*update-branch*) echo "$a" >> "$SW/puts"; return "${PUT_RC:-0}" ;;
    "pr comment"*) echo "$a" >> "$SW/comments-posted"; return 0 ;;
    *"--paginate"*"/pulls?"*) echo '[{"number":7,"head":{"sha":"abc","ref":"'"${PR_BRANCH:-issue-7-x}"'","repo":{"full_name":"o/r"}},"base":{"ref":"develop"},"user":{"login":"'"${PR_AUTHOR:-klaudiuszai[bot]}"'"}}]' ;;
    *"--paginate"*check-runs*) echo '{"check_runs":[{"status":"completed","conclusion":"failure","completed_at":"2026-12-21T09:00:00Z"}]}' ;;
    *"--paginate"*"/comments"*) echo "${COMMENTS:-[]}" ;;
    *commits/develop*) echo "$BASEDATE" ;;
    *"actions/runs?head_sha="*) [ -z "${RUN_JSON:-}" ] || echo "$RUN_JSON" ;;
  esac
}
kubectl_get_template() { echo '{}'; }
render_template() { echo '{"metadata":{"name":"x"}}'; }
start_run() { echo started >> "$SW/runs"; return 0; }
run_sweep() { : > "$SW/puts"; : > "$SW/runs"; : > "$SW/comments-posted"; ( sweep_repo o/r ) >/dev/null 2>&1; }
SWEEP_BOT='klaudiuszai[bot]'; FACTORY_MIN_AGE_MINUTES=3; MAX_START=3; DRY_RUN=false
PUT_RC=0 COMMENTS='[]' run_sweep
[ -s "$sw/puts" ] && grep -q 'pulls/7/update-branch.*expected_head_sha=abc' "$sw/puts" && [ ! -s "$sw/runs" ] && ok "sweep_repo: stale base updates the branch, no fix run queued" || bad "sweep wiring: puts=$(cat "$sw/puts") runs=$(cat "$sw/runs")"
# a re-run finishes late but reuses the merge commit of the first run (mm#9081): failed check 10:00 (re-run), base moved 09:30, first run created 08:00 -> update; unknown -> fix run
sed_checks_late='{"check_runs":[{"status":"completed","conclusion":"failure","completed_at":"2026-12-21T10:00:00Z"}]}'
gh_orig="$(declare -f gh)"
gh() { case "$*" in *"--paginate"*check-runs*) echo "$sed_checks_late" ;; *) eval "gh_o() ${gh_orig#gh ()}"; gh_o "$@" ;; esac; }
RUN_JSON='{"workflow_runs":[{"conclusion":"failure","created_at":"2026-12-21T09:20:00Z"},{"conclusion":"success","created_at":"2026-12-21T07:00:00Z"},{"conclusion":"failure","created_at":"2026-12-21T08:00:00Z"}]}' PUT_RC=0 COMMENTS='[]' run_sweep
[ -s "$sw/puts" ] && [ ! -s "$sw/runs" ] && ok "sweep_repo: re-run finished after the base moved, but the first run predates it: branch updated" || bad "re-run base: puts=$(cat "$sw/puts") runs=$(cat "$sw/runs")"
RUN_JSON= PUT_RC=0 COMMENTS='[]' run_sweep
[ ! -s "$sw/puts" ] && [ -s "$sw/runs" ] && ok "sweep_repo: first run time unknown, late check: no refresh (fix run)" || bad "re-run unknown: puts=$(cat "$sw/puts")"
# base (09:30) is OLDER than the first failed run (10:00): the merge commit already contains it, no update, the fix run is queued
RUN_JSON='{"workflow_runs":[{"conclusion":"failure","created_at":"2026-12-21T10:00:00Z"}]}' PUT_RC=0 COMMENTS='[]' run_sweep
[ ! -s "$sw/puts" ] && [ -s "$sw/runs" ] && ok "sweep_repo: base older than the first failed run: no update" || bad "negative: puts=$(cat "$sw/puts")"
# selection: the oldest FAILED run wins (a success and a later failure are ignored), also across pages
[ "$(gh() { echo '{"workflow_runs":[{"conclusion":"failure","created_at":"2026-12-21T09:20:00Z"},{"conclusion":"success","created_at":"2026-12-21T07:00:00Z"}]}'; echo '{"workflow_runs":[{"conclusion":"timed_out","created_at":"2026-12-21T08:00:00Z"}]}'; }; first_failed_run_created o/r abc)" = 2026-12-21T08:00:00Z ] && ok "first_failed_run_created: oldest failed run across pages, successes ignored" || bad "selection"
[ -z "$(gh() { echo '{"workflow_runs":[{"conclusion":"success","created_at":"2026-12-21T07:00:00Z"}]}'; }; first_failed_run_created o/r abc)" ] && ok "first_failed_run_created: no failed run is empty" || bad "selection empty"
eval "$gh_orig"
REFRESH_STALE=false PUT_RC=0 COMMENTS='[]' run_sweep
[ ! -s "$sw/puts" ] && [ -s "$sw/runs" ] && ok "sweep_repo: REFRESH_STALE=false queues the fix run" || bad "sweep switch-off"
PUT_RC=1 COMMENTS='[]' run_sweep
[ -s "$sw/puts" ] && [ -s "$sw/runs" ] && ok "sweep_repo: a refused update falls back to the fix run" || bad "sweep fallback"
# a refresh comment of the bot after the red is not an answer: the sweep asks again (the head did not move). Factory PR (issue-*, marker ci-) and dependency PR
# (renovate/*, no marker: any bot comment counts), so the exclusion itself is what keeps factory_spoke false
NEW='<!-- factory:ci-refresh abc -->\n<!-- factory:ci-fix -->'
OLD=':information_source: **No changes, reason: the base branch moved after the red CI of `abc`.** The branch was updated with the base through GitHub and CI runs again on the new commit.'
ORD='<!-- factory:ci-fix -->'
for kind in factory dependency; do
  if [ "$kind" = factory ]; then export PR_BRANCH=issue-7-x PR_AUTHOR='klaudiuszai[bot]'; else export PR_BRANCH=renovate/x PR_AUTHOR='renovate[bot]'; fi
  for c in "$NEW" "$OLD"; do
    PUT_RC=1 COMMENTS="[{\"user\":{\"login\":\"klaudiuszai[bot]\"},\"created_at\":\"2026-12-21T09:20:00Z\",\"body\":\"${c//$'\n'/\\n}\"}]" run_sweep
    [ -s "$sw/puts" ] && [ -s "$sw/runs" ] && ok "sweep_repo ($kind PR): a refresh comment does not count as the factory's answer" || bad "$kind: refresh comment is an answer: $c"
  done
  PUT_RC=1 COMMENTS="[{\"user\":{\"login\":\"klaudiuszai[bot]\"},\"created_at\":\"2026-12-21T09:20:00Z\",\"body\":\"$ORD\"}]" run_sweep
  [ ! -s "$sw/runs" ] && ok "sweep_repo ($kind PR): an ordinary ci-fix comment still counts as an answer" || bad "$kind: ordinary comment must answer"
done
# the CI fix waits for a red base branch (comment ci-base-wait of this commit, mm#9289): no fix run, the branch is updated once the base moved after the comment,
# and once the wait is older than BASE_WAIT_HOURS the fix run is queued again (it asks a person), once
export PR_BRANCH=issue-7-x PR_AUTHOR='klaudiuszai[bot]'
bw() { printf '[{"user":{"login":"klaudiuszai[bot]"},"created_at":"%s","body":"<!-- factory:ci-base-wait %s -->\\nwaiting"}]' "$1" "${2:-abc}"; }
PUT_RC=0 COMMENTS="$(bw 2026-12-21T09:20:00Z)" BASE_WAIT_HOURS=100000 run_sweep
[ -s "$sw/puts" ] && [ ! -s "$sw/runs" ] && ok "base wait: the base moved after the comment, branch updated, no fix run" || bad "base wait refresh: puts=$(cat "$sw/puts") runs=$(cat "$sw/runs")"
BASEDATE=2026-12-21T09:10:00Z PUT_RC=0 COMMENTS="$(bw 2026-12-21T09:20:00Z)" BASE_WAIT_HOURS=100000 run_sweep
[ ! -s "$sw/puts" ] && [ ! -s "$sw/runs" ] && ok "base wait: the base has not moved, nothing happens" || bad "base wait idle"
BASEDATE=2026-12-21T09:30:00Z PUT_RC=0 COMMENTS="$(bw 2026-12-21T09:20:00Z)" BASE_WAIT_HOURS=1 run_sweep
[ ! -s "$sw/puts" ] && [ -s "$sw/runs" ] && grep -q 'ci-base-wait-over abc' "$sw/comments-posted" && ok "base wait over: the fix run is queued once and marked" || bad "base wait over: puts=$(cat "$sw/puts") runs=$(cat "$sw/runs") posted=$(cat "$sw/comments-posted")"
OVER="$(jq -c '. + [{"user":{"login":"klaudiuszai[bot]"},"created_at":"2026-12-21T09:30:00Z","body":"<!-- factory:ci-base-wait-over abc -->"}]' <<<"$(bw 2026-12-21T09:20:00Z)")"
PUT_RC=0 COMMENTS="$OVER" BASE_WAIT_HOURS=1 run_sweep
[ ! -s "$sw/puts" ] && [ ! -s "$sw/runs" ] && ok "base wait over: not queued twice" || bad "base wait over twice"
# a wait-over marker of a person does not suppress the escalation; MAX_START bounds the expiry runs
FAKE="$(jq -c '. + [{"user":{"login":"somebody"},"created_at":"2026-12-21T09:30:00Z","body":"<!-- factory:ci-base-wait-over abc -->"}]' <<<"$(bw 2026-12-21T09:20:00Z)")"
PUT_RC=0 COMMENTS="$FAKE" BASE_WAIT_HOURS=1 run_sweep
[ -s "$sw/runs" ] && ok "base wait over: a wait-over marker of a person is ignored" || bad "fake wait-over marker suppressed the escalation"
MAX_START=0 PUT_RC=0 COMMENTS="$(bw 2026-12-21T09:20:00Z)" BASE_WAIT_HOURS=1 run_sweep
[ ! -s "$sw/runs" ] && ok "base wait over: MAX_START applies to the expiry runs" || bad "MAX_START ignored by the expiry run"
unset PR_BRANCH PR_AUTHOR
unset -f gh kubectl_get_template render_template start_run
rm -rf "$sw"

# ---- stall detector (observe): the layout of mm#9235 and the other waiting states ----
export STALL_OUT; STALL_OUT="$(mktemp)"; SWEEP_BOT='klaudiuszai[bot]'; STALL_DETECT=observe; STALL_GRACE_MIN=10; MIN_AGE_MINUTES=30; FACTORY_MIN_AGE_MINUTES=3; STALL_REVIEW_MIN=20
unset -f gh
S9=c21f472000000000000000000000000000000000
ep() { date -u -d "$1" +%s; }
dpr="$(jq -cn --arg s $S9 '{n:9235,sha:$s,branch:"renovate/x",base:"develop",author:"renovate[bot]",labels:[],draft:false}')"
# the CI of attempt 1 ended 12:17:59 with one failure and one cancelled check; the pending comment was posted 12:14
pend="[{\"user\":{\"login\":\"klaudiuszai[bot]\"},\"created_at\":\"2026-12-22T12:14:00Z\",\"body\":\"<!-- factory:ci-rerun-pending $S9 -->\"}]"
ended='{"check_runs":[{"status":"completed","conclusion":"failure","completed_at":"2026-12-22T12:17:00Z"},{"status":"completed","conclusion":"cancelled","completed_at":"2026-12-22T12:17:59Z"}]}'
: > "$STALL_OUT"; out="$(stall_pr R "$dpr" "$ended" "$pend" "$(ep 2026-12-22T12:48:00Z)")"
grep -q '^factory.stall .*"state":"rerun-pending-ci-ended".*"n":9235' <<<"$out" && ok "stall: mm#9235 (pending, CI ended 12:17:59, no re-run at 12:48) is reported" || bad "stall 9235: $out"
[ "$(jq -r '.age_min' <<<"${out#factory.stall }")" = 30 ] && ok "stall: age counted from the end of the CI (30 min)" || bad "stall age: $out"
: > "$STALL_OUT"; out="$(stall_pr R "$dpr" "$ended" "$pend" "$(ep 2026-12-22T12:25:00Z)")"
[ -z "$out" ] && ok "stall: 7 min after the end of the CI is within the grace" || bad "stall grace: $out"
only_cancel='{"check_runs":[{"status":"completed","conclusion":"cancelled","completed_at":"2026-12-22T12:17:59Z"}]}'
out="$(stall_pr R "$dpr" "$only_cancel" "$pend" "$(ep 2026-12-22T12:48:00Z)")"
grep -q 'rerun-pending-ci-ended' <<<"$out" && ok "stall: a CI that settled only as cancelled is reported (the sweep skipped it before asf#806)" || bad "stall cancelled: $out"
settled="$(jq -c ". + [{\"user\":{\"login\":\"klaudiuszai[bot]\"},\"created_at\":\"2026-12-22T12:30:00Z\",\"body\":\"<!-- factory:ci-rerun $S9 -->\"}]" <<<"$pend")"
out="$(stall_pr R "$dpr" "$ended" "$settled" "$(ep 2026-12-22T12:48:00Z)")"; [ -z "$out" ] && ok "stall: re-run marker present: not a stall" || bad "stall settled: $out"
green_ended='{"check_runs":[{"status":"completed","conclusion":"success","completed_at":"2026-12-22T12:17:59Z"}]}'
out="$(stall_pr R "$dpr" "$green_ended" "$pend" "$(ep 2026-12-22T12:48:00Z)")"; [ -z "$out" ] && ok "stall: pending but green (re-run by hand): not a stall" || bad "stall green: $out"
dpr_h="$(jq -c '.labels=["ai:needs-human"]' <<<"$dpr")"
out="$(stall_pr R "$dpr_h" "$ended" "$pend" "$(ep 2026-12-22T12:48:00Z)")"; [ -z "$out" ] && ok "stall: ai:needs-human = a person's queue, not a stall" || bad "stall needs-human: $out"
running='{"check_runs":[{"status":"in_progress","conclusion":null,"completed_at":null}]}'
out="$(stall_pr R "$dpr" "$running" "$pend" "$(ep 2026-12-22T14:20:00Z)")"; [ -z "$out" ] && ok "stall: CI still running at 2 h 6 min: the sweep's own limit comes first" || bad "stall running: $out"
out="$(stall_pr R "$dpr" "$running" "$pend" "$(ep 2026-12-22T14:30:00Z)")"; grep -q 'rerun-pending-expired' <<<"$out" && ok "stall: CI running past the limit + grace and nobody asked: reported" || bad "stall expired: $out"
STALL_DETECT=off; out="$(stall_pr R "$dpr" "$ended" "$pend" "$(ep 2026-12-22T12:48:00Z)")"; [ -z "$out" ] && ok "stall: STALL_DETECT=off reports nothing" || bad "stall off"; STALL_DETECT=observe
# red CI without a factory answer
red='{"check_runs":[{"status":"completed","conclusion":"failure","completed_at":"2026-12-22T10:00:00Z"}]}'
out="$(stall_pr R "$dpr" "$red" '[]' "$(ep 2026-12-22T10:35:00Z)")"; [ -z "$out" ] && ok "stall: red 35 min, dependency PR (term 30 + 10): not yet" || bad "stall red early: $out"
out="$(stall_pr R "$dpr" "$red" '[]' "$(ep 2026-12-22T10:45:00Z)")"; grep -q 'red-unanswered' <<<"$out" && ok "stall: red 45 min without an answer: reported" || bad "stall red: $out"
out="$(stall_pr R "$dpr" "$red" "[{\"user\":{\"login\":\"klaudiuszai[bot]\"},\"created_at\":\"2026-12-22T10:20:00Z\",\"body\":\"x\"}]" "$(ep 2026-12-22T10:45:00Z)")"; [ -z "$out" ] && ok "stall: red but the factory answered: not a stall" || bad "stall red answered: $out"
fpr="$(jq -cn '{n:70,sha:"abc",branch:"issue-7-x",base:"develop",author:"klaudiuszai[bot]",labels:[],draft:false}')"
out="$(stall_pr R "$fpr" "$red" '[]' "$(ep 2026-12-22T10:14:00Z)")"; grep -q 'red-unanswered' <<<"$out" && ok "stall: factory PR red 14 min (term 3 + 10): reported" || bad "stall factory red: $out"
red_gate='{"check_runs":[{"name":"CI / Backend","status":"completed","conclusion":"failure","completed_at":"2026-12-22T10:00:00Z"}]}'
out="$(CI_CONFIG_DIR="$dgcfg" stall_pr R "$(jq -c '.draft=true' <<<"$fpr")" "$red_gate" '[]' "$(ep 2026-12-22T10:14:00Z)")"; [ -z "$out" ] && ok "stall: a draft red only by its draft gates is not a stall" || bad "stall draft gates: $out"
out="$(CI_CONFIG_DIR="$dgcfg" stall_pr R "$(jq -c '.draft=true' <<<"$fpr")" "$red" '[]' "$(ep 2026-12-22T10:14:00Z)")"; grep -q 'red-unanswered' <<<"$out" && ok "stall: a draft with another red check is still reported" || bad "stall draft real: $out"
# green factory PR without a review
green='{"check_runs":[{"status":"completed","conclusion":"success","completed_at":"2026-12-22T10:00:00Z"}]}'
gh() { case "$*" in *"/reviews"*) echo "${REVIEWS:-[]}" ;; esac; }
REVIEWS='[]' out="$(stall_pr R "$fpr" "$green" '[]' "$(ep 2026-12-22T10:25:00Z)")"; [ -z "$out" ] && ok "stall: green 25 min (term 20 + 10): not yet" || bad "stall green early: $out"
REVIEWS='[]' out="$(stall_pr R "$fpr" "$green" '[]' "$(ep 2026-12-22T10:35:00Z)")"; grep -q 'green-no-review' <<<"$out" && ok "stall: green 35 min, no review: reported" || bad "stall green no review: $out"
REVIEWS='[{"commit_id":"abc"}]' out="$(stall_pr R "$fpr" "$green" '[]' "$(ep 2026-12-22T10:35:00Z)")"; [ -z "$out" ] && ok "stall: a review of this commit: not a stall" || bad "stall reviewed: $out"
dr="$(jq -c '.draft=true' <<<"$fpr")"; REVIEWS='[]' out="$(stall_pr R "$dr" "$green" '[]' "$(ep 2026-12-22T10:35:00Z)")"; [ -z "$out" ] && ok "stall: a draft is not waiting for a review" || bad "stall draft: $out"
unset -f gh
# stall_runs: a resume past its not-before that still waits, and ai:working with no unfinished run (also via the factory PR of the issue)
sd="$(mktemp -d)"; echo tok > "$sd/token"; export SA_DIR="$sd"; STALL_OUT="$sd/out"; : > "$STALL_OUT"
mkrun() { jq -cn --arg n "$1" --argjson num "$2" --arg st "$3" --arg done "$4" --arg nb "$5" \
  '{metadata:{name:$n,creationTimestamp:"2026-12-22T09:00:00Z",annotations:(if $nb=="" then {} else {"ai-factory/not-before":$nb} end)},spec:({params:[{name:"repo-full-name",value:"R"},{name:"issue",value:($num|tostring)}]} + (if $st=="pending" then {status:"PipelineRunPending"} else {} end)),status:(if $done=="" then {} else {completionTime:$done} end)}'; }
echo "{\"items\":[$(mkrun a 17 pending "" 2026-12-22T10:00:00Z),$(mkrun b 12 run "" ""),$(mkrun c 13 run 2026-12-22T09:30:00Z ""),$(mkrun d 80 run "" "")]}" > "$sd/runs.json"
curl_bearer() { local o=; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; shift; done; cp "$sd/runs.json" "$o"; echo 200; }
gh() { case "$*" in *labels=ai:needs-human*) echo '[{"number":11}]'; return ;; esac; echo '[{"number":11,"updated_at":"2026-12-22T09:00:00Z"},{"number":12,"updated_at":"2026-12-22T09:00:00Z"},{"number":13,"updated_at":"2026-12-22T09:00:00Z"},{"number":14,"updated_at":"2026-12-22T09:00:00Z"},{"number":15,"updated_at":"2026-12-22T11:55:00Z"},{"number":80,"updated_at":"2026-12-22T09:00:00Z"},{"number":19,"updated_at":"2026-12-22T11:40:00Z"},{"number":16,"updated_at":"2026-12-22T09:00:00Z","labels":[{"name":"ai:working"},{"name":"ai:needs-human"}]}]'; }
sprs='[{"n":80,"branch":"issue-14-fix"}]'
out="$(stall_runs R "$sprs" "$(ep 2026-12-22T12:00:00Z)")"
grep -q '"state":"pending-past-not-before".*"n":17' <<<"$out" && ok "stall: a run Pending 2 h after its not-before is reported" || bad "stall not-before: $out"
grep -q '"state":"working-no-run".*"n":13' <<<"$out" && ok "stall: ai:working, the only run finished 2 h 30 min ago: reported" || bad "stall working: $out"
! grep -q '"n":12,' <<<"$out" && ok "stall: ai:working with an unfinished run: not a stall" || bad "stall 12"
! grep -q '"n":14,' <<<"$out" && ok "stall: an issue whose factory PR (issue-14-*) has a run: not a stall" || bad "stall 14"
! grep -q '"n":80,' <<<"$out" && ok "stall: a PR item resolves to the run of its issue (issue-14-*)" || bad "stall 80"
! grep -q '"n":11,' <<<"$out" && ok "stall: ai:needs-human item with a late Pending run: not a stall" || bad "stall 11 human"
! grep -q '"n":16,' <<<"$out" && ok "stall: ai:working + ai:needs-human = a person's queue, not a stall" || bad "stall 16"
grep -q '"state":"working-no-run".*"n":19' <<<"$out" && ok "stall: ai:working with no run at all: grace only (20 min), not the 30 min hold" || bad "stall 19: $out"
! grep -q '"n":15,' <<<"$out" && ok "stall: ai:working touched 5 min ago, no run yet: inside the grace" || bad "stall 15"
# pagination: the continue token is URL-encoded and the run of the second page is seen
echo "{\"metadata\":{\"continue\":\"a+b/c=d\"},\"items\":[]}" > "$sd/p1.json"
echo "{\"items\":[$(mkrun p2 18 pending "" 2026-12-22T10:00:00Z)]}" > "$sd/p2.json"
curl_bearer() { local o= u=; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; case "$1" in https://*) u="$1" ;; esac; shift; done
  echo "$u" >> "$sd/urls"; case "$u" in *continue=*) cp "$sd/p2.json" "$o" ;; *) cp "$sd/p1.json" "$o" ;; esac; echo 200; }
gh() { case "$*" in *labels=ai:needs-human*) echo '[]' ;; *) echo '[]' ;; esac; }
: > "$sd/urls"; out="$(stall_runs R '[]' "$(ep 2026-12-22T12:00:00Z)")"
grep -q 'continue=a%2Bb%2Fc%3Dd' "$sd/urls" && grep -q '"n":18' <<<"$out" && ok "stall: the continue token is URL-encoded and the second page is read" || bad "stall pagination: $(cat "$sd/urls") $out"
unset -f curl_bearer gh; unset SA_DIR; rm -rf "$sd"; STALL_OUT="$(mktemp)"

# allowlisted cancelled check counts as green; a plain cancelled one does not
gc='{"check_runs":[{"name":"Task-ID Collision Guard","status":"completed","conclusion":"cancelled","completed_at":"2026-12-22T10:00:00Z"},{"name":"tests","status":"completed","conclusion":"success","completed_at":"2026-12-22T10:01:00Z"}]}'
[ -n "$(checks_green "$gc" '^Task-ID Collision Guard$')" ] && [ -z "$(checks_green "$gc" '')" ] && ok "stall: an allowlisted cancelled check is green for green-no-review, others are not" || bad "checks_green cancel-ok"
# unreadable ai:needs-human queue: the run states are skipped (not "queue empty")
sd2="$(mktemp -d)"; echo tok > "$sd2/token"; export SA_DIR="$sd2"; STALL_OUT="$sd2/out"; : > "$STALL_OUT"
qrun="$(mkrun q 33 pending "" 2026-12-22T08:00:00Z | jq -c '.metadata.labels = {"ai-factory/failure-class": "quota"}')"
rrun="$(mkrun r 34 pending "" 2026-12-22T08:00:00Z | jq -c '.metadata.labels = {"ai-factory/failure-class": "rate-limit"}')"
echo "{\"items\":[$qrun,$rrun,$(mkrun h1 31 pending "" 2026-12-22T08:00:00Z),$(mkrun h2 32 pending "" 2026-12-22T08:00:00Z),$(mkrun h3 32 run "" "")]}" > "$sd2/runs.json"
curl_bearer() { local o=; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; shift; done; cp "$sd2/runs.json" "$o"; echo 200; }
gh() { case "$*" in *labels=ai:needs-human*) return 1 ;; *) echo '[]' ;; esac; }
out="$(stall_runs R '[]' "$(ep 2026-12-22T12:00:00Z)" 2>/dev/null)"
[ -z "$out" ] && ok "stall: needs-human queue unreadable: no run state is reported" || bad "stall unreadable queue: $out"
gh() { echo '[]'; }
out="$(stall_runs R '[]' "$(ep 2026-12-22T12:00:00Z)")"
grep -q '"n":31' <<<"$out" && ok "stall: Pending 4 h after not-before, nothing running for the task: reported" || bad "stall 31: $out"
! grep -q '"n":34' <<<"$out" && ok "stall: a rate-limit resume waits for its engine too: not a stall" || bad "stall 34: $out"
! grep -q '"n":33' <<<"$out" && ok "stall: a quota resume waits for the engine reset by design: not a stall" || bad "stall 33: $out"
! grep -q '"n":32' <<<"$out" && ok "stall: Pending run whose task has a started run: held by the dispatcher, not a stall" || bad "stall 32: $out"
out="$(stall_runs R '[]' "$(ep 2026-12-22T08:50:00Z)")"
[ -z "$out" ] && ok "stall: Pending 50 min after not-before is within the engine-wait term (STALL_PENDING_MIN)" || bad "stall 31 early: $out"
out="$(stall_runs R '[]' "$(ep 2026-12-22T09:05:00Z)")"
[ -z "$out" ] && ok "stall: Pending 65 min after not-before: still within term plus grace (70 min)" || bad "stall 31 grace: $out"
out="$(stall_runs R '[]' "$(ep 2026-12-22T09:15:00Z)")"
grep -q '"n":31' <<<"$out" && ok "stall: Pending 75 min after not-before: reported" || bad "stall 31 late: $out"
unset -f curl_bearer gh; unset SA_DIR; rm -rf "$sd2"; STALL_OUT="$(mktemp)"
# stall_pr: an allowlisted cancelled check does not hide an unreviewed green factory PR
cr_ok="$(mktemp -d)"; echo '^Task-ID Collision Guard$' > "$cr_ok/ci-cancel-ok--r.txt"
gh() { case "$*" in *"/reviews"*) echo '[]' ;; esac; }
gcc='{"check_runs":[{"name":"Task-ID Collision Guard","status":"completed","conclusion":"cancelled","completed_at":"2026-12-22T10:00:00Z"},{"name":"tests","status":"completed","conclusion":"success","completed_at":"2026-12-22T10:01:00Z"}]}'
out="$(CI_CONFIG_DIR="$cr_ok" stall_pr r "$fpr" "$gcc" '[]' "$(ep 2026-12-22T10:35:00Z)")"
grep -q 'green-no-review' <<<"$out" && ok "stall_pr: green except an allowlisted cancelled check: green-no-review reported" || bad "stall_pr cancel-ok: $out"
out="$(stall_pr r "$fpr" "$gcc" '[]' "$(ep 2026-12-22T10:35:00Z)")"
[ -z "$out" ] && ok "stall_pr: the same without the allowlist: a cancelled check is not green" || bad "stall_pr no allowlist: $out"
unset -f gh; rm -rf "$cr_ok"
# the heartbeat: one line, one counter per state
: > "$STALL_OUT"; stall_emit red-unanswered R 1 abc 2026-12-22T10:00:00Z "$(ep 2026-12-22T10:45:00Z)" d >/dev/null; stall_emit red-unanswered R 2 abc 2026-12-22T10:00:00Z "$(ep 2026-12-22T10:45:00Z)" d >/dev/null
tick="$(stall_tick)"
[ "$(jq -r .run_states <<<"${tick#factory.stall.tick }")" = on ] && ok "stall: the heartbeat says whether the run states were scanned (run_states)" || bad "stall tick run_states: $tick"
[ "$(jq -r '.counts["red-unanswered"]' <<<"${tick#factory.stall.tick }")" = 2 ] && [ "$(jq -r '.counts["working-no-run"]' <<<"${tick#factory.stall.tick }")" = 0 ] && ok "stall: tick line counts every state (0 included)" || bad "stall tick: $tick"

# gh_to: a real gh binary runs under timeout 60 (a fake timeout in PATH records the limit); a timed-out call (exit 124) fails the call, which the callers treat as "skip"
gt="$(mktemp -d)"
printf '#!/bin/sh\necho "$@" > "%s/timeout.args"\nexit 124\n' "$gt" > "$gt/timeout"
printf '#!/bin/sh\necho real-gh\n' > "$gt/gh"; chmod +x "$gt/timeout" "$gt/gh"
( unset -f gh; PATH="$gt:$PATH"; gh_to api repos/x/y >/dev/null; echo $? > "$gt/rc" )
[ "$(cat "$gt/rc")" = 124 ] && grep -q '^60 gh api repos/x/y' "$gt/timeout.args" && ok "gh_to: real gh runs under timeout 60 and a timeout fails the call" || bad "gh_to: $(cat "$gt/timeout.args" 2>&1) rc=$(cat "$gt/rc")"
# every Kubernetes call goes through curl_bearer, which bounds it (connect 10 s, total 30 s)
printf '#!/bin/sh\necho "$@" > "%s/curl.args"\n' "$gt" > "$gt/curl"; chmod +x "$gt/curl"
( unset -f curl_bearer; . "$repo_root/agents/ci-sweep/ci-sweep.sh" >/dev/null 2>&1; PATH="$gt:$PATH"; curl_bearer tok -s http://x >/dev/null )
grep -q -- '--connect-timeout 10 --max-time 30' "$gt/curl.args" 2>/dev/null && ok "curl_bearer: Kubernetes calls are bounded" || bad "curl_bearer bound: $(cat "$gt/curl.args" 2>&1)"
rm -rf "$gt"

# without the pipelineruns read permission the run states are off by default: no kube call, no output
offd="$(mktemp -d)"; echo tok > "$offd/token"; : > "$offd/ca.crt"
# fresh source with STALL_RUN_STATES unset: the default is off; the sentinel curl_bearer proves whether a kube call is made (a readable SA token is present, so only the gate can stop it)
offrun() { ( unset STALL_RUN_STATES; [ -n "$1" ] && STALL_RUN_STATES="$1"; source "$repo_root/agents/ci-sweep/ci-sweep.sh"; curl_bearer() { echo called > "$offd/called"; echo 404; }; gh() { echo '[]'; }; SA_DIR="$offd"; stall_runs R '[]' "$(ep 2026-12-22T12:00:00Z)" >/dev/null 2>&1 ); }
rm -f "$offd/called"; offrun ""; [ ! -e "$offd/called" ] && ok "stall: STALL_RUN_STATES defaults to off: no kube call" || bad "stall run states default"
rm -f "$offd/called"; offrun on; [ -e "$offd/called" ] && ok "stall: STALL_RUN_STATES=on makes the kube call (control of the gate test)" || bad "stall run states on"

# stall_issue: one issue with numbers and state only (no detail, no title, no repository name); rewritten only when the list changed
STALL_COMPLETE=true; si="$(mktemp -d)"; STALL_OUT="$si/out"; : > "$STALL_OUT"; SWEEP_REPOS="Owner/private-repo"; STALL_ISSUE_REPO="Owner/public"
stall_emit red-unanswered Owner/private-repo 77 abc 2026-12-22T10:00:00Z "$(ep 2026-12-22T10:45:00Z)" "SECRET TITLE detail" >/dev/null
gh() { echo "$*" >> "$si/calls"; case "$*" in *"--jq .body"*) cat "$si/body" 2>/dev/null ;; *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; *"--paginate"*) [ -n "$si_num" ] && echo "[{\"number\":$si_num,\"title\":\"Factory stalls\",\"user\":{\"login\":\"klaudiuszai[bot]\"},\"body\":\"<!-- factory:stalls abc -->\"}]" || echo "[]" ;; esac; }
si_num=""; stall_issue
grep -q "issues -f title=Factory stalls" "$si/write" && grep -q "| repo1 | #77 | red-unanswered |" "$si/write" && ! grep -q "SECRET\|private-repo" "$si/write" && ok "stall issue: created with numbers and state only" || bad "stall issue create: $(cat "$si/write" 2>&1)"
sed -n 's/.*-f body=//p' "$si/write" > "$si/body"; rm -f "$si/write"; si_num=5; stall_issue
[ ! -e "$si/write" ] && ok "stall issue: an unchanged list is not rewritten" || bad "stall issue rewrite: $(cat "$si/write")"
: > "$STALL_OUT"; stall_issue
grep -q "PATCH.*issues/5" "$si/write" && grep -q "No open stalls" "$si/write" && ok "stall issue: the list emptied: the issue says so" || bad "stall issue empty: $(cat "$si/write" 2>&1)"
STALL_ISSUE_REPO=""; rm -f "$si/write" "$si/calls"; stall_issue; [ ! -e "$si/calls" ] && ok "stall issue: off when STALL_ISSUE_REPO is empty" || bad "stall issue off"
# a failed lookup creates nothing; DRY_RUN=true writes nothing
rm -f "$si/write"; : > "$STALL_OUT"; stall_emit red-unanswered Owner/private-repo 78 abc 2026-12-22T10:00:00Z "$(ep 2026-12-22T10:45:00Z)" d >/dev/null; STALL_ISSUE_REPO="Owner/public"
gh() { case "$*" in *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; *"--paginate"*) return 1 ;; esac; }
stall_issue 2>/dev/null; [ ! -e "$si/write" ] && ok "stall issue: a failed lookup creates no second issue" || bad "stall issue lookup failure: $(cat "$si/write")"
gh() { case "$*" in *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; esac; }
DRY_RUN=true stall_issue 2>/dev/null; [ ! -e "$si/write" ] && ok "stall issue: DRY_RUN=true writes nothing" || bad "stall issue dry run: $(cat "$si/write")"
# a failed read of the issue body is not a changed list: no rewrite
rm -f "$si/write"; gh() { case "$*" in *"--jq .body"*) return 1 ;; *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; *"--paginate"*) echo '[{"number":5,"title":"Factory stalls","user":{"login":"klaudiuszai[bot]"},"body":"<!-- factory:stalls abc -->"}]' ;; esac; }
stall_issue 2>/dev/null; [ ! -e "$si/write" ] && ok "stall issue: a failed body read does not rewrite the issue" || bad "stall issue body read: $(cat "$si/write")"
# repository index follows the sweep tokenization (extra spaces, newline); the table header is on its own line
: > "$STALL_OUT"; SWEEP_REPOS=$'A/a  B/b\nC/c'; stall_emit red-unanswered C/c 9 abc 2026-12-22T10:00:00Z "$(ep 2026-12-22T10:45:00Z)" d >/dev/null
rm -f "$si/write"; gh() { case "$*" in *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; *"--paginate"*) echo "[]" ;; esac; }
stall_issue 2>/dev/null; grep -q "| repo3 | #9 |" "$si/write" && ok "stall issue: repository index follows the sweep tokenization" || bad "stall issue index: $(cat "$si/write" 2>&1)"
tr '\n' '~' < "$si/write" | grep -q 'only\.~~| repo | number' && ok "stall issue: the table starts on its own paragraph" || bad "stall issue separator: $(cat "$si/write")"
# an incomplete scan (a failed read of one pull request) is not published as a list or as "no open stalls"
rm -f "$si/write"; STALL_COMPLETE=false; stall_issue 2>/dev/null; [ ! -e "$si/write" ] && ok "stall issue: an incomplete scan is not published" || bad "stall issue incomplete: $(cat "$si/write")"
STALL_COMPLETE=true; rm -f "$si/write"; stall_issue 2>/dev/null; [ -e "$si/write" ] && ok "stall issue: a complete scan is published (control)" || bad "stall issue complete control"
# a failed per-PR / PipelineRun read marks the scan incomplete
sd2="$(mktemp -d)"; echo tok > "$sd2/token"; ( SA_DIR="$sd2"; STALL_RUN_STATES=on; STALL_COMPLETE=true; curl_bearer() { echo 500; }; gh() { return 1; }; stall_runs R '[]' "$(date +%s)" >/dev/null 2>&1; [ "$STALL_COMPLETE" = false ] ) && ok "stall: a failed PipelineRun read marks the scan incomplete" || bad "stall incomplete flag"
rm -rf "$sd2"
gh() { case "$*" in *"/reviews"*) return 1 ;; esac; }
STALL_COMPLETE=true; stall_pr R "$fpr" "$green" '[]' "$(ep 2026-12-22T10:35:00Z)" >/dev/null 2>&1; [ "$STALL_COMPLETE" = false ] && ok "stall: a failed reviews read marks the scan incomplete" || bad "stall reviews flag"
# a foreign issue with the same title that copies our marker is never rewritten: a new issue is created instead
rm -f "$si/write"; gh() { case "$*" in *"-X POST"*|*"-X PATCH"*) echo "$*" > "$si/write" ;; *"--paginate"*) echo '[{"number":9,"title":"Factory stalls","user":{"login":"someone"},"body":"<!-- factory:stalls abc -->"}]' ;; esac; }
STALL_COMPLETE=true; stall_issue 2>/dev/null; grep -q -- '-X POST' "$si/write" && ! grep -q -- 'issues/9' "$si/write" && ok "stall issue: a foreign issue with our marker is not rewritten, a new one is created" || bad "stall issue foreign: $(cat "$si/write" 2>&1)"
unset -f gh; rm -rf "$si"

# rereview_stale_head: a green factory PR whose head was never reviewed gets a review, a merge of the base alone does not (mm#10187)
RR_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; RR_OLD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
RR_PR='{"n":10187,"sha":"'$RR_SHA'","branch":"issue-5-x","base":"develop","author":"klaudiuszai[bot]","labels":[],"draft":false}'
RR_GREEN='{"check_runs":[{"name":"c","status":"completed","conclusion":"success","completed_at":"2026-12-30T10:00:00Z"}]}'
RR_NOW="$(date -d 2026-12-30T11:00:00Z +%s)"
RR_REVIEWS='[{"user":{"login":"klaudiuszai[bot]"},"commit_id":"'$RR_OLD'","submitted_at":"2026-12-30T08:00:00Z"}]'
# files of the old commit and of the head: SAME_CHANGE=1 -> same patch (only line numbers of @@ differ), 0 -> the code changed
gh() {
  case "$*" in
    *"/reviews"*) echo "$RR_REVIEWS" ;;
    *"pulls/10187 "*) echo "$RR_BODY" ;;
    *"/compare/"*) [ "${RR_COMPARE_FAIL:-0}" = 1 ] && return 1 ;;&
    *"compare/develop...$RR_OLD"*) echo '{"files":[{"filename":"a.py","patch":"@@ -1,2 +1,3 @@\n x\n+y"}]}' ;;
    *"compare/develop...$RR_SHA"*) if [ "$SAME_CHANGE" = 1 ]; then echo '{"files":[{"filename":"a.py","patch":"@@ -10,2 +10,3 @@\n x\n+y"}]}'; else echo '{"files":[{"filename":"a.py","patch":"@@ -1,2 +1,4 @@\n x\n+y\n+z"}]}'; fi ;;
  esac
}
RR_BODY='_Opened by the AI factory. Agents: ci-fix claude, implement claude, plan claude._'
rereview_send() { echo "$1 $2 $3 $(tr '\n' ' ' <<<"$4")" >> "$RR_LOG"; [ "${RR_SEND_FAIL:-0}" != 1 ]; }
RR_LOG="$(mktemp)"
SAME_CHANGE=1; REREVIEW_DONE=0; : > "$RR_LOG"
out="$(rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" 2>&1)"
{ [ ! -s "$RR_LOG" ] && grep -q "only the base merged in" <<<"$out"; } && ok "rereview: a merge of develop alone (same own change) starts no review" || bad "rereview same change: $out $(cat "$RR_LOG")"
SAME_CHANGE=0; REREVIEW_DONE=0; : > "$RR_LOG"
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ "$(cat "$RR_LOG")" = "R 10187 $RR_SHA ci-fix claude implement claude plan claude " ] && ok "rereview: new code without a review of the head requests it" || bad "rereview changed code: $(cat "$RR_LOG")"
REREVIEW_DONE=0; : > "$RR_LOG"; RR_REVIEWS='[]'
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ -s "$RR_LOG" ] && ok "rereview: a pull request that was never reviewed gets one" || bad "rereview never reviewed"
RR_REVIEWS='[{"user":{"login":"klaudiuszai[bot]"},"commit_id":"'$RR_SHA'","submitted_at":"2026-12-30T10:30:00Z"}]'; REREVIEW_DONE=0; : > "$RR_LOG"
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ ! -s "$RR_LOG" ] && ok "rereview: a head that has its review is left alone" || bad "rereview reviewed head"
RR_REVIEWS='[]'; REREVIEW_DONE=0; : > "$RR_LOG"
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$(date -d 2026-12-30T10:05:00Z +%s)" >/dev/null 2>&1
[ ! -s "$RR_LOG" ] && ok "rereview: green for 5 min only: the normal path still has its chance" || bad "rereview too early"
rereview_stale_head R "$RR_PR" '{"check_runs":[{"name":"c","status":"completed","conclusion":"failure","completed_at":"2026-12-30T10:00:00Z"}]}' '[]' "$RR_NOW" >/dev/null 2>&1
[ ! -s "$RR_LOG" ] && ok "rereview: red CI: no review" || bad "rereview red"
rereview_stale_head R "$(jq -c '.draft = true' <<<"$RR_PR")" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
rereview_stale_head R "$(jq -c '.labels = ["ai:needs-human"]' <<<"$RR_PR")" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
rereview_stale_head R "$(jq -c '.branch = "feature/x"' <<<"$RR_PR")" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ ! -s "$RR_LOG" ] && ok "rereview: draft, needs-human and non-factory branches are skipped" || bad "rereview skips"
REREVIEW_DONE=0; DRY_RUN=true; out="$(rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" 2>&1)"; DRY_RUN=false
{ [ ! -s "$RR_LOG" ] && grep -q "would request the review" <<<"$out"; } && ok "rereview: DRY_RUN only logs" || bad "rereview dry run: $out"
REREVIEW_DONE=2; rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ ! -s "$RR_LOG" ] && ok "rereview: REREVIEW_MAX per tick" || bad "rereview max"
# the diff cannot be read (compare refused): never "the same change" (two empty inputs must not match), no request this tick
RR_REVIEWS='[{"user":{"login":"klaudiuszai[bot]"},"commit_id":"'$RR_OLD'","submitted_at":"2026-12-30T08:00:00Z"}]'; REREVIEW_DONE=0; : > "$RR_LOG"
RR_COMPARE_FAIL=1
out="$(rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" 2>&1)"
{ [ ! -s "$RR_LOG" ] && grep -q "cannot be read" <<<"$out"; } && ok "rereview: an unreadable diff starts no review and is not 'the same change'" || bad "rereview unreadable diff: $out"
RR_COMPARE_FAIL=0
# the pull request names no implementing engine: no request (the reviewer could be the author's own family)
RR_BODY='no agents line'; SAME_CHANGE=0; REREVIEW_DONE=0; : > "$RR_LOG"
out="$(rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" 2>&1)"
{ [ ! -s "$RR_LOG" ] && grep -q "names no implementing engine" <<<"$out"; } && ok "rereview: no engines in the body: no request" || bad "rereview no engines: $out"
RR_BODY='_Opened by the AI factory. Agents: ci-fix claude, implement claude, plan claude._'
# a request the event listener did not take does not use up the quota of the tick (REREVIEW_MAX)
REREVIEW_DONE=0; REREVIEW_TRIES=0; : > "$RR_LOG"; RR_SEND_FAIL=1
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1; rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1; rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$RR_NOW" >/dev/null 2>&1
[ "$REREVIEW_DONE" = 0 ] && [ "$(wc -l < "$RR_LOG")" = 3 ] && ok "rereview: failed requests are not counted as sent (3 tries, 0 done)" || bad "rereview failed count: done=$REREVIEW_DONE $(wc -l < "$RR_LOG")"
RR_SEND_FAIL=0; REREVIEW_TRIES=0
# mm#10240: head 90df9c4 (merge of develop 01:46Z), green CI 02:28Z, no review of the head; the last review was of an older commit with other code
RR_SHA=90df9c4aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; RR_PR='{"n":10187,"sha":"'$RR_SHA'","branch":"issue-9-x","base":"develop","author":"klaudiuszai[bot]","labels":[],"draft":false}'
RR_GREEN='{"check_runs":[{"name":"c","status":"completed","conclusion":"success","completed_at":"2026-12-31T02:28:00Z"}]}'
REREVIEW_DONE=0; : > "$RR_LOG"; SAME_CHANGE=0
rereview_stale_head R "$RR_PR" "$RR_GREEN" '[]' "$(date -d 2026-12-31T03:00:00Z +%s)" >/dev/null 2>&1
grep -q "^R 10187 90df9c4" "$RR_LOG" && ok "rereview: mm#10240 shape (merge of develop on top of unreviewed code) gets its review" || bad "rereview mm#10240: $(cat "$RR_LOG")"
unset -f gh rereview_send

# the CronJob mounts every ConfigMap that holds a file the sweep (and review-gate.sh, which it sources) reads from /config
python3 - "$repo_root" <<'EOPY' && ok "ci-sweep: every /config file it sources is mounted by the CronJob" || bad "ci-sweep: a sourced /config file is not mounted"
import sys, re, glob, yaml
root = sys.argv[1]
files = {}
for f in glob.glob(root + '/agents/**/kustomization.yaml', recursive=True):
    for g in (yaml.safe_load(open(f)) or {}).get('configMapGenerator', []):
        for x in g.get('files', []):
            files.setdefault(x.split('=')[-1].split('/')[-1], set()).add(g['name'])
cj = yaml.safe_load(open(root + '/tekton/cronjob-ci-sweep.yaml'))
vols = cj['spec']['jobTemplate']['spec']['template']['spec']['volumes']
mounted = {s['configMap']['name'] for v in vols if v['name'] == 'config' for s in v['projected']['sources']}
ref = re.compile(r'(?:/config\}?/|\$cfg/|\$\{?AGENT_CONFIG_DIR\}?/)([A-Za-z0-9_.-]+\.(?:sh|env))')
need, todo, bad = set(), ['ci-sweep.sh', 'review-gate.sh'], []
while todo:
    n = todo.pop()
    if n in need: continue
    need.add(n)
    found = glob.glob(root + '/agents/**/' + n, recursive=True)
    if not found: continue
    for m in ref.findall(open(found[0]).read()):
        if m not in need and m in files: todo.append(m)
for n in sorted(need):
    if n == 'ci-sweep.sh' or n not in files: continue
    if not (files[n] & mounted): bad.append((n, sorted(files[n])))
if bad: print('not mounted:', bad); sys.exit(1)
EOPY


[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
