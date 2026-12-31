#!/usr/bin/env bash
# A CI fix that changed nothing while CI is red (mm PRs 7180, 7172, 7171, 7083, 7097 ended "Finished" with ai:review): empty-fix.sh
# says why (infra | env | code) and re-runs the failed jobs for infrastructure. gh is a stub. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
cp "$repo_root/agents/agent-config/empty-fix.sh" "$w/empty-fix.sh"
[ -s "$w/empty-fix.sh" ] || fail "empty-fix.sh not found in the agent-config"
source "$w/empty-fix.sh"
cls() { printf '%s\n' "$1" > "$w/sum"; printf '%s\n' "$2" > "$w/fail"; empty_fix_class "$w/sum" "$w/fail"; }
[ "$(cls $'Looked at it.\nNo-change reason: infra' 'x')" = infra ] && ok "agent says infra" || fail "infra"
[ "$(cls $'Flaky.\n**No-change reason: Flaky.**' 'x')" = infra ] && ok "flaky counts as infra, markdown and case ignored" || fail "flaky"
[ "$(cls $'Fails on develop too.\nNo-change reason: unrelated' 'x')" = unrelated ] && ok "agent says unrelated" || fail "unrelated"
[ "$(cls $'Cannot install.\nNo-change reason: env' 'x')" = env ] && ok "agent says env" || fail "env"
[ "$(cls $'No-change reason: code' 'Known problem of the repository CI')" = code ] && ok "the agent's reason wins over the CI report" || fail "agent wins"
[ "$(cls 'nothing' $'> [!NOTE]\n> Known problem of the repository CI, most likely')" = infra ] && ok "a known CI failure is infra without a reason line" || fail "known"
[ "$(cls $'No-change reason: env' $'> [!NOTE]\n> Known problem of the repository CI, most likely')" = infra ] && ok "env plus a known flaky job is infra" || fail "env known"
[ "$(cls 'nothing' 'dial tcp: ECONNRESET while pulling')" = infra ] && ok "a typical infrastructure error is infra" || fail "econnreset"
[ "$(cls 'nothing' 'assertion failed: expected 3 got 4')" = code ] && ok "anything else is code" || fail "default code"
# a cancelled check is code until its log says infrastructure (the note of ci-failures.sh must not match the infra patterns)
printf '%s\n' "### Build: cancelled (github-actions)" "https://x" "> [!NOTE]" "> The newest run of the check \"Build\" was cancelled (a job time limit or a newer push), it did not pass. Look in the log for a time-limit message before deciding." "assertion failed: expected 3 got 4" > "$w/cancel.md"
ci_report_infra "$w/cancel.md" && fail "a cancelled section with a code error was classed as infra" || ok "cancelled note alone is not infra"
printf '%s\n' "### Build: cancelled (github-actions)" "The job exceeded the maximum execution time of 15m0s" > "$w/cancel2.md"
ci_report_infra "$w/cancel2.md" && ok "cancelled with a time-limit line is infra" || fail "cancelled timeout"
cc() { printf 'report\n' > "$w/k.md"; printf "$1" > "$w/k.checks"; ci_report_cancelled "$w/k.md"; }
cc 'cancelled\tAlembic\nfailure\tBridge Platform Gate\n' && ok "only cancelled checks (a Gate is ignored): cancelled-only" || fail "cancelled only"
cc 'cancelled\tAlembic\nfailure\tUnit\n' && fail "a failed check next to a cancelled one" || ok "cancelled plus a real failure is not cancelled-only"
cc 'cancelled\tX\nstatus\t-\n' && fail "commit status" || ok "a failed commit status is not cancelled-only"
cc '' && fail "empty inventory" || ok "empty inventory is not cancelled-only"
cc 'failure\tBridge Platform Gate\n' && fail "only a Gate" || ok "only an aggregate Gate is not cancelled-only"
# a report cut at max bytes or with a log line that looks like a check header does not matter: the inventory decides
printf '### Alembic: cancelled (x)\n### Test results\n' > "$w/k.md"; printf 'cancelled\tAlembic\n' > "$w/k.checks"
ci_report_cancelled "$w/k.md" && ok "a log heading '### Test results' does not break the classification" || fail "log heading"
printf '### Alembic: cancelled (x)\n' > "$w/k.md"; printf 'cancelled\tAlembic\nfailure\tUnit\n' > "$w/k.checks"
ci_report_cancelled "$w/k.md" && fail "truncated report" || ok "a failure cut off from the report text still counts (inventory)"
rm -f "$w/k.checks"; ci_report_cancelled "$w/k.md" && fail "no inventory" || ok "no inventory file: not cancelled-only (fails closed)"
printf '%s\n' "### Build: failure (github-actions)" "failed to register layer: no space" > "$w/pull.md"
ci_report_infra "$w/pull.md" && ok "image layer error is infra" || fail "layer pattern"
# empty_fix_rerun: one POST per workflow run of the failed GitHub Actions jobs
mkdir -p "$w/bin"; : > "$w/posts"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *check-runs*) printf '%s\n' '{"name":"CI","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/111/job/1"}' '{"name":"CI","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/111/job/2"}' '{"name":"CI","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/222/job/3"}' '{"name":"Task-ID Collision Guard","conclusion":"cancelled","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/555/job/9"}' ;;
  *"-X POST"*rerun-failed-jobs*) echo "$*" >> "$POSTS" ;;
