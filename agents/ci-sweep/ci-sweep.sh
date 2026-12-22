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

# curl_bearer TOKEN [curl args]: curl with the Authorization header read from a 0600 temp file (-H @file), so the token never
# shows in the process list (argv); the file is removed right after the call. printf is a builtin: no argv either.
if ! declare -F curl_bearer >/dev/null; then
curl_bearer() {
  local _t="$1" _hf _rc; shift
  _hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$_t" > "$_hf" || { rm -f "$_hf"; return 1; }
  curl -q -H @"$_hf" "$@"; _rc=$?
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
    '[.[] | select(.user.login == $bot and .created_at >= $since and (((.body // "") | (contains("<!-- factory:ci-refresh ") or contains("the base branch moved after the red CI of"))) | not) and ($marker == "" or ((.body // "") | contains($marker))))] | length > 0' <<<"$1" >/dev/null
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
    '[.[][] | select(((.head.ref | test("^(renovate|dependabot)/")) or ((.head.ref | test("^issue-")) and .user.login == $bot)) and .head.repo.full_name == $repo) | {n: .number, sha: .head.sha, branch: .head.ref, base: .base.ref, author: .user.login}]'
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
  gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post the marker ${marker}" >&2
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
  gh api --paginate "repos/$1/actions/runs?head_sha=$2&per_page=100" 2>/dev/null | jq -rs '[.[].workflow_runs[]? | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure") | .created_at] | if length == 0 then empty else min end' 2>/dev/null
}

# refresh_stale_branch REPO N SHA BASE FAILED: the base branch moved after the failed check of SHA completed (FAILED = ISO time, see last_failed_at), so the red may
# be caused by the base (mm 2026-12-21: develop failed type-check, 9 PRs red; a re-run reuses the old merge commit and stays red).
# The branch is merged with the base through GitHub (update-branch, expected_head_sha = SHA); new CI starts on the new commit, no fix run is queued.
# Exit 0: branch updated. 1: not stale, or GitHub refused (conflict, no access): go on as before.
refresh_stale_branch() {
  local base_date
  base_date="$(gh api "repos/$1/commits/$4" --jq .commit.committer.date 2>/dev/null)" || return 1
  [ -n "$base_date" ] && [[ "$base_date" > "$5" ]] || return 1
  gh api -X PUT "repos/$1/pulls/$2/update-branch" -f expected_head_sha="$3" >/dev/null 2>&1
}

refresh_stale_branch_dry() { local d; d="$(gh api "repos/$1/commits/$2" --jq .commit.committer.date 2>/dev/null)" || return 1; [ -n "$d" ] && [[ "$d" > "$3" ]]; }

