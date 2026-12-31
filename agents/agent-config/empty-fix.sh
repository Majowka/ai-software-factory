# The log lines that mean "the infrastructure, not the code" (one extended regex, used by empty_fix_class and ci_report_infra)
EMPTY_FIX_INFRA_RE='ECONNRESET|ETIMEDOUT|EAI_AGAIN|TLS handshake timeout|503 Service Unavailable|502 Bad Gateway|429 Too Many Requests|rate limit exceeded|no space left on device|lost communication with the server|received a shutdown signal|connection reset by peer|pull access denied|manifest unknown|toomanyrequests|ImagePullBackOff|ErrImagePull|gzip: .*unexpected end of file|early EOF|RPC failed|exceeded the maximum execution time|operation was canceled|job was canceled|devcontainer.*timed out|failed to register layer|error pulling image|failed to pull image|Cannot connect to the Docker daemon'
# ci_sentinel_regex REPO: the checks of the repository that only repeat what other jobs report (the fail-closed sentinels `CI / Backend`, `Quality Gates` ...: they turn red when a job
# they wait for is red or was cancelled). The same list as the draft gates of ci-sweep (ci-draft-gates--<owner>--<repo>.txt, one regex per line); EMPTY_FIX_SENTINEL_RE overrides it.
# Empty when there is no file or the regex is invalid. ci_report_infra / ci_report_cancelled leave such a check out of the decision, but only while at least one ordinary check is red:
# a red sentinel on its own goes to the agent as before. Trade-off (one shared list on purpose): a real failure of a listed job (Artifacts, Release, Smoke, Detect Contract) is
# not decisive while another job is red with an infra line; the re-run shows it again and then the agent gets it (mm 24-31.12: 7 of 15 ci-fix runs that only re-ran the jobs were started because of such a cascade).
ci_sentinel_regex() {
  local f ok
  [ -z "${EMPTY_FIX_SENTINEL_RE+x}" ] || { printf '%s' "$EMPTY_FIX_SENTINEL_RE"; return 0; }
  [ -n "${1:-}" ] || return 0
  f="${CI_CONFIG_DIR:-/config}/ci-draft-gates--$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
  [ -f "$f" ] || return 0
  ok="$(grep -vE '^[[:space:]]*(#|$)' "$f" | paste -sd'|' -)"
  [ -n "$ok" ] || return 0
  if [ "$(jq -en --arg r "$ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ]; then return 0; fi
  printf '%s' "$ok"
}
# ci_report_infra <ci-failures file>: exit 0 when the report is not empty and EVERY failed check in it looks like infrastructure
# (startup_failure, a known problem of the repository CI, or an infrastructure line in its log); a commit status section or a
# check that fails for any other reason is code. The pull request is then not touched by an agent: the jobs are run again.
ci_report_infra() {
  [ -s "$1" ] || return 1
  grep -q '^### Commit statuses' "$1" && return 1
  local sent; sent="$(ci_sentinel_regex "${REPO_FULL_NAME:-}")"
  # the sentinel regex goes through the environment: awk -v would interpret backslash escapes (`\.`) in it
  EF_SENT="$sent" awk -v re="$EMPTY_FIX_INFRA_RE" '
    BEGIN { sent = ENVIRON["EF_SENT"] }
    function flush() { if (n > 0 && !skip && !ok) bad = 1 }
    # an aggregate gate ("Bridge Platform Gate: failure") only repeats the jobs it waits for: it does not decide the class; so does a sentinel of the repository
    # (ci_sentinel_regex), which only counts for the decision when no ordinary check is red (n stays 0: not infra, the agent decides)
    /^### / { flush(); nm = substr($0, 5); sub(/: [a-z_]+ \(.*$/, "", nm)
      if (($0 ~ /^### [^:]* Gate: / && $0 !~ /^### Maintainer Review/) || (sent != "" && nm ~ sent)) { skip = 1; ok = 1; n_skip++; next } skip = 0; n++; ok = ($0 ~ /: startup_failure \(/); next }
    n > 0 && (/Known problem of the repository CI/ || tolower($0) ~ tolower(re)) { ok = 1 }
    END { flush(); exit (n > 0 && !bad) ? 0 : 1 }' "$1"
}
# ci_report_cancelled <ci-failures file>: exit 0 when every failed check in the report (an aggregate "... Gate" only repeats the jobs it
# waits for) was cancelled: a job that hit its time limit or was cancelled by GitHub (mm#8278: the alembic job at its 10 min limit, twice).
# The jobs are run again once per commit without an agent; a second cancellation is reported as a repeating infrastructure problem.
ci_report_cancelled() {
  local c="${1%.md}.checks"
  [ -s "$1" ] && [ -s "$c" ] || return 1
  local sent; sent="$(ci_sentinel_regex "${REPO_FULL_NAME:-}")"
  EF_SENT="$sent" awk -F'\t' 'BEGIN { sent = ENVIRON["EF_SENT"] } $1 == "status" { bad = 1; next }
       $2 ~ / Gate$/ && $2 !~ /^Maintainer Review/ { next }
       sent != "" && $2 ~ sent { next }
       { n++; if ($1 != "cancelled") bad = 1 }
       END { exit (n > 0 && !bad) ? 0 : 1 }' "$c"
}
# ci_report_gate <ci-failures file>: exit 0 when every failed check is the "Maintainer Review & Assignee Gate" (it needs a person
# to assign the issue, no code change helps) and nothing else failed.
ci_report_gate() {
  [ -s "$1" ] || return 1
  grep -q '^### Commit statuses' "$1" && return 1
  grep '^### ' "$1" | grep -qv '^### Maintainer Review & Assignee Gate:' && return 1
  grep -q '^### ' "$1"
}
empty_fix_class() {
  local v
  v="$(grep -iE '^[[:space:]*_`-]*No-change reason:' "$1" 2>/dev/null | tail -n 1 | sed -E 's/^[^:]*:[[:space:]]*//' | tr '[:upper:]' '[:lower:]' | tr -d '*_`' | awk '{print $1}' | tr -d '.,;')"
  case "$v" in
    infra|infrastructure|flaky) echo infra; return 0 ;;
    # "env" (the agent could not reproduce it) on a failure the repository lists as known flaky: re-run the jobs, do not ask a person
    env|environment|tooling) if grep -q 'Known problem of the repository CI' "$2" 2>/dev/null; then echo infra; else echo env; fi; return 0 ;;
    code) echo code; return 0 ;;
    # the failing check fails the same way on the base branch and the PR does not touch it: nothing this PR can fix (mm#7879, #8412, #8565)
    unrelated|preexisting|pre-existing|base) echo unrelated; return 0 ;;
  esac
  if grep -q 'Known problem of the repository CI' "$2" 2>/dev/null; then echo infra; return 0; fi
  if grep -qiE "$EMPTY_FIX_INFRA_RE" "$2" 2>/dev/null; then
    echo infra; return 0
  fi
  echo code
}
# ci_refresh_stale_branch <repo> <sha> <failed-at> [pr-number]: when the base branch has a commit newer than <failed-at> (ISO time the newest
# real failure completed; cancel-ok checks are not failures), merge the base into the pull request branch through GitHub (update-branch). A re-run
# of failed jobs reuses the OLD merge commit, so it stays red when the base was the cause (mm 2026-12-21: develop failed type-check, 9 pull requests
# red, re-runs red until update-branch). New CI starts on the new commit. With <pr-number> only that pull request is updated (a commit can belong to
# several pull requests: the caller's identity is kept), without it the first open one of this repository.
# Exit 0: branch updated. 1: not stale / no such open pull request / GitHub refused (conflict, no access).
ci_refresh_stale_branch() {
  local pr number base base_date
  [ -n "$3" ] || return 1
  pr="$(gh api "repos/$1/commits/$2/pulls" 2>/dev/null | jq -r --arg s "$2" --arg r "$1" --arg n "${4:-}" 'first(.[]? | select(.state == "open" and .head.sha == $s and .head.repo.full_name == $r and ($n == "" or (.number | tostring) == $n))) | "\(.number) \(.base.ref)"' 2>/dev/null)" || return 1
  [ -n "$pr" ] && [ "$pr" != null ] || return 1
  number="${pr%% *}"; base="${pr#* }"
  base_date="$(gh api "repos/$1/commits/$base" --jq .commit.committer.date 2>/dev/null)" || return 1
  [ -n "$base_date" ] && [[ "$base_date" > "$3" ]] || return 1
  gh api -X PUT "repos/$1/pulls/${number}/update-branch" -f expected_head_sha="$2" >/dev/null 2>&1
}
# empty_fix_refresh <repo> <sha> [pr-number]: ci_refresh_stale_branch with the failure time of the commit (newest real failure: a cancelled check
# on the repository's ci-cancel-ok list is not one). Also used where a re-run was already made (the base moved after it, so asking a person is wrong).
# REFRESH_STALE=false switches it off. Exit 0: branch updated.
empty_fix_refresh() {
  [ "${REFRESH_STALE:-true}" = true ] || return 1
  local cok ok="" failed_at created_at
  cok="${CI_CONFIG_DIR:-/config}/ci-cancel-ok--$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
  if [ -f "$cok" ]; then ok="$(grep -vE '^[[:space:]]*(#|$)' "$cok" | paste -sd'|' -)"; fi
  if [ -n "$ok" ] && [ "$(jq -en --arg r "$ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ]; then ok=""; fi
  failed_at="$(gh api --paginate "repos/$1/commits/$2/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null \
    | jq -rs --arg ok "$ok" '[.[] | select(.app.slug == "github-actions" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not)) | .completed_at // empty] | max // empty' 2>/dev/null)" || return 1
  # the merge commit of a re-run is the one of the oldest failed run (a re-run finishes later but does not rebuild it): the base moved since THEN is what counts
  created_at="$(gh api --paginate "repos/$1/actions/runs?head_sha=$2&per_page=100" 2>/dev/null | jq -rs '[.[].workflow_runs[]? | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure") | .created_at] | if length == 0 then empty else min end' 2>/dev/null)" || created_at=""
  [ -z "$created_at" ] || [ -z "$failed_at" ] || [[ "$created_at" > "$failed_at" ]] || failed_at="$created_at"
  ci_refresh_stale_branch "$1" "$2" "$failed_at" "${3:-}"
}
# ci_sweep_covers <repo> <pr-number>: the ci-sweep CronJob looks at this pull request (same rules as filter_prs in agents/ci-sweep/ci-sweep.sh: a repository of
# SWEEP_REPOS (default Majowka/mesh-manager, as cronjob-ci-sweep.yaml), branch renovate/*, dependabot/* or issue-* opened by the factory bot). Only such a PR can
# be left to the sweep (ci-rerun-pending); for any other the run keeps waiting for the CI itself. Unreadable PR: not covered (the safe, old behaviour).
ci_sweep_covers() {
  local repos="${SWEEP_REPOS:-Majowka/mesh-manager}" r info
  case " $repos " in *" $1 "*) ;; *) return 1 ;; esac
  info="$(gh api "repos/$1/pulls/$2" --jq '[.head.ref, .user.login, .head.repo.full_name] | @tsv' 2>/dev/null)" || return 1
  r="$(awk -F'\t' -v repo="$1" -v bot="${SWEEP_BOT:-klaudiuszai[bot]}" '$3 != repo { next } $1 ~ /^(renovate|dependabot)\// { print "yes" } $1 ~ /^issue-/ && $2 == bot { print "yes" }' <<<"$info")"
  [ -n "$r" ]
}

