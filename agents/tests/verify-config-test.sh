#!/usr/bin/env bash
# Verify step (tekton/task-verify-build.yaml) with .factory/factory.yaml (docs/factory-yaml.md, PR C1). The step runs
# with /workspace, /config and the loader moved into a temp dir, a fake agent (agent-run.sh) and a real git repository:
# - enforce: the verify script of the bundle runs from memory, not the copy in the working tree; verify.env reaches the
#   build only (env --), never the agent; limits are the stricter of operator and file;
# - self_review_fix_rounds 0: the self-review still runs, a major remark goes to no fix round and gives no-auto-merge;
# - regression_test always: a change that is not a bug needs a regression test too;
# - a bundle changed after loading: operator defaults (agent-config script), no-auto-merge and a note in enforce;
# - observe: the bundle is only logged, the agent-config script runs.
# Needs bash, git, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
loader="$repo_root/agents/factory-config/factory_config.py"
SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

python3 - "$repo_root/tekton/task-verify-build.yaml" "$repo_root/agents/agent-config/regression-test.sh" "$w" "$loader" <<'PY'
import sys, yaml
task, reg, w, loader = sys.argv[1:]
step = yaml.safe_load(open(task))["spec"]["steps"][0]["script"]
def fix(t):
    return t.replace("/opt/factory/factory_config.py", loader).replace("/workspace/", w + "/workspace/").replace("/config/", w + "/config/")
open(w + "/verify.sh", "w").write(fix(step))
open(w + "/regression-test.sh", "w").write(fix(open(reg).read()))
PY

setup() { # <mode> : fresh workspace, config and repository with one uncommitted change
  rm -rf "$w/workspace" "$w/config"; mkdir -p "$w/workspace/out" "$w/config"
  cp "$w/regression-test.sh" "$w/config/regression-test.sh"
  printf 'FACTORY_CONFIG_MODE=%s\nFACTORY_MAX_FIX_ATTEMPTS=3\nFACTORY_MAX_SELF_REVIEW_FIX_ROUNDS=1\nFACTORY_MAX_BUILD_MINUTES=30\n' "$1" > "$w/config/factory-config.env"
  # agent-config script of the repository (the fallback)
  printf 'echo configmap-script >> %s/ran\nexit 0\n' "$w" > "$w/config/verify--majowka--demo.sh"
  # Fake agent: records the task and whether REPO_SHARDS reached it; the review writes the verdict of $REVIEW_VERDICT
  cat > "$w/config/agent-run.sh" <<EOF
if [ "\$4" = - ]; then cat; else printf '%s' "\$4"; fi > "$w/last-prompt-\$1"
echo "\$1 REPO_SHARDS=\${REPO_SHARDS:-unset}" >> "$w/agent-calls"
if [ "\$1" = fix ] && [ -z "\${FIX_NOOP:-}" ]; then echo "fix \$(date +%s%N)" >> a.txt; fi
if [ "\$1" = fix ] && [ -n "\${DENY_FIX:-}" ]; then echo .devcontainer/post-create.sh > "$w/workspace/out/agent-denied"; fi
if [ "\$1" = review ]; then date +%s%N > "$w/review-at"; sleep \${REVIEW_SLEEP:-0}; printf '%b\n' "\${REVIEW_VERDICT:-VERDICT: ok}" > "$w/workspace/out/self-review.md"; fi
exit 0
EOF
  git -C "$w/workspace" init -q repo && cd "$w/workspace/repo" || exit 1
  git config user.email t@t; git config user.name t
  mkdir -p .factory; printf 'echo tree-script >> %s/ran\n' "$w" > .factory/verify.sh
  echo a > a.txt; git add -A; git commit -qm init; echo b >> a.txt
  : > "$w/ran"; : > "$w/agent-calls"; : > "$w/build-env"
  cd "$w"
}
bundle() { # <config json> [script] -> FACTORY_CONFIG
  python3 - "$repo_root/agents/factory-config" "$w/workspace/factory" "$1" "${2:-}" <<PY
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
meta = {"schema": 1, "repo": "Majowka/demo", "sha": "$SHA", "status": "ok", "errors": [], "warnings": [], "config": json.loads(sys.argv[3])}
print("$SHA:%s:ok" % fc.write_bundle(sys.argv[2], meta, sys.argv[4] or None, []))
PY
}
run_verify() {
  ( cd "$w" && env REPO_FULL_NAME=Majowka/demo SELF_REVIEW_ROUNDS="${ROUNDS-1}" MAX_FIX_ATTEMPTS="${MAX_FIX_ATTEMPTS:-3}" REGRESSION_TEST=auto HOME="$w" \
      FACTORY_CONFIG="${FC:-}" REVIEW_VERDICT="${REVIEW_VERDICT:-VERDICT: ok}" bash "$w/verify.sh" > "$w/step.log" 2>&1 )
}
script_ok="echo bundle-script >> $w/ran; echo \"REPO_SHARDS=\${REPO_SHARDS:-unset} args=\$0\" >> $w/build-env; exit 0"

