#!/usr/bin/env bash
set -uo pipefail
repo="$1"; sha="$2"; out="$3"; lines="${CI_LOG_LINES:-150}"; max_bytes="${CI_REPORT_MAX_BYTES:-60000}"; wait_s="${CI_WAIT_SECONDS:-0}"
: > "$out"
known="${CI_CONFIG_DIR:-/config}/ci-known--$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
# .factory/factory.yaml (mode enforce, bundle checked against the load task's result): its ci.known_failures replace
# the agent-config key, and ci.wait_seconds can make the wait for running checks longer (never shorter than the caller's)
if [ -n "${FACTORY_CONFIG:-}" ] && fc="$(python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" export "${FACTORY_BUNDLE_DIR:-/workspace/factory}" --expect "$FACTORY_CONFIG" \
     --operator /config/factory-config.env --operator /config/review.env --operator /config/routing.env --operator /config/skills.env 2>/dev/null)" \
   && [ "$(jq -r .mode <<<"$fc")" = enforce ]; then
  if [ -n "$(jq -r .ci_known <<<"$fc")" ]; then
    known="$(mktemp)"; jq -j .ci_known <<<"$fc" > "$known"
    echo "Known CI failures from .factory/factory.yaml"
  fi
  fw="$(jq -r '.config.ci.wait_seconds // 0' <<<"$fc")"
  [ "$fw" -gt "$wait_s" ] 2>/dev/null && wait_s="$fw"
fi
# ci-cancel-ok--<owner>--<repo>.txt: one regex per line on check names whose `cancelled` conclusion is not a failure (a job that GitHub cancels
# by its own concurrency group when a newer run starts, mm "Task-ID Collision Guard": 7 ci-fix runs without a push on 2026-12-20 had only
# this one at the head). Only `cancelled` is ignored; such a check that fails still counts. Without the file nothing changes.
cancel_ok=""
cok="${CI_CONFIG_DIR:-/config}/ci-cancel-ok--$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').txt"
[ -f "$cok" ] && cancel_ok="$(grep -vE '^[[:space:]]*(#|$)' "$cok" | paste -sd'|' -)"
# an invalid regex would make every jq filter below abort and hide all failures: then the list is ignored (a cancelled check counts as red)
if [ -n "$cancel_ok" ] && ! jq -en --arg r "$cancel_ok" '"x" | test($r)' >/dev/null 2>&1; then
  [ "$(jq -en --arg r "$cancel_ok" '"x" | test($r)' 2>&1 >/dev/null | wc -l)" -gt 0 ] && { echo "ci-cancel-ok list ignored: not a valid regular expression" >&2; cancel_ok=""; }
fi
cap="${CI_WAIT_CAP_SECONDS:-0}"; grace="${CI_WAIT_AFTER_FAILURE_SECONDS:-180}"
if [ "$cap" -gt 0 ] && [ "$wait_s" -gt "$cap" ]; then wait_s="$cap"; fi
# ci_log_trim: a job log without its closing noise (the "Post job cleanup" steps, "Cleaning up orphan processes", "Complete job")
ci_log_trim() { awk '/^##\[group\](Post job cleanup|Complete job)/ { exit } /^(Post job cleanup\.|Cleaning up orphan processes)/ { exit } { print }'; }
# ci_log_errors: the ##[error] lines of a job log with 6 lines before each, at most 80 lines
ci_log_errors() { grep --no-group-separator -B6 -F -- '##[error]' | head -n 80; }
# ci_log_failed_tests: the lines that NAME a failed test (Go `--- FAIL: TestX`, `FAIL<TAB>package`, pytest `FAILED path::test` / `ERROR path::test`, vitest `FAIL path > name`, `× name`, `panic:`, DATA RACE),
# without duplicates, at most 60. A `go test -v ./...` log runs on for thousands of lines after the failed test, so its tail and its ##[error] line ("exit code 1") never name it (mm#10240, #9892).
ci_log_failed_tests() { grep -E -- '^[[:space:]]*(--- FAIL: |=== FAIL|FAIL[[:space:]]|FAILED |ERROR [A-Za-z0-9_./-]+::|×[[:space:]]|✗[[:space:]]|✕[[:space:]]|panic: |WARNING: DATA RACE)|^FAIL$' | awk '!seen[$0]++' | head -n 60; }
list_runs() { gh api --paginate "repos/${repo}/commits/${sha}/check-runs?per_page=100" --jq '.check_runs[]' 2>/dev/null | jq -s '.'; }
runs="$(list_runs)" || { echo "Cannot list check runs of ${sha} (GitHub App needs Checks: read)"; exit 0; }
while [ "$wait_s" -gt 0 ] && [ "$(printf '%s' "$runs" | jq '[.[] | select(.status != "completed")] | length')" -gt 0 ]; do
  if [ "$wait_s" -gt "$grace" ] && printf '%s' "$runs" | jq -e --arg ok "$cancel_ok" 'any(.[]; .status == "completed" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not))' >/dev/null; then
    echo "A check has failed already: waiting at most ${grace}s for the others"; wait_s="$grace"
  fi
  echo "Waiting for running checks of ${sha} (${wait_s}s left)"
  sleep 30; wait_s=$((wait_s - 30))
  runs="$(list_runs)" || exit 0
