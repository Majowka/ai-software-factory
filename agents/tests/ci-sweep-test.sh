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
unset PR_BRANCH PR_AUTHOR
unset -f gh kubectl_get_template render_template start_run
rm -rf "$sw"

[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