esac
STUB
chmod +x "$w/bin/gh"
mkdir -p "$w/cfg"; printf '# c\n\n^Task-ID Collision Guard$\n^Other$\n' > "$w/cfg/ci-cancel-ok--o--r.txt"
PATH="$w/bin:$PATH" POSTS="$w/posts" CI_CONFIG_DIR="$w/cfg" empty_fix_rerun o/r abc && [ "$(wc -l < "$w/posts")" = 2 ] && ! grep -q runs/555/ "$w/posts" && grep -q runs/111/ "$w/posts" && grep -q runs/222/ "$w/posts" \
  && ok "the failed workflow runs are re-run once each; a cancel-ok check is not re-run" || fail "rerun: $(cat "$w/posts")"
printf '#!/usr/bin/env bash\nexit 0\n' > "$w/bin/gh"
PATH="$w/bin:$PATH" empty_fix_rerun o/r abc && fail "no GitHub Actions job must not count as a re-run" || ok "no job to re-run: not started"
# a run that is still in progress refuses the re-run (403) until it completes: the call waits and then restarts it
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *check-runs*) echo '{"name":"CI","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/333/job/1"}' ;;
  *"-X POST"*rerun-failed-jobs*) c=$(cat "$CNT" 2>/dev/null || echo 0); echo $((c + 1)) > "$CNT"
    if [ "$c" -lt 2 ]; then echo "Cannot rerun a workflow run that is still in progress (HTTP 403)" >&2; exit 1; fi; echo "$*" >> "$POSTS" ;;
  *actions/runs/333*) echo in_progress ;;
esac
STUB
: > "$w/posts"; rm -f "$w/cnt"
PATH="$w/bin:$PATH" POSTS="$w/posts" CNT="$w/cnt" EMPTY_FIX_RERUN_POLL=0 empty_fix_rerun o/r abc 2>/dev/null && [ "$(wc -l < "$w/posts")" = 1 ] \
  && ok "an in-progress run is waited for and then re-run" || fail "in-progress rerun"
rm -f "$w/cnt"; rc=0
PATH="$w/bin:$PATH" POSTS="$w/posts" CNT="$w/cnt" EMPTY_FIX_RERUN_POLL=0 EMPTY_FIX_RERUN_WAIT=0 empty_fix_rerun o/r abc 2>/dev/null || rc=$?
[ "$rc" = 2 ] && ok "still in progress after the wait: exit 2" || fail "pending rc=$rc"
# partial: run 111 is re-run, run 333 still runs at the deadline. Without the sweep the re-run made counts (0); with the sweep covering the PR the answer is "still running" (2)
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *check-runs*) printf '%s\n' '{"name":"A","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/111/job/1"}' '{"name":"B","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/333/job/1"}' ;;
  *"-X POST"*runs/111/rerun-failed-jobs*) echo "$*" >> "$POSTS" ;;
  *"-X POST"*rerun-failed-jobs*) echo "Cannot rerun a workflow run that is still in progress (HTTP 403)" >&2; exit 1 ;;
  *actions/runs/333*) echo in_progress ;;
