#!/usr/bin/env bash
# Test environment of the implement step (test-env.sh and VERIFY_MODE=prepare|describe of the mesh-manager verify script).
# - the mesh-manager script in prepare mode installs the environments, writes prepare.tsv and touches neither git nor tests;
#   describe prints how to run tests and does nothing else; a venv that differs from its install is recreated;
# - test-env.sh picks the script like verify-build (skip / verify-command, enforce bundle, agent-config key, pom.xml), runs it
#   without the engines' secrets, reports ready / partial / unavailable, kills a preparation that overruns with its children,
#   keeps the agent's deadline, and never fails.
# Needs bash, jq, python3 (PyYAML), setsid.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP:-}" ] || trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
# a killed process whose parent is gone may stay a zombie in a container without an init: that is not alive
alive() { local st; st="$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)"; [ -n "$st" ] && [ "$st" != Z ]; }
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm"; }

mkdir -p "$w/bin" "$w/home"
rm -f "$w/realpy"; printf '#!/usr/bin/env bash\nexit 0\n' > "$w/realpy"; chmod 755 "$w/realpy"
key verify--majowka--mesh-manager.sh > "$w/mm.sh"
# Fake tools. uv: venv creates the directory, pip install fails for the bridge when UV_FAIL=bridge, pip freeze lists what is
# "installed". go, git, pytest and mvn record their calls.
cat > "$w/bin/uv" <<EOF2
#!/usr/bin/env bash
echo "uv \$* UVDIR=\${UV_PYTHON_INSTALL_DIR:-}" >> "$w/calls"
case "\$1 \$2" in
  "pip install")
    [ -n "\${UV_FAIL_PIP:-}" ] && { echo "\$UV_FAIL_PIP" >&2; exit 1; }
    case "\${VIRTUAL_ENV:-}" in *bridge) [ "\${UV_FAIL:-}" = bridge ] && exit 1 ;; esac
    mkdir -p "\$VIRTUAL_ENV/lib"; echo "pkg==1" > "\$VIRTUAL_ENV/lib/installed" ;;
  "pip freeze") v="\${@: -1}"; v="\${v%/bin/python}"; cat "\$v/lib/installed" 2>/dev/null ;;
  "python install") ;;
  venv*) [ -n "\${UV_FAIL_VENV:-}" ] && { echo "\$UV_FAIL_VENV" >&2; exit 1; }; for a; do :; done; mkdir -p "\$a/bin"; [ -e "\$a/bin/python" ] || ln -s "$w/realpy" "\$a/bin/python" ;;
esac
exit 0
EOF2
for t in go pytest mvn; do printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\nexit 0\n' "$t" "$w" > "$w/bin/$t"; done
printf '#!/usr/bin/env bash\necho "git $*" >> "%s/calls"\nexec /usr/bin/git "$@"\n' "$w" > "$w/bin/git"
chmod +x "$w/bin/"*
export PATH="$w/bin:$PATH"

