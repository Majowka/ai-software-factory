#!/usr/bin/env bash
# verify-modes: prepare describe
# (VERIFY_MODE=lint is a third mode, run by the agent through `describe`'s instructions: lint of the changed files only)
# Majowka/mesh-manager: a small copy of the repository's CI, so that a factory pull request is not red there.
# Each gate runs only when the change touches its paths (like detect-changes in their workflows); all selected gates
# run even when one fails, then the script exits 1 with a summary. Exception (fail fast, VERIFY_FAIL_FAST=0 turns it
# off): a red guards gate stops alembic and backend, and a backend shard that failed last attempt runs first and, when
# still red, stops the other shards. Results also go to /workspace/out/ci-gates.md
# (self-review and the pull request description read it).
#   base-sync      backend/alembic/versions: the change moves onto the newest base branch, so a migration that a
#                  merged PR added meanwhile shows up here (alembic heads), not as a down_revision fork in CI
#   guards         always: scripts/ci/check-test-shard-coverage.py and the root guard tests (ci.yml ci-guard-tests:
#                  workflow guards, generated reference docs drift, db contract manifest)
#   go             bridge-go/**: go vet (3 variants), golangci-lint v2.15.0 with their .golangci.yml, openwrt build,
#                  go test -race and go test -tags openwrt (bridge-go.yml)
#   bridge         bridge/**: flake8 E9/F, Bandit -ll on the production code, bridge/tests/unit (bridge-pipeline.yml,
#                  security.yml)
#   alembic        backend/alembic/**, backend/app/models/**, requirements: alembic heads, upgrade head and alembic
#                  check on TimescaleDB (ci.yml alembic-check), against the shared verify-postgres service
#   backend        backend/** or frontend/src/services/**: API contract check and the unit shards of
#                  ci-backend.yml (unit-core, unit-api, unit-services, unit-bridge) on SQLite
#   frontend       frontend/**: the Vitest tests that import a changed file (`vitest related`, a changed test runs itself);
#                  the whole suite when package.json, the lock file or a Vitest/Vite/TypeScript config changed. npm ci
#                  (prepared before the agent starts, so the agent can run the same tests), a hard time limit per run (a test
#                  that never ends fails the gate instead of the step), unhandled errors fail the run like in CI
# Not here, left to their CI: real-integration shards, bridge-go integration tests (MQTT), QEMU/OpenWRT, image
# builds, smoke, frontend lint / type check / build (the tests are the frontend gate). VERIFY_GATES=all runs every gate whatever the change; VERIFY_GATES="go bridge" only
# those (when the change touches them).
set -uo pipefail

OUT="${VERIFY_OUT:-/workspace/out}"
GATES_MD="${OUT}/ci-gates.md"
GATE_LOGS="${HOME}/.cache/verify-gates"
mkdir -p "$GATE_LOGS" "$OUT"
ROOT="$(pwd)"
export GOTOOLCHAIN=auto
# The Go gates must not size themselves by the node (GOMAXPROCS = all its CPUs, race detector, parallel packages):
# the step is limited to a few CPUs and some GiB, and an OOM kill ends the whole run (2026-11-30, mesh-manager)
export GOMAXPROCS="${GOMAXPROCS:-2}" GOMEMLIMIT="${GOMEMLIMIT:-1GiB}" GOFLAGS="${GOFLAGS:--p=2}"
SECRET_KEY_CI=f0e1d2c3b4a5968778695a4b3c2d1e0f

# ---- Environments (uv cache in $HOME on the run workspace). Defined before anything that touches git, because the
# implement step runs this script with VERIFY_MODE=prepare (test-env.sh): dependencies only, no tests, no git, no database
venv_root="${HOME}/.cache/verify-venv"
backend_venv="${venv_root}/mesh-manager"
guards_venv="${venv_root}/mesh-manager-guards"
bridge_venv="${venv_root}/mesh-manager-bridge"
# Some bridge tests run a script through a fake venv whose bin/python is a symlink to sys.executable. A symlink
# outside the venv has no pyvenv.cfg next to it, so it starts the bare uv-managed Python 3.11 (no site-packages: no
# PyYAML), whereas in CI setup-python installs the requirements into the interpreter itself. PYTHONPATH gives such
# child interpreters the venv's packages, as in CI.
bridge_pyver=3.11   # the one version of the bridge venv (env_bridge and the path below)
bridge_pythonpath="${bridge_venv}/lib/python${bridge_pyver}/site-packages"
# venv_state <venv>: installed packages and every .pth / sitecustomize file. Recorded after an install; a venv that no
# longer matches (the agent installed or planted something) is recreated, so a gate never runs on what the agent added
venv_state() {
  { uv pip freeze --python "$1/bin/python" 2>/dev/null; find "$1" \( -name '*.pth' -o -name 'sitecustomize.py' -o -name 'usercustomize.py' \) 2>/dev/null | sort; } | sha256sum | cut -d' ' -f1
}
venv_fresh() { # venv_fresh <venv> <python>
  if [ -d "$1" ] && { [ ! -f "$1.state" ] || [ "$(venv_state "$1")" != "$(cat "$1.state")" ]; }; then
    echo "venv $1 differs from its install: recreated"; rm -rf "$1" "$1.state"
  fi
  # A venv's bin/python is a symlink to the uv-managed interpreter, and a test's fake venv symlinks to it again: a write
  # to either (the agent "repairing" it) overwrites the real binary. A broken interpreter is reinstalled, then the real
  # binary is made read-only, so a write through any symlink fails instead of clobbering it (no-op where it is root's).
  if { [ -e "$1/bin/python" ] || [ -L "$1/bin/python" ]; } && ! "$1/bin/python" -c 'import sys' >/dev/null 2>&1; then
    echo "venv $1: interpreter broken, recreated"; rm -rf "$1" "$1.state"
    uv python install -q --reinstall "$2" >/dev/null 2>&1 || echo "warning: reinstall of python $2 failed" >&2
  fi
  uv venv -q --allow-existing -p "$2" "$1" || return 1
  chmod a-w "$(readlink -f "$1/bin/python")" 2>/dev/null || echo "note: interpreter of $1 stays writable (not ours to chmod)" >&2
}
venv_done() { venv_state "$1" > "$1.state"; }
backend_env() {
  venv_fresh "$backend_venv" 3.13 || return 1
  VIRTUAL_ENV="$backend_venv" uv pip install -q -r "${ROOT}/backend/requirements_ci.txt" && venv_done "$backend_venv"
}
env_guards() {
  venv_fresh "$guards_venv" 3.13 || return 1
  VIRTUAL_ENV="$guards_venv" uv pip install -q pytest==8.3.4 pyyaml==6.0.3 requests==2.32.5 \
    "$(grep -E '^coverage==' "${ROOT}/backend/requirements_ci.txt")" && venv_done "$guards_venv"
}
env_bridge() {
  # Python 3.11 is not in the image: uv downloads it, and the image's install dir (/opt/uv/python) is root's
  UV_PYTHON_INSTALL_DIR="${HOME}/.cache/uv-python" venv_fresh "$bridge_venv" "$bridge_pyver" || return 1
  VIRTUAL_ENV="$bridge_venv" uv pip install -q -r "${ROOT}/bridge/requirements-dev.txt" flake8 bandit && venv_done "$bridge_venv"
}
env_go() { ( cd "${ROOT}/bridge-go" && go mod download ); }
# node_modules of the frontend (npm ci from the lock file, without install scripts). A tree that was installed from the same
# lock file is kept (the stamp), so the prepare step before the agent and the verify gate install it once
env_frontend() (
  cd "${ROOT}/frontend" || return 1
  [ -f package-lock.json ] || return 1
  if [ -d node_modules ] && [ "$(cat node_modules/.factory-lock-sha 2>/dev/null)" = "$(sha256sum package-lock.json | cut -d' ' -f1)" ]; then return 0; fi
  rm -rf node_modules
  npm_config_cache="${HOME}/.cache/npm" npm ci --ignore-scripts --no-audit --no-fund --prefer-offline --loglevel=error \
    && sha256sum package-lock.json | cut -d' ' -f1 > node_modules/.factory-lock-sha
)

# env_run <env function>: an environment that cannot be built for reasons of the infrastructure (permissions, network,
# disk) gives exit 4 (the gate is `infra`, not FAIL); any other failure (a dependency the change broke) stays exit 1
infra_re='permission denied|read-only file system|no space left|name resolution|could not resolve|network is unreachable|connection (refused|reset|timed out)|timed out|failed to (download|fetch)|error sending request|operation not permitted'
env_run() {
  local f rc=0; f="$(mktemp)"
  "$@" > "$f" 2>&1 || rc=$?
  cat "$f"
  if [ "$rc" -ne 0 ] && grep -qiE "$infra_re" "$f"; then
    echo "infrastructure: environment for the gate could not be built ($1): $(grep -iE "$infra_re" "$f" | tail -n 1 | cut -c1-160)"
    rm -f "$f"; return 4
  fi
  rm -f "$f"; return "$rc"
}

