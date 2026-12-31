#!/usr/bin/env bash
# A5: ci_log_trim and ci_log_errors of ci-failures.sh (agents/configmap-agent-config.yaml): the log given to ci-fix has the
# ##[error] lines and not only the "Post job cleanup" tail. Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
python3 - "$repo_root" "$w" <<'PY'
import sys
root, w = sys.argv[1], sys.argv[2]
s = open(root + "/agents/agent-config/ci-failures.sh").read()
fn = [l for l in s.splitlines() if l.startswith("    ci_log_") or l.startswith("ci_log_")]
open(w + "/fn.sh", "w").write("\n".join(l.strip() for l in fn) + "\n")
PY
source "$w/fn.sh"
log=$'step 1\nrunning tests\nFAIL test_x\n##[error]Process completed with exit code 1.\n##[group]Post job cleanup\ncleanup a\ncleanup b'
t="$(printf '%s\n' "$log" | ci_log_trim)"
grep -q 'FAIL test_x' <<<"$t" && ! grep -q 'cleanup a' <<<"$t" && ok "trim: cleanup removed, error kept" || fail "trim"
e="$(printf '%s\n' "$log" | ci_log_errors)"
grep -q 'FAIL test_x' <<<"$e" && grep -qF '##[error]Process' <<<"$e" && ok "errors: lines with context" || fail "errors"
[ -z "$(printf 'a\nb\n' | ci_log_errors)" ] && ok "errors: none" || fail "errors none"
# the failed tests are named even when they are far above the tail (mm#10240: Go -v log, the failure at line 5145 of 5300)
golog="$(printf '=== RUN   TestA\n--- PASS: TestA (0.00s)\n=== RUN   TestRadioNodeConcurrent\n    radio_node_test.go:234: Error: Should be empty\n--- FAIL: TestRadioNodeConcurrent (0.02s)\n'; for i in $(seq 1 400); do printf -- '--- PASS: TestOther%s (0.00s)\n' "$i"; done; printf 'FAIL\tmesh-bridge/internal/multicast\t3.1s\nFAIL\n##[error]Process completed with exit code 1.\n')"
n="$(printf '%s\n' "$golog" | ci_log_failed_tests)"
grep -qF -- '--- FAIL: TestRadioNodeConcurrent (0.02s)' <<<"$n" && grep -qF 'FAIL'$'\t''mesh-bridge/internal/multicast' <<<"$n" && ! grep -q 'PASS' <<<"$n" && ok "failed tests: Go --- FAIL and the package line, no PASS lines" || fail "go failed tests: $n"
n="$(printf 'FAILED tests/integration/real/test_x.py::TestX::test_y - TimeoutError\nERROR tests/unit/test_z.py::test_w\n FAIL  src/a.test.tsx > shows the editor\n × never shows the password\n.....\n' | ci_log_failed_tests)"
[ "$(wc -l <<<"$n")" = 4 ] && ok "failed tests: pytest FAILED/ERROR, vitest FAIL and ×" || fail "py/js failed tests: $n"
[ -z "$(printf 'all passed\nPASS ok\n' | ci_log_failed_tests)" ] && ok "failed tests: none in a green log" || fail "failed tests none"
printf 'FAIL a\nFAIL a\nFAIL a\n' | ci_log_failed_tests | wc -l | grep -qx 1 && ok "failed tests: no duplicates" || fail "dedupe"
# in the report: a name above the tail is put before it, a name already in the tail is not repeated
cp "$repo_root/agents/agent-config/ci-failures.sh" "$w/ci-failures.sh"
mkdir -p "$w/bin2"
cat > "$w/bin2/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *"/check-runs?per_page"*) printf '{"id":7,"name":"Test Suite","status":"completed","conclusion":"failure","app":{"slug":"github-actions"},"html_url":"u","output":{}}\n' ;;
  *"/annotations"*) : ;;
  *"/actions/jobs/7/logs") cat "$LOGFILE" ;;
  *"/commits/"*"/status") : ;;
esac
GH
chmod +x "$w/bin2/gh"
printf '%s\n' "$golog" > "$w/job.log"
env PATH="$w/bin2:$PATH" LOGFILE="$w/job.log" CI_LOG_LINES=20 bash "$w/ci-failures.sh" o/r abc "$w/rep.md" >/dev/null 2>&1
grep -qF 'Failing tests named in the log' "$w/rep.md" && grep -qF -- '--- FAIL: TestRadioNodeConcurrent' "$w/rep.md" && ok "report: the test name above the tail is in the report" || fail "report names: $(head -c 400 "$w/rep.md")"
printf 'x\n--- FAIL: TestB (0.01s)\nFAIL\n##[error]Process completed with exit code 1.\n' > "$w/job2.log"
env PATH="$w/bin2:$PATH" LOGFILE="$w/job2.log" CI_LOG_LINES=20 bash "$w/ci-failures.sh" o/r abc "$w/rep2.md" >/dev/null 2>&1
! grep -qF 'Failing tests named in the log' "$w/rep2.md" && grep -qF -- '--- FAIL: TestB' "$w/rep2.md" && ok "report: a name already in the tail is not repeated" || fail "report repeat"
# the wait for running checks: short after a failure and under a cap
cp "$repo_root/agents/agent-config/ci-failures.sh" "$w/ci-failures.sh"
mkdir -p "$w/bin"
printf '#!/usr/bin/env bash
case "$*" in *check-runs\?per_page*) cat "%s/runs" ;; esac
' "$w" > "$w/bin/gh"
printf '#!/usr/bin/env bash
exit 0
' > "$w/bin/sleep"; chmod +x "$w/bin/gh" "$w/bin/sleep"
running='{"id":1,"name":"a","status":"in_progress"}'
waits() { env PATH="$w/bin:$PATH" "$@" CI_WAIT_SECONDS=900 bash "$w/ci-failures.sh" o/r abc "$w/out.md" 2>/dev/null | grep -c '^Waiting'; }
echo "$running" > "$w/runs"
n="$(waits)"; [ "$n" = 30 ] && ok "wait: nothing failed, the whole 900 s" || fail "wait full: $n"
n="$(waits CI_WAIT_CAP_SECONDS=180)"; [ "$n" = 6 ] && ok "wait: capped" || fail "wait cap: $n"
echo "$running"'{"id":2,"name":"b","status":"completed","conclusion":"failure"}' > "$w/runs"
n="$(waits)"; [ "$n" = 6 ] && ok "wait: a failed check, 180 s more" || fail "wait grace: $n"
[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all ok"