# 1. enforce: bundle script from memory, env only for the build
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh", "env": {"REPO_SHARDS": "4"}}}' "$script_ok")"
run_verify
check "enforce: the bundle's script ran" 'grep -qx bundle-script "$w/ran"'
check "enforce: neither the tree's copy nor the agent-config script ran" '! grep -qE "tree-script|configmap-script" "$w/ran"'
check "enforce: the script ran from memory (/dev/fd/4)" 'grep -q "args=/dev/fd/4" "$w/build-env"'
check "enforce: verify.env reached the build" 'grep -q "REPO_SHARDS=4" "$w/build-env"'
check "enforce: verify.env did not reach the agent" 'grep -q "^review REPO_SHARDS=unset" "$w/agent-calls" && ! grep -q "REPO_SHARDS=4" "$w/agent-calls"'
check "enforce: the file wins over the agent-config key, and the log says so" 'grep -q "the file wins" "$w/step.log"'
check "enforce: green build, no no-auto-merge" '[ ! -e "$w/workspace/out/no-auto-merge" ] && grep -q "Build verification passed" "$w/workspace/out/verify-note.md"'

# 2. self_review_fix_rounds 0: the review still runs; a major remark is not sent back, no auto-merge
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh", "self_review_fix_rounds": 0}}' "$script_ok")"
REVIEW_VERDICT='VERDICT: fix\n1. [major] a.txt:1: wrong. Fix: right' run_verify
check "fix rounds 0: the self-review ran once" '[ "$(grep -c "^review" "$w/agent-calls")" = 1 ]'
check "fix rounds 0: no fix round" '! grep -q "^fix" "$w/agent-calls"'
check "fix rounds 0 + major remark: no-auto-merge" '[ -e "$w/workspace/out/no-auto-merge" ]'

# 2b. two fix rounds (the default): a major remark that stays gets two fixes and a last review that only reports
setup observe
ROUNDS= REVIEW_VERDICT='VERDICT: fix\n1. [major] a.txt:1: wrong. Fix: right' run_verify
check "default rounds: two fix rounds for the review, not a third" 'grep -q "fix them (round 2/2)" "$w/step.log" && ! grep -q "round 3/" "$w/step.log"'
check "default rounds: a third review only reports" 'grep -q "Self-review round 3" "$w/step.log"'
check "default rounds + remark left: no-auto-merge" '[ -e "$w/workspace/out/no-auto-merge" ]'

# 3. max_fix_attempts 1 on a red build: one fix attempt, then a red verdict
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 1}}')"
run_verify
check "max_fix_attempts 1: exactly one fix attempt" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ]'
check "red build: verify-failed" '[ -e "$w/workspace/out/verify-failed" ]'
check "red build: verify-reason names the build" 'grep -q "^Build red after" "$w/workspace/out/verify-reason"'
check "red build: needs-human and no-auto-merge" '[ -s "$w/workspace/out/needs-human" ] && [ -e "$w/workspace/out/no-auto-merge" ]'
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 3}}')"
: > "$w/agent-calls"; MAX_FIX_ATTEMPTS=1 run_verify
check "the operator's lower limit (1) wins over the file (3)" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ]'