esac
STUB
rc=0; : > "$w/posts"; PATH="$w/bin:$PATH" POSTS="$w/posts" EMPTY_FIX_RERUN_POLL=0 EMPTY_FIX_RERUN_WAIT=0 empty_fix_rerun o/r abc 2>/dev/null || rc=$?
[ "$rc" = 0 ] && ok "partial re-run without the sweep: the re-run made counts" || fail "partial without sweep rc=$rc"
rc=0; : > "$w/posts"; PATH="$w/bin:$PATH" POSTS="$w/posts" EMPTY_FIX_RERUN_POLL=0 EMPTY_FIX_RERUN_WAIT=0 EMPTY_FIX_PARTIAL_PENDING=1 empty_fix_rerun o/r abc 2>/dev/null || rc=$?
[ "$rc" = 2 ] && grep -q runs/111/ "$w/posts" && ok "partial re-run with the sweep: exit 2, the finished run was re-run once" || fail "partial with sweep rc=$rc"
# a completed run that refuses the re-run (no Actions access) is not waited for: exit 1
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *check-runs*) echo '{"name":"CI","conclusion":"failure","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/444/job/1"}' ;;
  *"-X POST"*) echo "Resource not accessible by integration (HTTP 403)" >&2; exit 1 ;;
  *actions/runs/444*) echo completed ;;
esac
STUB
rc=0; PATH="$w/bin:$PATH" EMPTY_FIX_RERUN_POLL=0 empty_fix_rerun o/r abc 2>/dev/null || rc=$?
[ "$rc" = 1 ] && ok "no Actions access: exit 1 without waiting" || fail "noaccess rc=$rc"
# the base moved after the red CI: update-branch instead of a re-run (a re-run reuses the old merge commit)
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"-X PUT"*update-branch*) echo "$*" >> "$POSTS" ;;
  *commits/abc/pulls*) echo '[{"number":77,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}},"base":{"ref":"develop"}},{"number":88,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}},"base":{"ref":"develop"}}]' ;;
  *check-runs*) echo '{"conclusion":"failure","completed_at":"2026-12-21T09:00:00Z","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/1/job/1"}' ;;
  *commits/develop*) echo "$BASE_DATE" ;;
  *"-X POST"*rerun-failed-jobs*) echo "$*" >> "$POSTS" ;;
esac
STUB
: > "$w/posts"
rc=0; PATH="$w/bin:$PATH" POSTS="$w/posts" BASE_DATE=2026-12-21T09:30:00Z empty_fix_rerun o/r abc 2>/dev/null || rc=$?
[ "$rc" = 3 ] && grep -q 'pulls/77/update-branch' "$w/posts" && grep -q 'expected_head_sha=abc' "$w/posts" && ! grep -q rerun-failed-jobs "$w/posts" \
  && ok "base newer than the red: the branch is updated (exit 3, not 0), no re-run" || fail "refresh: $(cat "$w/posts")"
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" BASE_DATE=2026-12-21T08:00:00Z empty_fix_rerun o/r abc 2>/dev/null && grep -q 'actions/runs/1/rerun-failed-jobs' "$w/posts" && ! grep -q update-branch "$w/posts" \
  && ok "base older than the red: the jobs are re-run" || fail "no refresh: $(cat "$w/posts")"
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" BASE_DATE=2026-12-21T09:30:00Z REFRESH_STALE=false empty_fix_rerun o/r abc 2>/dev/null && ! grep -q update-branch "$w/posts" \
  && ok "REFRESH_STALE=false switches the refresh off" || fail "switch: $(cat "$w/posts")"