# ---- the mesh-manager script
r="$w/repo"; mkdir -p "$r/backend" "$r/bridge" "$r/bridge-go" "$w/out"
echo "coverage==7.6.0" > "$r/backend/requirements_ci.txt"; echo "pytest" > "$r/bridge/requirements-dev.txt"; echo "module x" > "$r/bridge-go/go.mod"
run_mm() { ( cd "$r" && HOME="$w/home" VERIFY_OUT="$w/out" VERIFY_MODE="$1" bash "$w/mm.sh" ); }
: > "$w/calls"
run_mm prepare > "$w/prep.out" 2>&1; rc=$?
check "prepare: exit 0 and every environment ok" "[ $rc -eq 0 ] && [ \"\$(cut -f1,2 \"$w/out/prepare.tsv\" | tr '\n\t' '  ')\" = 'backend ok guards ok bridge ok go ok frontend skip ' ]"
check "prepare: no git, no tests, no gate" "! grep -qE '^(git|pytest) ' \"$w/calls\" && ! grep -q 'gate ' \"$w/prep.out\" && grep -q '^go mod download' \"$w/calls\""
check "prepare: the header declares the modes" "head -n 5 \"$w/mm.sh\" | grep -q '^# verify-modes: prepare describe'"
: > "$w/calls"
run_mm describe > "$w/desc.out" 2>&1; rc=$?
check "describe: exit 0, names the venvs and the SQLite rule, runs nothing" "[ $rc -eq 0 ] && grep -q 'mesh-manager/bin/python' \"$w/desc.out\" && grep -q 'SKIP_ENV_VALIDATION=1' \"$w/desc.out\" && [ ! -s \"$w/calls\" ]"
# A package the agent added and a planted .pth: the venv is recreated
echo "evil==1" >> "$w/home/.cache/verify-venv/mesh-manager/lib/installed"
echo x > "$w/home/.cache/verify-venv/mesh-manager/evil.pth"
run_mm prepare > "$w/prep2.out" 2>&1
check "a venv that differs from its install is recreated" "grep -q 'differs from its install' \"$w/home/.cache/verify-gates/prepare-backend.log\" && [ ! -e \"$w/home/.cache/verify-venv/mesh-manager/evil.pth\" ]"
check "the real interpreter behind a venv's bin/python symlink is read-only (mode without write bits)" "[ \"\$(stat -c %A \"$w/realpy\" | cut -c3,6,9)\" = '---' ]"
# A broken interpreter (fails -c): the venv is recreated and the interpreter reinstalled
rm -f "$w/realpy"; printf '#!/usr/bin/env bash\nexit 1\n' > "$w/realpy"; chmod 755 "$w/realpy"
run_mm prepare > "$w/prep4.out" 2>&1
check "a broken interpreter: venv recreated, python reinstalled" "grep -q 'interpreter broken' \"$w/home/.cache/verify-gates/prepare-bridge.log\" && grep -q 'python install -q --reinstall' \"$w/calls\""
rm -f "$w/realpy"; printf '#!/usr/bin/env bash\nexit 0\n' > "$w/realpy"; chmod 755 "$w/realpy"
UV_FAIL=bridge run_mm prepare > "$w/prep3.out" 2>&1; rc=$?
check "a failing environment: exit 1 and fail in prepare.tsv, the others are done" "[ $rc -eq 1 ] && grep -q '^bridge	fail' \"$w/out/prepare.tsv\" && grep -q '^go	ok' \"$w/out/prepare.tsv\""

# Python 3.11 is downloaded into a directory the step may write to, not the image's /opt/uv/python
check "bridge: uv downloads Python 3.11 into a writable directory" "grep -q 'venv.* -p 3.11 .*UVDIR=$w/home/.cache/uv-python' \"$w/calls\""
check "other environments keep the image's Python dir" "! grep -E 'venv.* -p 3.13' \"$w/calls\" | grep -q 'uv-python'"

# Full mode: an environment that cannot be built for reasons of the infrastructure is `infra` (no FAIL, exit 0, a
# construction row), a broken dependency stays FAIL
mkdir -p "$r/scripts/ci" "$r/tests/unit"
printf 'import sys\nsys.exit(0)\n' > "$r/scripts/ci/check-test-shard-coverage.py"
( cd "$r" && git init -q . && git config user.email t@t && git config user.name t && git add -A && git commit -qm init && echo x >> backend/requirements_ci.txt )
run_full() { ( cd "$r" && HOME="$w/full-home" VERIFY_OUT="$w/out" VERIFY_GATES=guards VERIFY_MODE=full bash "$w/mm.sh" ); }
rm -rf "$w/full-home"
UV_FAIL_VENV="error: Failed to create directory /opt/uv/python: Permission denied (os error 13)" run_full > "$w/full1.out" 2>&1; rc=$?
check "an environment that cannot be built (permission denied): gate infra, exit 0" "[ $rc -eq 0 ] && grep -q ':construction: infrastructure, not run' \"$w/out/ci-gates.md\" && grep -q 'gate guards: infra' \"$w/full1.out\" && ! grep -q ':x:' \"$w/out/ci-gates.md\""
rm -rf "$w/full-home"
UV_FAIL_PIP="error: No solution found when resolving dependencies: foo conflicts with bar" run_full > "$w/full2.out" 2>&1; rc=$?
check "a dependency conflict is the change's: gate FAIL, exit 1" "[ $rc -eq 1 ] && grep -q ':x: fail' \"$w/out/ci-gates.md\""

# ---- test-env.sh
mkdir -p "$w/c" "$w/ws/out" "$w/ws/repo" "$w/ws/factory"
key proc-sweep.sh > "$w/c/proc-sweep.sh"
key test-env.sh | sed -e "s#/config/#$w/c/#g" -e "s#/workspace/#$w/ws/#g" -e "s#/opt/factory/factory_config.py#$w/fc.py#g" > "$w/test-env.sh"
printf 'FACTORY_CONFIG_MODE=observe\n' > "$w/c/factory-config.env"
cat > "$w/fc.py" <<'EOF2'
#!/usr/bin/env python3
import json, os, sys
if os.environ.get("FC_FAIL"):
    sys.exit(1)