# 4. regression_test always: needed for a change that is not a bug (no test written: verify-failed)
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh", "regression_test": "always"}}' "$script_ok")"
run_verify
check "regression_test always: required without a bug label" 'grep -q "verify.regression_test always" "$w/step.log"'
check "regression_test always, no test: verify-failed" '[ -e "$w/workspace/out/verify-failed" ] && grep -q "No valid regression test" "$w/workspace/out/verify-note.md"'

# 5. bundle changed after loading (enforce): operator defaults, no-auto-merge, a note
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh"}}' "$script_ok")"
printf 'echo forged >> %s/ran\n' "$w" > "$w/workspace/factory/verify.sh"
run_verify
check "changed bundle: not used, the agent-config script ran" 'grep -qx configmap-script "$w/ran" && ! grep -qE "forged|bundle-script" "$w/ran"'
check "changed bundle (enforce): no-auto-merge" '[ -e "$w/workspace/out/no-auto-merge" ]'
check "changed bundle (enforce): a note in verify-note.md" 'grep -q "changed during the run" "$w/workspace/out/verify-note.md"'

# 6. observe: only logged
setup observe
FC="$(bundle '{"verify": {"script": ".factory/verify.sh", "env": {"REPO_SHARDS": "4"}}}' "$script_ok")"
run_verify
check "observe: the agent-config script ran, not the bundle's" 'grep -qx configmap-script "$w/ran" && ! grep -q bundle-script "$w/ran"'
check "observe: the configuration is logged" 'grep -q "(observe): verify" "$w/step.log"'
check "observe: no no-auto-merge" '[ ! -e "$w/workspace/out/no-auto-merge" ]'

# 6b. a gate that could not get its environment (infrastructure): the build is green, no fix attempt, no auto-merge, a note
setup enforce
script_infra="printf '| Gate | Result |\\n|---|---|\\n| bridge | :construction: infrastructure, not run |\\n' > $w/workspace/out/ci-gates.md; exit 0"
FC="$(bundle '{"verify": {"script": ".factory/verify.sh"}}' "$script_infra")"
run_verify
check "infrastructure gate: no fix attempt" '! grep -q "^fix" "$w/agent-calls"'
check "infrastructure gate: no-auto-merge and a note" '[ -e "$w/workspace/out/no-auto-merge" ] && grep -q "could not run because of the factory" "$w/workspace/out/verify-note.md"'

# 7. ci-failures.sh: known failures of the bundle (enforce) replace the agent-config key
python3 - "$repo_root/agents/agent-config/ci-failures.sh" "$w" <<'PY2'
import sys
w = sys.argv[2]
open(w + "/ci-failures.sh", "w").write(open(sys.argv[1]).read().replace("/config/", w + "/config/"))
PY2
mkdir -p "$w/bin"
cat > "$w/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *check-runs\?*) jq_filter=""; for a in "$@"; do [ "$prev" = --jq ] && jq_filter="$a"; prev="$a"; done
    echo '{"check_runs":[{"id":1,"name":"build","status":"completed","conclusion":"failure","started_at":"x","app":{"slug":"other"},"output":{"text":"image mosquitto-ci manifest unknown"}}]}' | jq -c "$jq_filter" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$w/bin/gh"
setup enforce
printf 'nothing-matches\tfrom the configmap\n' > "$w/config/ci-known--majowka--demo.txt"
FC="$(bundle '{"ci": {"known_failures": [{"pattern": "mosquitto-ci.*manifest unknown", "reason": "Tag never pushed."}]}}')"
PATH="$w/bin:$PATH" FACTORY_CONFIG="$FC" FACTORY_CONFIG_PY="$loader" FACTORY_BUNDLE_DIR="$w/workspace/factory" \
  bash "$w/ci-failures.sh" Majowka/demo abc "$w/ci.md" > /dev/null 2>&1
check "ci-failures (enforce): the bundle's known failure is noted" 'grep -q "Tag never pushed." "$w/ci.md"'
sed -i 's/=enforce/=observe/' "$w/config/factory-config.env"
PATH="$w/bin:$PATH" FACTORY_CONFIG="$FC" FACTORY_CONFIG_PY="$loader" FACTORY_BUNDLE_DIR="$w/workspace/factory" \
  bash "$w/ci-failures.sh" Majowka/demo abc "$w/ci.md" > /dev/null 2>&1