# the caller's pull request is the one that is updated (a commit can belong to several)
: > "$w/posts"
rc=0; PATH="$w/bin:$PATH" POSTS="$w/posts" BASE_DATE=2026-12-21T09:30:00Z empty_fix_rerun o/r abc 88 2>/dev/null || rc=$?
[ "$rc" = 3 ] && grep -q 'pulls/88/update-branch' "$w/posts" && ! grep -q 'pulls/77/' "$w/posts" && ok "update-branch goes to the caller's pull request" || fail "pr identity: $(cat "$w/posts")"
: > "$w/posts"
rc=0; PATH="$w/bin:$PATH" POSTS="$w/posts" BASE_DATE=2026-12-21T09:30:00Z empty_fix_rerun o/r abc 99 2>/dev/null || rc=$?
[ "$rc" = 0 ] && ! grep -q update-branch "$w/posts" && grep -q rerun-failed-jobs "$w/posts" && ok "a pull request that does not own the commit is not updated: jobs re-run" || fail "pr 99: rc=$rc $(cat "$w/posts")"
# an allowlisted cancellation finishing after the base moved is not the failure time
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"-X PUT"*update-branch*) echo "$*" >> "$POSTS" ;;
  *commits/abc/pulls*) echo '[{"number":77,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}},"base":{"ref":"develop"}}]' ;;
  *check-runs*) printf '%s\n' '{"name":"CI","conclusion":"failure","completed_at":"2026-12-21T09:00:00Z","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/1/job/1"}' '{"name":"Task-ID Collision Guard","conclusion":"cancelled","completed_at":"2026-12-21T09:50:00Z","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/2/job/2"}' ;;
  *commits/develop*) echo 2026-12-21T09:30:00Z ;;
  *"-X POST"*rerun-failed-jobs*) echo "$*" >> "$POSTS" ;;
