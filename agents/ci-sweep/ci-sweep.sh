#!/usr/bin/env bash
# Sweep of red dependency pull requests (CronJob ci-sweep, every 30 minutes).
# The trigger ci-failure (check_suite) starts the automatic CI fix only for a check suite that FINISHES after the factory
# is deployed or after a lost delivery; a Renovate / Dependabot pull request that was already red (or whose delivery was
# never handled) waits for a person. One tick, for every open pull request of SWEEP_REPOS whose branch is renovate/* or
# dependabot/* or issue-* opened by the factory bot (same repository):
#   1. all checks of the head commit finished and at least one failed (failure, timed_out), the newest finished at least
#      MIN_AGE_MINUTES ago (the normal trigger has had its chance);
#   2. the factory (bot SWEEP_BOT) has written nothing on the pull request since that moment (no fix attempt, no "No changes,
#      reason", no give-up, no sweep marker): this is the "red without a factory comment" the sweep exists to remove;
#   3. a run of the ci-fix kind is queued from the TriggerTemplate ci-fix (same PipelineRun as the trigger: name
#      pr-ci-fix-<sha>, so a run that already exists answers 409 and nothing starts twice), then a marker comment
#      `<!-- factory:ci-sweep <sha> -->` says so. The marker is the once-per-commit guard; the attempt limit and the
#      infrastructure re-run rules stay in `prepare` of pr-comment-agent.
# At most MAX_START runs per tick. DRY_RUN=true only logs. Sourcing with CI_SWEEP_LIB=1 defines the functions (agents/tests/ci-sweep-test.sh).
set -uo pipefail

SWEEP_REPOS="${SWEEP_REPOS:-Majowka/mesh-manager}"
SWEEP_BOT="${SWEEP_BOT:-klaudiuszai[bot]}"
MIN_AGE_MINUTES="${MIN_AGE_MINUTES:-30}"
# Factory pull requests (branch issue-*, author SWEEP_BOT): the App does not subscribe to check_suite, so the trigger never
# fires for them and the sweep is the only path; the red time is the first failed check and the wait is short (the target is a fix started within 15 minutes of red CI).
FACTORY_MIN_AGE_MINUTES="${FACTORY_MIN_AGE_MINUTES:-3}"
MAX_START="${MAX_START:-3}"
DRY_RUN="${DRY_RUN:-false}"
NAMESPACE="${NAMESPACE:-ai-factory}"
TEMPLATE_NAME="${TEMPLATE_NAME:-ci-fix}"

# gh_to: gh with a 60 s limit per call (the Job has a deadline: a hung call must not eat it); a shell function stub (tests) is called as is
gh_to() { if [ "$(type -t gh)" = file ] && command -v timeout >/dev/null 2>&1; then timeout 60 gh "$@"; else gh "$@"; fi; }

# curl_bearer TOKEN [curl args]: curl with the Authorization header read from a 0600 temp file (-H @file), so the token never
# shows in the process list (argv); the file is removed right after the call. printf is a builtin: no argv either.
if ! declare -F curl_bearer >/dev/null; then
curl_bearer() {
  local _t="$1" _hf _rc; shift
  _hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$_t" > "$_hf" || { rm -f "$_hf"; return 1; }
  curl -q --connect-timeout 10 --max-time "${KUBE_MAX_TIME:-30}" -H @"$_hf" "$@"; _rc=$?
  rm -f "$_hf"; return "$_rc"
}
fi
log() { echo "ci-sweep: $*"; }

# render_template TEMPLATE_JSON NAME=VALUE...: the first resource template with $(tt.params.NAME) replaced; fails on a leftover
render_template() {
  local tpl="$1" out kv; shift
  out="$(jq -c '.spec.resourcetemplates[0]' <<<"$tpl")" || return 1
  for kv in "$@"; do
    out="$(jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" 'tojson | gsub("\\$\\(tt\\.params\\." + $k + "\\)"; $v | gsub("\\\\"; "\\\\") | gsub("\""; "\\\"")) | fromjson' <<<"$out")" || return 1
  done
  if grep -q 'tt\.params\.' <<<"$out"; then log "unreplaced template parameter: $(grep -o 'tt\.params\.[a-z-]*' <<<"$out" | sort -u | tr '\n' ' ')" >&2; return 1; fi
  printf '%s\n' "$out"
}

# red_since CHECKRUNS_JSON: the time the head turned red (newest completed_at) when every check finished and one failed, else empty
red_since() {
  jq -r '[.check_runs[]] as $c
    | if ($c | length) == 0 or ([$c[] | select(.status != "completed")] | length) > 0 then empty
      elif ([$c[] | select(.conclusion == "failure" or .conclusion == "timed_out")] | length) == 0 then empty
      else ([$c[].completed_at] | max) end' <<<"$1"
}