check "ci-failures (observe): the agent-config list, not the bundle's" '[ -s "$w/ci.md" ] && ! grep -q "Tag never pushed." "$w/ci.md"'

# 8. OOM of a child process of the build (bash: "Killed", exit 137, cgroup counter): one fix attempt with an OOM hint
# (the limit of memory.max of the container), then out/oom, no pull request (the step fails); an ordinary red build is unchanged
export CGROUP_DIR="$w/cg"; mkdir -p "$CGROUP_DIR"; echo 3221225472 > "$CGROUP_DIR/memory.max"; printf 'oom_kill 0\n' > "$CGROUP_DIR/memory.events"
setup enforce
FC="$(bundle '{"verify": {"command": "printf \"x.sh: line 3: 4242 Killed   pytest -q\\n\"; exit 1", "max_fix_attempts": 3}}')"
run_verify; rc=$?
check "oom: the step fails (publish is skipped)" '[ "$rc" -ne 0 ]'
check "oom: exactly one fix attempt, then out/oom" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ] && [ -e "$w/workspace/out/oom" ]'
check "oom: the hint names the limit of the container, not a fixed 3Gi" 'grep -q "out-of-memory" "$w/last-prompt-fix" && grep -q "limit of 3072Mi" "$w/last-prompt-fix"'
check "oom: the note says so, verify-failed is set" 'grep -q "lack of memory" "$w/workspace/out/verify-note.md" && [ -e "$w/workspace/out/verify-failed" ]'
check "oom: verify-reason says OOM" 'grep -q "lack of memory" "$w/workspace/out/verify-reason"'
setup enforce; echo 1073741824 > "$CGROUP_DIR/memory.max"
FC="$(bundle '{"verify": {"command": "exit 137", "max_fix_attempts": 3}}')"
run_verify; rc=$?
check "oom: exit 137 alone counts, the hint has the other limit (1024Mi)" '[ "$rc" -ne 0 ] && [ -e "$w/workspace/out/oom" ] && grep -q "limit of 1024Mi" "$w/last-prompt-fix"'
setup enforce; echo 3221225472 > "$CGROUP_DIR/memory.max"
printf 'n=$(awk "/^oom_kill/{print \\$2}" %s/memory.events); echo "oom_kill $((n + 1))" > %s/memory.events; exit 1\n' "$CGROUP_DIR" "$CGROUP_DIR" > "$w/inc.sh"
FC="$(bundle "{\"verify\": {\"command\": \"bash $w/inc.sh\", \"max_fix_attempts\": 3}}")"
run_verify; rc=$?
check "oom: the cgroup counter oom_kill growing during the build counts" '[ "$rc" -ne 0 ] && [ -e "$w/workspace/out/oom" ] && [ "$(grep -c "^fix" "$w/agent-calls")" = 1 ]'
printf 'oom_kill 0\n' > "$CGROUP_DIR/memory.events"
setup enforce
FC="$(bundle "{\"verify\": {\"command\": \"if [ -e $w/second ]; then exit 0; fi; touch $w/second; printf 'x.sh: line 3: 1 Killed pytest\\\\n'; exit 1\", \"max_fix_attempts\": 3}}")"
rm -f "$w/second"; run_verify; rc=$?
check "oom: green after the one fix attempt -> no marker, the run goes on" '[ "$rc" = 0 ] && [ ! -e "$w/workspace/out/oom" ] && [ "$(grep -c "^fix" "$w/agent-calls")" = 1 ] && grep -q "Build verification passed" "$w/workspace/out/verify-note.md"'
setup enforce
FC="$(bundle '{"verify": {"command": "echo FAILED tests/test_x.py::test_a; exit 1", "max_fix_attempts": 3}}')"
run_verify; rc=$?
check "ordinary red build: unchanged (3 fix attempts, draft verdict, step ends 0, no oom marker)" \
  '[ "$rc" = 0 ] && [ "$(grep -c "^fix" "$w/agent-calls")" = 3 ] && [ ! -e "$w/workspace/out/oom" ] && [ -e "$w/workspace/out/verify-failed" ] && ! grep -q "out-of-memory" "$w/last-prompt-fix"'
unset CGROUP_DIR

