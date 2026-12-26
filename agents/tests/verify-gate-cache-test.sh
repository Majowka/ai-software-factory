#!/usr/bin/env bash
# Gate cache of the mesh-manager verify script: a gate that passed on the same inputs is not run again in the next
# attempt of the verify-build loop; a change under its paths, a failure or VERIFY_GATE_CACHE=0 runs it.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP:-}" ] || trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cp "$repo_root/agents/agent-config/verify--majowka--mesh-manager.sh" "$w/script-under-test.sh"
# the functions under test: record, then gate_key and run_gate (up to skip_gate)
{
  echo 'declare -a G_NAME G_STATUS G_SECS G_NOTE'
  awk '/^record\(\) \{/' "$w/script-under-test.sh"
  awk '/^# gate_key <name>/ { on = 1 } on { print } /^skip_gate\(\)/ { on = 0 }' "$w/script-under-test.sh"
} > "$w/funcs.sh"
check "functions extracted" "grep -q '^gate_key()' $w/funcs.sh && grep -q '^run_gate()' $w/funcs.sh && grep -q '^record()' $w/funcs.sh"

mkdir -p "$w/repo/go" "$w/repo/py" "$w/home"
cd "$w/repo" && git init -q && git config user.email t@t && git config user.name t
echo a > go/a.txt; echo b > py/b.txt; git add -A && git commit -qm init
cat > "$w/driver.sh" <<DRIVER
set -uo pipefail
HOME="$w/home"; GATE_LOGS="\$HOME/gates"; mkdir -p "\$GATE_LOGS"
BASH_SOURCE=("$w/script-under-test.sh")
base_ref=HEAD
source "$w/funcs.sh"
gate_mem() { echo n/a; }
g_go() { echo go >> "$w/ran"; return "\${GO_RC:-0}"; }
g_py() { echo py >> "$w/ran"; return 0; }
run_gate go g_go go >/dev/null
run_gate py g_py py >/dev/null
printf '%s\n' "\${G_STATUS[*]}"
DRIVER
run() { rm -f "$w/ran"; bash "$w/driver.sh" 2> "$w/err"; }
ran() { tr '\n' ' ' < "$w/ran" 2>/dev/null; }