esac
STUB
: > "$w/posts"
rc=0; PATH="$w/bin:$PATH" POSTS="$w/posts" CI_CONFIG_DIR="$w/cfg" empty_fix_rerun o/r abc 77 2>/dev/null || rc=$?
[ "$rc" = 3 ] && grep -q update-branch "$w/posts" && ok "a cancel-ok check finishing later does not hide the stale base" || fail "cancel-ok: rc=$rc $(cat "$w/posts")"
# empty_fix_refresh alone (used after a re-run was already made)
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" CI_CONFIG_DIR="$w/cfg" empty_fix_refresh o/r abc 77 2>/dev/null && grep -q 'pulls/77/update-branch' "$w/posts" && ok "empty_fix_refresh updates a stale branch without a re-run" || fail "refresh alone: $(cat "$w/posts")"
# empty_fix_base_wait: the failing checks fail the same way on the base (mm#9289): wait, no person asked, for EMPTY_FIX_BASE_WAIT_HOURS from the first wait comment
mkdir -p "$w/bw"
cat > "$w/bw/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in *issues/*/comments*) cat "$BW_COMMENTS" ;; *pulls/*) printf '%s\t%s\t%s\n' "${BW_BRANCH:-issue-5-x}" "${BW_AUTHOR:-klaudiuszai[bot]}" "o/r" ;; *) exit 1 ;; esac
STUB
chmod +x "$w/bw/gh"
export SWEEP_REPOS="o/r"
bwc() { printf '%s' "$1" > "$w/bwc.json"; PATH="$w/bw:$PATH" BW_COMMENTS="$w/bwc.json" "${@:2}"; }
recent="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"; old="$(date -u -d '-13 hours' +%Y-%m-%dT%H:%M:%SZ)"
bwc '[]' empty_fix_base_wait o/r 5 && ok "base wait: the first time, wait" || fail "base wait first"
bwc "[{\"user\":{\"type\":\"Bot\"},\"created_at\":\"$recent\",\"body\":\"<!-- factory:ci-base-wait abc -->\"}]" empty_fix_base_wait o/r 5 && ok "base wait: 1 h in, still waiting" || fail "base wait recent"
bwc "[{\"user\":{\"type\":\"Bot\"},\"created_at\":\"$old\",\"body\":\"<!-- factory:ci-base-wait abc -->\"},{\"user\":{\"type\":\"Bot\"},\"created_at\":\"$recent\",\"body\":\"<!-- factory:ci-base-wait def -->\"}]" empty_fix_base_wait o/r 5 && fail "base wait: 13 h since the FIRST wait must end it, a newer commit does not restart it" || ok "base wait: over after 12 h from the first wait comment (a newer commit does not restart it)"
bwc "[{\"user\":{\"type\":\"User\"},\"created_at\":\"$old\",\"body\":\"<!-- factory:ci-base-wait abc -->\"}]" empty_fix_base_wait o/r 5 && ok "base wait: a comment of a person does not count" || fail "base wait person"
EMPTY_FIX_BASE_WAIT_HOURS=0 bwc '[]' empty_fix_base_wait o/r 5 && fail "base wait switched off" || ok "base wait: EMPTY_FIX_BASE_WAIT_HOURS=0 switches it off"
PATH="$w/nobw:$PATH" empty_fix_base_wait o/r 5 && fail "base wait: unreadable comments must not wait" || ok "base wait: unreadable comments, a person is asked"
BW_BRANCH=feature/x bwc '[]' empty_fix_base_wait o/r 5 && fail "base wait: a branch the sweep does not serve must not wait" || ok "base wait: not for a branch the sweep does not serve (feature/x)"
bwc '[]' empty_fix_base_wait other/repo 5 && fail "base wait: a repository the sweep does not scan must not wait" || ok "base wait: not for a repository the sweep does not scan"
BASE_WAIT_HOURS=1 bwc "[{\"user\":{\"type\":\"Bot\"},\"created_at\":\"$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)\",\"body\":\"<!-- factory:ci-base-wait abc -->\"}]" empty_fix_base_wait o/r 5 && fail "base wait: BASE_WAIT_HOURS is the shared deadline" || ok "base wait: BASE_WAIT_HOURS overrides, the same name as the sweep"
# ci_sweep_covers: only the pull requests the ci-sweep CronJob looks at can be left to it (ci-rerun-pending)
(
  source "$repo_root/agents/agent-config/empty-fix.sh"
  gh() { case "$*" in *pulls/1*) printf 'issue-5-x\tklaudiuszai[bot]\tR/r\n';; *pulls/2*) printf 'feature/x\tperson\tR/r\n';; *pulls/3*) printf 'renovate/a\trenovate[bot]\tR/r\n';; *pulls/4*) printf 'issue-6-x\tperson\tR/r\n';; *) return 1;; esac; }
  export SWEEP_REPOS="R/r"
  ci_sweep_covers R/r 1 && ci_sweep_covers R/r 3 && ! ci_sweep_covers R/r 2 && ! ci_sweep_covers R/r 4 && ! ci_sweep_covers R/r 9 && ! ci_sweep_covers Other/x 1
) && ok "ci_sweep_covers: factory issue-*, dependency branches; not a person's branch, other repositories or an unreadable PR" || fail "ci_sweep_covers"
# a re-run finishes after the base moved but reuses the merge commit of the first run (mm#9081): the first run's creation time decides
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"-X PUT"*update-branch*) echo "$*" >> "$POSTS" ;;
  *commits/abc/pulls*) echo '[{"number":77,"state":"open","head":{"sha":"abc","repo":{"full_name":"o/r"}},"base":{"ref":"develop"}}]' ;;
  *"actions/runs?head_sha="*) [ -z "${RUN_JSON:-}" ] || echo "$RUN_JSON" ;;
  *check-runs*) echo '{"name":"CI","conclusion":"failure","completed_at":"2026-12-21T10:00:00Z","app":{"slug":"github-actions"},"details_url":"https://github.com/o/r/actions/runs/1/job/1"}' ;;
  *commits/develop*) echo 2026-12-21T09:30:00Z ;;