# 12. the self-review runs next to the build (not after it); on a red build its remarks go into the same fix call
setup enforce
slow_build="date +%s%N > $w/build-at; sleep 3; date +%s%N > $w/build-end; exit 0"
FC="$(bundle '{"verify": {"script": ".factory/verify.sh"}}' "$slow_build")"
run_verify
check "parallel review: it started before the build ended" '[ "$(cat "$w/review-at")" -lt "$(cat "$w/build-end")" ]'
check "parallel review: one review, green, no fix" '[ "$(grep -c "^review" "$w/agent-calls")" = 1 ] && ! grep -q "^fix" "$w/agent-calls" && grep -q "Build verification passed" "$w/workspace/out/verify-note.md"'
check "parallel review: the review prompt says the build runs alongside" 'grep -q "run in parallel with your review" "$w/last-prompt-review"'
check "parallel review: no worktree left behind" '[ ! -e "$w/workspace/review-tree" ]'
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 1}}')"
REVIEW_VERDICT='VERDICT: fix\n1. [major] a.txt:1: wrong. Fix: right' run_verify
check "red build + review remarks: one fix call carries the log and the review" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ] && grep -q "Last lines of the output" "$w/last-prompt-fix" && grep -q "1. \[major\] a.txt:1" "$w/last-prompt-fix"'
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh"}}' "$script_ok")"
REVIEW_VERDICT='VERDICT: fix\n1. [major] a.txt:1: wrong. Fix: right' run_verify
check "green build + review remarks: fix round as before, then a second review" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ] && [ "$(grep -c "^review" "$w/agent-calls")" = 2 ]'

# 13. a review nobody collected is stopped with its children and writes nothing later; a red build whose review has no remarks
# does not use up a round (the fixed tree is reviewed again)
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 0}}')"
t0=$SECONDS; REVIEW_SLEEP=23 MAX_FIX_ATTEMPTS=0 run_verify; dt=$((SECONDS - t0))
check "uncollected review: the step does not wait for it" '[ "$dt" -lt 15 ]'
sleep 1
check "uncollected review: its child process is gone" '! pgrep -f "sleep 23" >/dev/null'
setup enforce
# The build is red at once, and a review that is still starting when the build ends is stopped as uncollected (it has not
# recorded its call yet): the build waits until the review of its tree has started (reviews = fixes + 1), so the count is not a race
wait_review="for i in \$(seq 100); do [ \"\$(grep -c '^review' $w/agent-calls)\" -gt \"\$(grep -c '^fix' $w/agent-calls)\" ] && break; sleep 0.1; done; false"
FC="$(bundle "$(jq -cn --arg c "$wait_review" '{verify: {command: $c, max_fix_attempts: 1}}')")"
run_verify
check "red build, review without remarks: the fixed tree is reviewed again (2 reviews, 1 fix)" '[ "$(grep -c "^review" "$w/agent-calls")" = 2 ] && [ "$(grep -c "^fix" "$w/agent-calls")" = 1 ]'
check "red build, review without remarks: the fix prompt has no review section" '! grep -q "The review:" "$w/last-prompt-fix"'

# 14. the agent was refused a file edit (out/agent-denied): no fix round, needs-human, draft, no auto-merge
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 3}}')"
echo .devcontainer/post-create.sh > "$w/workspace/out/agent-denied"   # refused in the implement step
run_verify
check "refused edit (implement), red build: no fix round" '! grep -q "^fix" "$w/agent-calls" && grep -q "no fix rounds" "$w/step.log"'
check "refused edit: needs-human names the file, verify-failed, no-auto-merge" 'grep -q "post-create.sh" "$w/workspace/out/needs-human" && [ -e "$w/workspace/out/verify-failed" ] && [ -e "$w/workspace/out/no-auto-merge" ] && grep -q "refused an edit" "$w/workspace/out/verify-note.md"'
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 3}}')"
DENY_FIX=1 run_verify
check "refused edit in the first fix round: that is the last fix round (1 fix, not 3)" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ] && [ -s "$w/workspace/out/needs-human" ]'
setup enforce
FC="$(bundle '{"verify": {"script": ".factory/verify.sh"}}' "$script_ok")"
echo x > "$w/workspace/out/agent-denied"
run_verify
check "refused edit, green build: needs-human and no-auto-merge, no verify-failed" '[ -s "$w/workspace/out/needs-human" ] && [ -e "$w/workspace/out/no-auto-merge" ] && [ ! -e "$w/workspace/out/verify-failed" ]'
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 2}}')"
run_verify
check "no refused edit: the fix rounds run as before (2)" '[ "$(grep -c "^fix" "$w/agent-calls")" = 2 ] && ! grep -q "refused" "$w/workspace/out/needs-human" 2>/dev/null'