# red_settled CHECKRUNS_JSON: like red_since, but startup_failure counts too (a re-run that settles with only startup_failure is red again)
red_settled() {
  jq -r '[.check_runs[]] as $c
    | if ($c | length) == 0 or ([$c[] | select(.status != "completed")] | length) > 0 then empty
      elif ([$c[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure")] | length) == 0 then empty
      else ([$c[].completed_at] | max) end' <<<"$1"
}

# first_red_since CHECKRUNS_JSON: the time the FIRST check failed (oldest completed_at among failures), even while other checks still run.
# For factory pull requests: their slow gates (Bridge Platform Gate, real-integration) finish 20+ minutes after the first failure, and waiting
# for all of them (red_since) made the fix start ~33 minutes after the CI went red (measured 2026-12-18).
first_red_since() {
  jq -r '[.check_runs[] | select(.conclusion == "failure" or .conclusion == "timed_out") | .completed_at] | if length == 0 then empty else min end' <<<"$1"
}

# factory_spoke COMMENTS_JSON SINCE [MARKER]: the bot wrote a comment after SINCE; with MARKER only a comment containing it counts.
# Factory PRs pass MARKER (a ci-fix / ci-sweep comment): the bot also posts status, plan, review and advice comments while the
# CI is red, and those are not an answer to the red CI.
# A branch-refresh comment (`<!-- factory:ci-refresh SHA -->`: update-branch was accepted) is never an answer: GitHub answers 202 before the merge is
# applied, and when the head does not move the next tick must try again (it also carries the ci-fix marker in a publish summary). The wording of the
# first version (asf#767, without the marker) is matched too.
factory_spoke() {
  jq -e --arg bot "$SWEEP_BOT" --arg since "$2" --arg marker "${3:-}" \
    '[.[] | select(.user.login == $bot and .created_at >= $since and (((.body // "") | (contains("<!-- factory:ci-refresh ") or contains("<!-- factory-diag:") or contains("the base branch moved after the red CI of"))) | not) and ($marker == "" or ((.body // "") | contains($marker))))] | length > 0' <<<"$1" >/dev/null
}

# factory_run_active COMMENTS_JSON NOW_EPOCH: another factory run is working on this pull request now: the status comment of the factory
# (`<!-- ai-factory:run-status -->`, bot) says **Running** and was updated in the last 195 min (the pipeline timeout of the ci-fix run, timeouts.pipeline 3h15m in triggertemplate-ci-fix.yaml: a run cannot be alive longer, and a run that waits for an engine or quota does not edit the comment). A fix run started now would queue behind it (one
# run per task at a time), wait up to an hour and then find the commit stale (mm#9224, 2026-12-22: 50 min of queue, 75 s of run, skipped
# stale-head). The sweep tries again at the next tick; when that run ended without a push and the CI is still red on the commit, the run is queued
# then. An older or missing status comment is no reason to wait (the run is dead).
factory_run_active() {
  jq -e --arg bot "$SWEEP_BOT" --argjson now "$2" '
    [.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- ai-factory:run-status")) and ((.body // "") | contains("**Running**"))
      and ((.updated_at // "") != "") and (($now - ((.updated_at | fromdateiso8601?) // 0)) < 11700))] | length > 0' <<<"$1" >/dev/null 2>&1
}

start_run() {
  local run="$1" sa=/var/run/secrets/kubernetes.io/serviceaccount code
  code="$(curl_bearer "$(cat "$sa/token")" -s -o /tmp/response.json -w '%{http_code}' --cacert "$sa/ca.crt" \
    -H 'Content-Type: application/json' -X POST "https://kubernetes.default.svc/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns" --data-binary "$run")"
  case "$code" in
    201) return 0 ;;
    409) return 2 ;;
    *) log "could not start the run (HTTP $code): $(jq -r '.message // .' /tmp/response.json 2>/dev/null)" >&2; return 1 ;;
  esac
}

# filter_prs REPO: (stdin: the pages of `pulls`) the pull requests to sweep: renovate/* and dependabot/*, and issue-* opened by SWEEP_BOT
filter_prs() {
  jq -cs --arg repo "$1" --arg bot "$SWEEP_BOT" \
    '[.[][] | select(((.head.ref | test("^(renovate|dependabot)/")) or ((.head.ref | test("^issue-")) and .user.login == $bot)) and .head.repo.full_name == $repo) | {n: .number, sha: .head.sha, branch: .head.ref, base: .base.ref, author: .user.login, labels: [.labels[]?.name], draft: (.draft // false)}]'
}

# rerun_followup COMMENTS_JSON SHA RED_ALL: the factory re-ran the failed jobs of SHA (comment `<!-- factory:ci-rerun SHA -->`, "infrastructure or
# flaky") and the CI settled red AGAIN after that comment (RED_ALL = the time every check finished, one failed), and the follow-up has not been
# queued yet (marker `<!-- factory:ci-sweep-rerun SHA -->`). The first run ended at the re-run and the once-per-commit sweep marker kept the sweep from
# acting again, so a CI that failed twice on one commit waited for a person who was never asked (mm#8278, #8283, 2026-12-19).
rerun_followup() {
  jq -e --arg bot "$SWEEP_BOT" --arg sha "$2" --arg red "$3" '
    ([.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:ci-rerun " + $sha + " -->"))) | .created_at] | max) as $r
    | $r != null and $red > $r
      and ([.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:ci-sweep-rerun " + $sha + " -->")))] | length) == 0' <<<"$1" >/dev/null
}

# post_marker REPO N MARKER SHA RED FOLLOWUP: the comment with the once-per-commit marker (second try after 5 s)
post_marker() {
  local repo="$1" n="$2" marker="$3" sha="$4" red="$5" followup="$6" body
  if [ "$followup" = 1 ]; then
    body="<!-- ${marker} ${sha} -->
:information_source: CI of \`${sha:0:7}\` failed again after the re-run (red since ${red}), so the automatic CI fix was queued once more: it fixes the code, or a person is asked."
  else
    body="<!-- ${marker} ${sha} -->
:information_source: CI of \`${sha:0:7}\` has been red since ${red} and the factory had not answered on this pull request, so the automatic CI fix was queued now (it fixes the code, or says why it cannot be fixed and asks a person; the attempt limit applies)."
  fi
  gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post the marker ${marker}" >&2
  return 0
}

# last_failed_at CHECKRUNS_JSON: the newest completed_at among the FAILED checks (not among passing ones that finished later), else empty
last_failed_at() {
  jq -r '[.check_runs[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure") | .completed_at // empty] | if length == 0 then empty else max end' <<<"$1"
}

# first_failed_run_created REPO SHA: created_at of the OLDEST failed GitHub Actions run of the commit (attempt 1: its merge ref was built then). A re-run of failed
# jobs reuses that merge commit but finishes much later, so the check's completed_at alone hides that the base moved in between (mm#9081 2026-12-22: run 02:51,
# re-run failed 04:05, develop fixed 03:57, the branch was never updated and the factory gave up). Empty when unknown.
first_failed_run_created() {
  gh_to api --paginate "repos/$1/actions/runs?head_sha=$2&per_page=100" 2>/dev/null | jq -rs '[.[].workflow_runs[]? | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure") | .created_at] | if length == 0 then empty else min end' 2>/dev/null
}

# refresh_stale_branch REPO N SHA BASE FAILED: the base branch moved after the failed check of SHA completed (FAILED = ISO time, see last_failed_at), so the red may
# be caused by the base (mm 2026-12-21: develop failed type-check, 9 PRs red; a re-run reuses the old merge commit and stays red).
# The branch is merged with the base through GitHub (update-branch, expected_head_sha = SHA); new CI starts on the new commit, no fix run is queued.
# Exit 0: branch updated. 1: not stale, or GitHub refused (conflict, no access): go on as before.
refresh_stale_branch() {
  local base_date
  base_date="$(gh_to api "repos/$1/commits/$4" --jq .commit.committer.date 2>/dev/null)" || return 1
  [ -n "$base_date" ] && [[ "$base_date" > "$5" ]] || return 1
  gh_to api -X PUT "repos/$1/pulls/$2/update-branch" -f expected_head_sha="$3" >/dev/null 2>&1
}

refresh_stale_branch_dry() { local d; d="$(gh_to api "repos/$1/commits/$2" --jq .commit.committer.date 2>/dev/null)" || return 1; [ -n "$d" ] && [[ "$d" > "$3" ]]; }

# repo_regex PREFIX REPO: the regex list of a repository (<PREFIX>--<owner>--<repo>.txt in the config directory, one regex per line, # comments) joined with |;
# empty when there is no file or the regex is invalid (an invalid list hides nothing)
repo_regex() {
  local f ok
  f="${CI_CONFIG_DIR:-/config}/$1--$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
  [ -f "$f" ] || return 0
  ok="$(grep -vE '^[[:space:]]*(#|$)' "$f" | paste -sd'|' -)"
  [ -n "$ok" ] || return 0
  if [ "$(jq -en --arg r "$ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ]; then return 0; fi
  printf '%s' "$ok"
}

# cancel_ok_regex REPO: the checks of the repository that may end as `cancelled` (ci-cancel-ok--<owner>--<repo>.txt, the same file as ci-failures.sh / empty_fix_rerun)
cancel_ok_regex() { repo_regex ci-cancel-ok "$1"; }

# draft_unlisted_failures REPO CHECKS_JSON: the failed checks that are not on the draft-gate list of the repository, comma separated (all of them without a list)
draft_unlisted_failures() {
  local rx
  rx="$(repo_regex ci-draft-gates "$1")"; [ -n "$rx" ] || rx='^$.^'
  jq -r --arg rx "$rx" '[.check_runs[] | select(.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required")) | (.name // "") | select(test($rx) | not)] | unique | join(", ")' <<<"$2" 2>/dev/null
}

# draft_only_gates REPO CHECKS_JSON: succeeds when something failed and EVERY failed check is a draft gate of the repository (ci-draft-gates--<owner>--<repo>.txt:
# checks that fail closed on a draft pull request by design, mm#10133). Without the file nothing is a draft gate, so a draft keeps its fix run.
draft_only_gates() {
  local rx
  rx="$(repo_regex ci-draft-gates "$1")"; [ -n "$rx" ] || return 1
  jq -e --arg rx "$rx" '[.check_runs[] | select(.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required"))] as $f
    | ($f | length) > 0 and ($f | all((.name // "") | test($rx)))' <<<"$2" >/dev/null 2>&1
}

# rerun_pending COMMENTS_JSON SHA: the ci-fix run ended while the CI was still running (comment `<!-- factory:ci-rerun-pending SHA -->`, the failed jobs cannot be
# re-run until every job ends) and nothing settled it yet (no `<!-- factory:ci-rerun SHA -->`, `ci-rerun-failed`, `ci-rerun-expired` marker of the bot).
# Prints the creation time of the pending comment (mm#9079, 2026-12-22: the run held its slot for 25 min and asked a person anyway).
rerun_pending() {
  jq -er --arg bot "$SWEEP_BOT" --arg sha "$2" '
    def has($m): [.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:" + $m + " " + $sha + " -->")))] | length > 0;
    if has("ci-rerun") or has("ci-rerun-failed") or has("ci-rerun-expired") then empty
    else ([.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:ci-rerun-pending " + $sha + " -->"))) | .created_at] | max) // empty end' <<<"$1"
}

# rerun_pending_run REPO N SHA DONE PENDING_AT BASE FAILED REFRESH: one tick of a pending re-run. DONE = 1 when every check of SHA has finished (any conclusion,
# cancelled included). CI ended in time: the base moved after the red (REFRESH=true, FAILED = time of the newest failure) -> the branch is updated instead (a re-run
# would reuse the old merge commit; the new head has its own CI); else the failed GitHub Actions runs of SHA run again once (marker `<!-- factory:ci-rerun SHA -->`: the
# same marker the ci-fix run writes, so a red CI after it queues the follow-up fix run and a second failure is a repeating infrastructure problem).
# A person is asked (comment + ai:needs-human, once; marker ci-rerun-failed / ci-rerun-expired) when the re-run is refused or there is nothing to re-run, or when
# more than PENDING_MAX_MINUTES passed since the pending comment (whether the CI ended or not).
rerun_pending_run() {
  local repo="$1" n="$2" sha="$3" done_="$4" pending_at="$5" base="${6:-}" failed_at="${7:-}" refresh="${8:-false}" done_at="${9:-}" checks_json="${10:-}" ids id att cok ok=0 refused=0 age body kind="" cr jrc
  local max="${PENDING_MAX_MINUTES:-120}" end_ts
  # CI that ended: the limit is measured to the end of the CI (a sweep tick a little later must not turn a re-run in time into "did not end"); CI still running: to now
  end_ts="$(date +%s)"; [ "$done_" = 1 ] && [ -n "$done_at" ] && end_ts="$(date -d "$done_at" +%s)"
  age=$(( end_ts - $(date -d "$pending_at" +%s) ))
  # every tick leaves one line per pending marker (mm#9278/#9352, 2026-12-22: the re-run did not start and the log said nothing): the next reading is unambiguous
  log "$repo#$n: pending re-run of ${sha:0:7}: ci_ended=${done_} age=$((age / 60))min refresh=${refresh}"
  # CI ended and nothing failed any more (re-run by hand and green): settled, no comment, no label, whatever the age
  if [ "$done_" = 1 ]; then
    # the check runs the tick already read (the same data the stall detector judged: mm#9788, 2026-12-25: this function read them a second time with `gh --paginate --jq`
    # in the container and judged "nothing failed any more" on a red commit); a caller without them gets one read
    if [ -n "$checks_json" ]; then
      cr="$(jq -c '.check_runs[]?' <<<"$checks_json" 2>/dev/null)" || { log "$repo#$n: pending re-run of ${sha:0:7}: cannot parse the check runs, next tick" >&2; return 0; }
    else
      cr="$(gh_to api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null)" || { log "$repo#$n: pending re-run of ${sha:0:7}: cannot read the check runs, next tick" >&2; return 0; }
    fi
    # an allowlisted cancelled check (ci-cancel-ok) is not a failure: only that left = settled, like green
    cok="$(cancel_ok_regex "$repo")"
    jq -e --arg ok "$cok" 'select((.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required")) and ((.conclusion == "cancelled" and $ok != "" and (.name // "" | test($ok))) | not))' <<<"$cr" >/dev/null 2>&1
    jrc=$?
    # 0 = something failed; 1 / 4 = nothing failed (settled); anything else is a jq error, not a verdict: logged, the next tick tries again
    if [ "$jrc" -ne 0 ]; then
      if [ "$jrc" = 1 ] || [ "$jrc" = 4 ]; then log "$repo#$n: pending re-run of ${sha:0:7}: nothing failed any more (settled, no comment, jq rc ${jrc}, $(printf '%s\n' "$cr" | grep -c .) check runs)"
      else log "$repo#$n: pending re-run of ${sha:0:7}: jq failed on the check runs (rc ${jrc}), next tick" >&2; fi
      return 0
    fi
  fi
  if [ "$age" -ge $(( max * 60 )) ]; then
    kind=ci-rerun-expired
    body=":x: **No changes, reason: the CI of \`${sha:0:7}\` did not end within ${max} minutes after the failure, so the failed jobs were not started again.** This pull request needs a person."
  elif [ "$done_" = 1 ]; then
    if [ "$refresh" = true ] && [ -n "$base" ] && [ -n "$failed_at" ]; then
      if [ "$DRY_RUN" = true ]; then
        refresh_stale_branch_dry "$repo" "$base" "$failed_at" && { log "$repo#$n: the base moved after the red, would update the branch instead of the pending re-run"; return 0; }
      elif refresh_stale_branch "$repo" "$n" "$sha" "$base" "$failed_at"; then
        log "$repo#$n: the base branch moved after the red CI of ${sha:0:7}: branch updated instead of the pending re-run"; return 0
      fi
    fi
    # cancelled counts too (a cancelled-only report was handed over by ci-fix, asf#780), except the checks the repository lists in ci-cancel-ok--<repo>.txt (cok, above)
    ids="$(printf '%s\n' "$cr" \
      | jq -r --arg ok "$cok" 'select(.app.slug == "github-actions" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name // "" | test($ok))) | not)) | .details_url' 2>/dev/null \
      | grep -oE '/actions/runs/[0-9]+' | cut -d/ -f4 | sort -u)"
    [ -n "$ids" ] || log "$repo#$n: pending re-run of ${sha:0:7}: no failed GitHub Actions run to re-run"
    for id in $ids; do
      if [ "$DRY_RUN" = true ]; then ok=1; continue; fi
      # a run that already has a second attempt was re-run by the factory (partial re-run before the wait ended): one re-run per case
      # an unreadable run is not re-run blind (it may already have its retry): counted as refused, so a person is asked
      att="$(gh_to api "repos/${repo}/actions/runs/${id}" --jq '.run_attempt // 1' 2>/dev/null)" || { refused=1; log "$repo#$n: run ${id}: attempt unreadable, not re-run" >&2; continue; }
      [ "${att:-1}" -gt 1 ] 2>/dev/null && continue
      gh_to api -X POST "repos/${repo}/actions/runs/${id}/rerun-failed-jobs" >/dev/null 2>&1 && ok=1 || { refused=1; log "$repo#$n: run ${id} could not be re-run" >&2; }
    done
    # a refused run stays red and the success marker would end the pending check: with any refusal a person is asked
    if [ "$ok" = 1 ] && [ "$refused" = 0 ]; then
      log "$repo#$n: CI of ${sha:0:7} ended, the pending re-run of the failed jobs$([ "$DRY_RUN" = true ] && echo " (dry run: not started)")"
      [ "$DRY_RUN" = true ] && return 0
      body="<!-- factory:ci-rerun ${sha} -->
:information_source: **No changes, reason: infrastructure or a flaky check, not caused by this pull request.** The CI of \`${sha:0:7}\` has ended, so the failed CI jobs were started again (the re-run waited for the end of the CI). If they fail again, a person is asked."
      gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post the re-run marker" >&2
      return 0
    fi
    kind=ci-rerun-failed
    body=":x: **No changes, reason: the failed jobs could not be started again (no Actions access or no GitHub Actions job)** after the CI of \`${sha:0:7}\` ended, so this pull request needs a person."
  else
    log "$repo#$n: pending re-run of ${sha:0:7}: CI still running, waits"
    return 0
  fi
  log "$repo#$n: ${kind} for ${sha:0:7}: a person is asked"
  [ "$DRY_RUN" = true ] && return 0
  body="<!-- factory:${kind} ${sha} -->
${body}"
  gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post ${kind}" >&2
  gh_to api -X POST "repos/${repo}/issues/${n}/labels" -f 'labels[]=ai:needs-human' >/dev/null 2>&1 || log "$repo#$n: could not set ai:needs-human" >&2
  return 0
}

# pending_stuck_report REPO N SHA DONE DONE_AT PENDING_AT REFRESH FAILED_AT CHECKS TICK_LOG NOW: the CI of SHA ended more than 10 minutes ago and the pending re-run is
# still not settled after this tick (mm#9788, 2026-12-25: the re-run did not start for 21 min and the cluster log was lost, Loki refused the writes). One comment
# per commit (marker factory-diag:rerun-stuck, not a `<!-- factory:ci-` marker: it is no answer to a red CI) with the state the tick saw, so the cause is readable on GitHub itself. It asks nobody and sets no label.
pending_stuck_report() {
  local repo="$1" n="$2" sha="$3" done_="$4" done_at="$5" pending_at="$6" refresh="$7" failed_at="$8" checks="$9" tick_log="${10}" now="${11}" fresh nfail nact body
  [ "$done_" = 1 ] && [ -n "$done_at" ] && [ "$DRY_RUN" != true ] || return 0
  [ $(( now - $(date -d "$done_at" +%s) )) -ge 600 ] || return 0
  fresh="$(gh_to api --paginate "repos/${repo}/issues/${n}/comments?per_page=100" 2>/dev/null | jq -cs 'add // []')" || return 0
  rerun_pending "$fresh" "$sha" >/dev/null || return 0
  jq -e --arg bot "$SWEEP_BOT" --arg m "<!-- factory-diag:rerun-stuck ${sha} -->" '[.[] | select(.user.login == $bot and ((.body // "") | contains($m)))] | length > 0' <<<"$fresh" >/dev/null 2>&1
  # 1 = no diagnostic of this commit yet; anything else (0 = there is one, 2/5 = jq error) posts nothing
  [ $? = 1 ] || return 0
  nfail="$(jq -r '[.check_runs[] | select(.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required"))] | length' <<<"$checks" 2>/dev/null)"
  # nothing red any more, or the tick itself settled it (green, only an allowlisted cancelled check): no marker is written then, and no diagnostic either
  [ "${nfail:-0}" -gt 0 ] 2>/dev/null || return 0
  case "$tick_log" in *"nothing failed any more"*|*"branch updated instead"*|*"the pending re-run of the failed jobs"*) return 0 ;; esac
  nact="$(jq -r '[.check_runs[] | select(.app.slug == "github-actions" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled")))] | length' <<<"$checks" 2>/dev/null)"
  body="<!-- factory-diag:rerun-stuck ${sha} -->
:warning: **Diagnostics, no action needed from a person:** the CI of \`${sha:0:7}\` ended at ${done_at}, the pending re-run is still not settled after the tick at $(date -u -d "@${now}" +%H:%M:%SZ). State of the sweep: pending comment ${pending_at}, refresh=${refresh}, newest failure ${failed_at:-none}, failing checks ${nfail:-?} (GitHub Actions ${nact:-?}). Log of this tick:
\`\`\`
$(printf '%s' "$tick_log" | tail -n 12 | sed 's/`/'"'"'/g' | cut -c1-300)
\`\`\`"
  gh_to pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || log "$repo#$n: could not post rerun-stuck" >&2
}

# ---- Stall detector (observe) --------------------------------------------------------------------------------------------------------------------
# The factory alerts counted FAILED runs; a task the factory promised to continue and does not (mm#9235, 2026-12-22: ci-rerun-pending, the CI ended 12:17:59 UTC, no re-run
# until a person started it at 12:48) is no failed run. Every tick the sweep looks at the waiting states below and prints one line per stalled item:
#   factory.stall {"state":...,"repo":...,"n":...,"since":...,"age_min":...,"detail":...}      (details go to the log; the alert groups by `state` only: a few series)
# and one line `factory.stall.tick {...counts per state...}` (the heartbeat of the detector; the alert factory-stall-detector-silent watches it).
# A state is a stall when it is older than its term plus STALL_GRACE_MIN (so it is reported within STALL_GRACE_MIN + one tick of the term). STALL_DETECT=observe only logs
# (the first version: nothing is written to GitHub); off disables it. A person's own queue (ai:needs-human) is not a stall.
# Terms (minutes, each plus STALL_GRACE_MIN): rerun-pending-ci-ended 0 (the re-run is due when the CI ends); rerun-pending-expired PENDING_MAX_MINUTES (the sweep asks a person then);
# red-unanswered MIN_AGE (3 factory PR / 30 dependency PR); green-no-review STALL_REVIEW_MIN (20); pending-past-not-before STALL_PENDING_MIN (60: a resume whose wait is over; the dispatcher also holds a run for a started run of its task or while every engine is blocked, which is not visible here);
# working-no-run STALL_GRACE_MIN, or 30 min more (STALL_WORKING_HOLD_MIN) after a finished run, because the mirror keeps ai:working while the re-run CI runs (label ai:working, no unfinished run).
STALL_DETECT="${STALL_DETECT:-observe}"
STALL_GRACE_MIN="${STALL_GRACE_MIN:-10}"
STALL_REVIEW_MIN="${STALL_REVIEW_MIN:-20}"
STALL_PENDING_MIN="${STALL_PENDING_MIN:-60}"
STALL_RUN_STATES="${STALL_RUN_STATES:-off}" # on: also pending-past-not-before and working-no-run (needs get,list on pipelineruns, not granted by default)
STALL_COMPLETE=true # false once any read of the scan failed: the issue is then not rewritten
STALL_ISSUE_REPO="${STALL_ISSUE_REPO:-}" # owner/repo: keep one open issue "Factory stalls" there (numbers and state only); empty = off
STALL_STATES="rerun-pending-ci-ended rerun-pending-expired red-unanswered green-no-review pending-past-not-before working-no-run"
STALL_OUT="${STALL_OUT:-/tmp/stalls.jsonl}"

# stall_emit STATE REPO N SHA SINCE NOW DETAIL: one stall line (also appended to STALL_OUT, which stall_tick counts)
stall_emit() {
  local line
  line="$(jq -cn --arg state "$1" --arg repo "$2" --argjson n "${3:-0}" --arg sha "${4:-}" --arg since "$5" --argjson now "$6" --arg detail "$7" \
    '{state: $state, repo: $repo, n: $n, sha: $sha, since: $since, age_min: (($now - ($since | fromdateiso8601? // $now)) / 60 | floor), detail: $detail}')" || return 0
  echo "factory.stall $line"
  printf '%s\n' "$line" >> "$STALL_OUT"
}

# all_done CHECKRUNS_JSON: 1 when there are checks and every one has completed
checks_done() { jq -r 'if (.check_runs | length) > 0 and ([.check_runs[] | select(.status != "completed")] | length) == 0 then 1 else 0 end' <<<"$1"; }

# checks_green CHECKRUNS_JSON [CANCEL_OK_REGEX]: the time the head turned green (all checks completed, none failed or cancelled; a cancelled check of the ci-cancel-ok list is green), else empty
checks_green() {
  jq -r --arg ok "${2:-}" '[.check_runs[]] as $c
    | if ($c | length) == 0 or ([$c[] | select(.status != "completed")] | length) > 0 then empty
      elif ([$c[] | select((.conclusion | IN("success", "skipped", "neutral") | not) and ((.conclusion == "cancelled" and $ok != "" and (.name // "" | test($ok))) | not))] | length) > 0 then empty
      else ([$c[].completed_at] | max) end' <<<"$1"
}

# stall_pr REPO PR_JSON CHECKS COMMENTS NOW: the pull request stalls (see the header); PR_JSON is one element of filter_prs
stall_pr() {
  local repo="$1" pr="$2" checks="$3" comments="$4" now="$5" n sha branch author draft labels grace pending_at done_ done_at cr cok red min_age red_all green_at reviews
  [ "$STALL_DETECT" = off ] && return 0
  n="$(jq -r .n <<<"$pr")"; sha="$(jq -r .sha <<<"$pr")"; branch="$(jq -r .branch <<<"$pr")"; author="$(jq -r '.author // ""' <<<"$pr")"
  draft="$(jq -r '.draft // false' <<<"$pr")"; labels="$(jq -c '.labels // []' <<<"$pr")"
  grace=$(( STALL_GRACE_MIN * 60 ))
  # a person was asked: the queue is theirs
  jq -e 'index("ai:needs-human") != null' <<<"$labels" >/dev/null && return 0
  if pending_at="$(rerun_pending "$comments" "$sha")"; then
    done_="$(checks_done "$checks")"
    if [ "$done_" = 1 ]; then
      done_at="$(jq -r '[.check_runs[].completed_at // empty] | max // empty' <<<"$checks")"
      # the CI ended: a re-run is due at once, unless nothing failed any more (settled by hand); cancelled counts as failed (mm#9235), except ci-cancel-ok checks
      cok="$(cancel_ok_regex "$repo")"
      if jq -e --arg ok "$cok" '[.check_runs[] | select((.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required")) and ((.conclusion == "cancelled" and $ok != "" and (.name // "" | test($ok))) | not))] | length > 0' <<<"$checks" >/dev/null \
         && [ -n "$done_at" ] && [ $(( now - $(date -d "$done_at" +%s) )) -gt "$grace" ]; then
        stall_emit rerun-pending-ci-ended "$repo" "$n" "$sha" "$done_at" "$now" "ci-rerun-pending comment ${pending_at}, the CI ended ${done_at}, no re-run, no ci-rerun / ci-rerun-failed / ci-rerun-expired marker"
      fi
    elif [ $(( now - $(date -d "$pending_at" +%s) )) -gt $(( ${PENDING_MAX_MINUTES:-120} * 60 + grace )) ]; then
      stall_emit rerun-pending-expired "$repo" "$n" "$sha" "$pending_at" "$now" "the CI has not ended ${PENDING_MAX_MINUTES:-120} min after the ci-rerun-pending comment and the sweep did not ask a person"
    fi
    return 0
  fi
  # a draft pull request whose only red checks are the draft gates is red by design (the sweep starts no fix run on it): not a stall
  [ "$draft" = true ] && draft_only_gates "$repo" "$checks" && return 0
  # red CI that the factory has not answered
  min_age="$MIN_AGE_MINUTES"; case "$branch" in issue-*) min_age="$FACTORY_MIN_AGE_MINUTES"; red="$(first_red_since "$checks")" ;; *) red="$(red_since "$checks")" ;; esac
  red_all="$(red_settled "$checks")"
  if [ -n "$red_all" ] && rerun_followup "$comments" "$sha" "$red_all"; then red="$red_all"; fi
  if [ -n "$red" ] && [ $(( now - $(date -d "$red" +%s) )) -gt $(( min_age * 60 + grace )) ]; then
    local followup=0
    if [ -n "$red_all" ] && rerun_followup "$comments" "$sha" "$red_all"; then followup=1; fi
    # the original sweep marker answers the first failure only: a follow-up (red again after the re-run) is not hidden by it (same rule as sweep_repo)
    if ! factory_spoke "$comments" "$red" "$([ "${branch#issue-}" != "$branch" ] && echo '<!-- factory:ci-')" \
       && { [ "$followup" = 1 ] || ! jq -e --arg m "<!-- factory:ci-sweep ${sha} -->" '[.[] | select((.body // "") | contains($m))] | length > 0' <<<"$comments" >/dev/null; }; then
      stall_emit red-unanswered "$repo" "$n" "$sha" "$red" "$now" "red CI, no factory answer (term ${min_age} min), branch ${branch}"
    fi
    return 0
  fi
  # a green factory pull request that nobody reviewed
  case "$branch" in issue-*) ;; *) return 0 ;; esac
  [ "$author" = "$SWEEP_BOT" ] && [ "$draft" != true ] || return 0
  jq -e 'any(.[]; . == "ai:working" or . == "ai:done" or . == "ai:backlog")' <<<"$labels" >/dev/null && return 0
  green_at="$(checks_green "$checks" "$(cancel_ok_regex "$repo")")"
  [ -n "$green_at" ] && [ $(( now - $(date -d "$green_at" +%s) )) -gt $(( STALL_REVIEW_MIN * 60 + grace )) ] || return 0
  # a review comment of the factory after the green (also a superseded / dropped review) or a review of this commit is an answer
  jq -e --arg bot "$SWEEP_BOT" --arg since "$green_at" '[.[] | select(.user.login == $bot and .created_at >= $since and ((.body // "") | contains("<!-- factory:review")))] | length > 0' <<<"$comments" >/dev/null && return 0
  reviews="$(gh_to api --paginate "repos/${repo}/pulls/${n}/reviews?per_page=100" 2>/dev/null | jq -cs 'add // []')" || { STALL_COMPLETE=false; return 0; }
  jq -e --arg sha "$sha" '[.[] | select(.commit_id == $sha)] | length > 0' <<<"$reviews" >/dev/null && return 0
  stall_emit green-no-review "$repo" "$n" "$sha" "$green_at" "$now" "green CI, no review of this commit and no review comment of the factory (term ${STALL_REVIEW_MIN} min)"
}

# own_diff_sig REPO BASE SHA: a signature of the pull request's OWN change at SHA: the three-dot diff BASE...SHA (file names and patches without the @@ line numbers, which a
# merge of the base branch shifts). A merge of develop into the branch leaves it unchanged, new code changes it. Prints nothing and fails when the diff cannot be read
# (compare refused, commit gone, no file): an unreadable diff is never "the same change" (the hash of an empty input must not match another empty input).
own_diff_sig() {
  local out sig
  out="$(gh_to api --paginate "repos/$1/compare/$2...$3?per_page=100" 2>/dev/null)" || return 1
  sig="$(jq -s -r '[.[].files[]? | [.filename, ((.patch // .sha // "") | split("\n") | map(select(startswith("@@") | not)) | join("\n"))]] | if length == 0 then empty else tojson end' <<<"$out" 2>/dev/null)" || return 1
  [ -n "$sig" ] || return 1
  printf '%s' "$sig" | sha256sum | cut -c1-24
}

# pr_engines REPO N: the engines of the pull request from the line the factory writes into its body (`_Opened by the AI factory. Agents: implement opencode, plan claude._`,
# refreshed after the fix rounds), one `<task> <engine>` line each, as engines.txt of a run. Empty when the body has no such line (review_impl_engine would then say "opencode"
# and the Claude family could review Claude's own code).
pr_engines() {
  gh_to api "repos/$1/pulls/$2" --jq '.body // ""' 2>/dev/null | sed -n 's/^_Opened by the AI factory\. Agents: \(.*\)\._$/\1/p' | tail -n 1 | sed 's/, /\n/g' | grep -E '^[a-z-]+ [a-z-]+$'
}

# rereview_send REPO N SHA ENGINES: the event factory_review for the head (review-gate.sh rereview_after_push: factory configuration, drafts, reviewer other than the
# implementation, limits of the dispatcher). ENGINES = the engines.txt of the pull request. Exit 0 only when the event was taken (the function itself never fails);
# the tests replace this function.
rereview_send() {
  local dir out rc=1
  dir="$(mktemp -d)" || return 1
  printf '%s\n' "$4" > "$dir/engines.txt"
  out="$( export REPO_FULL_NAME="$1" REVIEW_FOR="" REVIEW_GATE_OUT="$dir"
    # shellcheck disable=SC1091
    source "${AGENT_CONFIG_DIR:-/config}/review-gate.sh" && rereview_after_push "https://github.com/$1/pull/$2" "$3" 2>&1 )" || true
  printf '%s\n' "$out" | sed 's/^/ci-sweep: review request: /'
  grep -q 'independent review of the new head .* requested' <<<"$out" && rc=0
  rm -rf "$dir"
  return "$rc"
}

# rereview_stale_head REPO PR_JSON CHECKS COMMENTS NOW: a green factory pull request (issue-*, author SWEEP_BOT) whose head has no review although its code was never reviewed gets
# one (mm#10187, 2026-12-30: review of 207a499 waited for CI and was replaced by two merges of develop made through update-branch, which the relay does not forward for a
# bot's pull request, and no head was reviewed for 2 h). The head counts as reviewed when a review of the factory exists for it, a factory review comment came after the green,
# or the LAST reviewed commit has the same own change (own_diff_sig): a merge of develop alone never starts another review of the same diff. At most REREVIEW_MAX per tick,
# only after REREVIEW_MIN_MIN minutes of green (the normal path has had its chance); the dispatcher still keeps one run per pull request and commit and its daily limit.
# REREVIEW_STALE=off turns it off; DRY_RUN only logs.
REREVIEW_DONE=0
REREVIEW_TRIES=0
rereview_stale_head() {
  local repo="$1" pr="$2" checks="$3" comments="$4" now="$5" n sha branch author draft labels base green_at reviews last_sha sig_head sig_last engines
  [ "${REREVIEW_STALE:-on}" = off ] && return 0
  n="$(jq -r .n <<<"$pr")"; sha="$(jq -r .sha <<<"$pr")"; branch="$(jq -r .branch <<<"$pr")"; author="$(jq -r '.author // ""' <<<"$pr")"
  base="$(jq -r '.base // ""' <<<"$pr")"; draft="$(jq -r '.draft // false' <<<"$pr")"; labels="$(jq -c '.labels // []' <<<"$pr")"
  case "$branch" in issue-*) ;; *) return 0 ;; esac
  [ "$author" = "$SWEEP_BOT" ] && [ "$draft" != true ] && [ -n "$base" ] || return 0
  jq -e 'any(.[]; . == "ai:needs-human" or . == "ai:working" or . == "ai:done" or . == "ai:backlog")' <<<"$labels" >/dev/null && return 0
  green_at="$(checks_green "$checks" "$(cancel_ok_regex "$repo")")"
  [ -n "$green_at" ] && [ $(( now - $(date -d "$green_at" +%s) )) -gt $(( ${REREVIEW_MIN_MIN:-10} * 60 )) ] || return 0
  jq -e --arg bot "$SWEEP_BOT" --arg since "$green_at" '[.[] | select(.user.login == $bot and .created_at >= $since and ((.body // "") | contains("<!-- factory:review")))] | length > 0' <<<"$comments" >/dev/null && return 0
  reviews="$(gh_to api --paginate "repos/${repo}/pulls/${n}/reviews?per_page=100" 2>/dev/null | jq -cs 'add // []')" || return 0
  jq -e --arg sha "$sha" '[.[] | select(.commit_id == $sha)] | length > 0' <<<"$reviews" >/dev/null && return 0
  # the newest review of the factory (any commit): the diff it saw
  last_sha="$(jq -r --arg bot "$SWEEP_BOT" '[.[] | select(.user.login == $bot and (.commit_id // "") != "")] | sort_by(.submitted_at) | last | .commit_id // empty' <<<"$reviews")"
  if [ -n "$last_sha" ]; then
    sig_head="$(own_diff_sig "$repo" "$base" "$sha")" && sig_last="$(own_diff_sig "$repo" "$base" "$last_sha")" \
      || { log "$repo#$n: head ${sha:0:7}: the diff against ${base} (or of the last reviewed ${last_sha:0:7}) cannot be read: no review request this tick" >&2; return 0; }
    if [ "$sig_head" = "$sig_last" ]; then
      log "$repo#$n: head ${sha:0:7} has no review of its own, but its change is the one reviewed at ${last_sha:0:7} (only the base merged in): no new review"; return 0
    fi
  fi
  if [ "$REREVIEW_DONE" -ge "${REREVIEW_MAX:-2}" ] || [ "$REREVIEW_TRIES" -ge "${REREVIEW_TRY_MAX:-4}" ]; then log "$repo#$n: head ${sha:0:7} was never reviewed, over REREVIEW_MAX: next tick"; return 0; fi
  engines="$(pr_engines "$repo" "$n")"
  if ! grep -qE '^(implement|ci-fix|fix) ' <<<"$engines"; then
    log "$repo#$n: head ${sha:0:7} was never reviewed, but the pull request names no implementing engine: no automatic review (a person comments @ai review)" >&2; return 0
  fi
  if [ "$DRY_RUN" = true ]; then log "$repo#$n: would request the review of ${sha:0:7} (green since $green_at, ${last_sha:+last reviewed ${last_sha:0:7}, }code changed)"; REREVIEW_DONE=$((REREVIEW_DONE + 1)); return 0; fi
  log "$repo#$n: head ${sha:0:7} green since $green_at, never reviewed (${last_sha:+last reviewed ${last_sha:0:7}, }code changed): requesting the review"
  REREVIEW_TRIES=$((REREVIEW_TRIES + 1))
  if rereview_send "$repo" "$n" "$sha" "$engines"; then REREVIEW_DONE=$((REREVIEW_DONE + 1)); else log "$repo#$n: the review request failed" >&2; fi
}

# stall_rel N PRS: the numbers that belong to the item N: itself, the factory pull requests of an issue (issue-<n>-*), and for a pull request the issue of its branch and its sibling pull requests
stall_rel() {
  jq -c --argjson n "$1" '([.[] | select(.n == $n) | .branch | capture("^issue-(?<k>[0-9]+)-")? | .k | tonumber] | first) as $k
    | [$n] + (if $k != null then [$k] + [.[] | select(.branch | startswith("issue-\($k)-")) | .n] else [.[] | select(.branch | startswith("issue-\($n)-")) | .n] end) | unique' <<<"$2"
}

# stall_runs REPO PRS_JSON NOW: states of runs and labels: a resume past its not-before that still waits, and ai:working without an unfinished run
stall_runs() {
  local hold rel human repo="$1" prs="$2" now="$3" sa="${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}" runs items item n key since grace nb created last pr_n code cont="" page
  [ "$STALL_DETECT" = off ] && return 0
  [ "$STALL_RUN_STATES" = on ] || return 0
  [ -r "$sa/token" ] || { STALL_COMPLETE=false; return 0; }
  grace=$(( STALL_GRACE_MIN * 60 ))
  runs=""
  while :; do
    code="$(curl_bearer "$(cat "$sa/token")" -s -o /tmp/stall-runs.json -w '%{http_code}' --cacert "$sa/ca.crt" \
      "https://kubernetes.default.svc/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns?limit=200${cont:+&continue=$cont}")" || { STALL_COMPLETE=false; return 0; }
    [ "$code" = 200 ] || { STALL_COMPLETE=false; log "stall detector: cannot list PipelineRuns (HTTP $code)" >&2; return 0; }
    page="$(jq -c --arg repo "$repo" '.items[] | ((.spec.params // []) | map({key: .name, value: (.value | tostring)}) | from_entries) as $p
      | select(($p["repo-full-name"] // "") == $repo and (($p.issue // $p["pr-number"] // "") != ""))
      | {name: .metadata.name, n: (($p.issue // $p["pr-number"]) | tonumber), pending: (.spec.status == "PipelineRunPending"), done: .status.completionTime, created: .metadata.creationTimestamp,
         not_before: ((.metadata.annotations["ai-factory/not-before"] // "") | fromdateiso8601? // 0),
         quota: ((.metadata.labels["ai-factory/failure-class"] // "") != "")}' /tmp/stall-runs.json)" || { STALL_COMPLETE=false; return 0; }
    runs="${runs}${page}"$'\n'
    cont="$(jq -r '.metadata.continue // empty | @uri' /tmp/stall-runs.json)"; [ -n "$cont" ] || break
  done
  runs="$(jq -cs '.' <<<"$runs")" || { STALL_COMPLETE=false; return 0; }
  # a resume (or any run) whose not-before has passed and that still waits (the dispatcher starts it as soon as it is due)
  # the human queue (ai:needs-human) is not a stall, for run states as well
  # an unreadable queue is not an empty queue: skip the run states this tick (the heartbeat still counts the PR states)
  human="$(gh_to api --paginate "repos/${repo}/issues?labels=ai:needs-human&state=open&per_page=100" 2>/dev/null | jq -cs '[.[][] | .number]')" || { STALL_COMPLETE=false; log "stall detector: cannot read the ai:needs-human queue" >&2; return 0; }
  [ -n "$human" ] || return 0
  while IFS=$'\t' read -r n nb created; do
    [ -n "$n" ] || continue
    jq -e --argjson n "$n" 'index($n) != null' <<<"$human" >/dev/null && continue
    # the dispatcher holds a run while its task has a started, unfinished run: that is work, not a stall
    rel="$(stall_rel "$n" "$prs")"
    jq -e --argjson r "$rel" '[.[] | select((.n | IN($r[])) and (.pending | not) and (.done | not))] | length > 0' <<<"$runs" >/dev/null && continue
    # a resume after an engine limit (any label failure-class, e.g. quota or rate-limit) waits for the engine's reset by design and is not listed; another wait for an engine (all engines blocked, slots) is not visible here, so the term is long (STALL_PENDING_MIN)
    [ $(( now - nb )) -gt $(( STALL_PENDING_MIN * 60 + grace )) ] || continue
    stall_emit pending-past-not-before "$repo" "$n" "" "$(date -u -d "@$nb" +%Y-%m-%dT%H:%M:%SZ)" "$now" "run still Pending $(( (now - nb) / 60 )) min after its ai-factory/not-before (created ${created})"
  done < <(jq -r --argjson now "$now" --argjson g "$grace" '.[] | select(.pending and (.done | not) and (.quota | not) and .not_before > 0 and ($now - .not_before) > $g) | [.n, .not_before, .created] | @tsv' <<<"$runs")
  # ai:working with no unfinished run for the item (or, for an issue, for its factory pull request issue-<n>-*)
  items="$(gh_to api --paginate "repos/${repo}/issues?labels=ai:working&state=open&per_page=100" 2>/dev/null | jq -cs '[.[][] | select(any(.labels[]?; .name == "ai:needs-human") | not) | {n: .number, updated: .updated_at, pr: (.pull_request != null)}]')" || { STALL_COMPLETE=false; return 0; }
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    n="$(jq -r .n <<<"$item")"; since="$(jq -r .updated <<<"$item")"
    jq -e --argjson n "$n" 'index($n) != null' <<<"$human" >/dev/null && continue
    # the runs of the item: its own number, the factory pull request of an issue (issue-<n>-*), and for a pull request the issue of its branch (issue-<k>-*) and the
    # sibling pull requests of that issue
    rel="$(stall_rel "$n" "$prs")"
    if jq -e --argjson r "$rel" '[.[] | select((.n | IN($r[])) and (.done | not))] | length > 0' <<<"$runs" >/dev/null; then continue; fi
    last="$(jq -r --argjson r "$rel" '[.[] | select((.n | IN($r[])) and .done) | .done] | max // empty' <<<"$runs")"
    # the mirror keeps ai:working for 30 min after a finished run while the re-run CI runs (intentional hold): then the term is 30 min plus the grace;
    # an item with no finished run at all has only the grace
    hold=0; [ -n "$last" ] && { since="$last"; hold=$(( ${STALL_WORKING_HOLD_MIN:-30} * 60 )); }
    [ $(( now - $(date -d "$since" +%s) )) -gt $(( grace + hold )) ] || continue
    stall_emit working-no-run "$repo" "$n" "" "$since" "$now" "label ai:working, no unfinished run (last run ended ${last:-unknown}; label updated $(jq -r .updated <<<"$item"))"
  done < <(jq -c '.[]' <<<"$items")
}

# stall_tick: the heartbeat line with the count per state (the only thing the alert counts besides the per-item lines)
stall_tick() {
  local counts
  [ "$STALL_DETECT" = off ] && return 0
  counts="$(jq -cs --arg states "$STALL_STATES" '. as $l | $states | split(" ") | map(. as $s | {key: $s, value: ([$l[] | select(.state == $s)] | length)}) | from_entries' "$STALL_OUT" 2>/dev/null)" \
    || counts="$(jq -cn --arg states "$STALL_STATES" '$states | split(" ") | map({key: ., value: 0}) | from_entries')"
  [ -n "$counts" ] || counts='{}'
  echo "factory.stall.tick {\"mode\":\"${STALL_DETECT}\",\"run_states\":\"${STALL_RUN_STATES}\",\"counts\":${counts}}"
}

# stall_issue: the open stalls as one open issue in STALL_ISSUE_REPO (public repository: only a repository index, a number, the state and the time, no titles or text);
# rewritten only when the list changed. A failed write is logged, never fatal.
stall_issue() {
  local list body sum num cur title="Factory stalls" repos="$SWEEP_REPOS"
  [ -n "$STALL_ISSUE_REPO" ] && [ "$STALL_DETECT" != off ] || return 0
  [ "${DRY_RUN:-false}" = true ] && { log "DRY_RUN: stall issue not written"; return 0; }
  [ "$STALL_COMPLETE" = true ] || { log "stall issue: the scan was incomplete, the report is kept" >&2; return 0; }
  list="$(jq -rs --arg repos "$repos" '($repos | [splits("\\s+")] | map(select(length > 0))) as $r | map(. as $l | "| repo\(($r | index($l.repo)) // -1 | . + 1) | #\($l.n) | \($l.state) | \($l.since) |") | .[]' "$STALL_OUT" 2>/dev/null)" || return 0
  sum="$(printf '%s' "$list" | sha256sum | cut -c1-16)"
  body="$(printf '<!-- factory:stalls %s -->\nOpen stalls found by ci-sweep (observe mode). Numbers and state only.' "$sum")"
  body="${body}"$'\n\n'
  if [ -n "$list" ]; then body="${body}$(printf '| repo | number | state | since |\n|---|---|---|---|\n%s\n' "$list")"; else body="${body}No open stalls."; fi
  # only an issue of the factory App (author SWEEP_BOT) that carries our marker is ours: another issue with the same title, or a foreign one that copies the marker, is never rewritten;
  # a failed lookup is not "no issue": skip the tick instead of creating a second issue
  num="$(gh_to api --paginate "repos/${STALL_ISSUE_REPO}/issues?state=open&per_page=100" 2>/dev/null \
    | jq -rs --arg t "$title" --arg bot "$SWEEP_BOT" '[.[][] | select(.title == $t and (.pull_request | not) and .user.login == $bot and ((.body // "") | contains("<!-- factory:stalls")))] | .[0].number // empty')" \
    || { log "stall issue: cannot list the issues of ${STALL_ISSUE_REPO}" >&2; return 0; }
  num="$(printf '%s\n' "$num" | head -n1)"
  if [ -z "$num" ]; then
    [ -n "$list" ] || return 0
    gh_to api -X POST "repos/${STALL_ISSUE_REPO}/issues" -f title="$title" -f body="$body" >/dev/null 2>&1 || log "stall issue: could not create in ${STALL_ISSUE_REPO}" >&2
    return 0
  fi
  cur="$(gh_to api "repos/${STALL_ISSUE_REPO}/issues/${num}" --jq .body 2>/dev/null)" || { log "stall issue: cannot read #${num} in ${STALL_ISSUE_REPO}" >&2; return 0; }
  grep -q "factory:stalls ${sum} " <<<"$cur" && return 0
  gh_to api -X PATCH "repos/${STALL_ISSUE_REPO}/issues/${num}" -f body="$body" >/dev/null 2>&1 || log "stall issue: could not update #${num} in ${STALL_ISSUE_REPO}" >&2
}

# base_wait_at COMMENTS_JSON SHA: the time of the newest `<!-- factory:ci-base-wait SHA -->` comment (the CI fix found that the failing checks fail the same
# way on the base branch and waits for it instead of asking a person, mm#9289), else empty. base_wait_first COMMENTS_JSON: the oldest such comment of any commit
# (the wait started then). base_wait_over COMMENTS_JSON: exit 0 when that wait is older than BASE_WAIT_HOURS (default 12; the pipeline asks a person then).
base_wait_at() {
  jq -r --arg bot "$SWEEP_BOT" --arg sha "$2" '[.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:ci-base-wait " + $sha + " -->"))) | .created_at] | max // empty' <<<"$1"
}
base_wait_first() {
  jq -r --arg bot "$SWEEP_BOT" '[.[] | select(.user.login == $bot and ((.body // "") | contains("<!-- factory:ci-base-wait "))) | .created_at] | min // empty' <<<"$1"
}
base_wait_over() {
  local first; first="$(base_wait_first "$1")"; [ -n "$first" ] || return 1
  [ $(( $(date +%s) - $(date -d "$first" +%s) )) -ge $(( ${BASE_WAIT_HOURS:-${EMPTY_FIX_BASE_WAIT_HOURS:-12}} * 3600 )) ]
}

sweep_repo() {
  local repo="$1" wait_rc waited_at wait_run pending_at min_age spoke_marker followup red_all run_name marker prs pr n sha branch base checks red failed_at created_at author refresh comments tpl run started=0 now age
  prs="$(gh_to api --paginate "repos/${repo}/pulls?state=open&per_page=100" 2>/dev/null | filter_prs "$repo")" \
    || { log "$repo: cannot list pull requests" >&2; return 1; }
  now="$(date +%s)"
  while IFS= read -r pr; do
    [ -n "$pr" ] || continue
    n="$(jq -r .n <<<"$pr")"; sha="$(jq -r .sha <<<"$pr")"; branch="$(jq -r .branch <<<"$pr")"; base="$(jq -r .base <<<"$pr")"; author="$(jq -r '.author // ""' <<<"$pr")"
    checks="$(gh_to api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" 2>/dev/null | jq -cs '{check_runs: [.[].check_runs[]?]}')" || { STALL_COMPLETE=false; log "$repo#$n: cannot read checks" >&2; continue; }
    case "$branch" in issue-*) red="$(first_red_since "$checks")" ;; *) red="$(red_since "$checks")" ;; esac
    red_all="$(red_settled "$checks")"
    comments="$(gh_to api --paginate "repos/${repo}/issues/${n}/comments?per_page=100" 2>/dev/null | jq -cs 'add // []')" || { STALL_COMPLETE=false; log "$repo#$n: cannot read comments" >&2; continue; }
    stall_pr "$repo" "$pr" "$checks" "$comments" "$now"
    rereview_stale_head "$repo" "$pr" "$checks" "$comments" "$now"
    # A ci-fix run that ended while the CI was still running left the one re-run to the sweep (comment ci-rerun-pending): done first, no age wait, whatever the
    # red state (a dependency PR with a running check, a CI that settled only as cancelled): the 2 h limit must fire in every case
    if pending_at="$(rerun_pending "$comments" "$sha")"; then
      done_=$(jq -r 'if (.check_runs | length) > 0 and ([.check_runs[] | select(.status != "completed")] | length) == 0 then 1 else 0 end' <<<"$checks")
      failed_at="$(last_failed_at "$checks")"
      refresh=false; [ "${REFRESH_STALE:-true}" = true ] && case "$author" in "$SWEEP_BOT"|"renovate[bot]"|"dependabot[bot]") refresh=true ;; esac
      done_at="$(jq -r '[.check_runs[].completed_at // empty] | max // empty' <<<"$checks")"
      pend_out="$(rerun_pending_run "$repo" "$n" "$sha" "$done_" "$pending_at" "$base" "$failed_at" "$refresh" "$done_at" "$checks" 2>&1)"
      [ -z "$pend_out" ] || printf '%s\n' "$pend_out"
      pending_stuck_report "$repo" "$n" "$sha" "$done_" "$done_at" "$pending_at" "$refresh" "$failed_at" "$checks" "$pend_out" "$now"
      continue
    fi
    # a pending marker of this head that rerun_pending ignored (settled by ci-rerun / -failed / -expired, or not the bot's): say so, the sweep goes on
    jq -e --arg sha "$sha" '[.[] | select((.body // "") | contains("<!-- factory:ci-rerun-pending " + $sha + " -->"))] | length > 0' <<<"$comments" >/dev/null 2>&1 \
      && log "$repo#$n: pending marker of ${sha:0:7} is settled or not the bot's (SWEEP_BOT=${SWEEP_BOT}), the normal rules go on"
    [ -n "$red" ] || [ -n "$red_all" ] || continue
    # A draft pull request whose failed checks are all draft gates (the repository fails closed on drafts: "Draft pull request: Tests run once this PR is no longer
    # a draft", mm#10133, 2026-12-28 22:00: the fix run found nothing to fix and asked a person) waits for the end of the draft; a real failure on a draft still gets its run
    if [ "$(jq -r '.draft // false' <<<"$pr")" = true ] && draft_only_gates "$repo" "$checks"; then
      log "$repo#$n: draft pull request, the red CI of ${sha:0:7} is the draft gates only: no fix run until it is ready for review"; continue
    fi
    followup=0
    if [ -n "$red_all" ] && rerun_followup "$comments" "$sha" "$red_all"; then followup=1; red="$red_all"; fi
    [ -n "$red" ] || continue
    age=$(( now - $(date -d "$red" +%s) ))
    min_age="$MIN_AGE_MINUTES"; case "$branch" in issue-*) min_age="$FACTORY_MIN_AGE_MINUTES" ;; esac
    [ "$age" -ge $(( min_age * 60 )) ] || { log "$repo#$n: red for $((age / 60)) min, the trigger may still act"; continue; }
    # The CI fix waits for a red base branch (comment ci-base-wait of this commit): update the branch when the base moved after it; when the wait is over
    # (BASE_WAIT_HOURS) queue the fix run once more, the pipeline then asks a person. Otherwise nothing: the wait is the answer.
    waited_at="$(base_wait_at "$comments" "$sha")"
    if [ -n "$waited_at" ]; then
      failed_at="$(last_failed_at "$checks")"; [ -n "$failed_at" ] || failed_at="$red"
      if base_wait_over "$comments"; then
        if jq -e --arg bot "$SWEEP_BOT" --arg m "<!-- factory:ci-base-wait-over ${sha} -->" '[.[] | select(.user.login == $bot and ((.body // "") | contains($m)))] | length > 0' <<<"$comments" >/dev/null; then continue; fi
        if [ "$started" -ge "$MAX_START" ]; then log "$repo#$n: wait over, MAX_START reached: next tick"; continue; fi
        log "$repo#$n: waiting for the base branch longer than ${BASE_WAIT_HOURS:-${EMPTY_FIX_BASE_WAIT_HOURS:-12}} h, the fix run asks a person"
        [ "$DRY_RUN" = true ] && continue
        wait_run="pr-ci-fix-${sha}-w"
        tpl="$(kubectl_get_template)" || { log "cannot read TriggerTemplate ${TEMPLATE_NAME}" >&2; return 1; }
        run="$(render_template "$tpl" "head-sha=$sha" "event-type=check_suite" "repo-url=https://github.com/${repo}.git" "repo-full-name=$repo" \
          "pr-number=$n" "branch=$branch" "check-app=ci-sweep" "base-branch=$base" "delivery=sweepw-${sha:0:12}")" || return 1
        run="$(jq -c --arg n "$wait_run" '.metadata.name = $n' <<<"$run")" || return 1
        start_run "$run"; wait_rc=$?; case $wait_rc in
          0|2) [ "$wait_rc" = 0 ] && started=$((started + 1)); gh pr comment "$n" --repo "$repo" --body "<!-- factory:ci-base-wait-over ${sha} -->
:information_source: The base branch stayed red for more than ${BASE_WAIT_HOURS:-${EMPTY_FIX_BASE_WAIT_HOURS:-12}} h, so the automatic CI fix was queued once more: it asks a person." >/dev/null 2>&1 || log "$repo#$n: could not post the marker ci-base-wait-over" >&2 ;;
          *) return 1 ;;
        esac
        continue
      fi
      refresh=false; [ "${REFRESH_STALE:-true}" = true ] && case "$author" in "$SWEEP_BOT") refresh=true ;; esac
      if [ "$refresh" = true ] && [ "$DRY_RUN" = true ]; then
        refresh_stale_branch_dry "$repo" "$base" "$waited_at" && log "$repo#$n: the base moved while the CI fix waited, would update the branch"
      elif [ "$refresh" = true ] && refresh_stale_branch "$repo" "$n" "$sha" "$base" "$waited_at"; then
        log "$repo#$n: the base branch moved while the CI fix waited for it: branch updated, new CI runs"
      fi
      continue
    fi
    spoke_marker=""; case "$branch" in issue-*) spoke_marker="<!-- factory:ci-" ;; esac
    if factory_spoke "$comments" "$red" "$spoke_marker"; then continue; fi
    # The once-per-commit guard: a sweep marker of this very commit (the run may be pruned by now) is an answer too
    if [ "$followup" = 0 ] && jq -e --arg m "<!-- factory:ci-sweep ${sha} -->" '[.[] | select((.body // "") | contains($m))] | length > 0' <<<"$comments" >/dev/null; then continue; fi
    if [ "$started" -ge "$MAX_START" ]; then log "$repo#$n: red ${age}s without a factory comment, over MAX_START: next tick"; continue; fi
    run_name="pr-ci-fix-$sha"; marker="factory:ci-sweep"; [ "$followup" = 1 ] && { run_name="pr-ci-fix-${sha}-r2"; marker="factory:ci-sweep-rerun"; }
    log "$repo#$n ($branch): red since $red ($((age / 60)) min), the factory has not answered$([ "$followup" = 1 ] && echo " (follow-up: red again after the re-run)")"
    # A draft whose fix run is about to start: name the failed checks that are not on the draft-gate list, so a new gate of the repository shows up in the log (mm#10225, 2026-12-30:
    # three gates were missing from the list and the run ended "all failed checks are draft-only gates"). The check runs carry no text that tells a gate apart (annotations: "exit code 1").
    if [ "$(jq -r '.draft // false' <<<"$pr")" = true ]; then
      log "$repo#$n: WARN draft pull request gets a fix run, failed checks outside the draft-gate list: $(draft_unlisted_failures "$repo" "$checks")"
    fi
    failed_at="$(last_failed_at "$checks")"; [ -n "$failed_at" ] || failed_at="$red"
    created_at="$(first_failed_run_created "$repo" "$sha")"; [ -z "$created_at" ] || [[ "$created_at" > "$failed_at" ]] || failed_at="$created_at"
    # the branch is written only for the bots the sweep serves (Tekton enforced the same boundary for the fix run): a person's branch named renovate/* is not touched
    refresh=false; [ "${REFRESH_STALE:-true}" = true ] && case "$author" in "$SWEEP_BOT"|"renovate[bot]"|"dependabot[bot]") refresh=true ;; esac
    if [ "$DRY_RUN" = true ]; then
      if [ "$refresh" = true ] && refresh_stale_branch_dry "$repo" "$base" "$failed_at"; then log "$repo#$n: the base moved after the red, would update the branch instead of starting $run_name"
      elif factory_run_active "$comments" "$now"; then log "$repo#$n: another factory run is working on this pull request, the fix run waits for the next tick (no queueing behind it)"
      else log "$repo#$n: would start $run_name"; fi
      continue
    fi
    if [ "$refresh" = true ] && refresh_stale_branch "$repo" "$n" "$sha" "$base" "$failed_at"; then
      log "$repo#$n: the base branch moved after the red CI of ${sha:0:7}: branch updated, new CI runs, no fix run queued"; continue
    fi
    # The branch refresh above needs no slot; only the queued fix run waits for a running factory run of the same pull request
    if factory_run_active "$comments" "$now"; then log "$repo#$n: another factory run is working on this pull request, the fix run waits for the next tick (no queueing behind it)"; continue; fi
    tpl="$(kubectl_get_template)" || { log "cannot read TriggerTemplate ${TEMPLATE_NAME}" >&2; return 1; }
    run="$(render_template "$tpl" "head-sha=$sha" "event-type=check_suite" "repo-url=https://github.com/${repo}.git" "repo-full-name=$repo" \
      "pr-number=$n" "branch=$branch" "check-app=ci-sweep" "base-branch=$base" "delivery=sweep$([ "$followup" = 1 ] && echo 2)-${sha:0:12}")" || return 1
    [ "$followup" = 1 ] && { run="$(jq -c --arg n "$run_name" '.metadata.name = $n' <<<"$run")" || return 1; }
    start_run "$run"; case $? in
      0) log "$repo#$n: queued $run_name"; started=$((started + 1)); post_marker "$repo" "$n" "$marker" "$sha" "$red" "$followup" ;;
      2) log "$repo#$n: $run_name already exists (the run is waiting or was handled)"
         # A follow-up whose marker post failed once: the run exists, the marker is still missing, say it now so a pruned run is not queued again
         [ "$followup" = 1 ] && post_marker "$repo" "$n" "$marker" "$sha" "$red" "$followup" ;;
      *) return 1 ;;
    esac
  done < <(jq -c '.[]' <<<"$prs")
  stall_runs "$repo" "$(jq -c '.' <<<"$prs")" "$now"
}

kubectl_get_template() {
  local sa=/var/run/secrets/kubernetes.io/serviceaccount
  curl_bearer "$(cat "$sa/token")" -sf --cacert "$sa/ca.crt" \
    "https://kubernetes.default.svc/apis/triggers.tekton.dev/v1beta1/namespaces/${NAMESPACE}/triggertemplates/${TEMPLATE_NAME}"
}

main() {
  local repo rc=0
  GH_TOKEN="$(bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { log "no GitHub token" >&2; exit 1; }
  export GH_TOKEN
  : > "$STALL_OUT"
  STALL_COMPLETE=true
  for repo in $SWEEP_REPOS; do sweep_repo "$repo" || rc=1; done
  stall_tick
  # an incomplete scan (a failed repository) must not publish "no open stalls"
  [ "$rc" = 0 ] && stall_issue
  exit "$rc"
}

[ -n "${CI_SWEEP_LIB:-}" ] || main