out="$(run)"; check "first attempt runs both gates" "[ \"\$(ran)\" = 'go py ' ]"
out="$(run)"; check "same inputs: no gate runs again" "[ ! -e $w/ran ]"
check "cached gates are reported as pass" "[ \"\$out\" = 'pass pass' ]"
echo changed >> go/a.txt
out="$(run)"; check "change under go/: only go runs" "[ \"\$(ran)\" = 'go ' ]"
echo new > go/new.txt
out="$(run)"; check "new untracked file under go/: go runs" "[ \"\$(ran)\" = 'go ' ]"
rm go/new.txt
out="$(GO_RC=1 run)"; check "removed file changes the key: go runs and fails" "[ \"\$(ran)\" = 'go ' ] && [ \"\$out\" = 'FAIL pass' ]"
out="$(GO_RC=1 run)"; check "a failed gate is never cached" "[ \"\$(ran)\" = 'go ' ]"
out="$(run)"; check "passes again after the fix" "[ \"\$out\" = 'pass pass' ]"
out="$(VERIFY_GATE_CACHE=0 run)"; check "VERIFY_GATE_CACHE=0 runs everything" "[ \"\$(ran)\" = 'go py ' ]"
# Fail fast: a running gate of FAIL_FAST_STOPS is stopped (with its child processes) once a cheap gate wrote the fail-fast
# file; it is recorded as skipped, not FAIL or pass, and its pass key is not written
awk '/^# Fail fast: a cheap gate/ { on = 1 } on { print } on && /^fail_fast_skip\(\)/ { last = 1 } last && /^}/ { exit }' "$w/script-under-test.sh" > "$w/failfast.sh"
cat > "$w/driver-ff.sh" <<DRIVER
set -uo pipefail
HOME="$w/home"; GATE_LOGS="\$HOME/gates"; mkdir -p "\$GATE_LOGS"
BASH_SOURCE=("$w/script-under-test.sh")
base_ref=HEAD
source "$w/funcs.sh"
source "$w/failfast.sh"
gate_mem() { echo n/a; }
rm -f "\$FAIL_FAST_FILE"
g_backend() { bash -c 'sleep 30; echo done > "$w/slow-child"'; }
( sleep 1; echo guards > "\$FAIL_FAST_FILE" ) &
run_gate backend g_backend py >/dev/null
printf '%s|%s\n' "\${G_STATUS[*]}" "\${G_NOTE[*]}"
DRIVER
t0=$SECONDS; out="$(VERIFY_GATE_CACHE=0 bash "$w/driver-ff.sh" 2>"$w/err")"; dt=$((SECONDS - t0))
check "fail fast: the running backend gate is stopped within seconds" "[ $dt -lt 10 ]"
check "fail fast: recorded as skipped with the reason" "grep -q '^skip|stopped: guards failed first' <<<\"\$out\""
sleep 1; check "fail fast: the gate's child processes are gone" "[ ! -e $w/slow-child ]"
check "fail fast: no pass key written" "[ ! -e $w/home/gates/backend.passed-key ]"
# A hung gate (mm#9709): stopped when its log stops growing, run once more on the same tree; green on the repeat = pass with a note,
# a second hang = FAIL (red); children gone, no pass key after a hang
cat > "$w/driver-to.sh" <<DRIVER
set -uo pipefail
HOME="$w/home"; GATE_LOGS="\$HOME/gates"; mkdir -p "\$GATE_LOGS"
BASH_SOURCE=("$w/script-under-test.sh")
base_ref=HEAD
source "$w/funcs.sh"
source "$w/failfast.sh"
gate_mem() { echo n/a; }
rm -f "\$FAIL_FAST_FILE" "$w/hang-count" "$w/hung-pids"
g_backend() { echo started; echo x >> "$w/hang-count"; if [ "\${HANG_TIMES:-9}" -ge "\$(wc -l < "$w/hang-count")" ]; then bash -c 'echo \$\$ >> "$w/hung-pids"; trap "" TERM; sleep 60 & wait'; fi; }
run_gate backend g_backend py >/dev/null
printf '%s|%s|%s\n' "\${G_STATUS[*]}" "\${G_NOTE[*]}" "\$(wc -l < "$w/hang-count")"
DRIVER
t0=$SECONDS; out="$(VERIFY_GATE_CACHE=0 HANG_TIMES=1 VERIFY_GATE_STALL_BACKEND=2 bash "$w/driver-to.sh" 2>"$w/err")"; dt=$((SECONDS - t0))
check "one hang: the gate ran twice and passed, within seconds" "[ $dt -lt 25 ] && grep -q '^pass|repeated after a hang (no output for 2s' <<<\"\$out\" && [[ \"\$out\" == *'|2' ]]"
check "one hang: the hang log is kept" "[ -s $w/home/gates/backend.hung.log ] && grep -q 'hung (no output for 2s)' $w/home/gates/backend.hung.log"
gone() { local st; st="$(ps -o stat= -p "$1" 2>/dev/null)"; [ -z "$st" ] || [[ "$st" == Z* ]]; }
sleep 1; check "one hang: the hung gate's children (also one that ignores TERM) are gone" '[ -s "$w/hung-pids" ] && gone "$(head -n1 "$w/hung-pids")"'
out="$(HANG_TIMES=9 VERIFY_GATE_STALL_BACKEND=2 bash "$w/driver-to.sh" 2>"$w/err")"
check "two hangs: FAIL, not pass" "grep -q '^FAIL|' <<<\"\$out\" && [[ \"\$out\" == *'|2' ]]"
check "two hangs: no pass key" "[ ! -e $w/home/gates/backend.passed-key ]"
out="$(VERIFY_GATE_CACHE=0 HANG_TIMES=9 VERIFY_GATE_STALL_BACKEND=2 VERIFY_GATE_HANG_REPEAT=0 bash "$w/driver-to.sh" 2>"$w/err")"
check "repeat off: one run, FAIL" "grep -q '^FAIL|' <<<\"\$out\" && [[ \"\$out\" == *'|1' ]]"
# A failed gate names the failed tests in its note (mm#8310): pytest "FAILED path::test - reason" lines, first 3
cat > "$w/driver-fn.sh" <<DRIVER
set -uo pipefail
HOME="$w/home"; GATE_LOGS="\$HOME/gates"; mkdir -p "\$GATE_LOGS"
BASH_SOURCE=("$w/script-under-test.sh")
base_ref=HEAD
source "$w/funcs.sh"
source "$w/failfast.sh"
gate_mem() { echo n/a; }
g_red() { printf 'E   assert a == b\nFAILED tests/unit/a_test.py::test_one - AssertionError: x\nFAILED tests/unit/b_test.py::test_two - KeyError\n=== 2 failed in 1s ===\n--- shard done in 1s (exit 1) ---\n'; return 1; }
g_plain() { echo 'only this line'; return 1; }
run_gate red g_red >/dev/null; run_gate plain g_plain >/dev/null
printf '%s\n' "\${G_NOTE[0]}" "\${G_NOTE[1]}"
DRIVER
out="$(VERIFY_GATE_CACHE=0 bash "$w/driver-fn.sh" 2>"$w/err")"
check "failed gate: the note names the failed tests" "grep -q '^FAILED tests/unit/a_test.py::test_one - AssertionError: x; FAILED tests/unit/b_test.py::test_two - KeyError\$' <<<\"\$out\""
check "failed gate without pytest lines: the last line, as before" "[ \"\$(tail -n1 <<<\"\$out\")\" = 'only this line' ]"
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