esac
STUB
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" RUN_JSON='{"workflow_runs":[{"conclusion":"failure","created_at":"2026-12-21T09:40:00Z"},{"conclusion":"failure","created_at":"2026-12-21T09:00:00Z"}]}' CI_CONFIG_DIR="$w/cfg" empty_fix_refresh o/r abc 77 2>/dev/null && grep -q 'pulls/77/update-branch' "$w/posts" && ok "re-run finished late, first run predates the base: branch updated" || fail "first-run time: $(cat "$w/posts")"
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" RUN_JSON= CI_CONFIG_DIR="$w/cfg" empty_fix_refresh o/r abc 77 2>/dev/null && fail "unknown first run must not update: $(cat "$w/posts")" || ok "first run time unknown, late failure: not updated"
# the first failed run (10:00) is NEWER than the base (09:30): the merge commit already contains it, no update although the check ended later
: > "$w/posts"
PATH="$w/bin:$PATH" POSTS="$w/posts" RUN_JSON='{"workflow_runs":[{"conclusion":"failure","created_at":"2026-12-21T10:00:00Z"}]}' CI_CONFIG_DIR="$w/cfg" empty_fix_refresh o/r abc 77 2>/dev/null && fail "base older than the first run must not update: $(cat "$w/posts")" || ok "base older than the first failed run: not updated"
BW_BRANCH=renovate/x BW_AUTHOR=person bwc '[]' empty_fix_base_wait o/r 5 && fail "base wait: a dependency PR of a person must not wait" || ok "base wait: not for a dependency PR of a person"
BW_AUTHOR=person bwc '[]' empty_fix_base_wait o/r 5 && fail "base wait: an issue-* PR of a person must not wait" || ok "base wait: not for an issue-* PR of a person"

# ci_fix_attempts: a re-run, a pending re-run, a branch refresh and a base wait are not attempts (mm#10240), at most 3 per commit and 6 per pull request; a code attempt always counts
cm() { printf '{"user":{"type":"Bot"},"body":"%s\\n<!-- factory:ci-fix -->\\nattempt"}' "$1"; }
FIX="$(cm 'push')"
RR="$(cm '<!-- factory:ci-rerun aaaaaaa1111 -->')"
RP="$(cm '<!-- factory:ci-rerun-pending aaaaaaa1111 -->')"
RF="$(cm '<!-- factory:ci-refresh bbbbbbb2222 -->')"
RF3="$(cm '<!-- factory:ci-refresh aaaaaaa1111 -->')"
BW="$(cm '<!-- factory:ci-base-wait ccccccc3333 -->')"
[ "$(ci_fix_attempts "[$FIX]")" = 1 ] && ok "attempts: a code attempt counts" || fail "attempts: code"
[ "$(ci_fix_attempts "[$FIX,$RR]")" = 1 ] && ok "attempts: a re-run without a code change is not an attempt (mm#10240: attempt 2 stays free)" || fail "attempts: rerun"
[ "$(ci_fix_attempts "[$FIX,$RP,$RF,$BW]")" = 1 ] && ok "attempts: pending re-run, branch refresh and base wait are not attempts" || fail "attempts: pending/refresh/base-wait"
[ "$(ci_fix_attempts "[$RR,$RP,$RF3,$RR]")" = 1 ] && ok "attempts: the fourth re-run-type comment of one commit counts (limit 3 per commit)" || fail "attempts: per-commit limit: $(ci_fix_attempts "[$RR,$RP,$RF3,$RR]")"
[ "$(ci_fix_attempts "[$RR,$RP,$RF3]")" = 0 ] && ok "attempts: pending, re-run and refresh of one commit are all free" || fail "attempts: one commit sequence"
[ "$(ci_fix_attempts "[$RR,$RR,$RR,$RR,$(cm '<!-- factory:ci-rerun ddddddd4444 -->')]")" = 1 ] && ok "attempts: the limit is per commit, another commit starts again" || fail "attempts: other commit"
[ "$(ci_fix_attempts "[$RR,$RR,$RR]" 1)" = 2 ] && ok "attempts: MAX_PER_COMMIT=1 counts the second re-run" || fail "attempts: max 1"
PRL="[$(for k in 1 2 3 4 5 6 7; do printf '%s,' "$(cm "<!-- factory:ci-refresh ${k}${k}${k}${k}${k}${k}${k} -->")"; done | sed 's/,$//')]"
[ "$(ci_fix_attempts "$PRL")" = 1 ] && ok "attempts: at most 6 free re-run-type comments per pull request (new commits do not reset it)" || fail "attempts: per-PR limit: $(ci_fix_attempts "$PRL")"
true 
[ "$(ci_fix_attempts '[]')" = 0 ] && ok "attempts: no comments, no attempts" || fail "attempts: empty"
ci_fix_attempts 'not json' >/dev/null && fail "attempts: unreadable JSON must fail" || ok "attempts: unreadable JSON is an error"

