#!/usr/bin/env bash
# gate_frontend kills a Vitest run that prints nothing for VERIFY_FRONTEND_STALL seconds (a hang), does not touch a run that keeps
# printing, and passes a clean run (mm 8735: a render loop hung the gate for the whole 1400 s limit).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
script="$repo_root/agents/agent-config/verify--majowka--mesh-manager.sh"
awk '/^kill_tree\(\) /{print} /^gate_frontend\(\) \{/{on=1} on{print} on && /^\}/{exit}' "$script" > "$w/fn.sh"
check "gate_frontend extracted" "grep -q 'Vitest stalled' $w/fn.sh"
mkdir -p "$w/root/frontend/src" "$w/bin" "$w/logs"; touch "$w/root/frontend/vitest.config.ts" "$w/root/frontend/src/a.ts"
cat > "$w/bin/npx" <<'N'
#!/usr/bin/env bash
case "${FAKE_MODE:-}" in
  hang) echo "✓ src/a.test.ts"; exec -a vitest-fake-hang sleep 60 ;;
  stubborn) (trap '' TERM; exec -a stubborn-child sleep 61) & trap '' TERM; echo "✓ src/a.test.ts"; exec -a vitest-fake-stub sleep 62 ;;
  orphan) (trap '' TERM; exec -a orphan-grandchild sleep 63) & echo "✓ src/a.test.ts"; exec -a vitest-fake-orph sleep 64 ;;
  silent) sleep 8; echo "✓ late"; exit 0 ;;
  slow) for i in 1 2 3 4; do echo "✓ file$i"; sleep 2; done ;;
  *) echo "✓ src/a.test.ts"; exit 0 ;;
esac
N
chmod +x "$w/bin/npx"
run() { ( export PATH="$w/bin:$PATH" FAKE_MODE="$1" VERIFY_FRONTEND_STALL="$2"; ROOT="$w/root"; GATE_LOGS="$w/logs"; CHANGED="frontend/src/a.ts"
  env_run() { return 0; }; source "$w/fn.sh"; gate_frontend; ) > "$w/out" 2>&1; echo $?; }
rc="$(run hang 6)"; check "hang: killed by the stall guard (rc != 0)" "[ '$rc' != 0 ]"
check "hang: error names the stall" "grep -q 'Vitest stalled' $w/out"
check "hang: Vitest output reaches the gate log" "grep -q 'src/a.test.ts' $w/out"
check "hang: no Vitest process is left behind" "sleep 1; ! pgrep -f vitest-fake-hang >/dev/null"
rc="$(run stubborn 5)"; check "stubborn: killed" "[ '$rc' != 0 ]"
check "stubborn: processes that ignore SIGTERM are killed too" "! pgrep -f 'vitest-fake-stub|stubborn-child' >/dev/null"
rc="$(run orphan 5)"; check "orphan: killed" "[ '$rc' != 0 ]"
check "orphan: a grandchild that traps SIGTERM dies when its parent dies on SIGTERM" "sleep 1; ! pgrep -f 'orphan-grandchild|vitest-fake-orph' >/dev/null"
rc="$(run slow 6)"; check "steady output with gaps below the limit: passes" "[ '$rc' = 0 ]"
rc="$(run ok 6)"; check "clean run passes" "[ '$rc' = 0 ]"
check "clean run: Vitest output reaches the gate log" "grep -q 'src/a.test.ts' $w/out"
rc="$(run silent 0)"; check "VERIFY_FRONTEND_STALL=0: a silent run is not killed" "[ '$rc' = 0 ]"
rc="$(run silent 4)"; check "a silent run past the limit is killed" "[ '$rc' != 0 ]"
[ "$fails" -eq 0 ] || { cat "$w/out"; exit 1; }
