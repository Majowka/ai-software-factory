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
import sys, yaml, re
root, w = sys.argv[1], sys.argv[2]
s = yaml.safe_load(open(root + "/agents/configmap-agent-config.yaml"))["data"]["ci-failures.sh"]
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
# the wait for running checks: short after a failure and under a cap
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
open(w + "/ci-failures.sh", "w").write(yaml.safe_load(open(root + "/agents/configmap-agent-config.yaml"))["data"]["ci-failures.sh"])
PY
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
