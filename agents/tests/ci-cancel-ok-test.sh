#!/usr/bin/env bash
# ci-failures.sh with a ci-cancel-ok--<owner>--<repo>.txt: file name mapping, comments and blank lines, several patterns, the wait loop.
# gh and sleep are stubs. Needs bash, jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
mkdir -p "$w/bin" "$w/cfg"
printf '#!/usr/bin/env bash\nexit 0\n' > "$w/bin/sleep"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *check-runs*)
    n=$(cat "$CNT" 2>/dev/null || echo 0); echo $((n + 1)) > "$CNT"
    echo '{"id":1,"name":"Task-ID Collision Guard","status":"completed","conclusion":"cancelled","started_at":"2026-12-20T10:00:00Z","app":{"slug":"github-actions"}}'
    echo '{"id":2,"name":"Lint","status":"completed","conclusion":"success","started_at":"2026-12-20T10:00:00Z","app":{"slug":"github-actions"}}'
    echo '{"id":3,"name":"Backend","status":"'"$([ "$n" = 0 ] && echo in_progress || echo completed)"'","conclusion":"'"$([ "$n" = 0 ] && echo null || echo success)"'","started_at":"2026-12-20T10:00:00Z","app":{"slug":"github-actions"}}'
    echo '{"id":5,"name":"Other Guard","status":"completed","conclusion":"cancelled","started_at":"2026-12-20T10:00:00Z","app":{"slug":"github-actions"}}'
    echo '{"id":4,"name":"Build","status":"completed","conclusion":"cancelled","started_at":"2026-12-20T10:00:00Z","app":{"slug":"github-actions"}}' | { [ "${WITH_BUILD:-}" = 1 ] && cat || true; } ;;
esac
STUB
chmod +x "$w/bin/gh" "$w/bin/sleep"
run() { rm -f "$w/cnt"; PATH="$w/bin:$PATH" CNT="$w/cnt" CI_CONFIG_DIR="$w/cfg" CI_WAIT_SECONDS=900 CI_WAIT_AFTER_FAILURE_SECONDS=60 bash "$repo_root/agents/agent-config/ci-failures.sh" "$1" deadbeef "$w/out.md" 2>&1; }
# the file of OTHER/repo does not apply to o/r (name mapping, lower case)
printf '# a comment\n\n^Task-ID Collision Guard$\n^Other Guard$\n' > "$w/cfg/ci-cancel-ok--o--r.txt"
out="$(run O/R)"
[ ! -s "$w/out.md" ] && ok "listed cancelled check: empty report (file name is lower-cased, owner--repo)" || fail "report: $(cat "$w/out.md")"
printf '%s' "$out" | grep -q "A check has failed already" && fail "the wait loop shortened its wait for a listed cancelled check" || ok "the wait loop ignores a listed cancelled check"
[ "$(cat "${w}/out.summary" 2>/dev/null)" = "2 check(s): 2 passed, 0 failed, 0 still running" ] && ok "summary" || fail "summary: $(cat "$w/out.summary" 2>/dev/null)"
# a second pattern from the list also works, an unlisted cancelled check still counts
out="$(WITH_BUILD=1 run o/r)"
grep -q '^### Build: cancelled' "$w/out.md" && ! grep -q '^### Task-ID Collision Guard' "$w/out.md" && ok "an unlisted cancelled check is reported, the listed one is not" || fail "unlisted: $(cat "$w/out.md")"
printf '%s' "$out" | grep -q "A check has failed already" && ok "an unlisted cancelled check shortens the wait" || fail "no shortened wait for an unlisted check"
# no file: the old behaviour
rm -f "$w/cfg/ci-cancel-ok--o--r.txt"
out="$(run o/r)"
grep -q '^### Task-ID Collision Guard: cancelled' "$w/out.md" && ok "without the file a cancelled check is red" || fail "no file: $(cat "$w/out.md")"
# an invalid regex in the list is ignored: the cancelled check is red, the script does not hide the failures
printf '^Task-ID Collision (Guard$\n' > "$w/cfg/ci-cancel-ok--o--r.txt"
out="$(run o/r)"
grep -q '^### Task-ID Collision Guard: cancelled' "$w/out.md" && ok "an invalid regex in the list is ignored (nothing hidden)" || fail "invalid regex: $(cat "$w/out.md")"

# the inventory next to the report: one conclusion<TAB>name line per red check (fresh config: no cancel-ok file)
rm -f "$w/cfg/"*; out="$(WITH_BUILD=1 run o/r)"
[ "$(sort "$w/out.checks")" = "$(printf 'cancelled\tBuild\ncancelled\tOther Guard\ncancelled\tTask-ID Collision Guard')" ] && ok "inventory file lists every red check" || fail "inventory: $(cat "$w/out.checks")"

[ "$fails" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