# cancel_ok_regex REPO: the checks of the repository that may end as `cancelled` (ci-cancel-ok--<owner>--<repo>.txt, one regex per line, the same
# file as ci-failures.sh / empty_fix_rerun); empty when there is no file or the regex is invalid (an invalid list hides nothing)
cancel_ok_regex() {
  local f ok
  f="${CI_CONFIG_DIR:-/config}/ci-cancel-ok--$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
  [ -f "$f" ] || return 0
  ok="$(grep -vE '^[[:space:]]*(#|$)' "$f" | paste -sd'|' -)"
  [ -n "$ok" ] || return 0
  if [ "$(jq -en --arg r "$ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ]; then return 0; fi
  printf '%s' "$ok"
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
  local repo="$1" n="$2" sha="$3" done_="$4" pending_at="$5" base="${6:-}" failed_at="${7:-}" refresh="${8:-false}" done_at="${9:-}" ids id att cok ok=0 refused=0 age body kind="" cr
  local max="${PENDING_MAX_MINUTES:-120}" end_ts
  # CI that ended: the limit is measured to the end of the CI (a sweep tick a little later must not turn a re-run in time into "did not end"); CI still running: to now
  end_ts="$(date +%s)"; [ "$done_" = 1 ] && [ -n "$done_at" ] && end_ts="$(date -d "$done_at" +%s)"
  age=$(( end_ts - $(date -d "$pending_at" +%s) ))
  # CI ended and nothing failed any more (re-run by hand and green): settled, no comment, no label, whatever the age
  if [ "$done_" = 1 ]; then
    cr="$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null)" || return 0
    # an allowlisted cancelled check (ci-cancel-ok) is not a failure: only that left = settled, like green
    cok="$(cancel_ok_regex "$repo")"
    jq -e --arg ok "$cok" 'select((.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled", "action_required")) and ((.conclusion == "cancelled" and $ok != "" and (.name // "" | test($ok))) | not))' <<<"$cr" >/dev/null 2>&1 || return 0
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
    for id in $ids; do
      if [ "$DRY_RUN" = true ]; then ok=1; continue; fi
      # a run that already has a second attempt was re-run by the factory (partial re-run before the wait ended): one re-run per case
      # an unreadable run is not re-run blind (it may already have its retry): counted as refused, so a person is asked
      att="$(gh api "repos/${repo}/actions/runs/${id}" --jq '.run_attempt // 1' 2>/dev/null)" || { refused=1; log "$repo#$n: run ${id}: attempt unreadable, not re-run" >&2; continue; }
      [ "${att:-1}" -gt 1 ] 2>/dev/null && continue
      gh api -X POST "repos/${repo}/actions/runs/${id}/rerun-failed-jobs" >/dev/null 2>&1 && ok=1 || { refused=1; log "$repo#$n: run ${id} could not be re-run" >&2; }
    done
    # a refused run stays red and the success marker would end the pending check: with any refusal a person is asked
    if [ "$ok" = 1 ] && [ "$refused" = 0 ]; then
      log "$repo#$n: CI of ${sha:0:7} ended, the pending re-run of the failed jobs$([ "$DRY_RUN" = true ] && echo " (dry run: not started)")"
      [ "$DRY_RUN" = true ] && return 0
      body="<!-- factory:ci-rerun ${sha} -->
:information_source: **No changes, reason: infrastructure or a flaky check, not caused by this pull request.** The CI of \`${sha:0:7}\` has ended, so the failed CI jobs were started again (the re-run waited for the end of the CI). If they fail again, a person is asked."
      gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post the re-run marker" >&2
      return 0
    fi
    kind=ci-rerun-failed
    body=":x: **No changes, reason: the failed jobs could not be started again (no Actions access or no GitHub Actions job)** after the CI of \`${sha:0:7}\` ended, so this pull request needs a person."
  else
    return 0
  fi
  log "$repo#$n: ${kind} for ${sha:0:7}: a person is asked"
  [ "$DRY_RUN" = true ] && return 0
  body="<!-- factory:${kind} ${sha} -->
${body}"
  gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1 || { sleep "${MARKER_RETRY_SLEEP:-5}"; gh pr comment "$n" --repo "$repo" --body "$body" >/dev/null 2>&1; } || log "$repo#$n: could not post ${kind}" >&2
  gh api -X POST "repos/${repo}/issues/${n}/labels" -f 'labels[]=ai:needs-human' >/dev/null 2>&1 || log "$repo#$n: could not set ai:needs-human" >&2
  return 0
}

sweep_repo() {
  local repo="$1" pending_at min_age spoke_marker followup red_all run_name marker prs pr n sha branch base checks red failed_at created_at author refresh comments tpl run started=0 now age
  prs="$(gh api --paginate "repos/${repo}/pulls?state=open&per_page=100" 2>/dev/null | filter_prs "$repo")" \
    || { log "$repo: cannot list pull requests" >&2; return 1; }
  now="$(date +%s)"
  while IFS= read -r pr; do
    [ -n "$pr" ] || continue
    n="$(jq -r .n <<<"$pr")"; sha="$(jq -r .sha <<<"$pr")"; branch="$(jq -r .branch <<<"$pr")"; base="$(jq -r .base <<<"$pr")"; author="$(jq -r '.author // ""' <<<"$pr")"
    checks="$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" 2>/dev/null | jq -cs '{check_runs: [.[].check_runs[]?]}')" || { log "$repo#$n: cannot read checks" >&2; continue; }
    case "$branch" in issue-*) red="$(first_red_since "$checks")" ;; *) red="$(red_since "$checks")" ;; esac
    red_all="$(red_settled "$checks")"
    comments="$(gh api --paginate "repos/${repo}/issues/${n}/comments?per_page=100" 2>/dev/null | jq -cs 'add // []')" || { log "$repo#$n: cannot read comments" >&2; continue; }
    # A ci-fix run that ended while the CI was still running left the one re-run to the sweep (comment ci-rerun-pending): done first, no age wait, whatever the
    # red state (a dependency PR with a running check, a CI that settled only as cancelled): the 2 h limit must fire in every case
    if pending_at="$(rerun_pending "$comments" "$sha")"; then
      done_=$(jq -r 'if (.check_runs | length) > 0 and ([.check_runs[] | select(.status != "completed")] | length) == 0 then 1 else 0 end' <<<"$checks")
      failed_at="$(last_failed_at "$checks")"
      refresh=false; [ "${REFRESH_STALE:-true}" = true ] && case "$author" in "$SWEEP_BOT"|"renovate[bot]"|"dependabot[bot]") refresh=true ;; esac
      rerun_pending_run "$repo" "$n" "$sha" "$done_" "$pending_at" "$base" "$failed_at" "$refresh" "$(jq -r '[.check_runs[].completed_at // empty] | max // empty' <<<"$checks")"; continue
    fi
    [ -n "$red" ] || [ -n "$red_all" ] || continue
    followup=0
    if [ -n "$red_all" ] && rerun_followup "$comments" "$sha" "$red_all"; then followup=1; red="$red_all"; fi
    [ -n "$red" ] || continue
    age=$(( now - $(date -d "$red" +%s) ))
    min_age="$MIN_AGE_MINUTES"; case "$branch" in issue-*) min_age="$FACTORY_MIN_AGE_MINUTES" ;; esac
    [ "$age" -ge $(( min_age * 60 )) ] || { log "$repo#$n: red for $((age / 60)) min, the trigger may still act"; continue; }
    spoke_marker=""; case "$branch" in issue-*) spoke_marker="<!-- factory:ci-" ;; esac
    if factory_spoke "$comments" "$red" "$spoke_marker"; then continue; fi
    # The once-per-commit guard: a sweep marker of this very commit (the run may be pruned by now) is an answer too
    if [ "$followup" = 0 ] && jq -e --arg m "<!-- factory:ci-sweep ${sha} -->" '[.[] | select((.body // "") | contains($m))] | length > 0' <<<"$comments" >/dev/null; then continue; fi
    if [ "$started" -ge "$MAX_START" ]; then log "$repo#$n: red ${age}s without a factory comment, over MAX_START: next tick"; continue; fi
    run_name="pr-ci-fix-$sha"; marker="factory:ci-sweep"; [ "$followup" = 1 ] && { run_name="pr-ci-fix-${sha}-r2"; marker="factory:ci-sweep-rerun"; }
    log "$repo#$n ($branch): red since $red ($((age / 60)) min), the factory has not answered$([ "$followup" = 1 ] && echo " (follow-up: red again after the re-run)")"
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
  for repo in $SWEEP_REPOS; do sweep_repo "$repo" || rc=1; done
  exit "$rc"
}

[ -n "${CI_SWEEP_LIB:-}" ] || main
