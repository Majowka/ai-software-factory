#!/usr/bin/env bash
# The shared agent policy (agent-policy.sh in the agent-config ConfigMap, applied by agent-run.sh to EVERY agent invocation).
# Fails when an agent-run.sh call site names a task the policy table does not know, when a task misses a part of the policy that is not a
# documented exception, when an engine is started anywhere but in agent-run.sh, or when the Claude Code settings (hooks) are not the single
# settings of every Claude call. Background (2026-12-06): the rules were copied into four prompts; ci-fix, review, triage, requirements and
# the verify fix calls had a part or none ("bash file reads 3, lsp 0" on a ci-fix run). Needs python3 with yaml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; fails=$((fails + 1)); }

cp "$repo_root/agents/agent-config/agent-policy.sh" "$w/policy.sh"
cp "$repo_root/agents/agent-config/agent-run.sh" "$w/agent-run.sh"
cp "$repo_root/agents/agent-config/claude-settings.json" "$w/settings.json"
source "$w/policy.sh"

# 1. every agent-run.sh call site: the task it runs is in the table of known tasks (a new task name must be added here AND decided in policy_parts)
known=" plan implement fix ci-fix review requirements triage "
sites=0
while IFS=: read -r f n line; do
  task="$(sed -nE 's/.*bash \/config\/agent-run\.sh +("?\$TASK"?|[a-z-]+).*/\1/p' <<<"$line" | head -n 1)"
  [ -n "$task" ] || continue
  sites=$((sites + 1))
  if [ "$task" = '$TASK' ] || [ "$task" = '"$TASK"' ]; then
    # the pr-comment pipeline: TASK is implement or ci-fix
    grep -q '^ *TASK=implement' "$repo_root/$f" && grep -q '^ *TASK=ci-fix' "$repo_root/$f" || fail "$f:$n: TASK is not set to implement/ci-fix"
    continue
  fi
  case "$known" in *" $task "*) ;; *) fail "$f:$n: agent-run.sh runs the unknown task '$task': add it to agent-policy.sh (policy_parts) and to this test" ;; esac
