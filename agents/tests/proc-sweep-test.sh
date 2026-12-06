#!/usr/bin/env bash
# Processes an agent leaves behind (W1, docs/factory-yaml.md): agent-run.sh runs every engine in a session of its own and,
# when it returns, kills that session and sweeps the container (proc-sweep.sh: everything that is not PID 1 and not a
# descendant of the step's top process). A fake engine leaves `cmd &`, `setsid`, `nohup`, a renamed process (`exec -a`)
# and a double fork; none of them may be alive after agent-run.sh, while the step's own background loop is. The same for
# a "build" that leaves a process, and proc_sweep stays inert outside a Tekton step container.
# Runs in a PID namespace of its own (unshare --pid --fork --mount-proc, needs root or user namespaces).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
cm="$repo_root/agents/configmap-agent-config.yaml"
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm"; }

if ! unshare --pid --fork --mount-proc true 2>/dev/null; then
  echo "FAIL: unshare --pid --fork --mount-proc is not available (run as root or with user namespaces)"; exit 1
fi

mkdir -p "$w/config" "$w/workspace/out" "$w/bin"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
key proc-sweep.sh > "$w/config/proc-sweep.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\n' > "$w/config/routing.env"
# Fake engines: leave five kinds of processes behind and exit; their PIDs go to $w/left
cat > "$w/bin/opencode" <<EOF
#!/usr/bin/env bash
sleep 600 & echo \$! >> "$w/left"
setsid sleep 601 & echo \$! >> "$w/left"
nohup sleep 602 >/dev/null 2>&1 & echo \$! >> "$w/left"
( exec -a innocent sleep 603 ) & echo \$! >> "$w/left"
( ( sleep 604 & echo \$! >> "$w/left" ) & )
sleep 0.3
head -c 600 /dev/zero | tr '\0' x
EOF
cp "$w/bin/opencode" "$w/bin/claude"
chmod +x "$w/bin/"*

# The step: its own background loop, then the agent task, then a "build" that leaves a process, then the sweep
cat > "$w/step.sh" <<EOF
set -uo pipefail
fails=0
check() { if eval "\$2"; then echo "ok   \$1"; else echo "FAIL \$1"; fails=\$((fails + 1)); fi; }
alive() { local p; for p in "\$@"; do [ -e "/proc/\$p" ] && ! grep -q '^State:.*Z' "/proc/\$p/status" 2>/dev/null && return 0; done; return 1; }
( while sleep 1; do :; done ) & own=\$!
export PROC_SWEEP=1 PATH="$w/bin:\$PATH"
for task in implement plan; do
  : > "$w/left"
  CLAUDE_CODE_OAUTH_TOKEN=x bash "$w/agent-run.sh" "\$task" 5m "$w/log" prompt > /dev/null 2>&1
  left=( \$(cat "$w/left") )
  check "\$task: the engine left \${#left[@]} processes (expected 5)" '[ "\${#left[@]}" -eq 5 ]'
  check "\$task: none of them is alive after agent-run.sh" '! alive "\${left[@]}"'
  check "\$task: the step's own background loop is alive" 'alive "\$own"'
done
check "the sweep is in the task's log" 'grep -q "Process sweep (after " "$w/log"'
source "$w/config/proc-sweep.sh"
bash -c 'sleep 605 & echo \$! > "$w/build-left"'
proc_sweep "after the build" 2>/dev/null
check "a process left by the build is killed" '! alive "\$(cat "$w/build-left")"'
check "the step's own background loop survives the sweep" 'alive "\$own"'
sleep 606 & mine=\$!
proc_sweep "own child" 2>/dev/null
check "a child of the step itself is kept" 'alive "\$mine"'
kill "\$mine" "\$own" 2>/dev/null
# Outside a Tekton step container (PID 1 is not /tekton/bin/entrypoint) and without PROC_SWEEP=1: nothing is touched
bash -c 'sleep 607 & echo \$! > "$w/stray"'
PROC_SWEEP= proc_sweep "not tekton" 2>/dev/null
check "PID 1 is not Tekton's entrypoint: the sweep does nothing" 'alive "\$(cat "$w/stray")"'
PROC_SWEEP=0 proc_sweep "off" 2>/dev/null
check "PROC_SWEEP=0: the sweep does nothing" 'alive "\$(cat "$w/stray")"'
kill "\$(cat "$w/stray")" 2>/dev/null
exit "\$fails"
EOF

# PID 1 of the namespace: a shell that runs the step as its child (so the step is the top process under PID 1)
unshare --pid --fork --mount-proc bash -c 'bash "$0"; rc=$?; exit $rc' "$w/step.sh"
fails=$?
if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