print(json.dumps({"mode": "enforce", "verify_script": open(os.environ["FC_SCRIPT"]).read(), "config": {"verify": {}}}))
EOF2
# A verify script that declares the modes and leaves a record of its environment: good <exit of prepare> <prepare.tsv>
good() {
  cat <<EOF2
#!/usr/bin/env bash
# verify-modes: prepare describe
env > "$w/script-env"; echo "mode=\$VERIFY_MODE" >> "$w/script-env"
case "\$VERIFY_MODE" in
  prepare) printf '$2' > "\$VERIFY_OUT/prepare.tsv"; exit $1 ;;
  describe) echo "HOWTO: run pytest on one file" ;;
esac
EOF2
}
te() { ( cd "$w" && env -i PATH="$PATH" HOME="$w/home" REPO_FULL_NAME="Majowka/demo" "$@" bash "$w/test-env.sh" 2> "$w/te.err" ); }
good 0 'backend\tok\t3\nguards\tok\t1\n' > "$w/c/verify--majowka--demo.sh"
out="$(te OPENCODE_API_KEY=secret1 CLAUDE_CODE_OAUTH_TOKEN=secret2 GH_TOKEN=secret3 FOO=bar)"; rc=$?
check "ready: block with status, environments, how-to and the rules" "[ $rc -eq 0 ] && grep -q 'prepared before you started): ready' <<<\"\$out\" && grep -q 'backend ready (3s)' <<<\"\$out\" && grep -q 'HOWTO: run pytest' <<<\"\$out\" && grep -q 'Do not run whole CI shards' <<<\"\$out\""
check "the script ran without the engines' secrets" "grep -q '^mode=describe' \"$w/script-env\" && ! grep -q 'secret' \"$w/script-env\""
good 1 'backend\tok\t3\nbridge\tfail\t2\n' > "$w/c/verify--majowka--demo.sh"
out="$(te)"; check "one environment failed: partial" "grep -q 'started): partial' <<<\"\$out\" && grep -q 'bridge FAILED' <<<\"\$out\""
good 1 'backend\tfail\t2\n' > "$w/c/verify--majowka--demo.sh"
out="$(te)"; check "none ready: unavailable" "grep -q 'started): unavailable' <<<\"\$out\""
printf '#!/usr/bin/env bash\n# no declaration\nexit 0\n' > "$w/c/verify--majowka--demo.sh"
out="$(te)"; rc=$?; check "a script without the declaration: a block that says why, exit 0" "[ $rc -eq 0 ] && grep -q 'not prepared by the pipeline (the verify script of the repository does not support the prepare mode)' <<<\"\$out\""
good 0 'backend\tok\t3\n' > "$w/c/verify--majowka--demo.sh"
out="$(te VERIFY_COMMAND=skip)"; check "verify-command skip: nothing" "[ -z \"\$out\" ]"
out="$(te VERIFY_COMMAND='make test')"; check "verify-command set by the run: a block that says why" "grep -q 'not prepared by the pipeline (the run sets its own verify command)' <<<\"\$out\""
touch "$w/ws/skip"; out="$(te)"; check "/workspace/skip (the plan asked questions): nothing" "[ -z \"\$out\" ]"; rm -f "$w/ws/skip"
out="$(te AGENT_DEADLINE=$(( $(date +%s) + 100 )))"; check "too little time before the agent deadline: a block that says why" "grep -q 'not prepared by the pipeline (not enough time' <<<\"\$out\" && grep -q 'not enough time' \"$w/te.err\""
out="$(te AGENT_DEADLINE=$(( $(date +%s) + 1500 )) TEST_ENV_MIN_SECONDS=60)"; check "15 minutes of margin are kept, the rest may be used" "grep -q 'started): ready' <<<\"\$out\""
out="$(env -i PATH="$PATH" bash "$w/test-env.sh" 2>/dev/null)"; rc=$?; check "no variables at all (set -u): exit 0, a block that says why" "[ $rc -eq 0 ] && grep -q 'not prepared by the pipeline (no verify script' <<<\"\$out\""
# An enforce bundle wins over the agent-config key; one that changed since loading (the loader fails) falls back to the key
printf 'FACTORY_CONFIG_MODE=enforce\n' > "$w/c/factory-config.env"
printf '#!/usr/bin/env bash\n# verify-modes: prepare\nprintf "backend\\tok\\t9\\n" > "$VERIFY_OUT/prepare.tsv"\n' > "$w/bundle.sh"
out="$(te FACTORY_CONFIG=abc:def:ok FC_SCRIPT="$w/bundle.sh")"; check "enforce: the script of the bundle runs" "grep -q 'backend ready (9s)' <<<\"\$out\""
out="$(te FACTORY_CONFIG=abc:def:ok FC_SCRIPT="$w/bundle.sh" FC_FAIL=1)"; check "enforce, bundle changed since loading: the agent-config script" "grep -q 'backend ready (3s)' <<<\"\$out\""
printf 'FACTORY_CONFIG_MODE=observe\n' > "$w/c/factory-config.env"
out="$(te FACTORY_CONFIG=abc:def:ok FC_SCRIPT="$w/bundle.sh")"; check "observe: the bundle is not used" "grep -q 'backend ready (3s)' <<<\"\$out\""
# An overrun: killed with its children, the half-installed venv cache is discarded
cat > "$w/c/verify--majowka--demo.sh" <<EOF2
#!/usr/bin/env bash
# verify-modes: prepare
mkdir -p "$w/home/.cache/verify-venv/x"
sleep 301 & echo \$! > "$w/child.pid"
sleep 300
EOF2
out="$(te TEST_ENV_TIMEOUT=2 TEST_ENV_MIN_SECONDS=1)"; sleep 0.5
check "an overrun: unavailable, the child killed, the venv cache discarded" "grep -q 'started): unavailable' <<<\"\$out\" && ! alive \$(cat \"$w/child.pid\") && [ ! -e \"$w/home/.cache/verify-venv\" ]"
# A Maven repository without a script
rm -f "$w/c/verify--majowka--demo.sh"; touch "$w/ws/repo/pom.xml"
: > "$w/calls"; out="$(te)"
check "pom.xml without a script: Maven dependencies, ready" "grep -q 'started): ready' <<<\"\$out\" && grep -q 'dependency:resolve' \"$w/calls\""
rm -f "$w/ws/repo/pom.xml"; out="$(te)"; check "no script, no pom.xml: a block that says why" "grep -q 'not prepared by the pipeline (no verify script for the repository and no Maven build)' <<<\"\$out\""
# Every pipeline with an implement / fix step calls it fail-open, after the plan's early exit and before the engine
python3 - "$repo_root/tekton" <<'PY' && ok_step=1 || ok_step=0
import sys, yaml
for f, task, run in (("pipeline-issue-agent", "implement-and-create-pr", "agent-run.sh implement"),
                     ("pipeline-issue-comment-agent", "handle-issue-comment", "agent-run.sh implement"),
                     ("pipeline-pr-comment-agent", "handle-pr-comment", 'agent-run.sh "$TASK"')):
    d = yaml.safe_load(open("%s/%s.yaml" % (sys.argv[1], f)))
    t = [x for x in d["spec"]["tasks"] if x["name"] == task][0]
    spec = t["taskSpec"]
    step = [x for x in spec["steps"] if x["name"] == "agent"][0]
    sc = step["script"]
    assert sc.index("test-env.sh") < sc.index(run), f
    assert '|| TEST_ENV_BLOCK=""' in sc, f
    assert "[test-env] prepare.tsv: " in sc and "[test-env] took" in sc and "test-env.log" in sc, f   # the result reaches the pod log
    env = {e["name"]: e.get("value") for e in step["env"]}
    assert env["VERIFY_COMMAND"] == "$(params.verify-command)" and env["REPO_FULL_NAME"] == "$(params.repo-full-name)" and env["GOMEMLIMIT"], f
    assert step["computeResources"]["limits"]["memory"] == "3Gi", f
    assert any(p["name"] == "verify-command" for p in spec["params"]), f
    assert any(p["name"] == "verify-command" for p in t["params"]), f
    if f == "pipeline-issue-agent":
        assert sc.index("/workspace/skip") < sc.index("test-env.sh")
PY
check "the pipelines with an implement step: order, fail-open, env, 3Gi, verify-command passed" "[ $ok_step -eq 1 ]"
[ "$fails" -eq 0 ] && echo "all tests passed" || { echo "$fails check(s) failed"; exit 1; }