done < <(grep -n 'bash /config/agent-run\.sh [a-z"$]' "$repo_root"/tekton/*.yaml | sed -E "s#^$repo_root/##; s/^([^:]+):([0-9]+):/\1:\2:/")
[ "$sites" -ge 12 ] || fail "agent-run.sh call sites not found ($sites)"
ok "$sites agent-run.sh call sites, every task is in the table of known tasks"

# 2. the policy of every task
parts() { AGENT_ISOLATED="${2-}" policy_parts "$1"; }
for t in PLAN IMPLEMENT FIX CI_FIX REVIEW TRIAGE REQUIREMENTS SOMETHING_NEW; do
  [ -n "$(AGENT_ISOLATED= agent_policy_prompt "$t")" ] || fail "$t gets no policy"
  case "$(parts "$t")" in *nav*|*readonly*) ;; *) fail "$t has no rule for finding code: $(parts "$t")" ;; esac
done
for t in PLAN IMPLEMENT FIX CI_FIX TRIAGE REQUIREMENTS SOMETHING_NEW; do
  case "$(parts "$t")" in *nav*) ;; *) fail "$t misses the LSP rule (only the isolated review of a pull request is exempt)" ;; esac
done
case "$(parts REVIEW 1)" in readonly) ;; *) fail "the review of a pull request must be readonly (no LSP, documented exception): $(parts REVIEW 1)" ;; esac
case "$(parts REVIEW)" in nav) ;; *) fail "the self-review (not isolated) has LSP: $(parts REVIEW)" ;; esac
for t in IMPLEMENT FIX CI_FIX; do policy_has "$t" tests || fail "$t misses the targeted-test rule"; done
for t in PLAN REVIEW TRIAGE REQUIREMENTS; do ! policy_has "$t" tests || fail "$t has a test rule but runs no tests (documented exception list is out of date)"; done
policy_has PLAN plan || fail "PLAN misses the plan-shape rule"
policy_has PLAN workflow || fail "PLAN misses the workflow rule (the planner must not plan .github/workflows/ edits, mm#10151)"
for t in IMPLEMENT FIX CI_FIX REVIEW TRIAGE REQUIREMENTS; do ! policy_has "$t" workflow || fail "$t has the planner's workflow rule"; done
p_wf="$(agent_policy_prompt PLAN)"
for want in "Needs a person" "_No code changes._" ".github/workflows/"; do grep -qF -- "$want" <<<"$p_wf" || fail "the PLAN workflow rule lacks: $want"; done
for t in IMPLEMENT FIX CI_FIX; do policy_has "$t" deps || fail "$t misses the dependency rule (npm install and lock file updates must be allowed)"; done
for t in PLAN REVIEW TRIAGE REQUIREMENTS; do ! policy_has "$t" deps || fail "$t has a dependency rule but installs nothing"; done
grep -q "export npm_config_ignore_scripts=true" "$w/agent-run.sh" || fail "agent-run.sh does not export npm_config_ignore_scripts=true (install scripts must stay off)"
grep -q "package-lock.json" <<<"$(agent_policy_prompt IMPLEMENT)" && grep -q "npm install" <<<"$(agent_policy_prompt FIX)" || fail "the dependency text lacks npm install or the lock file"
! grep -q 'LSP tool' <<<"$(AGENT_ISOLATED=1 agent_policy_prompt REVIEW)" || fail "the isolated review is told to use LSP"
grep -q "documentSymbol" <<<"$(agent_policy_prompt CI_FIX)" && grep -q "targeted" <<<"$(agent_policy_prompt CI_FIX)" || fail "the ci-fix text lacks LSP or the test rule"
ok "every task has the LSP / read rule (exception: review of a pull request), IMPLEMENT FIX CI_FIX have the test rule, a new task gets the default"

# 2b. learned lessons: the rules of the arm=on runs are in the prompt of the editing tasks (the installed skills were never invoked), never without the file
mkdir -p "$w/out"; printf '### demo-lesson\nRead once.\n' > "$w/out/learned-rules.md"
for t in IMPLEMENT FIX CI_FIX; do
  grep -q "demo-lesson" <<<"$(FACTORY_OUT_DIR="$w/out" agent_policy_prompt "$t" 2>/dev/null)" || fail "$t: learned lessons are not in the prompt"
done
for t in PLAN TRIAGE REQUIREMENTS; do ! grep -q "demo-lesson" <<<"$(FACTORY_OUT_DIR="$w/out" agent_policy_prompt "$t" 2>/dev/null)" || fail "$t gets learned lessons"; done
rm -f "$w/out/learned-rules.md"
! grep -q "Lessons from earlier" <<<"$(FACTORY_OUT_DIR="$w/out" agent_policy_prompt IMPLEMENT 2>/dev/null)" || fail "lessons text without a lessons file (control arm)"
ok "learned lessons go into the prompt of IMPLEMENT FIX CI_FIX only when the run is in arm=on"

# 3. agent-run.sh applies it to every task: sources the policy, appends it to the prompt, derives FACTORY_TARGETED_TESTS from it
grep -q 'source /config/agent-policy.sh' "$w/agent-run.sh" && grep -q 'prompt="${prompt}$(agent_policy_prompt "$task")"' "$w/agent-run.sh" \
  && grep -q 'policy_has "$task" tests' "$w/agent-run.sh" && ok "agent-run.sh applies the policy to the prompt and derives the test hook from it" || fail "agent-run.sh does not apply the policy"
# no task-specific prompt rules left outside the policy (the copies of the LSP rule in the pipelines)
! grep -ln 'call the lsp tool before grep' "$repo_root"/tekton/*.yaml || fail "a pipeline still carries its own copy of the LSP rule"

# 3b. the hooks are enforced uniformly: both hook switches of run_claude come from the policy, for every task, in the one process env of the one Claude call
grep -q 'policy_has "$task" tests' "$w/agent-run.sh" && grep -q 'policy_has "$task" nav && \[ -n "$lsp_plugins" \]' "$w/agent-run.sh" \
  && grep -q 'FACTORY_LSP_READ_GATE="$lsp_read_gate" FACTORY_TARGETED_TESTS="$targeted_tests"' "$w/agent-run.sh" \
  && ok "run_claude sets the Read gate (nav tasks with LSP plugins) and the test hook (tests tasks) from the policy" || fail "run_claude hook switches are not derived from the policy"
# the always-on hooks (source print shim for all text files, edit gate, workflow guard, refusal caps) have no switch: they apply to every Claude call
python3 - "$repo_root/agents/agent-config" <<'PY3' && ok "print shim covers the code of the language servers (not config, doc, script files); caps: 2 per file / 4 per session (read gate), 2 / 8 (edit gate), 3 per command kind (suite hook)" || fail "hook coverage or caps changed"
import os, sys
sp = open(os.path.join(sys.argv[1], "deny-source-print.sh")).read()
for ext in ("go", "py", "ts", "js"):
    assert ext in sp.split("sed[[:space:]]+-n")[1], ext
lg = open(os.path.join(sys.argv[1], "lsp-gate.sh")).read()
assert '"$n" -lt 2 ] && [ "$t" -lt 4 ]' in lg and '"$n" -lt 2 ] && [ "$t" -lt 8 ]' in lg
assert "-lt 3" in open(os.path.join(sys.argv[1], "deny-full-suite.sh")).read()
PY3

# 4. engines are started only by agent-run.sh, and Claude Code always with the one settings file (hooks: Read gate, source print, full suite, workflow guard)
others="$(grep -rnE '(^|[ (;])(claude -p|opencode run)' "$repo_root"/tekton "$repo_root"/agents --include=*.yaml --include=*.sh --include=*.py | grep -v '/tests/' | grep -v 'agents/agent-config/agent-run.sh' | grep -vE '^[^:]+:[0-9]+: *#' || true)"
[ -z "$others" ] || fail "an engine is started outside agent-run.sh: $others"
[ "$(grep -c 'claude -p --model' "$w/agent-run.sh")" = 1 ] && grep -q 'claude -p --model "$model" ${effort:+--effort "$effort"} --settings /config/claude-settings.json' "$w/agent-run.sh" \
  && ok "one Claude Code invocation, always with claude-settings.json; no engine outside agent-run.sh" || fail "Claude Code is started more than once or without the settings"
python3 - "$w/settings.json" <<'PY2' || fail "claude-settings.json: a policy hook is missing"
import sys, json
h = json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]
cmds = " ".join(x["command"] for e in h for x in e["hooks"])
for need in ("deny-source-print.sh", "deny-full-suite.sh", "read-guard.sh", "lsp-gate.sh gate", "lsp-gate.sh mark", "deny-workflow-edit.sh"):
    assert need in cmds, need
assert any(e["matcher"] == "Read" for e in h)
PY2
ok "claude-settings.json carries every policy hook"

# 5. fail closed: without the policy file agent-run.sh refuses to start the agent (exit 78), it never runs without the test rule and the Read gate
mkdir -p "$w/cfg" "$w/ws"
sed -e "s#/config/#$w/cfg/#g" -e "s#/workspace/#$w/ws/#g" "$w/agent-run.sh" > "$w/agent-run-local.sh"
rc=0; (cd "$w/ws" && bash "$w/agent-run-local.sh" implement 60 "$w/ws/log" "x" >/dev/null 2>"$w/err" </dev/null) || rc=$?
{ [ "$rc" = 78 ] && grep -q "refusing to run the agent without the shared policy" "$w/err"; } && ok "a missing agent-policy.sh stops the run (exit 78)" || fail "missing policy: rc=$rc $(cat "$w/err")"
# 6. the definition of a bash file read (usage metric): a print that starts a command; a filter after a pipe is not one
python3 - "$repo_root/agents/agent-config/agent-run.sh" <<'PY4' && ok "bash_reads counts commands that start with a print, not pipe filters" || fail "bash_reads definition"
import sys, re, json, subprocess
src = open(sys.argv[1]).read()
m = re.search(r"jq -cs '(def isread:.*?);\n\s+\. as \$all", src, re.S)
defn = m.group(1) + ";"
def isread(c):
    out = subprocess.run(["jq", "-c", defn + " select(.tool == \"bash\" and isread)", "-"], input=json.dumps({"tool": "bash", "a": {"c": c}}), capture_output=True, text=True, check=True).stdout
    return bool(out.strip())
for c in ("cat package.json", "sed -n 1,5p a.md", "cd x && head -n 3 f", "echo a; tail -5 f", "tail -c 200 f | od -c", "cat self-review.diff", "cat a.txt 2>&1", "cat a.txt 2>/dev/null", "printf 'x\n' > o.txt; cat other.txt", "cat > a.md <<EOF\nx\nEOF\ncat b.md", "echo hi\ncat a.md"):
    assert isread(c), c
for c in ("go test ./... | tail -n 40", "git diff | head", "grep x f | sed -n 1,3p", "ls | head", "cat > plan.md <<EOF\nx\nEOF", "cat >> plan.md <<'EOF'\nx\nEOF", "cat <<EOF\nx\nEOF", "printf '%s' x > plan.md", "sed -n 1,5p a.md > out.md", "echo a; cat > b.md <<EOF", "printf 'title: fix(x): y\n\nscope: partial\n' > .agent-pr.txt", "printf 'title: x\n' > .agent-pr.txt && cat .agent-pr.txt", "printf 'a\ncat b\nhead c; d\n' > p.txt", "cat > pr.md <<'EOF'\nhead of the text; a | b\ncat x\nEOF\ncat pr.md", "cat"):
    assert not isread(c), c
PY4
# 7. the run-status table of the factory is no task context: every pipeline that builds a conversation leaves it out
for f in pipeline-triage-agent pipeline-issue-comment-agent pipeline-pr-comment-agent; do
  grep -q 'startswith("<!-- ai-factory:run-status -->")' "$repo_root/tekton/$f.yaml" && ok "$f leaves the run-status comment out of the conversation" || fail "$f puts the run-status comment into the prompt"
done

[ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
