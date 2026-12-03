#!/usr/bin/env bash
# Verify of Majowka/ai-software-factory (contract: docs/factory-yaml.md). Gates: every agents/tests/*-test.sh and
# *_test.py, and a compile check of the Python code. Writes $VERIFY_OUT/ci-gates.md. Exit 0 green, 1 red, 3 green with
# a warning caused by the environment (a test that needs what the verify container does not have).
set -uo pipefail
out="${VERIFY_OUT:-/workspace/out}"; mkdir -p "$out"
logs="${HOME:-/tmp}/.cache/verify-gates"; mkdir -p "$logs"
rows=(); red=0; warn=0
gate() { # <name> <command...>
  local name="$1"; shift
  local t0=$SECONDS rc=0
  echo "=== ${name} ===" ; echo "gate ${name}" >&3 2>/dev/null || true
  "$@" > "${logs}/${name}.log" 2>&1 || rc=$?
  tail -n 15 "${logs}/${name}.log"
  if [ "$rc" -eq 0 ]; then rows+=("| ${name} | :white_check_mark: | $((SECONDS - t0))s |")
  else rows+=("| ${name} | :x: (exit ${rc}) | $((SECONDS - t0))s |"); red=1; fi
}
for t in agents/tests/*-test.sh; do
  n="$(basename "$t" .sh)"
  # The process sweep test needs a PID namespace of its own (root or user namespaces)
  if [ "$n" = proc-sweep-test ] && ! unshare --pid --fork --mount-proc true 2>/dev/null; then
    rows+=("| ${n} | :warning: no PID namespace here | 0s |"); warn=1; continue
  fi
  gate "$n" bash "$t"
done
for t in agents/tests/*_test.py; do gate "$(basename "$t" .py)" python3 -m unittest "$t"; done
gate py-compile python3 -m py_compile agents/factory-config/factory_config.py agents/approve-gate/approve_gate.py agents/standing/flaky_scan.py
{ echo "| Gate | Result | Time |"; echo "|---|---|---|"; printf '%s\n' "${rows[@]}"; } > "$out/ci-gates.md"
cat "$out/ci-gates.md"
[ "$red" -eq 0 ] || exit 1
[ "$warn" -eq 0 ] || exit 3
exit 0