# empty_fix_rerun <repo> <sha> [pr-number]: run the failed jobs of the GitHub Actions workflow runs of a commit again, once per workflow run.
# GitHub refuses "rerun-failed-jobs" (HTTP 403 "... still in progress") until EVERY job of that run has ended, and a long CI keeps
# running for tens of minutes after the first job failed (mm PRs 8288, 8300 on 2026-12-19: asked a person, the run ended 41 min after
# the red job and the later re-run was green). So a refused POST on a run that is not completed is retried every EMPTY_FIX_RERUN_POLL s
# (default 30) for at most EMPTY_FIX_RERUN_WAIT s (default 1500: the task has 1h25m and the agent steps stop 20 min before it) per call; the GitHub error goes to stderr for the run log.
# Exit 0: at least one run restarted. 1: nothing to re-run or the API refused (no Actions access). 2: a run was still in progress when the wait ended.
# 3: no run was restarted, the branch was merged with the moved base (ci_refresh_stale_branch) and new CI runs on the new commit: callers must not say "re-run".
empty_fix_rerun() {
  local ids id n=0 pend=0 out status deadline
  local wait_max="${EMPTY_FIX_RERUN_WAIT:-1500}" poll="${EMPTY_FIX_RERUN_POLL:-30}"
  # a cancelled check on the repository's ci-cancel-ok list (ci-failures.sh) is not a failure: its workflow is not re-run for it
  local cok ok=""
  cok="${CI_CONFIG_DIR:-/config}/ci-cancel-ok--$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
  if [ -f "$cok" ]; then ok="$(grep -vE '^[[:space:]]*(#|$)' "$cok" | paste -sd'|' -)"; fi
  if [ -n "$ok" ] && [ "$(jq -en --arg r "$ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ]; then ok=""; fi
  ids="$(gh api --paginate "repos/$1/commits/$2/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null \
    | jq -r --arg ok "$ok" 'select(.app.slug == "github-actions" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not)) | .details_url' 2>/dev/null \
    | grep -oE '/actions/runs/[0-9]+' | cut -d/ -f4 | sort -u)" || return 1
  # the base moved after the newest real failure: the branch is updated instead (a re-run would reuse the old merge commit)
  if [ -n "$ids" ] && empty_fix_refresh "$1" "$2" "${3:-}"; then echo "empty_fix_rerun: base moved after the red CI, branch updated" >&2; return 3; fi
  deadline=$((SECONDS + wait_max))
  for id in $ids; do
    while :; do
      if out="$(gh api -X POST "repos/$1/actions/runs/${id}/rerun-failed-jobs" 2>&1)"; then n=$((n + 1)); break; fi
      echo "empty_fix_rerun: run ${id}: ${out:0:300}" >&2
      status="$(gh api "repos/$1/actions/runs/${id}" --jq .status 2>/dev/null || true)"
      case "$status" in completed|"") break ;; esac   # a completed run refused for another reason (no Actions access): not waited for
      if [ "$SECONDS" -ge "$deadline" ]; then pend=1; break; fi
      sleep "$poll"
    done
  done
  # some runs were re-run but another still ran at the deadline: with EMPTY_FIX_PARTIAL_PENDING=1 (the ci-sweep covers this PR) the answer is "still running" (2),
  # so the sweep re-runs the rest once the CI ends (it skips the runs that already have a second attempt); otherwise the re-runs made count
  [ "$n" -gt 0 ] && [ "$pend" = 1 ] && [ "${EMPTY_FIX_PARTIAL_PENDING:-0}" = 1 ] && return 2
  [ "$n" -gt 0 ] && return 0
  [ "$pend" = 1 ] && return 2
  return 1
}
# ci_fix_attempts COMMENTS_JSON [MAX_PER_COMMIT] [MAX_PER_PR]: the automatic CI fix attempts used on a pull request (the comments `<!-- factory:ci-fix -->` of the factory, one per run).
# Not an attempt: a run that only waited for a red base branch (`ci-base-wait`), and a run that changed no code and only started the failed jobs again (`ci-rerun SHA`), waits for the
# CI to end (`ci-rerun-pending SHA`) or updated the branch with the moved base (`ci-refresh SHA`): at most MAX_PER_COMMIT (default 3, MAX_CI_RERUNS_PER_COMMIT) of them per commit and
# MAX_PER_PR (default 6, MAX_CI_RERUNS_PER_PR) per pull request; beyond that they count, so a failure that is taken for a flake again and again still ends with a person
# (mm#10240, 2026-12-31: attempt 2 of 2 went to a flaky test that passed on develop). Prints the number; exit 1 when the JSON cannot be read.
ci_fix_attempts() {
  jq -r --argjson maxc "${2:-${MAX_CI_RERUNS_PER_COMMIT:-3}}" --argjson maxp "${3:-${MAX_CI_RERUNS_PER_PR:-6}}" '
    [.[] | select(.user.type == "Bot" and ((.body // "") | contains("<!-- factory:ci-fix -->")) and (((.body // "") | contains("<!-- factory:ci-base-wait ")) | not))
         | {sha: (((.body // "") | capture("<!-- factory:ci-(rerun-pending|rerun|refresh) (?<s>[0-9a-f]{7,40}) -->") | .s)? // null)}] as $a
    | ([$a[] | select(.sha == null)] | length) as $code
    | ([$a[] | select(.sha != null)] | length) as $re
    | ([$a[] | select(.sha != null)] | group_by(.sha) | map([length, $maxc] | min) | add // 0) as $free
    | $code + $re - ([$free, $maxp] | min)' <<<"$1" 2>/dev/null
}
# empty_fix_base_wait <repo> <pr-number>: the failing checks fail the same way on the base branch (class "unrelated"), so nothing in the pull request can
# fix them, but the base is expected to become green (mm#9289, 2026-12-22: develop was red for hours, the PR got ai:needs-human at once and merged
# 5 h later after a plain merge of develop). Exit 0: wait (no person asked): the first wait, or the first `<!-- factory:ci-base-wait -->` comment of the
# pull request is younger than BASE_WAIT_HOURS, else EMPTY_FIX_BASE_WAIT_HOURS (default 12; the sweep reads the same pair, set it in BOTH the pr-comment-agent pipeline and the ci-sweep CronJob or in neither, nothing wires it today). The sweep (ci-sweep.sh) updates the branch when the base moves. Exit 1: the wait is over,
# or the comments cannot be read: a person is asked as before. EMPTY_FIX_BASE_WAIT_HOURS=0 switches the wait off.
empty_fix_base_wait() {
  local hours="${BASE_WAIT_HOURS:-${EMPTY_FIX_BASE_WAIT_HOURS:-12}}" first c info
  [ "$hours" -gt 0 ] 2>/dev/null || return 1
  # Only a pull request the sweep serves can be woken when the base moves or the wait ends: for any other the wait would never end, a person is asked at once
  ci_sweep_covers "$1" "$2" || return 1
  # ... and only a factory PR (issue-* of the bot): the timeout fix run of a dependency PR of a person exits at author-not-allowed without asking anyone
  info="$(gh api "repos/$1/pulls/$2" --jq '[.head.ref, .user.login] | @tsv' 2>/dev/null)" || return 1
  [ "$(awk -F'\t' -v bot="${SWEEP_BOT:-klaudiuszai[bot]}" '$1 ~ /^issue-/ && $2 == bot { print "yes" }' <<<"$info")" = yes ] || return 1
  c="$(gh api --paginate "repos/$1/issues/$2/comments?per_page=100" 2>/dev/null | jq -cs 'add // []' 2>/dev/null)" || return 1
  [ -n "$c" ] || return 1
  first="$(jq -r '[.[] | select(.user.type == "Bot" and ((.body // "") | contains("<!-- factory:ci-base-wait "))) | .created_at] | min // empty' <<<"$c" 2>/dev/null)" || return 1
  [ -n "$first" ] || return 0
  [ $(( $(date +%s) - $(date -d "$first" +%s) )) -lt $(( hours * 3600 )) ]
}
