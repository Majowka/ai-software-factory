#!/usr/bin/env bash
# Test environment for the implement step (docs/factory-yaml.md, "Test environment of the agent"). Called by the agent step
# of the three pipelines with an implement step, before the engine starts. Prints to stdout a block for the prompt (a skip
# prints a block that says why; empty only for a plan that waits for answers, or verification switched off) and logs to
# stderr. Never fails: every error gives such a block or a "not ready" status, and the run goes on as before.
# Picks the verify script like verify-build (parameter, bundle in enforce mode with a matching digest, agent-config key),
# runs it with VERIFY_MODE=prepare (dependencies only: no tests, no git, no database) and VERIFY_MODE=describe, from
# memory, without the engines' secrets and without verify.env (that is for the build only).
set -uo pipefail
log() { echo "test-env: $*" >&2; }
# not_prepared <reason>: the agent and the run log both learn why there is no prepared environment (a silent skip hid it)
not_prepared() {
  log "not prepared: $1"
  printf 'Test environment: not prepared by the pipeline (%s). The pipeline did not install dependencies for you: if you cannot run the tests, say so in the "### Testing" section instead of writing that tests passed.\n' "$1"
  exit 0
}
trap 'exit 0' EXIT
OUT=/workspace/out
mkdir -p "$OUT" 2>/dev/null
[ -f /workspace/skip ] && exit 0
cd /workspace/repo 2>/dev/null || exit 0
[ -f /config/proc-sweep.sh ] && source /config/proc-sweep.sh
declare -F proc_kill_session >/dev/null || proc_kill_session() { :; }

repo="${REPO_FULL_NAME:-}"
cmd="${VERIFY_COMMAND:-}"
text=""; fc_script=""
if [ "$cmd" = skip ]; then log "verification disabled, nothing to prepare"; exit 0; fi
if [ -z "$cmd" ] && [ -n "${FACTORY_CONFIG:-}" ] && grep -qE '^[[:space:]]*FACTORY_CONFIG_MODE=["'"'"']?enforce' /config/factory-config.env 2>/dev/null; then
  if fc="$(python3 /opt/factory/factory_config.py export /workspace/factory --expect "$FACTORY_CONFIG" \
       --operator /config/factory-config.env --operator /config/review.env --operator /config/routing.env --operator /config/skills.env 2>/dev/null)" \
     && [ "$(jq -r .mode <<<"$fc")" = enforce ]; then
    if [ "$(jq -r '.verify_script != null' <<<"$fc")" = true ]; then
      text="$(jq -r .verify_script <<<"$fc")"
    elif [ -n "$(jq -r '.config.verify.command // empty' <<<"$fc")" ]; then
      not_prepared "the repository sets its own verify command"
    fi
  fi
fi
[ -n "$cmd" ] && not_prepared "the run sets its own verify command"
repo_script="/config/verify--$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]' | sed 's|/|--|').sh"
if [ -z "$text" ] && [ -n "$repo" ] && [ -f "$repo_script" ]; then text="$(cat "$repo_script")"; fi

# Time: the preparation must leave the agent at least 15 minutes of its deadline (the verify step keeps its reserve)
limit="${TEST_ENV_TIMEOUT:-480}"
if [[ "${AGENT_DEADLINE:-}" =~ ^[0-9]+$ ]]; then
  left=$(( AGENT_DEADLINE - $(date +%s) - 930 ))   # 15 minutes for the agent after prepare, plus the 30 s of describe
  [ "$left" -lt "$limit" ] && limit="$left"
fi
if [ "$limit" -lt "${TEST_ENV_MIN_SECONDS:-60}" ]; then not_prepared "not enough time before the agent deadline"; fi

# run_mode <mode> <seconds> <outfile>: the verify script in a session of its own, from memory, with a reduced environment
run_mode() {
  local mode="$1" secs="$2" outfile="$3" pid t=0 rc
  setsid env -u OPENCODE_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u GH_TOKEN -u GITHUB_TOKEN \
    VERIFY_MODE="$mode" VERIFY_OUT="$OUT" REPO_FULL_NAME="$repo" \
    GOMAXPROCS="${GOMAXPROCS:-2}" GOMEMLIMIT="${GOMEMLIMIT:-1GiB}" GOFLAGS="${GOFLAGS:--p=2}" \
    bash <(printf '%s\n' "$text") > "$outfile" 2>&1 < /dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$t" -lt "$secs" ]; do sleep 1; t=$((t + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    log "mode ${mode} did not finish in ${secs}s, killed"
    proc_kill_session "$pid" "$outfile"; kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    return 124
  fi
  wait "$pid"; rc=$?
  return "$rc"
}

status=""; detail=""; howto=""
if [ -n "$text" ]; then
  if ! sed -n '1,30p' <<<"$text" | grep -qE '^# verify-modes:.*\bprepare\b'; then
    not_prepared "the verify script of the repository does not support the prepare mode"
  fi
  rm -f "$OUT/prepare.tsv"
  run_mode prepare "$limit" "$OUT/prepare.log"; rc=$?
  if [ "$rc" -eq 124 ]; then rm -rf "${HOME}/.cache/verify-venv"; fi   # a half-installed environment is not kept
  ok=0; bad=0
  if [ "$rc" -ne 124 ] && [ -f "$OUT/prepare.tsv" ]; then
    while IFS=$'\t' read -r name st secs; do
      case "$st" in ok) ok=$((ok + 1)); detail+="${name} ready (${secs}s); " ;; fail) bad=$((bad + 1)); detail+="${name} FAILED; " ;; esac
    done < "$OUT/prepare.tsv"
  else
    bad=1; detail="the preparation timed out and was discarded; "
  fi
  if [ "$bad" -eq 0 ] && [ "$ok" -gt 0 ]; then status=ready
  elif [ "$ok" -gt 0 ]; then status=partial
  else status=unavailable; fi
  if grep -qE '^# verify-modes:.*\bdescribe\b' <<<"$(sed -n '1,30p' <<<"$text")"; then
    run_mode describe 30 "$OUT/describe.txt" && howto="$(cat "$OUT/describe.txt")"
  fi
elif [ -f pom.xml ]; then
  (setsid timeout "$limit" mvn -B -ntp -q dependency:resolve > "$OUT/prepare.log" 2>&1 < /dev/null) && status=ready || status=unavailable
  detail="Maven dependencies"
  howto="Run single tests with: mvn -B -ntp test -Dtest=<TestClass>"
else
  not_prepared "no verify script for the repository and no Maven build"
fi
log "status ${status}: ${detail}"
printf 'Test environment (prepared before you started): %s\n%s\n\n%s\n\n' "$status" "${detail%; }" "$howto"
cat <<'RULES'
Rules for testing: run the existing tests of the code you change and the tests you add (single files or directories, as above)
before you finish. Do not run whole CI shards or full suites: the verify step does that, and this step has little memory. Do not
install packages other than the dependency change the task itself is (see the dependency rule below), and do not change CI files or verify scripts to make a test pass. If the status above is not "ready", or a
test could not run, say so in the '### Testing' section instead of writing that tests passed.
RULES
exit 0
