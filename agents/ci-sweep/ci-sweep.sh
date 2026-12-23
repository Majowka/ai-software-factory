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
  local repo="$1" wait_rc waited_at wait_run min_age spoke_marker followup red_all run_name marker prs pr n sha branch base checks red failed_at author refresh comments tpl run started=0 now age
  prs="$(gh api --paginate "repos/${repo}/pulls?state=open&per_page=100" 2>/dev/null | filter_prs "$repo")" \
    || { log "$repo: cannot list pull requests" >&2; return 1; }
  now="$(date +%s)"
  while IFS= read -r pr; do
    [ -n "$pr" ] || continue
    n="$(jq -r .n <<<"$pr")"; sha="$(jq -r .sha <<<"$pr")"; branch="$(jq -r .branch <<<"$pr")"; base="$(jq -r .base <<<"$pr")"; author="$(jq -r '.author // ""' <<<"$pr")"
    checks="$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" 2>/dev/null | jq -cs '{check_runs: [.[].check_runs[]?]}')" || { log "$repo#$n: cannot read checks" >&2; continue; }
    case "$branch" in issue-*) red="$(first_red_since "$checks")" ;; *) red="$(red_since "$checks")" ;; esac
    red_all="$(red_settled "$checks")"
    [ -n "$red" ] || [ -n "$red_all" ] || continue
    comments="$(gh api --paginate "repos/${repo}/issues/${n}/comments?per_page=100" 2>/dev/null | jq -cs 'add // []')" || { log "$repo#$n: cannot read comments" >&2; continue; }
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
    failed_at="$(last_failed_at "$checks")"; [ -n "$failed_at" ] || failed_at="$red"
    # the branch is written only for the bots the sweep serves (Tekton enforced the same boundary for the fix run): a person's branch named renovate/* is not touched
    refresh=false; [ "${REFRESH_STALE:-true}" = true ] && case "$author" in "$SWEEP_BOT"|"renovate[bot]"|"dependabot[bot]") refresh=true ;; esac
    if [ "$DRY_RUN" = true ]; then
      if [ "$refresh" = true ] && refresh_stale_branch_dry "$repo" "$base" "$failed_at"; then log "$repo#$n: the base moved after the red, would update the branch instead of starting $run_name"
      else log "$repo#$n: would start $run_name"; fi
      continue
    fi
    if [ "$refresh" = true ] && refresh_stale_branch "$repo" "$n" "$sha" "$base" "$failed_at"; then
      log "$repo#$n: the base branch moved after the red CI of ${sha:0:7}: branch updated, new CI runs, no fix run queued"; continue
    fi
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