case "${VERIFY_MODE:-full}" in
  prepare)
    # One line per environment in $OUT/prepare.tsv: <name> <ok|fail|skip> <seconds>
    : > "${OUT}/prepare.tsv"; prep_rc=0
    for e in backend guards bridge go frontend; do
      case "$e" in
        backend) fn=backend_env; need="${ROOT}/backend/requirements_ci.txt" ;;
        guards)  fn=env_guards;  need="${ROOT}/backend/requirements_ci.txt" ;;
        bridge)  fn=env_bridge;  need="${ROOT}/bridge/requirements-dev.txt" ;;
        go)      fn=env_go;      need="${ROOT}/bridge-go/go.mod" ;;
        frontend) fn=env_frontend; need="${ROOT}/frontend/package-lock.json" ;;
      esac
      if [ ! -f "$need" ]; then printf '%s\tskip\t0\n' "$e" >> "${OUT}/prepare.tsv"; continue; fi
      t0=$SECONDS
      if "$fn" > "${GATE_LOGS}/prepare-${e}.log" 2>&1; then st=ok; else st=fail; prep_rc=1; tail -n 5 "${GATE_LOGS}/prepare-${e}.log"; fi
      printf '%s\t%s\t%s\n' "$e" "$st" "$((SECONDS - t0))" >> "${OUT}/prepare.tsv"
    done
    exit "$prep_rc" ;;
  describe)
    cat <<TXT
How the repository's tests run here (single files or directories, not the CI gates; the full gates run in verify):
- backend (Python 3.13): cd backend && env -u CI -u GITHUB_ACTIONS -u POSTGRES_AVAILABLE -u DATABASE_URL -u DATABASE_URL_SYNC \\
    TESTING=1 SKIP_ENV_VALIDATION=1 BCRYPT_ROUNDS=4 PYTEST_XDIST_AUTO_NUM_WORKERS=2 ${backend_venv}/bin/python -m pytest -p no:cacheprovider --timeout=120 <test file or dir>
  (SQLite, no Postgres or MQTT; tests/unit/bridge/ must run on its own, never together with other test directories)
- bridge (Python 3.11): PYTHONPATH=${bridge_pythonpath}\${PYTHONPATH:+:\$PYTHONPATH} ${bridge_venv}/bin/python -m pytest bridge/tests/unit/<file>   (flake8 and bandit are in that venv)
- root guard tests: ${guards_venv}/bin/python -m pytest tests/unit/<file> scripts/ci
- Go: cd bridge-go && go test ./<package>/...   (modules are downloaded; no -race, no integration tag)
- frontend (Vitest, node_modules are installed): cd frontend && NODE_OPTIONS=--max-old-space-size=2048 CI=1 timeout 300 npx --no-install vitest --config ./vitest.config.ts --run --maxWorkers=2 <test file>
  or the tests that import a file you changed: ... --run related <changed source file>. Run every frontend test you changed or added
  and the tests of the files you changed, and fix every failure and every "unhandled error" Vitest prints (verify fails on them like CI does;
  a leaked timer or socket that keeps running after the test is such an error). A test that hangs is a failure (the timeout above kills it): do not
  leave a test that waits for something that never comes (a fake-timer test must advance the timers it waits for).