# sentinels of the repository (same list as the draft gates): left out of the class decision only while an ordinary check is red (mm 24-31.12: 7 of 15 re-run-only agent runs)
sd="$(mktemp -d)"; printf '%s\n' '# sentinels' '^CI / (Backend|Frontend)$' '^📊 Quality Gates$' > "$sd/ci-draft-gates--o--r.txt"
printf '%s\n' "### test-frontend: failure (github-actions)" "npm error code ETIMEDOUT" "### CI / Frontend: failure (github-actions)" "sentinel: test-frontend failed" "### 📊 Quality Gates: failure (github-actions)" "sentinel" > "$w/sn.md"
REPO_FULL_NAME=o/r CI_CONFIG_DIR="$sd" ci_report_infra "$w/sn.md" && ok "sentinels: an infra job plus its cascading sentinels is infra" || fail "sentinel cascade"
REPO_FULL_NAME=o/r CI_CONFIG_DIR="$w/none" ci_report_infra "$w/sn.md" && fail "sentinels: without the list the sentinels decide (code)" || ok "sentinels: without the list the cascade goes to the agent as before"
printf '%s\n' "### CI / Frontend: failure (github-actions)" "sentinel only" > "$w/sn2.md"
REPO_FULL_NAME=o/r CI_CONFIG_DIR="$sd" ci_report_infra "$w/sn2.md" && fail "sentinels: a red sentinel alone must go to the agent" || ok "sentinels: a red sentinel on its own goes to the agent"
printf '%s\n' "### test-frontend: failure (github-actions)" "AssertionError: expected 3 got 4" "### CI / Frontend: failure (github-actions)" "sentinel" > "$w/sn3.md"
REPO_FULL_NAME=o/r CI_CONFIG_DIR="$sd" ci_report_infra "$w/sn3.md" && fail "sentinels: an ordinary code failure next to a sentinel" || ok "sentinels: an ordinary job with a code error next to a sentinel is code"
scc() { printf 'report\n' > "$w/k.md"; printf "$1" > "$w/k.checks"; REPO_FULL_NAME=o/r CI_CONFIG_DIR="$sd" ci_report_cancelled "$w/k.md"; }
scc 'cancelled\ttest-integration\nfailure\tCI / Backend\nfailure\t📊 Quality Gates\n' && ok "sentinels: a cancelled job plus its sentinels is cancelled-only" || fail "sentinel cancelled"
scc 'failure\tCI / Backend\n' && fail "sentinels: a sentinel alone is not cancelled-only" || ok "sentinels: a sentinel alone is not cancelled-only"
scc 'cancelled\ttest-integration\nfailure\tUnit\nfailure\tCI / Backend\n' && fail "sentinels: a real failure next to a cancelled job" || ok "sentinels: cancelled plus a real failure is not cancelled-only"
printf 'cancelled\ttest-integration\nfailure\tCI / Backend\n' > "$w/k.checks"; printf 'report\n' > "$w/k.md"
REPO_FULL_NAME=o/r CI_CONFIG_DIR="$w/none" ci_report_cancelled "$w/k.md" && fail "sentinels: no list, a failure sentinel is a real failure" || ok "sentinels: without the list a failure sentinel is a real failure"
# a backslash in the sentinel regex reaches awk unchanged (not as an escape sequence)
printf '%s\n' "### test-frontend: failure (github-actions)" "npm error code ETIMEDOUT" "### CI v1.2 Frontend: failure (github-actions)" "sentinel" > "$w/sn4.md"
REPO_FULL_NAME=o/r EMPTY_FIX_SENTINEL_RE='^CI v1\.2 Frontend$' ci_report_infra "$w/sn4.md" && ok "sentinels: a regex with a backslash is matched as written" || fail "sentinel backslash"
echo "all empty-fix tests passed"