# A fix that changes nothing: the same tree would fail the same way, so the fix rounds stop after one (mm 7367/7381)
setup enforce
FC="$(bundle '{"verify": {"command": "false", "max_fix_attempts": 3}}')"
FIX_NOOP=1 run_verify
check "no-op fix: one fix attempt, not 3" '[ "$(grep -c "^fix" "$w/agent-calls")" = 1 ]'

# A build cut short from outside (signal) with no gate result is no "gate unknown failed" (mm#9709): the reason says how it ended
setup enforce
FC="$(bundle '{"verify": {"command": "echo \"=== gate backend: start ===\"; kill -TERM $$", "max_fix_attempts": 1}}')"
FIX_NOOP=1 run_verify
check "cut-short build: the log has exit code and cause" 'grep -q "Build ended without a red gate: exit 143, killed by signal 15, running: backend" "$w/step.log"'
check "cut-short build: reason is not gate unknown" '! grep -q "gate unknown" "$w/workspace/out/verify-reason" && grep -q "^Build red after .*did not finish.*killed by signal 15" "$w/workspace/out/verify-reason"'
check "cut-short build: still not green (verify-failed, needs-human, no-auto-merge)" '[ -e "$w/workspace/out/verify-failed" ] && [ -s "$w/workspace/out/needs-human" ] && [ -e "$w/workspace/out/no-auto-merge" ]'
# A real red gate keeps naming the gate
setup enforce
FC="$(bundle '{"verify": {"command": "printf \"| backend | :x: fail |\\n\" > '"$w"'/workspace/out/ci-gates.md; exit 1", "max_fix_attempts": 1}}')"
FIX_NOOP=1 run_verify
check "red gate: reason names the gate" 'grep -q "^Build red after .*gate backend failed" "$w/workspace/out/verify-reason"'

# Every build attempt is kept in out/debug/verify-attempts.jsonl (a red first attempt that the fix cured left nothing in the run log)
setup enforce
cmd='H="| Gate | Result | Time | Note |\n|---|---|---|---|\n"; if [ -e '"$w"'/m ]; then printf "$H| backend | :white_check_mark: pass | 40s | |\n" > '"$w"'/workspace/out/ci-gates.md; exit 0; fi; touch '"$w"'/m; echo "=== gate backend: FAIL (exit 1) ==="; echo "FAILED tests/unit/test_a.py::test_x - assert 0 == 1"; printf "$H| backend | :x: fail | 90s | FAILED tests/unit/test_a.py::test_x | \n" > '"$w"'/workspace/out/ci-gates.md; exit 1'
FC="$(bundle "$(jq -nc --arg c "$cmd" '{verify: {command: $c, max_fix_attempts: 2}}')")"
run_verify
att="$w/workspace/out/debug/verify-attempts.jsonl"
check "attempts record: one line per build attempt" '[ "$(wc -l < "$att")" = 2 ]'
check "attempts record: first attempt red with exit code, gate, test name and log lines" 'jq -e -s ".[0] | .attempt == 1 and .rc == 1 and .gates[0].g == \"backend\" and .gates[0].r == \"f\" and .gates[0].s == 90 and (.gates[0].n | test(\"test_x\")) and (.why | test(\"gate backend: FAIL\"))" "$att" >/dev/null'
check "attempts record: second attempt green" 'jq -e -s ".[1] | .attempt == 2 and .rc == 0 and .gates[0].r == \"p\"" "$att" >/dev/null'
check "attempts record: reason is bounded" '[ "$(jq -s "[.[].why | length] | max" "$att")" -le 3000 ]'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; echo "--- last step log:"; tail -n 30 "$w/step.log"; exit 1; fi
echo "all tests passed"