done
# The newest run per check name. A `skipped` run (another workflow's job of the same name that did not apply, mm#8324: "Test Suite" skipped
# at 01:35, started AFTER the red one of 01:31) is not a re-run and must not hide a failed run of that name: skipped runs only count when
# nothing else of that name exists. A cancelled run of a check on the cancel-ok list is dropped BEFORE the newest run is chosen, so a newer
# concurrency cancellation does not hide an earlier real failure of the same check.
CI_LATEST='def latest_runs: [.[] | select(((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not))] | [group_by(.name)[] | (map(select(.conclusion != "skipped")) as $r | if ($r | length) > 0 then $r else . end) | max_by(.started_at // "")][]; '
# One line on the state of all checks (<output file without .md>.summary): the review reads it, so "nothing failed" is not
# confused with "nothing finished" (a check still running is not green)
CI_SUMMARY='[latest_runs] as $l
  | ([$l[] | select(.status == "completed" and (.conclusion | IN("failure", "timed_out", "action_required", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not))] | length) as $f
  | ([$l[] | select(.status != "completed")]) as $p
  | "\($l | length) check(s): \([$l[] | select(.conclusion == "success")] | length) passed, \($f) failed, \($p | length) still running"
    + (if ($p | length) > 0 then " (" + ($p | map(.name) | join(", ")) + ")" else "" end)'
printf '%s' "$runs" | jq -r --arg ok "$cancel_ok" "$CI_LATEST$CI_SUMMARY" > "${out%.md}.summary" 2>/dev/null || : > "${out%.md}.summary"
# Latest run per check name (a re-run that passed hides the older failure), only the failed ones
CI_FAILED_SEL='latest_runs | select(.status == "completed" and (.conclusion | IN("failure", "timed_out", "action_required", "startup_failure", "cancelled")) and ((.conclusion == "cancelled" and $ok != "" and (.name | test($ok))) | not))'
failed="$(printf '%s' "$runs" | jq -c --arg ok "$cancel_ok" "$CI_LATEST""[$CI_FAILED_SEL] | .[]")"
# An API error (for example 403: the App lacks "Commit statuses: read") is not a failed status: it is said on stderr and
# leaves the report empty; the approval re-reads the statuses itself and then says why it does not approve
if statuses="$(gh api "repos/${repo}/commits/${sha}/status" --jq '.statuses[] | select(.state == "failure" or .state == "error") | "- **\(.context)**: \(.state), \(.description // "") \(.target_url // "")"' 2>&1)"; then :
else echo "Cannot read the commit statuses of ${sha} (GitHub App needs Commit statuses: read): $(printf '%s' "$statuses" | head -c 200)" >&2; statuses=""; fi
# Machine-readable inventory of what is red, written BEFORE the report is cut at max_bytes (<report without .md>.checks): one "conclusion<TAB>name"
# line per failed check and a "status<TAB>-" line when a commit status failed. empty-fix.sh classifies from this file, never from the report text
# (a long log can cut the report, and a log line can look like a check header).
{ [ -z "$failed" ] || printf '%s\n' "$failed" | jq -r '[.conclusion, .name] | @tsv'; [ -z "$statuses" ] || printf 'status\t-\n'; } > "${out%.md}.checks" 2>/dev/null || : > "${out%.md}.checks"
[ -n "$failed" ] || [ -n "$statuses" ] || exit 0
{
  printf 'Failed checks of commit %s:\n' "$sha"
  while IFS= read -r run; do
    [ -n "$run" ] || continue
    id="$(jq -r .id <<<"$run")"
    printf '\n### %s: %s (%s)\n%s\n' "$(jq -r .name <<<"$run")" "$(jq -r .conclusion <<<"$run")" "$(jq -r '.app.slug // "?"' <<<"$run")" "$(jq -r '.html_url // ""' <<<"$run")"
    # A cancelled job in the newest run of its name is mostly a job that hit its time limit (mm 11-13.12: every such case): the agent must see it,
    # a summary gate alone hides it
    if [ "$(jq -r .conclusion <<<"$run")" = cancelled ]; then
      printf '\n> [!NOTE]\n> The newest run of the check "%s" was cancelled (a job time limit or a newer push), it did not pass. Look in the log for a time-limit message before deciding.\n' "$(jq -r .name <<<"$run")"
    fi
    jq -r '[.output.title, .output.summary] | map(select(. != null and . != "")) | join("\n")' <<<"$run" | head -c 4000
    gh api "repos/${repo}/check-runs/${id}/annotations?per_page=50" \
      --jq '.[] | "- \(.annotation_level) \(.path):\(.start_line): \(.title // "") \(.message)"' 2>/dev/null | head -n 50 || true
    if [ "$(jq -r '.app.slug // ""' <<<"$run")" = "github-actions" ]; then
      # For GitHub Actions the check run id is the job id. Timestamps and colour codes are noise for the agent.
      # The tail of a job log is often only "Post job cleanup" / "Complete job" (mm PR 7131: no error in the 150 lines, no
      # diagnosis). So: the log without that closing noise, its tail, and before the tail the ##[error] lines with context.
      if full="$(gh api "repos/${repo}/actions/jobs/${id}/logs" 2>/dev/null)"; then
        full="$(printf '%s\n' "$full" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//; s/\x1b\[[0-9;]*[A-Za-z]//g')"
        trimmed="$(printf '%s\n' "$full" | ci_log_trim)"; [ -n "$trimmed" ] && full="$trimmed"
        log="$(printf '%s\n' "$full" | tail -n "$lines")"
        errs="$(printf '%s\n' "$full" | ci_log_errors)"
        if [ -n "$errs" ] && ! grep -qF -- "$(printf '%s\n' "$errs" | grep -F '##[error]' | head -n 1)" <<<"$log"; then
          log="$(printf 'Error lines of the log (with the lines before them):\n%s\n\n[... log continues ...]\n%s' "$errs" "$log")"
        fi
        # the failed tests by name, also when they are far above the tail (skipped when the tail already holds every one of those lines)
        names="$(printf '%s\n' "$full" | ci_log_failed_tests)"
        if [ -n "$names" ]; then
          missing=0; while IFS= read -r nl; do grep -qxF -- "$nl" <<<"$log" || { missing=1; break; }; done <<<"$names"
          [ "$missing" = 0 ] || log="$(printf 'Failing tests named in the log (not only its tail):\n%s\n\n%s' "$names" "$log")"
        fi
      else
        log="(log not available: the GitHub App needs Actions: read)"
      fi
    else
      log="$(jq -r '.output.text // ""' <<<"$run" | tail -n "$lines")"
    fi
    # History of the same workflow on the default branch: a job that also fails there is not caused by this change
    if [ "$(jq -r '.app.slug // ""' <<<"$run")" = "github-actions" ]; then
      wid="$(gh api "repos/${repo}/actions/jobs/${id}" --jq '.run_id' 2>/dev/null | head -n 1 | xargs -I{} gh api "repos/${repo}/actions/runs/{}" --jq '.workflow_id' 2>/dev/null)" || wid=""
      dbr="$(gh api "repos/${repo}" --jq '.default_branch' 2>/dev/null)" || dbr=""
      if [ -n "$wid" ] && [ -n "$dbr" ] && hist="$(gh api "repos/${repo}/actions/workflows/${wid}/runs?branch=${dbr}&status=completed&per_page=8" --jq '[.workflow_runs[] | .conclusion] | join(" ")' 2>/dev/null)" && [ -n "$hist" ]; then
        printf '\n> [!NOTE]\n> Last completed runs of this workflow on %s (newest first): %s. Failures there mean the problem is not new in this pull request; a mix of success and failure with the same error means a flaky job.\n' "$dbr" "$hist"
      fi
    fi
    # Known failures of the repository's own CI (ci-known--<owner>--<repo>.txt): say so, so nobody changes code for them
    if [ -f "$known" ]; then
      while IFS=$'\t' read -r pat why; do
        case "$pat" in ''|'#'*) continue ;; esac
        if printf '%s\n%s\n' "$(jq -r .name <<<"$run")" "$log" | grep -qiE -- "$pat"; then
          printf '\n> [!NOTE]\n> Known problem of the repository CI, most likely not caused by this change: %s Do not change code for it; mention it in the reply.\n' "$why"
        fi
      done < "$known"
    fi
    if [ -n "$log" ]; then printf '\nLast lines of the log:\n~~~~text\n%s\n~~~~\n' "$log"; fi
  done <<<"$failed"
  if [ -n "$statuses" ]; then printf '\n### Commit statuses\n%s\n' "$statuses"; fi
} | head -c "$max_bytes" > "$out"
echo "CI failures of ${sha}: $(grep -c '^### ' "$out") section(s), $(wc -c < "$out") bytes"