- Lint, like the verify step (Go: go vet x3 + golangci-lint with the repository's config; bridge: flake8 + Bandit) on the files
  you changed, in seconds. Run it before you finish and fix every finding (an unchecked error such as recv.Close() fails the gate):
    VERIFY_MODE=lint bash /config/verify--majowka--mesh-manager.sh
Not available to you: the verify-postgres database (alembic), the real-integration shards, the frontend lint and type check (only the repository CI
runs them). Do not install packages, except the dependency change the task itself asks for (the dependency rule: npm install updates package.json and package-lock.json; node_modules exist, installed with --ignore-scripts).
TXT
    exit 0 ;;
esac

# ---- what changed: against the merge base with the base branch (covers the commits of a PR branch) plus the tree
upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
default_ref="$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/develop)"
if [ -n "$upstream" ] && [ "$(git rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 1)" = 0 ]; then
  base_ref="$upstream"      # issue pipelines: HEAD is the base branch, the change is only in the working tree
else
  base_ref="$default_ref"   # a pull request branch: compare with the default branch
fi
changed() {
  local mh
  # A conflict run has the base branch merged in and staged (MERGE_HEAD): the fork point of HEAD is then old, and a diff from it
  # lists everything the base changed since (a Tailwind PR 36 files + develop's own frontend files: package.json => the whole Vitest
  # suite, 12 min). The change under test is the tree against the merged base: what the PR itself changes.
  # Only when MERGE_HEAD is a commit of the base branch (an ancestor of base_ref): after a reset the unwind may also leave the
  # agent's own merge commit there, and the tree then equals it (an empty list) - that case keeps the fork-point diff below.
  # Also a commit of the default branch counts: a fix run on a PR branch has base_ref = the PR branch's upstream (origin/issue-...), and a
  # staged merge of develop is not an ancestor of it (mm 8724: 51 files instead of 7, package.json => the whole Vitest, 1453 s timeout).
  if mh="$(git rev-parse -q --verify MERGE_HEAD 2>/dev/null)" && { git merge-base --is-ancestor "$mh" "$base_ref" 2>/dev/null || git merge-base --is-ancestor "$mh" "$default_ref" 2>/dev/null; }; then
    local m; m="$({ git diff --name-only MERGE_HEAD; git ls-files --others --exclude-standard; } | sort -u)"
    # An empty list = the tree equals MERGE_HEAD. When MERGE_HEAD is the tip of the base branch (a real staged merge that adds nothing of
    # the PR's own) the empty list is right. When it is an older commit (the agent's own merge commit that develop already contains) the
    # PR's files are in the fork-point diff below.
    if [ -n "$m" ] || [ "$mh" = "$(git rev-parse -q --verify "$base_ref" 2>/dev/null)" ] || [ "$mh" = "$(git rev-parse -q --verify "$default_ref" 2>/dev/null)" ]; then
      printf '%s' "$m"; [ -z "$m" ] || printf '\n'; return 0
    fi
  fi
  local mb; mb="$(git merge-base HEAD "$base_ref" 2>/dev/null || git rev-parse HEAD)"
  { git diff --name-only "$mb"; git ls-files --others --exclude-standard; } | sort -u
}
CHANGED="$(changed)"
touches() { grep -qE "$1" <<<"$CHANGED"; }
want() {  # want <gate> <regex>; VERIFY_GATES: "all" runs every gate, a list of names runs only those (when touched)
  [ "${VERIFY_GATES:-}" = all ] && return 0
  if [ -n "${VERIFY_GATES:-}" ] && ! grep -qw -- "$1" <<<"$VERIFY_GATES"; then return 1; fi
  touches "$2"
}

declare -a G_NAME G_STATUS G_SECS G_NOTE
record() { G_NAME+=("$1"); G_STATUS+=("$2"); G_SECS+=("$3"); G_NOTE+=("${4:-}"); }
# run_gate <name> <function>: output to its own log (shown in full when it fails)
# gate_key <name> <path>...: fingerprint of what a gate reads (content of the files under the paths, working tree
# included, plus this script and, for gates that look at the base branch, its commit). The verify-build loop runs the
# script again after every fix (build fix, regression test, self-review fix): a gate that passed on the same
# fingerprint is not run again. VERIFY_GATE_CACHE=0 turns it off.
gate_key() {
  local name="$1"; shift
  {
    sha256sum "${BASH_SOURCE[0]}" 2>/dev/null
    case "$name" in base-sync|alembic|backend) git rev-parse "$base_ref" 2>/dev/null ;; esac
    git ls-files -z -c -o --exclude-standard -- "$@" 2>/dev/null \
      | while IFS= read -r -d '' f; do [ -f "$f" ] && printf '%s\0' "$f"; done \
      | xargs -0 -r sha256sum 2>/dev/null
  } | sha256sum | cut -d' ' -f1
}
declare -gA GATE_HUNG_ONCE=()
# gate_stacks <pid>: SIGABRT to the python processes below pid (pytest's faulthandler prints the stacks to its stderr, which is the
# gate log), py-spy dump where the image has it
gate_descendants() { local c; for c in $(cat /proc/"$1"/task/*/children 2>/dev/null || ps -o pid= --ppid "$1" 2>/dev/null); do echo "$c"; gate_descendants "$c"; done; }
gate_stacks() {
  local c p
  for c in $(cat /proc/"$1"/task/*/children 2>/dev/null || ps -o pid= --ppid "$1" 2>/dev/null); do gate_stacks "$c"; done
  case "$(tr '\0' ' ' < /proc/"$1"/cmdline 2>/dev/null)" in
    *python*)
      if command -v py-spy >/dev/null 2>&1; then echo "--- py-spy dump $1"; timeout 20 py-spy dump --pid "$1" 2>&1 | head -n 80; fi
      kill -ABRT "$1" 2>/dev/null ;;
  esac
}
run_gate() {
  local name="$1" fn="$2" rc=0 start=$SECONDS key="" kf="${GATE_LOGS}/${1}.passed-key"
  local orig_args=("${@:3}")
  shift 2
  if [ "${VERIFY_GATE_CACHE:-1}" != 0 ] && [ "$#" -gt 0 ]; then
    key="$(gate_key "$name" "$@")"
    if [ -n "$key" ] && [ "$(cat "$kf" 2>/dev/null)" = "$key" ]; then
      record "$name" pass 0 "unchanged since the attempt that passed, not run again"
      echo "=== gate ${name}: pass (inputs unchanged since the passing attempt, not run again) ==="
      { echo "=== gate ${name}: pass (cached) ===" >&3; } 2>/dev/null || true
      return 0
    fi
  fi
  rm -f "$kf"
  echo "=== gate ${name}: start ==="
  # fd 3 is the step's real stdout (verify-build task): the log file is only printed after the build, so an OOM kill
  # would otherwise not show which gate was running
  { echo "=== gate ${name}: start (cgroup memory $(gate_mem)) ===" >&3; } 2>/dev/null || true
  # While the gate runs: every 20 s its memory and the biggest processes to the step's stdout (fd 3), so that an OOM
  # kill leaves the culprit in the pod log (the 2026-11-30 OOM happened in the backend gate, not in Go)
  ( while sleep 20; do { echo "--- ${name} +$((SECONDS - start))s cgroup memory $(gate_mem): $(ps -eo rss=,pid=,comm= --sort=-rss 2>/dev/null | head -n 3 | awk '{r=$1; $1=""; printf "[%dMi%s] ", r/1024, substr($0,1,90)}') | last: $(tail -n 1 "${GATE_LOGS}/${name}.log" 2>/dev/null | cut -c1-140)" >&3; } 2>/dev/null; done ) &
  local sampler=$! watcher="" gpid
  rm -f "${GATE_LOGS}/${name}.stopped" "${GATE_LOGS}/${name}.note"
  ( "$fn" ) > "${GATE_LOGS}/${name}.log" 2>&1 &
  gpid=$!
  # Fail fast: a gate in FAIL_FAST_STOPS (the long backend lane) is stopped as soon as a cheap gate failed (fail_fast_trip).
  # Its result would be thrown away anyway: the fix round changes the code and the gate runs again. Without this, one red
  # guard cost two full backend runs (2026-12-03, mesh-manager#6985: verify 1003 s)
  if [ "${VERIFY_FAIL_FAST:-1}" != 0 ] && grep -qw -- "$name" <<<"${FAIL_FAST_STOPS:-}"; then
    ( while kill -0 "$gpid" 2>/dev/null; do
        if [ -f "$FAIL_FAST_FILE" ]; then : > "${GATE_LOGS}/${name}.stopped"; kill_tree "$gpid"; break; fi
        sleep 2
      done ) &
    watcher=$!
  fi
  # A gate that hangs (mm#9709: the backend gate never ended, the whole build was cut at 30 min and no gate had a result) is stopped
  # when its log stops growing for VERIFY_GATE_STALL_<NAME> seconds, or after VERIFY_GATE_TIMEOUT_<NAME> seconds in all (backend:
  # 420 / 840, two tries fit the 1800 s build limit; a green backend takes 280-500 s and prints per test; 0 = off). Python processes get SIGABRT first (pytest's
  # faulthandler prints the stacks into the log), then the tree is killed. The gate then runs ONCE more on the same tree (no agent: the
  # code is not at fault when a gate hangs); a second hang is FAIL, red.
  local gvar="${name^^}"; gvar="${gvar//[^A-Z0-9_]/_}"
  local gstall_var="VERIFY_GATE_STALL_${gvar}" glimit_var="VERIFY_GATE_TIMEOUT_${gvar}" gstall glimit gwatch="" gwhy=""
  gstall="${!gstall_var:-$([ "$name" = backend ] && echo 420 || echo 0)}"
  glimit="${!glimit_var:-$([ "$name" = backend ] && echo 840 || echo 0)}"
  [[ "$gstall" =~ ^[0-9]+$ ]] || gstall=0; [[ "$glimit" =~ ^[0-9]+$ ]] || glimit=0
  # The build is cut by its own timeout (VERIFY_BUILD_DEADLINE, epoch seconds, set by the verify task): a gate is stopped 20 s before
  # that, so its result and the repeat's are recorded instead of the whole build being killed
  if [[ "${VERIFY_BUILD_DEADLINE:-}" =~ ^[0-9]+$ ]] && { [ "$gstall" -gt 0 ] || [ "$glimit" -gt 0 ]; }; then
    local grem=$(( VERIFY_BUILD_DEADLINE - $(date +%s) - 20 )); [ "$grem" -ge 60 ] || grem=60
    { [ "$glimit" -eq 0 ] || [ "$grem" -lt "$glimit" ]; } && glimit=$grem
  fi
  rm -f "${GATE_LOGS}/${name}.timedout"
  if { [[ "$gstall" =~ ^[0-9]+$ ]] && [ "$gstall" -gt 0 ]; } || { [[ "$glimit" =~ ^[0-9]+$ ]] && [ "$glimit" -gt 0 ]; }; then
    ( t=0; last="$(stat -c %s "${GATE_LOGS}/${name}.log" 2>/dev/null || echo 0)"; idle=0
      while kill -0 "$gpid" 2>/dev/null; do
        sleep 5; t=$((t + 5)); cur="$(stat -c %s "${GATE_LOGS}/${name}.log" 2>/dev/null || echo 0)"
        if [ "$cur" != "$last" ]; then last="$cur"; idle=0; else idle=$((idle + 5)); fi
        why=""
        [ "$gstall" -gt 0 ] && [ "$idle" -ge "$gstall" ] && why="no output for ${gstall}s"
        [ -z "$why" ] && [ "$glimit" -gt 0 ] && [ "$t" -ge "$glimit" ] && why="still running after ${glimit}s"
        if [ -n "$why" ]; then
          echo "$why" > "${GATE_LOGS}/${name}.timedout"
          echo "=== gate ${name} hung (${why}): stacks of its processes follow, then it is stopped ===" >> "${GATE_LOGS}/${name}.log"
          gate_stacks "$gpid" >> "${GATE_LOGS}/${name}.log" 2>&1
          # the pids are taken first: a child that outlives its parent is reparented and would not be found again
          pids="$(gate_descendants "$gpid" | tr '\n' ' ') $gpid"
          sleep 3; kill -TERM $pids 2>/dev/null; sleep 5; kill -KILL $pids 2>/dev/null
          break
        fi
      done ) &
    gwatch=$!
  fi
  wait "$gpid" || rc=$?
  # after a hang the watchdog finishes its cleanup (TERM, then KILL of every process it found) before anything runs again
  if [ -n "$gwatch" ]; then
    [ -f "${GATE_LOGS}/${name}.timedout" ] || kill "$gwatch" 2>/dev/null
    wait "$gwatch" 2>/dev/null
  fi
  if [ -f "${GATE_LOGS}/${name}.timedout" ]; then
    gwhy="$(cat "${GATE_LOGS}/${name}.timedout")"; rm -f "${GATE_LOGS}/${name}.timedout"
    [ -n "$watcher" ] && { kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null; }
    kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
    local gleft=999999
    [[ "${VERIFY_BUILD_DEADLINE:-}" =~ ^[0-9]+$ ]] && gleft=$(( VERIFY_BUILD_DEADLINE - $(date +%s) ))
    if [ -z "${GATE_HUNG_ONCE[$name]:-}" ] && [ "${VERIFY_GATE_HANG_REPEAT:-1}" != 0 ] && [ "$gleft" -ge 240 ]; then
      GATE_HUNG_ONCE[$name]=1
      cp "${GATE_LOGS}/${name}.log" "${GATE_LOGS}/${name}.hung.log" 2>/dev/null || true
      echo "=== gate ${name} hung (${gwhy}) after $((SECONDS - start))s: running it once more on the same tree ==="
      { echo "=== gate ${name} hung (${gwhy}): repeating once ===" >&3; } 2>/dev/null || true
      run_gate "$name" "$fn" "${orig_args[@]}"
      local li=$((${#G_NOTE[@]} - 1))
      G_NOTE[$li]="repeated after a hang (${gwhy}; stacks in ${name}.hung.log): ${G_NOTE[$li]}"
      return 0
    fi
    echo "error: gate ${name} hung twice (${gwhy}) and was stopped (a hung test or process; the stacks are in the log above)" >> "${GATE_LOGS}/${name}.log"
    rc=1
  fi
  [ -n "$watcher" ] && { kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null; }
  kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
  if [ -f "${GATE_LOGS}/${name}.stopped" ]; then
    rm -f "${GATE_LOGS}/${name}.stopped"
    record "$name" skip $((SECONDS - start)) "stopped: $(cat "$FAIL_FAST_FILE" 2>/dev/null) failed first (fail fast); runs again after the fix"
    echo "=== gate ${name}: stopped after $((SECONDS - start))s ($(cat "$FAIL_FAST_FILE" 2>/dev/null) failed first) ==="
    { echo "=== gate ${name}: stopped after $((SECONDS - start))s, fail fast ===" >&3; } 2>/dev/null || true
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    tail -n 5 "${GATE_LOGS}/${name}.log"
    record "$name" pass $((SECONDS - start)) "$(cat "${GATE_LOGS}/${name}.note" 2>/dev/null)"
    if [ -n "$key" ]; then printf '%s\n' "$key" > "$kf"; fi
  elif [ "$rc" -eq 4 ]; then
    # Infrastructure, not the change: the gate could not get its environment (no permission, no network, no disk). The
    # fix agent cannot repair that, so it is not a FAIL: the gate is shown as not run and the pull request stays off auto-merge
    tail -n 20 "${GATE_LOGS}/${name}.log"
    record "$name" infra $((SECONDS - start)) "$(grep -E '^infrastructure:' "${GATE_LOGS}/${name}.log" | tail -n 1 | cut -c1-200)"
  elif [ "$rc" -eq 3 ]; then
    tail -n 5 "${GATE_LOGS}/${name}.log"
    record "$name" warn $((SECONDS - start)) "$(grep -E '^warning:' "${GATE_LOGS}/${name}.log" | tail -n 1 | cut -c1-200)"
  else
    tail -n 80 "${GATE_LOGS}/${name}.log"
    # The note names the failed tests (pytest "FAILED path::test - reason", first 3) when the log has them; the last line of a long
    # assertion diff or "shard done (exit 1)" said nothing (mm#8310, 25.12: the fix agent "never identified" the 2 failed tests)
    failed_tests="$(grep -E '^(FAILED|ERROR) ' "${GATE_LOGS}/${name}.log" | head -n 3 | cut -c1-150 | paste -sd';' - | sed 's/;/; /g')"
    record "$name" FAIL $((SECONDS - start)) "${failed_tests:-$(grep -vE '^\s*$' "${GATE_LOGS}/${name}.log" | tail -n 1 | cut -c1-160)}"
  fi
  echo "=== gate ${name}: $(case "$rc" in 0) echo pass ;; 3) echo warn ;; 4) echo infra ;; *) echo FAIL ;; esac) in $((SECONDS - start))s ==="
  { echo "=== gate ${name}: $(case "$rc" in 0) echo pass ;; 3) echo warn ;; 4) echo infra ;; *) echo FAIL ;; esac) in $((SECONDS - start))s (container memory peak since start: $(gate_mem peak)) ===" >&3; } 2>/dev/null || true
  return 0
}
# Current (or peak since the container started) memory of the step's cgroup, for finding the gate that hits the limit
gate_mem() {
  local f=/sys/fs/cgroup/memory.current v
  [ "${1:-}" = peak ] && f=/sys/fs/cgroup/memory.peak
  v="$(cat "$f" 2>/dev/null)" || { echo n/a; return 0; }
  echo "$((v / 1048576))Mi"
}
skip_gate() { record "$1" skip 0 "$2"; echo "=== gate $1: skipped ($2) ==="; }
# Fail fast: a cheap gate (guards) that fails writes its name into FAIL_FAST_FILE; the gates in FAIL_FAST_STOPS that have
# not started are skipped, a running one is stopped (run_gate). VERIFY_FAIL_FAST=0 turns it off.
FAIL_FAST_FILE="${GATE_LOGS}/fail-fast"
FAIL_FAST_STOPS="alembic backend"
# children from /proc (no procps needed), ps as a fallback where /proc/<pid>/task/*/children is not available
kill_tree() { local c; for c in $(cat /proc/"$1"/task/*/children 2>/dev/null || ps -o pid= --ppid "$1" 2>/dev/null); do kill_tree "$c"; done; kill -TERM "$1" 2>/dev/null; }
fail_fast_trip() { # fail_fast_trip <gate>: after run_gate, when the gate's record is FAIL
  [ "${VERIFY_FAIL_FAST:-1}" != 0 ] && [ "${G_STATUS[${#G_STATUS[@]}-1]:-}" = FAIL ] && printf '%s\n' "$1" > "$FAIL_FAST_FILE"
  return 0
}
fail_fast_skip() { # fail_fast_skip <gate>: true (and recorded as skipped) when a cheap gate already failed
  [ "${VERIFY_FAIL_FAST:-1}" != 0 ] && [ -f "$FAIL_FAST_FILE" ] || return 1
  skip_gate "$1" "not run: $(cat "$FAIL_FAST_FILE") failed first (fail fast); runs after the fix"
}

# ---- gates
gate_base_sync() {
  # Only when nothing is committed on top of the base branch (issue pipelines); a PR branch gets the heads check
  # on a preview of the merge instead.
  git fetch -q origin "${base_ref#origin/}" || { echo "fetch of ${base_ref} failed, checking the current base"; }
  if [ "$base_ref" = "$upstream" ] && git merge-base --is-ancestor HEAD "$base_ref" && [ "$(git rev-parse HEAD)" != "$(git rev-parse "$base_ref")" ]; then
    local before; before="$(git rev-parse HEAD)"
    echo "Base branch moved: $(git rev-list --count HEAD.."$base_ref") new commit(s) on ${base_ref}; moving the change onto it"
    git stash push -q -u -m verify-base-sync || return 1
    git merge -q --ff-only "$base_ref" || { git stash pop -q; return 1; }
    if ! git stash pop -q; then
      echo "The change conflicts with the newest ${base_ref}; staying on the old base"
      git reset -q --hard "$before" && git clean -qfd && git stash pop -q
      echo "error: rebase the change onto ${base_ref} by hand (conflicting files: see above)"
      return 1
    fi
    echo "Now on $(git rev-parse --short HEAD) (was ${before:0:8})"
  else
    echo "Base is current or this is a pull request branch (base ${base_ref})"
  fi
  local base_tmp all_tmp base_heads all_heads
  base_tmp="$(mktemp -d)"; all_tmp="$(mktemp -d)"
  # Heads of the base alone, and of the base plus the change's migration files
  git archive "$( [ "$base_ref" = "$upstream" ] && echo HEAD || echo "$base_ref")" backend/alembic/versions | tar -x -C "$base_tmp"
  cp -r "$base_tmp/backend" "$all_tmp/"
  cp "${ROOT}"/backend/alembic/versions/*.py "$all_tmp/backend/alembic/versions/"
  base_heads="$(alembic_heads "$base_tmp/backend/alembic/versions")"
  all_heads="$(alembic_heads "$all_tmp/backend/alembic/versions")"
  rm -rf "$base_tmp" "$all_tmp"
  local nb na; nb="$(grep -c . <<<"$base_heads")"; na="$(grep -c . <<<"$all_heads")"
  echo "Alembic heads of ${base_ref}: ${nb} ($(paste -sd ' ' <<<"$base_heads")); with the change: ${na} ($(paste -sd ' ' <<<"$all_heads"))"
  if [ "$na" -gt "$nb" ] || { [ "$nb" -le 1 ] && [ "$na" -ne 1 ]; }; then
    echo "error: the change adds an Alembic head (${nb} -> ${na}): its migration shares a down_revision with a migration on ${base_ref}."
    if [ "$base_ref" = "$upstream" ]; then
      if [ "$nb" -gt 1 ]; then
        echo "Set down_revision of the new migration to one of the heads of ${base_ref} ($(paste -sd ' ' <<<"$base_heads")). The base is already forked (a repository problem, not this change); do not add a merge migration unless the task asks for it."
      else
        echo "Set down_revision of the new migration to the head of ${base_ref}: ${base_heads}."
      fi
    else
      echo "Merge ${base_ref} into this branch (git merge, no force push), then point down_revision of the new migration at its head."
    fi
    return 1
  fi
  if [ "$nb" -gt 1 ]; then
    # Not the change's fault: their CI (test_alembic_single_head, alembic-heads-guard) is red for every PR until a
    # merge migration lands on the base branch
    echo "warning: ${base_ref} itself has ${nb} Alembic heads (a fork already merged there); CI fails on that for every PR. Not caused by this change."
    return 3
  fi
}

# alembic_heads <versions dir>: revisions nobody names as down_revision (static, like their test_alembic_single_head)
alembic_heads() {
  python3 - "$1" <<'PY'
import ast, sys, pathlib
revs, parents = set(), set()
for p in pathlib.Path(sys.argv[1]).glob("*.py"):
    for n in ast.parse(p.read_text()).body:
        t, v = (n.target, n.value) if isinstance(n, ast.AnnAssign) else ((n.targets[0], n.value) if isinstance(n, ast.Assign) else (None, None))
        if not isinstance(t, ast.Name) or v is None: continue
        if t.id == "revision": revs.add(ast.literal_eval(v))
        elif t.id == "down_revision":
            d = ast.literal_eval(v)
            if isinstance(d, str): parents.add(d)
            elif d: parents.update(d)
for h in sorted(revs - parents): print(h)
PY
}

# guards_hint: the fix for a guard that wants a CI workflow change. The repository's own advice (check-test-shard-coverage.py) is to add a
# new test file to a shard in .github/workflows, which the factory agent must not do (mm round 5, PR 6985: the agent edited ci-backend.yml).
# Printed last, so it is also the note of the FAIL record that the fix agent reads.
guards_hint() {
  echo "factory: fix without touching .github/workflows/ (agents must not edit CI workflows): if a NEW test file is not covered by a CI shard, move its tests into an existing test file, or into a test directory that already holds tests CI runs (a subdirectory listed in COVERED_BY_CI), and delete the new file; do not add it to a workflow."
}
gate_guards() {
  python3 scripts/ci/check-test-shard-coverage.py --self-test > /dev/null
  python3 scripts/ci/check-test-shard-coverage.py || { local rc0=$?; guards_hint; return "$rc0"; }
  env_run env_guards || return $?
  local v="$guards_venv"
  local log="${GATE_LOGS}/guards-pytest.log"
  "$v/bin/python" -m pytest tests/unit scripts/ci -q -rs -p no:cacheprovider 2>&1 | tee "$log" | tail -n 40
  local rc="${PIPESTATUS[0]}" summary; summary="$(tail -n 1 "$log")"
  if [ "$rc" -ne 0 ] && grep -qiE 'workflow|shard' "$log"; then guards_hint; fi
  [ "$rc" -eq 0 ] || return "$rc"
  if grep -q skipped <<<"$summary"; then echo "error: guard tests were skipped (CI fails on skips): $summary"; return 1; fi
}

# The lint steps of the go and bridge gates, shared with VERIFY_MODE=lint (the implement step runs it before the agent
# finishes, so a finding of the gate does not first show up in verify and cost a fix cycle). One definition: the gate and
# the agent's check cannot drift apart. Called in bridge-go/ (go_lint) or bridge/ (bridge_lint).
# go_lint [<package dir relative to bridge-go>...]: no argument = the whole module (the gate)
go_lint() {
  local pk=("./...")
  [ "$#" -gt 0 ] && pk=("$@")
  go vet "${pk[@]}" && go vet -tags openwrt "${pk[@]}" && go vet -printf.funcs=Info,Debug,Warn,Critical "${pk[@]}" || return 1
  echo "go vet: ok"
  golangci-lint run --timeout=5m --concurrency=2 "${pk[@]}"
}
# bridge_lint <venv> [<file under bridge/, relative to the repository root>...]: flake8 (E9,F63,F7,F82) and Bandit -ll;
# no file = the whole of bridge/ (the gate)
bridge_lint() {
  local v="$1" rc=0; shift
  local fl=(".") bl=("-r" "bridge") f
  if [ "$#" -gt 0 ]; then
    fl=(); bl=()
    for f in "$@"; do fl+=("${f#bridge/}"); case "$f" in bridge/tests/*) ;; *) bl+=("$f") ;; esac; done
  fi
  echo "--- flake8 (E9,F63,F7,F82) ---"
  (cd bridge && "$v/bin/flake8" "${fl[@]}" --count --select=E9,F63,F7,F82 --show-source --statistics) || rc=1
  echo "--- bandit -ll (production code; a '# nosec' must sit on the line Bandit reports) ---"
  if [ "${#bl[@]}" -gt 0 ]; then "$v/bin/bandit" -q "${bl[@]}" -x bridge/tests -ll -f txt 2>/dev/null || rc=1; fi
  return "$rc"
}

gate_go() {
  cd bridge-go
  go_lint || return 1
  CGO_ENABLED=0 go build -tags openwrt -o /dev/null ./cmd/bridge || return 1
  # Temp files of the tests on the RAM disk of the verify task: the tests fsync them, and on the node disks that takes
  # seconds under load. t.TempDir() reads GOTMPDIR (not TMPDIR), which `go build` uses too, so both are set only for the
  # test binary (-exec): the build and the binaries stay on disk, not in memory.
  local tt="${VERIFY_TEST_TMPDIR:-/test-tmp}" run_on_ram=()
  if [ -d "$tt" ] && [ -w "$tt" ]; then
    run_on_ram=(-exec "env GOTMPDIR=$tt TMPDIR=$tt")
  fi
  CGO_ENABLED=1 go test ${run_on_ram[@]+"${run_on_ram[@]}"} -race -count=1 -timeout 300s -p=2 ./... || return 1
  CGO_ENABLED=0 go test ${run_on_ram[@]+"${run_on_ram[@]}"} -tags openwrt -count=1 -timeout 300s ./...
}

gate_bridge() {
  env_run env_bridge || return $?
  local v="$bridge_venv"
  local rc=0
  bridge_lint "$v" || rc=1
  echo "--- bridge/tests/unit ---"
  (cd bridge && PYTHONPATH="${bridge_pythonpath}${PYTHONPATH:+:$PYTHONPATH}" "$v/bin/python" -m pytest tests/unit/ -q -p no:cacheprovider --no-cov --maxfail=10) || rc=1
  return "$rc"
}

# gate_frontend: Vitest on the tests that import the changed files. The limit is wall clock: a test that deadlocks (an await on a
# timer that never fires, a socket that never closes) must end the gate with its name in the log, not the verify step
gate_frontend() {
  env_run env_frontend || return $?
  cd "$ROOT" || return 1
  local rc=0 limit="${VERIFY_FRONTEND_TIMEOUT:-1400}" args=() files=() f
  local cfg_re='^frontend/(package(-lock)?\.json|(vitest|vite|alias)\.config\.[cm]?[jt]s|tsconfig[^/]*\.json|src/(setupTests|test-setup|setup)[^/]*)$'
  mapfile -t files < <(grep -E '^frontend/' <<<"$CHANGED" | while IFS= read -r f; do [ -f "$f" ] && echo "${f#frontend/}"; done)
  if grep -qE "$cfg_re" <<<"$(printf 'frontend/%s\n' "${files[@]}")"; then
    echo "--- frontend: configuration or dependencies changed, the whole Vitest suite ---"; limit="${VERIFY_FRONTEND_FULL_TIMEOUT:-1400}"
  else
    mapfile -t files < <(printf '%s\n' "${files[@]}" | grep -E '^src/' | grep -vE '\.(md|snap)$')
    if [ "${#files[@]}" -eq 0 ]; then echo "--- frontend: no source file changed, nothing to run ---"; return 0; fi
    echo "--- frontend: tests related to ${#files[@]} changed file(s) ---"; args=(related "${files[@]}")
  fi
  cd frontend || return 1
  # CI=1: no watch mode and no prompts. NODE_OPTIONS: the step is shared with the other gates (6 GiB), CI gives Node 3 GiB
  # Stall guard: Vitest prints a line when a test file finishes. No new output for VERIFY_FRONTEND_STALL seconds (default 300,
  # 0 = off) is a hang (mm 8735: a mock returned a new object on every render, no file finished for ~20 min and the gate waited
  # for the whole 1400 s limit): the run is killed at once and the error names the stall, so the fix round starts minutes earlier.
  local stall="${VERIFY_FRONTEND_STALL:-300}" vlog="${GATE_LOGS}/frontend.vitest.out" vpid wpid="" stalled="${GATE_LOGS}/frontend.stalled"
  rm -f "$stalled"; : > "$vlog"
  # Own session (setsid) when there is one: the watcher then ends the whole group (SIGTERM, then SIGKILL after a grace period), also workers
  # that outlive the killed parent; without setsid it walks the process tree (SIGTERM only).
  local sid=(); command -v setsid >/dev/null 2>&1 && sid=(setsid)
  CI=1 NO_COLOR=1 NODE_OPTIONS="--max-old-space-size=2048" ${sid[@]+"${sid[@]}"} timeout -k 15 "$limit" \
    npx --no-install vitest --config ./vitest.config.ts --run --passWithNoTests --bail=5 --maxWorkers="${VERIFY_FRONTEND_WORKERS:-2}" "${args[@]}" > "$vlog" 2>&1 &
  vpid=$!
  if [ "$stall" -gt 0 ] 2>/dev/null; then
    ( while kill -0 "$vpid" 2>/dev/null; do
        sleep 5
        now=$(date +%s); last=$(stat -c %Y "$vlog" 2>/dev/null || echo "$now")
        if [ $((now - last)) -ge "$stall" ]; then
          : > "$stalled"
          if [ "${#sid[@]}" -gt 0 ]; then kill -TERM -- "-$vpid" 2>/dev/null; sleep 10; kill -KILL -- "-$vpid" 2>/dev/null; else kill_tree "$vpid"; fi
          break
        fi
      done ) &
    wpid=$!
  fi
  tail -n +1 -f "$vlog" --pid="$vpid" 2>/dev/null &
  local tpid=$!
  wait "$vpid" || rc=$?
  [ -n "$wpid" ] && { kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null; }
  # The parent may die on SIGTERM before the watcher's grace period ends and the watcher is gone by now: finish the group here,
  # so a worker that traps SIGTERM does not outlive the gate.
  if [ -f "$stalled" ] && [ "${#sid[@]}" -gt 0 ]; then sleep 2; kill -KILL -- "-$vpid" 2>/dev/null; fi
  sleep 1; kill "$tpid" 2>/dev/null; wait "$tpid" 2>/dev/null
  if [ -f "$stalled" ]; then
    rm -f "$stalled"; [ "$rc" -ne 0 ] || rc=124
    echo "error: Vitest stalled: no test file finished for ${stall}s, killed (limit ${limit}s not reached). This is a hang, not a slow run: a promise or timer that never resolves, a mock that returns a new object on every render (a render loop), a socket that never closes. Find the test file that never printed a result in the log above and fix it."
  elif [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    echo "error: Vitest did not finish within ${limit}s. First check the log above: if the test files kept finishing with passes until the kill, the run was only slow (a change to a shared util pulls in 100+ test files), not hung: change nothing in the code and re-run the gate. Only if one test file never completes is it a hang (a promise or timer that never resolves, a socket that never closes): fix that test."
  elif [ "$rc" -ne 0 ]; then
    echo "error: frontend tests failed (Vitest exit ${rc}); unhandled errors after the tests (for example a reconnect timer that survives the test) count as failures, as in CI. Run the same command from frontend/ to see them."
  fi
  return "$rc"
}

gate_alembic() {
  env_run backend_env || return $?
  local host="${VERIFY_PG_HOST:-verify-postgres}" db
  db="verify_$(date +%s)_$$"
  local admin="postgresql://mesh_user:${VERIFY_PG_PASSWORD:-mesh_test_pass_secure_2024}@${host}:5432/postgres"
  "$backend_venv/bin/python" - "$admin" "$db" create <<'PY' || { echo "error: no TimescaleDB at the verify-postgres service"; return 1; }
import sys, time, psycopg
url, db, op = sys.argv[1:]
for i in range(30):
    try:
        with psycopg.connect(url, autocommit=True, connect_timeout=5) as c:
            if op == "create": c.execute(f'CREATE DATABASE "{db}"')
            else: c.execute(f'DROP DATABASE IF EXISTS "{db}" WITH (FORCE)')
        break
    except psycopg.OperationalError as e:
        if i == 29: raise
        time.sleep(2)
PY
  local rc=0
  (
    cd backend
    export DATABASE_URL="postgresql+asyncpg://mesh_user:${VERIFY_PG_PASSWORD:-mesh_test_pass_secure_2024}@${host}:5432/${db}?ssl=disable"
    export DATABASE_URL_SYNC="postgresql+psycopg://mesh_user:${VERIFY_PG_PASSWORD:-mesh_test_pass_secure_2024}@${host}:5432/${db}?sslmode=disable"
    export SECRET_KEY="$SECRET_KEY_CI" ENVIRONMENT=ci
    unset TESTING SKIP_ENV_VALIDATION
    "$backend_venv/bin/alembic" heads && "$backend_venv/bin/alembic" upgrade head && "$backend_venv/bin/alembic" check
  ) || rc=1
  "$backend_venv/bin/python" - "$admin" "$db" drop <<'PY' || true
import sys, psycopg
url, db, _ = sys.argv[1:]
with psycopg.connect(url, autocommit=True, connect_timeout=5) as c:
    c.execute(f'DROP DATABASE IF EXISTS "{db}" WITH (FORCE)')
PY
  [ "$rc" -eq 0 ] || echo "error: model/migration parity failed (alembic check): add a migration for the model change, or make the models match the migrations"
  return "$rc"
}

# ---- Delta mode of the backend gate (after a fix round): the gate passed on one tree (backend.passed-manifest = sha256 of
# every file it reads), the fix changed a few files, so only the tests those files affect run again (the changed tests, the
# tests that import a changed module, and the same for the modules that import it: one level). Fail safe: anything shared
# or unusual (conftest, config, models, schemas, core, migrations, requirements, scripts, a module no test mentions, too
# many files or tests, a changed script or base branch) runs the full gate. The repository CI always runs everything.
# VERIFY_DELTA=0 turns it off.
backend_manifest() ( cd "$ROOT" || exit 1
  git ls-files -z -c -o --exclude-standard -- backend frontend/src/services scripts 2>/dev/null \
    | while IFS= read -r -d '' f; do [ -f "$f" ] && printf '%s\0' "$f"; done | xargs -0 -r sha256sum 2>/dev/null | sort
)
backend_delta_files() { cat "$1" "$2" | sort | uniq -u | sed -E 's/^[0-9a-f]{64}  //' | sort -u; }  # paths that differ between two manifests
# backend_module_tests <module path under backend/, e.g. app/services/foo.py>: test files (under backend/) that mention the module
backend_module_tests() {
  local mod pkg base rx
  mod="${1%.py}"; mod="${mod//\//.}"; pkg="${mod%.*}"; base="${mod##*.}"
  rx="(^|[^A-Za-z0-9_.])${mod//./\\.}([^A-Za-z0-9_]|$)|from[[:space:]]+${pkg//./\\.}[[:space:]]+import[^#]*\\<${base}\\>"
  { grep -rlE --include='*.py' -e "$rx" backend/tests 2>/dev/null; find backend/tests -name "test_${base}*.py" 2>/dev/null; } | sed 's|^backend/||' | sort -u
}
# backend_delta_select: stdin = changed paths (from the repository root); stdout = the test files to run (relative to backend/),
# exit 0; exit 1 = run the full gate
backend_delta_select() ( cd "$ROOT" || exit 1
  local f n=0 t tests="" found refs r max_files="${VERIFY_DELTA_MAX_FILES:-12}" max_tests="${VERIFY_DELTA_MAX_TESTS:-40}"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in */__pycache__/*|*.pyc|backend/test*.db|backend/.pytest_cache/*) continue ;; esac
    n=$((n + 1))
    case "$f" in
      */__init__.py|*/conftest.py|backend/conftest.py) return 1 ;;
      backend/tests/*/test_*.py|backend/tests/test_*.py|backend/tests/*/*_test.py|backend/tests/*_test.py) [ -f "$f" ] && tests+="${f#backend/}"$'\n'; continue ;;   # a deleted test has nothing to run
      backend/tests/*) return 1 ;;   # a helper, fixture or data file under tests/: its importers are unknown, run the full gate
      backend/app/core/*|backend/app/models/*|backend/app/db/*|backend/app/schemas/*|backend/app/main.py|backend/app/config*|backend/app/database*|backend/app/dependencies*|backend/app/deps*) return 1 ;;
      backend/app/*.py)
        [ -f "$f" ] || return 1
        found="$(backend_module_tests "${f#backend/}")"
        # the modules that import this one, and their tests (a service used through an API route)
        refs="$(grep -rlE --include='*.py' -e "$(basename "${f%.py}")" backend/app 2>/dev/null | grep -vxF "$f" || true)"
        for r in $refs; do found+=$'\n'"$(backend_module_tests "${r#backend/}")"; done
        found="$(grep . <<<"$found" || true)"
        [ -n "$found" ] || return 1
        tests+="$found"$'\n' ;;
      *) return 1 ;;
    esac
  done
  [ "$n" -gt 0 ] && [ "$n" -le "$max_files" ] || return 1
  tests="$(printf '%s' "$tests" | grep . | sort -u || true)"
  [ -n "$tests" ] && [ "$(grep -c . <<<"$tests")" -le "$max_tests" ] || return 1
  printf '%s\n' "$tests"
)

gate_backend() {
  env_run backend_env || return $?
  cd backend
  # No CI markers and no database URL: conftest.py then uses SQLite instead of the CI Postgres service
  unset CI GITHUB_ACTIONS POSTGRES_AVAILABLE DATABASE_URL DATABASE_URL_SYNC
  export TESTING=1 SKIP_ENV_VALIDATION=1 BCRYPT_ROUNDS=4
  # pytest-xdist "-n auto" would start one worker per CPU of the node (each with its own app and SQLite)
  export PYTEST_XDIST_AUTO_NUM_WORKERS=2
  local rc=0 deselect=() t nb
  # A base branch that is already forked (several Alembic heads) fails test_alembic_single_head for every change: not
  # this change's fault, so that one test is left out (the base-sync gate checks that the change adds no head)
  t="$(mktemp -d)"
  git -C "$ROOT" archive "$( [ "$base_ref" = "$upstream" ] && echo HEAD || echo "$base_ref")" backend/alembic/versions | tar -x -C "$t"
  nb="$(alembic_heads "$t/backend/alembic/versions" | grep -c .)"; rm -rf "$t"
  if [ "$nb" -gt 1 ]; then
    echo "warning: ${base_ref} has ${nb} Alembic heads (repository problem); test_alembic_single_head left out"
    deselect=(--deselect tests/unit/test_alembic_single_head.py::test_alembic_has_single_head)
  fi
  echo "--- API contract (frontend paths vs backend spec) ---"
  SECRET_KEY="$SECRET_KEY_CI" DATABASE_URL="sqlite+aiosqlite:///:memory:" ENVIRONMENT=ci PYTHONPATH=. \
    "$backend_venv/bin/python" ../scripts/ci/check-api-contract.py || rc=1
  # A stale OpenAPI snapshot (tests/unit/api/test_openapi_snapshot_fresh.py in CI) is a mechanical fix: say how, in the log
  echo "--- OpenAPI snapshot (frontend/openapi.json vs backend spec) ---"
  ( cd "$ROOT" && backend_venv="$backend_venv" bash /config/openapi-snapshot--majowka--mesh-manager.sh check ) || rc=1
  shard() {
    local shard_name="$1" shard_log="${GATE_LOGS:-/tmp}/shard-${1}.log"
    echo "--- ${1} ---"; { echo "=== backend shard ${1}: start (cgroup memory $(gate_mem)) ===" >&3; } 2>/dev/null || true; shift
    rm -f test*.db
    local r=0 s=$SECONDS
    # -v: the log (and the sampler's "last:" line) names the running test. The address-space cap (per process, 2.5 GiB:
    # with at most 2 xdist workers plus the main process that stays under the 6Gi step limit even when two grow) makes a
    # runaway test fail with MemoryError (its name in the log) instead of the kernel killing the whole step
    # (2026-11-30: one pytest process of unit-services grew to 5.95 GiB in tests/unit/services).
    # the output streams into the gate log as it is produced (the sampler's "last:" line reads it, so an OOM kill still leaves the
    # running test visible) and into the per-shard log (its tail is printed when the shard fails)
    rm -f "${shard_log}.rc"
    ( ulimit -v "${VERIFY_SHARD_MEM_KB:-2621440}"; PYTHONUNBUFFERED=1 "$backend_venv/bin/python" -m pytest -v --no-header -p no:cacheprovider --timeout=120 --maxfail=5 ${deselect[@]+"${deselect[@]}"} "$@"; echo $? > "${shard_log}.rc" ) 2>&1 | tee "${shard_log}" || true
    r=$(cat "${shard_log}.rc" 2>/dev/null || echo 137)
    # a failed shard prints its own tail to the step log now: the combined gate log is capped, and a later shard's output
    # would otherwise push the failing test and its traceback out of it
    if [ "$r" -ne 0 ] && [ "$r" -ne 5 ]; then { echo "=== backend shard ${shard_name} FAILED (exit ${r}), failed tests, then last 80 lines ==="; grep -E '^(FAILED|ERROR) ' "${shard_log}" | head -n 20 | cut -c1-300; tail -n 80 "${shard_log}"; } >&3 2>/dev/null || true; fi
    echo "--- shard done in $((SECONDS - s))s (exit ${r}) ---"
    { echo "=== backend shard done in $((SECONDS - s))s, exit ${r} (container memory peak since start: $(gate_mem peak)) ===" >&3; } 2>/dev/null || true
    # 5 = no tests collected: a branch older than these test paths, not a failure of the change
    [ "$r" -eq 5 ] && r=0
    return "$r"
  }
  shard_paths() {
    case "$1" in
      unit-core) echo tests/core/ tests/unit/core/ tests/unit/models/ tests/unit/middleware/ tests/unit/schemas/ tests/unit/scripts/ \
        tests/regression/ tests/unit/test_celery_schedule_guard.py tests/unit/test_compose_celery_module_guard.py \
        tests/unit/test_compose_uat_db_pool.py tests/unit/test_main_smoke.py tests/unit/test_pagination_gh4091.py \
        tests/unit/test_pytest_configuration.py tests/unit/test_release_please_extra_files_guard.py \
        tests/unit/test_root_docker_compose_config.py tests/unit/test_security_logging_rate_limit.py \
        tests/unit/test_security_blocks.py tests/unit/test_alembic_single_head.py \
        tests/unit/test_add_alert_type_column_migration.py tests/unit/test_add_system_logs_timestamps_migration.py \
        tests/unit/test_drop_v1_update_tables_migration.py tests/unit/test_gh3171_mqtt_username_partial_unique_migration.py \
        tests/unit/test_gh4193_backfill_cancelled_commands_migration.py \
        tests/unit/test_rename_bridge_logs_metadata_migration.py tests/unit/test_nginx_v2_websocket_proxy.py ;;
      unit-api) echo tests/unit/api/ tests/unit/tasks/ tests/unit/test_v2_surface.py ;;
      unit-services) echo tests/services/ tests/unit/services/ tests/unit/test_mosquitto_logging_config.py tests/unit/test_user_service.py ;;
      # Its own run: together with the other shards, tests/unit/bridge shadows the repository's bridge package
      unit-bridge) echo tests/unit/bridge/ tests/unit/test_issue_6052_bridge_logs_and_tasks.py tests/unit/test_mirror_helper.py ;;
    esac
  }
  # Delta mode (see backend_delta_select): after a fix on a tree where this gate passed, only the affected tests run
  local mf_pass="${GATE_LOGS}/backend.passed-manifest" mf_env="${GATE_LOGS}/backend.passed-env" mf_now="${GATE_LOGS}/backend.manifest.now" cur_env delta_tests="" dfiles
  cur_env="$( { sha256sum "${BASH_SOURCE[0]}" 2>/dev/null; git -C "$ROOT" rev-parse "$base_ref" 2>/dev/null; } | sha256sum | cut -d' ' -f1)"
  backend_manifest > "$mf_now"
  if [ "${VERIFY_DELTA:-1}" != 0 ] && [ -s "$mf_pass" ] && [ "$(cat "$mf_env" 2>/dev/null)" = "$cur_env" ] && [ "${#deselect[@]}" -eq 0 ]; then
    dfiles="$(backend_delta_files "$mf_pass" "$mf_now")"
    delta_tests="$(backend_delta_select <<<"$dfiles")" || delta_tests=""
  fi
  rm -f "${GATE_LOGS}/backend.note"
  # The selected tests per shard; a test outside the four shards is not run by the CI shards either, and when none is left
  # nothing would run at all: the full gate then
  local -A shard_sel=(); local p
  if [ -n "$delta_tests" ]; then
    for s in unit-core unit-api unit-services unit-bridge; do
      while IFS= read -r t; do
        for p in $(shard_paths "$s"); do case "$t" in "$p"*) shard_sel[$s]+="$t "; break ;; esac; done
      done <<<"$delta_tests"
    done
    [ "${#shard_sel[@]}" -gt 0 ] || delta_tests=""
  fi
  if [ -n "$delta_tests" ]; then
    echo "=== backend delta mode: $(grep -c . <<<"$dfiles") changed file(s) since the passing run, $(grep -c . <<<"$delta_tests") test file(s) ==="
    for s in unit-core unit-api unit-services unit-bridge; do
      [ -n "${shard_sel[$s]:-}" ] || continue
      # shellcheck disable=SC2086 # paths without spaces
      shard "$s" ${shard_sel[$s]} || rc=1
    done
    rm -f test*.db "$mf_now"
    printf 'delta: only the tests the fix touches ran (%s test files; full gate passed on the tree before the fix)\n' "$(grep -c . <<<"$delta_tests")" > "${GATE_LOGS}/backend.note"
    [ "$rc" -ne 0 ] && echo "error: a delta test failed"
    return "$rc"
  fi
  rm -f "$mf_pass" "$mf_env"   # a full run: the manifest is written again only when it passes
  # Fail fast on a fix round: the shards that failed in the last attempt run first, and when one of them still fails the
  # others are not run (the next fix changes the code again, so their result would be thrown away). Every shard still has
  # to pass in one attempt for the gate to pass. VERIFY_FAIL_FAST=0: all four, in the fixed order.
  local sf="${GATE_LOGS:-/tmp}/backend.failed-shards" prev="" order=() s still=""
  [ "${VERIFY_FAIL_FAST:-1}" != 0 ] && prev="$(cat "$sf" 2>/dev/null || true)"
  for s in $prev; do case " unit-core unit-api unit-services unit-bridge " in *" $s "*) order+=("$s") ;; esac; done
  for s in unit-core unit-api unit-services unit-bridge; do grep -qw -- "$s" <<<"$prev" || order+=("$s"); done
  : > "${sf}.new"   # moved over $sf after the loop: a gate stopped by fail fast keeps the last list
  # Per-shard memory: a shard that ran in full and passed leaves its own manifest (backend.shard-<name>.passed-*). On a later
  # attempt it runs again only as the delta of the files changed since (same selector and fail-safe as the delta mode above:
  # shared files, too many files, an unknown module run the whole shard); nothing changed = not run. A shard that failed has no
  # manifest, so it runs in full. The manifest only moves forward when the shard runs in full, so the changes of several fix
  # rounds add up against the tree it passed on. VERIFY_DELTA=0 runs every shard in full again.
  local reused=() reuse_tests="" sm
  rm -f "${GATE_LOGS}/backend.reuse-reason"
  shard_reuse() {   # stdout: test files of shard $1 to run (empty = nothing to run); exit 1 = run the whole shard
    local mp="${GATE_LOGS}/backend.shard-$1.passed-manifest" me="${GATE_LOGS}/backend.shard-$1.passed-env" d sel t p out="" rf="${GATE_LOGS}/backend.reuse-reason"
    # why a shard runs in full goes to $rf and from there into the step log (the caller prints it): without it the share of reused shards is not measurable
    if [ "${VERIFY_DELTA:-1}" = 0 ]; then echo "VERIFY_DELTA=0" > "$rf"; return 1; fi
    if [ "${#deselect[@]}" -ne 0 ]; then echo "a test is deselected (several Alembic heads)" > "$rf"; return 1; fi
    if [ ! -s "$mp" ]; then echo "it has no earlier pass on this tree (first attempt, or it failed last time)" > "$rf"; return 1; fi
    if [ "$(cat "$me" 2>/dev/null)" != "$cur_env" ]; then echo "the verify script or the base branch changed since its pass" > "$rf"; return 1; fi
    d="$(backend_delta_files "$mp" "$mf_now")"
    [ -n "$d" ] || return 0
    sel="$(backend_delta_select <<<"$d")" || { echo "the selector refused $(grep -c . <<<"$d") changed file(s): $(head -n 6 <<<"$d" | tr '\n' ' ')" > "$rf"; return 1; }
    while IFS= read -r t; do
      # a selected test that no shard covers would run nowhere (every shard skipped = an empty pass): the whole shard instead
      local hit=0 sh2
      for sh2 in unit-core unit-api unit-services unit-bridge; do
        for p in $(shard_paths "$sh2"); do case "$t" in "$p"*) hit=1; [ "$sh2" = "$1" ] && out+="$t "; break ;; esac; done
        [ "$hit" -eq 1 ] && break
      done
      [ "$hit" -eq 1 ] || { echo "a selected test belongs to no shard: ${t}" > "$rf"; return 1; }
    done <<<"$sel"
    printf '%s' "$out"
  }
  for s in "${order[@]}"; do
    if [ -n "$still" ]; then echo "--- ${s}: not run, ${still} still fails (fail fast) ---"; continue; fi
    sm="${GATE_LOGS:-/tmp}/backend.shard-${s}.passed-manifest"
    if reuse_tests="$(shard_reuse "$s")"; then
      if [ -z "$reuse_tests" ]; then
        echo "--- ${s}: nothing it covers changed since it passed in an earlier attempt, not run ---"; reused+=("${s}: unchanged")
        { echo "=== backend shard ${s}: not run, nothing it covers changed since it passed ===" >&3; } 2>/dev/null || true; continue
      fi
      echo "--- ${s}: delta, only the tests the changes since its passing run touch ---"
      { echo "=== backend shard ${s}: delta, $(wc -w <<<"$reuse_tests") test file(s) ===" >&3; } 2>/dev/null || true
      reused+=("${s}: $(wc -w <<<"$reuse_tests") test file(s)")
      # shellcheck disable=SC2086 # paths without spaces
      if ! shard "$s" $reuse_tests; then
        rc=1; echo "$s" >> "${sf}.new"
        if grep -qw -- "$s" <<<"$prev"; then still="$s"; fi
      fi
      continue
    fi
    { echo "=== backend shard ${s}: full run, $(cat "${GATE_LOGS}/backend.reuse-reason" 2>/dev/null || echo 'no reason recorded') ===" >&3; } 2>/dev/null || true
    # shellcheck disable=SC2046 # paths without spaces
    if ! shard "$s" $(shard_paths "$s"); then
      rc=1; echo "$s" >> "${sf}.new"; rm -f "$sm" "${sm%manifest}env"
      if grep -qw -- "$s" <<<"$prev"; then still="$s"; fi
    elif [ -s "$mf_now" ]; then
      cp -f "$mf_now" "$sm"; printf '%s\n' "$cur_env" > "${sm%manifest}env"
    fi
  done
  [ "${#reused[@]}" -eq 0 ] || printf 'delta: shards that passed in an earlier attempt ran only what the fix touches (%s)\n' "$(IFS=';'; echo "${reused[*]}")" > "${GATE_LOGS}/backend.note"
  mv -f "${sf}.new" "$sf"
  [ -n "$still" ] && echo "error: shard ${still} failed again; the other shards were not run in this attempt (fail fast)"
  rm -f test*.db
  if [ "$rc" -eq 0 ] && [ -z "$still" ] && [ "${#reused[@]}" -eq 0 ]; then mv -f "$mf_now" "$mf_pass"; printf '%s\n' "$cur_env" > "$mf_env"; else rm -f "$mf_now"; fi
  if [ "$rc" -eq 0 ] && [ "${#deselect[@]}" -gt 0 ]; then return 3; fi
  return "$rc"
}

# ---- VERIFY_MODE=lint: the lint steps of the gates for the touched stacks only, on the changed packages / files (seconds, not
# minutes). Run by the agent before it finishes (see `describe`). Exit 0 clean (or nothing to lint), 1 findings.
if [ "${VERIFY_MODE:-full}" = lint ]; then
  lint_rc=0
  # A tool the image does not have is not a finding: say so and skip (the agent must not chase it)
  go_lint_ok=1
  command -v golangci-lint >/dev/null 2>&1 || { echo "lint go: golangci-lint not installed here, skipped"; go_lint_ok=0; }
  mapfile -t go_files < <(grep -E '^bridge-go/.*\.go$' <<<"$CHANGED" | while IFS= read -r f; do [ -f "$f" ] && echo "$f"; done)
  if [ "$go_lint_ok" -eq 0 ]; then :
  elif grep -qE '^bridge-go/(go\.(mod|sum)|\.golangci\.ya?ml)$' <<<"$CHANGED"; then
    echo "=== lint go: module config changed, whole module ==="
    (cd bridge-go && go_lint) || lint_rc=1
  elif [ "${#go_files[@]}" -gt 0 ]; then
    mapfile -t go_pkgs < <(for f in "${go_files[@]}"; do d="$(dirname "${f#bridge-go/}")"; echo "./${d}"; done | sort -u | sed 's|^\./\.$|.|')
    echo "=== lint go: ${go_pkgs[*]} ==="
    (cd bridge-go && go_lint "${go_pkgs[@]}") || lint_rc=1
  fi
  mapfile -t py_files < <(grep -E '^bridge/.*\.py$' <<<"$CHANGED" | while IFS= read -r f; do [ -f "$f" ] && echo "$f"; done)
  if [ "${#py_files[@]}" -gt 0 ]; then
    echo "=== lint bridge: ${py_files[*]} ==="
    if [ -x "${bridge_venv}/bin/flake8" ]; then
      bridge_lint "$bridge_venv" "${py_files[@]}" || lint_rc=1
    else echo "lint bridge: the bridge environment is not prepared, skipped"; fi
  fi
  [ "$lint_rc" -eq 0 ] && echo "lint: clean" || echo "lint: findings above, fix them before you finish"
  exit "$lint_rc"
fi

# ---- run
echo "=== changed files: $(grep -c . <<<"$CHANGED") (base ${base_ref}) ==="
if want base-sync '^backend/alembic/versions/'; then run_gate base-sync gate_base_sync backend/alembic/versions; CHANGED="$(changed)"; else skip_gate base-sync "no new migration"; fi
# The gates run in three lanes next to each other (VERIFY_GATE_LANES=1: one after the other, as before; =2: the guards share
# the lane of alembic and backend, the two-lane layout). Most of a gate is one process (pytest, golangci-lint) and the pod has
# 4 CPUs, so the lanes take about as long as the longest of them. The lanes are balanced by their usual time (go 1-3.5 min,
# bridge 3 min | guards 1.5 min | alembic, backend 5 min); on a run of 2026-12-02 the backend gate waited for the guards
# (74 + 306 s). The guards are light, so a third lane costs little memory. A lane keeps its own records (the arrays of a
# background shell are lost), the summary below reads them back in the fixed order of the table.
lane_go_bridge() {
  if want go '^bridge-go/'; then run_gate go gate_go bridge-go; else skip_gate go "no change in bridge-go/"; fi
  if want bridge '^bridge/'; then run_gate bridge gate_bridge bridge scripts; else skip_gate bridge "no change in bridge/"; fi
}
lane_guards() {
  if want guards .; then run_gate guards gate_guards .; fail_fast_trip guards; else skip_gate guards "not selected"; fi
  if want frontend '^frontend/'; then run_gate frontend gate_frontend frontend; else skip_gate frontend "no change in frontend/"; fi
}
lane_alembic_backend() {
  if ! want alembic '^backend/(alembic/|app/models/|app/core/database|requirements)'; then skip_gate alembic "no migration or model change"
  elif ! fail_fast_skip alembic; then run_gate alembic gate_alembic backend; fi
  if ! want backend '^backend/|^frontend/src/services/'; then skip_gate backend "no change in backend/"
  elif ! fail_fast_skip backend; then run_gate backend gate_backend backend frontend/src/services scripts; fi
}
lane_guards_backend() { lane_guards; lane_alembic_backend; }
dump_records() { local i; for i in "${!G_NAME[@]}"; do printf '%s\t%s\t%s\t%s\n' "${G_NAME[$i]}" "${G_STATUS[$i]}" "${G_SECS[$i]}" "$(printf '%s' "${G_NOTE[$i]}" | tr '\t\n' '  ')"; done > "$1"; }
rm -f "$FAIL_FAST_FILE"
if [ "${VERIFY_GATE_LANES:-3}" -ge 2 ]; then
  rm -f "${GATE_LOGS}"/lane-*.rec
  ( lane_go_bridge; dump_records "${GATE_LOGS}/lane-1.rec" ) &
  lane1=$!
  if [ "${VERIFY_GATE_LANES:-3}" -ge 3 ]; then
    ( lane_guards; dump_records "${GATE_LOGS}/lane-2.rec" ) &
    lane2=$!
    ( lane_alembic_backend; dump_records "${GATE_LOGS}/lane-3.rec" ) &
    lane3=$!
  else
    ( lane_guards_backend; dump_records "${GATE_LOGS}/lane-2.rec" ) &
    lane2=$!
    lane3=""
  fi
  wait "$lane1" "$lane2" $lane3
  # Back into the arrays: base-sync (recorded before the lanes) stays, the lane records are added in the order of the table
  declare -A rec_line=()
  for f in "${GATE_LOGS}"/lane-1.rec "${GATE_LOGS}"/lane-2.rec "${GATE_LOGS}"/lane-3.rec; do
    [ -f "$f" ] || continue
    while IFS=$'\t' read -r n st sc nt; do rec_line[$n]="$st"$'\t'"$sc"$'\t'"$nt"; done < "$f" 2>/dev/null || true
  done
  for n in guards frontend go bridge alembic backend; do
    if [ -n "${rec_line[$n]:-}" ]; then
      IFS=$'\t' read -r st sc nt <<< "${rec_line[$n]}"
      record "$n" "$st" "$sc" "$nt"
    else
      # a lane that died before it recorded: the gate did not run, which must not look like a pass
      record "$n" FAIL 0 "the gate lane ended without a result"
    fi
  done
else
  lane_guards_backend; lane_go_bridge
fi

# ---- summary (stdout and ci-gates.md)
failed=0
{
  printf '| Gate | Result | Time | Note |\n|---|---|---|---|\n'
  for i in "${!G_NAME[@]}"; do
    case "${G_STATUS[$i]}" in pass) icon=':white_check_mark: pass' ;; warn) icon=':warning: repo problem' ;; infra) icon=':construction: infrastructure, not run' ;; FAIL) icon=':x: fail'; failed=1 ;; *) icon=':heavy_minus_sign: skipped' ;; esac
    printf '| %s | %s | %ss | %s |\n' "${G_NAME[$i]}" "$icon" "${G_SECS[$i]}" "$(printf '%s' "${G_NOTE[$i]}" | tr '|' '/')"
  done
  printf '\nNot run here (left to the repository CI): real-integration shards, bridge-go integration (MQTT), QEMU/OpenWRT, image builds, smoke, frontend lint / type check / build.\n'
} > "$GATES_MD"
echo "=== CI gates summary ==="
cat "$GATES_MD"
exit "$failed"
