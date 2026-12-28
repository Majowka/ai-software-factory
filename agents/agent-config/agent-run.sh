#!/usr/bin/env bash
set -uo pipefail
task="$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')"; limit="$2"; log="$3"
# The prompt: "-" reads it from stdin (the pipelines: `agent-run.sh <task> <limit> <log> - <<<"$PROMPT"`), anything else is
# the prompt itself. It never goes into an argument of a process: one argument over the kernel limit (MAX_ARG_STRLEN, 128 KiB)
# stops the engine from starting ("Argument list too long", exit 126; mm #6985, a long conversation with CI logs).
if [ "${4-}" = - ]; then prompt="$(cat)"; else prompt="${4-}"; fi
t0="$(date +%s)"; ran=(); fallback=""; effort_arm=""; ctx_arm=""; lspc_arm=""
# free_slow_class <ran entries after the free attempt>...: 0 when none of them ran an engine, they were all only skipped because the engine is
# used up (a Lease, a usage threshold). The free model then timed out (rc 124, slow) and nothing else could take the task: the failure is `slow`,
# a short wait, not `quota` until the reset of another engine (2026-12-23, mm#9442: a ci-fix timed out on a free IP, Claude and agy were used up,
# the resume got not-before 25.12 22:43Z and waited for the agy reset although free was usable again within the hour).
free_slow_class() {
  local e
  for e in "$@"; do
    case "$e" in
      *"usage limit used up"*|*"quota used up"*|*"usage threshold"*|*"usage below the reserve"*|*"egress unknown"*) ;;
      *) return 1 ;;
    esac
  done
  return 0
}
# Project configuration of the checkout (settings and hooks of Claude Code, MCP servers, OpenCode project config and
# plugins) is never loaded by an engine: the checkout may be a pull request branch written by anyone with write access,
# and the engines run with the factory's secrets. On by default for every task; only AGENT_ISOLATED=0 turns it off
# (an empty or any other value keeps it on). $iso is "1" or empty, used as ${iso:+...}.
case "${AGENT_ISOLATED-1}" in 0) iso="" ;; *) iso=1 ;; esac
# Hooks and the fsmonitor command of the checkout (.git is writable by code of the repository) would run inside git calls of
# this step, with its secrets: off for this script and everything it starts. Appended to GIT_CONFIG_* already set.
if [ -n "$iso" ]; then
  n="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${n}=core.hooksPath" "GIT_CONFIG_VALUE_${n}=/dev/null" \
    "GIT_CONFIG_KEY_$((n + 1))=core.fsmonitor" "GIT_CONFIG_VALUE_$((n + 1))=" "GIT_CONFIG_COUNT=$((n + 2))"
fi
# $rev: the review of a pull request sets AGENT_ISOLATED=1 itself; it also runs without language servers (their tsserver
# comes from the checkout's node_modules). The default-on isolation of the other tasks keeps the lsp tool.
case "${AGENT_ISOLATED:-}" in ""|0) rev="" ;; *) rev=1 ;; esac
# An isolated engine does not load CLAUDE.md natively, and the one in a pull request branch is not trusted. The agent gets
# CLAUDE.md and AGENTS.md of the repository root as of the default branch (origin/HEAD of the clone, i.e. reviewed and
# merged text), in front of the task prompt. No repository in the working directory (the review runs outside the
# checkout and strips these files on purpose): nothing is added.
if [ -n "$iso" ] && git rev-parse --git-dir >/dev/null 2>&1; then
  # origin/HEAD of a full clone; a shallow single-branch clone of the base branch (triage, requirements) has none, and its
  # checked-out branch is the default branch there, so its origin/<branch> is used. Neither: said in the log, nothing injected.
  ref="$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" || ref=""
  if [ -z "$ref" ]; then
    br="$(git symbolic-ref -q --short HEAD 2>/dev/null)" || br=""
    [ -n "$br" ] && git rev-parse -q --verify "refs/remotes/origin/${br}" >/dev/null 2>&1 && ref="origin/${br}"
  fi
  if [ -z "$ref" ]; then
    mkdir -p "$(dirname "$log")"
    echo "No default branch ref in the checkout: CLAUDE.md and AGENTS.md are not added to the prompt" | tee -a "$log"
  fi
  instr=""
  # At most 20000 bytes of each file (they go in front of every prompt)
  for f in CLAUDE.md AGENTS.md; do
    [ -n "$ref" ] || break
    c="$(git show "${ref}:${f}" 2>/dev/null | head -c 20000)"
    [ -n "$c" ] && instr="$(printf '%s\n### %s\n\n%s\n' "$instr" "$f" "$c")"
  done
  if [ -n "$instr" ]; then
    prompt="$(printf 'Instructions of the repository (CLAUDE.md and AGENTS.md of the default branch %s, not of the branch you work on). They describe the project; the task below and its pipeline rules win where they differ.\n%s\n\n---\n\n%s' "$ref" "$instr" "$prompt")"
  fi
fi
# In-session tests and repeat reads (telemetry 2026-12-06: implement sessions spent 68% of their time in tools, mostly full test suites that verify
# runs again anyway; 34 of 101 reads were repeats). Every plan names the code and the targeted test; implement and fix run only that test.
# The Bash hook deny-full-suite.sh enforces the test rule for Claude Code (FACTORY_TARGETED_TESTS, set in run_claude); OpenCode only gets the paragraph.
# The shared agent policy (agent-policy.sh: one table for every task); a missing file is loud, never silent
base_prompt="$prompt"
if [ -f /config/agent-policy.sh ]; then
  source /config/agent-policy.sh
  prompt="${prompt}$(agent_policy_prompt "$task")"
else
  # Fail closed: without the policy no test rule and no Read gate would apply (exit 78 fails the step like any engine error)
  echo "agent-run.sh: /config/agent-policy.sh is missing: refusing to run the agent without the shared policy" >&2
  exit 78
fi
# The engines read the prompt from this file on stdin (claude -p and opencode run both take a piped prompt)
prompt_file="$(mktemp)"
agy_usage_cache="$(mktemp)"; rm -f "$agy_usage_cache"
# Dependency pull request: the agent may not lower the version a bump raised (dep-downgrade-guard.py), checked when this script ends
dep_guard_run() {
  case "$task" in IMPLEMENT|FIX|CI_FIX) ;; *) return 0 ;; esac
  [ -f /workspace/dep-pr ] && [ -s /workspace/start-sha ] && [ -f /config/dep-downgrade-guard.py ] || return 0
  python3 /config/dep-downgrade-guard.py /workspace/repo "$(cat /workspace/start-sha)" /workspace/out /workspace/dep-pr 2>&1 | tee -a "$log" || true
}
agent_cleanup() {
  local f
  if declare -F stall_guard_stop >/dev/null; then stall_guard_stop || true; fi
  if declare -F engine_cleanup >/dev/null; then engine_cleanup || true; fi
  if declare -F llm_slot_release >/dev/null; then llm_slot_release; fi
  dep_guard_run
  for f in "${prompt_file:-}" "${engine_sid_file:-}" "${usage_file:-}" "${tools_file:-}" "${denied_file:-}" "${stall_flag:-}" "${agy_usage_cache:-}" "${engine_rc_file:-}"; do
    if [ -n "$f" ]; then rm -f "$f"; fi
  done
  return 0
}
trap 'agent_cleanup' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
printf '%s' "$prompt" > "$prompt_file"
# Dependency work (policy part `deps`): the registry of the pod, no install scripts of other people's packages, the same npm cache as the verify gate (env_frontend)
export npm_config_ignore_scripts=true npm_config_audit=false npm_config_fund=false npm_config_update_notifier=false npm_config_cache="${npm_config_cache:-${HOME}/.cache/npm}"
set -a; source /config/routing.env; set +a
# telemetry.env is NOT exported: FACTORY_OTLP_ENDPOINT is for this script only (otel_env_for / otel_task_event). Exported, it leaked into
# the engine's Bash tool, and tests run by an agent on this repo (agent-run.sh stubs, rc 1/124) posted fake factory.task events to the prod collector.
[ -f /config/telemetry.env ] && source /config/telemetry.env
bug=""
if [ -f /config/regression-test.sh ]; then source /config/regression-test.sh; is_bug && bug=1; fi
# Size of the task from the bundle of load-factory-config (checked by digest: factory_size in regression-test.sh): s | m | l,
# empty without one (routing as before). Order of the lookup: <VAR>_<TASK>_BUG, <VAR>_<TASK>_<SIZE>, <VAR>_<TASK>, <VAR>.
size=""
if declare -F factory_size >/dev/null; then size="$(factory_size 2>/dev/null | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]')" || size=""; fi
case "$size" in S|M|L) ;; *) size="" ;; esac
# review_diff_size <diff file>: "S" for a small, low-risk diff, empty otherwise. The independent review of a pull request had no
# size unless a person set one (`@ai size`), so CLAUDE_MODEL_REVIEW_S (Haiku) never applied and every review ran on Sonnet
# (mm 2026-12-14: 3 of 3 checked reviews of tiny token refactors). Small = at most REVIEW_SMALL_MAX_LINES (250) changed lines in at most
# REVIEW_SMALL_MAX_FILES (6) files, none of them a manifest, lock file, build / CI / container file, migration or a path about
# auth, security or secrets (the same classes verify-build raises to Sonnet for).
review_diff_size() {
  [ -s "$1" ] || return 0
  # colour class swaps do not count towards the line limit (diff_mechanical_lines, regression-test.sh)
  local mech=0; if declare -F diff_mechanical_lines >/dev/null; then mech="$(diff_mechanical_lines "$1")" || mech=0; fi
  # The risky classes are matched on the whole `diff --git a/<old> b/<new>` header, so both sides of a rename count and a path with spaces is not cut;
  # a quoted header (non-ASCII or special characters in the path) is not parsed: it keeps the default size. Header lines of a file are skipped only
  # outside a hunk, so a removed `-- comment` (`--- comment` in the diff) is counted.
  awk -v mech="${mech:-0}" -v ml="${REVIEW_SMALL_MAX_LINES:-250}" -v mf="${REVIEW_SMALL_MAX_FILES:-6}" '
    /^diff --git / { files++; inhunk = 0
      if ($0 ~ /"/ || $0 ~ /(^|[\/ ])(package(-lock)?\.json|pnpm-lock\.yaml|yarn\.lock|requirements[^\/ ]*\.txt|go\.(mod|sum)|pyproject\.toml|poetry\.lock|uv\.lock|Cargo\.(toml|lock)|pom\.xml|build\.gradle(\.kts)?|Gemfile(\.lock)?|Dockerfile[^\/ ]*|Makefile|\.gitlab-ci\.yml|tailwind\.config\.[a-z]+|vite\.config\.[a-z]+|tsconfig[^\/ ]*\.json)( |$)/ \
        || $0 ~ /\/(\.github|\.factory|\.devcontainer|migrations|alembic|agents|tekton|secrets)\// || $0 ~ /(auth|security|secret|permission|rbac|crypto)/) risky = 1
      next }
    /^(Binary files |GIT binary patch)/ { risky = 1; next }
    /^@@/ { inhunk = 1; next }
    !inhunk { next }
    /^[+-]/ { lines++ }
    END { if (files > 0 && !risky && files <= mf && lines - mech <= ml) print "S" }' "$1"
}
if [ -z "$size" ] && [ "$task" = REVIEW ] && [ "${AGENT_ROUTE_TAG:-}" != SELF ] && [ "${REVIEW_SIZE_FROM_DIFF:-on}" = on ]; then
  size="$(review_diff_size /workspace/pr.diff 2>/dev/null || true)"
fi
scope=""
if [ -n "$size" ] && declare -F factory_size_scope >/dev/null; then scope="$(factory_size_scope 2>/dev/null)" || scope=""; fi
pick() {
  local v
  if [ -n "$bug" ]; then v="${1}_${task}_BUG"; if [ -n "${!v:-}" ]; then printf '%s' "${!v}"; return; fi; fi
  # AGENT_ROUTE_TAG=SELF (self-review of verify-build): <VAR>_<TASK>_SELF wins over every size. The size of the issue (inherited by
  # conflict and pr-comment runs) says nothing about this diff; verify-build raises the model to Sonnet itself (AGENT_MODEL_MIN_SONNET)
  # for a big diff or a change of dependencies / build configuration.
  if [ "${AGENT_ROUTE_TAG:-}" = SELF ]; then v="${1}_${task}_SELF"; if [ -n "${!v:-}" ]; then printf '%s' "${!v}"; return; fi; fi
  # (a size that the fix of a pull request only inherited from the issue picks no <VAR>_<TASK>_<SIZE>, e.g. PLAN_L=opus)
  if [ -n "$size" ] && ! { [ "${AGENT_ROUTE_TAG:-}" = PR ] && [ "$scope" != run ]; }; then v="${1}_${task}_${size}"; if [ -n "${!v:-}" ]; then printf '%s' "${!v}"; return; fi; fi
  # AGENT_ROUTE_TAG=PR (the plan of pr-comment-agent: a fix on an existing pull request): <VAR>_<TASK>_PR applies unless a
  # person sized THIS pull request M or L (`@ai size` on the pull request, size-scope "run"). A size inherited from the issue
  # does not count: mm #6985 (issue sized L) re-planned a fix of two failing tests on Opus, $1.22 of a $1.81 run.
  if [ -n "${AGENT_ROUTE_TAG:-}" ] && { [ -z "$size" ] || [ "$size" = S ] || { [ "$AGENT_ROUTE_TAG" = PR ] && [ "$scope" != run ]; }; }; then v="${1}_${task}_${AGENT_ROUTE_TAG}"; if [ -n "${!v:-}" ]; then printf '%s' "${!v}"; return; fi; fi
  v="${1}_${task}"; if [ -n "${!v:-}" ]; then printf '%s' "${!v}"; else v="$1"; printf '%s' "${!v:-${2:-}}"; fi
}
engine="$(pick AGENT_ENGINE "${AGENT_ENGINE_DEFAULT:-opencode}")"
# AGENT_ENGINE_FIXED (pr-review-agent: the engine decided by its prepare task): final. Neither labels nor routing.env
# choose the engine, and with AGENT_NO_FALLBACK=1 no other engine takes over when this one has no token, hit its limit
# or its quota: the task fails instead (a review whose engine the author could steer, or that silently ran on the
# engine that wrote the code, must not count).
nofb=""
if [ -n "${AGENT_ENGINE_FIXED:-}" ]; then
  case "$AGENT_ENGINE_FIXED" in opencode|claude|claude-api|agy) engine="$AGENT_ENGINE_FIXED" ;; *) echo "Invalid AGENT_ENGINE_FIXED '${AGENT_ENGINE_FIXED}'"; exit 2 ;; esac
  [ -z "${AGENT_NO_FALLBACK:-}" ] || nofb=1
fi
# .factory/factory.yaml (engines section, factory-overlay.sh): in mode enforce the repository's engine, models and
# variant for this task replace routing.env (within the operator's allowlists); AGENT_ENGINE_FIXED and labels still win.
fc_engine=""; fc_model_claude=""; fc_model_opencode=""; fc_variant=""
if [ -f /config/factory-overlay.sh ]; then
  mkdir -p "$(dirname "$log")"
  source /config/factory-overlay.sh
  factory_route "$task" "$bug" "$log" || true
  if [ -n "$fc_engine" ] && [ -z "${AGENT_ENGINE_FIXED:-}" ]; then engine="$fc_engine"; fi
fi
# GitHub labels of the issue / PR (written by the prepare steps) win over routing.env:
# engine-<task>:<engine> for one task (e.g. engine-implement:opencode), engine:<engine> for all tasks.
# With FACTORY_CONFIG only from the bundle checked by digest (factory_labels in regression-test.sh); a changed bundle: no label
labels=""
if [ -z "${AGENT_ENGINE_FIXED:-}" ] && declare -F factory_labels >/dev/null; then
  lrc=0; labels="$(factory_labels)" || lrc=$?
  if [ "$lrc" = 3 ]; then labels=""; echo "Labels ignored: the factory configuration bundle changed since it was loaded" | tee -a "$log"; fi
elif [ -z "${AGENT_ENGINE_FIXED:-}" ] && [ -s /workspace/agent-labels ]; then
  labels="$(cat /workspace/agent-labels)"
fi
# Size for the free model (the default below and the guard on a manual label): see the comments in the block
free_size="$size"
if [ -z "$free_size" ] && [ "$(cat /workspace/out/plan-json-status 2>/dev/null)" = ok ]; then
  free_size="$(jq -r '.size // "" | ascii_upcase' /workspace/out/plan.json 2>/dev/null || true)"
  case "$free_size" in S|M|L) ;; *) free_size="" ;; esac
fi
# A fix on a pull request has no plan.json: without any size it counts as S (FREE_DEFAULT_SIZES) when the task is FIX or CI_FIX,
# a size L still stays out; Claude Haiku takes over when the free model fails.
case "$task" in FIX|CI_FIX) [ -n "$free_size" ] || free_size="S" ;; esac
# pr-comment-agent (`@ai fix`, conflicts, review remarks) runs the task `implement` on an existing pull request: it sets
# AGENT_FREE_UNSIZED=1, the same rule applies (no size = S).
[ -n "$free_size" ] || [ -z "${AGENT_FREE_UNSIZED:-}" ] || free_size="S"
# The plan was not possible (plan_unavailable_skip: every engine of the plan used up): an unsized implement counts as S, so the free model can write it
case "$task" in IMPLEMENT) [ -n "$free_size" ] || [ ! -e /workspace/out/plan-unavailable ] || free_size="S" ;; esac
if [ -n "$labels" ]; then
  t="$(printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-')"
  # opencode-free (a free model) only for the tasks that write code, not urgent ones by the person's choice: never the
  # plan, a review or triage (the provider refuses review requests, 2026-12-07)
  free_label=""; case "$task" in IMPLEMENT|FIX|CI_FIX) free_label="|opencode-free" ;; esac
  # A size L task never goes to the free model, not even by a manual label (it would hit the cap and end on Haiku anyway)
  if [ -n "$free_label" ] && [ "$free_size" = L ] && grep -qxE "engine(-${t})?:opencode-free" <<<"$labels"; then
    free_label=""; echo "Label engine:opencode-free ignored: size L stays off the free model" | tee -a "$log"
  fi
  label="$(grep -xE "engine-${t}:(opencode${free_label}|claude|claude-api|agy)" <<<"$labels" | head -n1 || true)"
  [ -n "$label" ] || label="$(grep -xE "engine:(opencode${free_label}|claude|claude-api|agy)" <<<"$labels" | head -n1 || true)"
  if [ -n "$label" ]; then engine="${label#*:}"; echo "Engine from label ${label}" | tee -a "$log"; fi
fi
# Free model by default (no label, no factory.yaml engine, no fixed engine): code-writing tasks of a size in
# FREE_DEFAULT_SIZES on a repository in FREE_DEFAULT_REPOS (routing.env), bugs too. Plan and review stay as routed, an
# unsized task and L stay on routing.env; a refused or used-up free model falls back to Claude Haiku (case opencode-free).
# The size is a person's or triage's (factory_size); without one, the plan's own estimate (plan.json of the plan step, validated
# by plan_json_check). Without it nearly every run had no size and never got here (mm 2026-12-08/09: 30 runs, 0 on free).
# Dependency work (a dependency pull request, /workspace/dep-pr, or a plan whose files include a manifest or lock file) stays on
# the free default but gets a longer cap: it needs installs and builds, the free model was cut at 360 s while working
# (mm #7348, TypeScript bump, 2026-12-09: slow, then Haiku).
free_deps=""
[ ! -e /workspace/dep-pr ] || free_deps=1
if [ -z "$free_deps" ] && [ "$(cat /workspace/out/plan-json-status 2>/dev/null)" = ok ] \
  && jq -e '[.files[]? | select(test("(^|/)(package(-lock)?\\.json|pnpm-lock\\.yaml|yarn\\.lock|requirements[^/]*\\.txt|go\\.(mod|sum)|pyproject\\.toml|poetry\\.lock|uv\\.lock)$"))] | length > 0' /workspace/out/plan.json >/dev/null 2>&1; then free_deps=1; fi
if [ -z "${label:-}" ] && [ -z "${AGENT_ENGINE_FIXED:-}" ] && [ -z "${fc_engine:-}" ] && [ -n "$free_size" ]; then
  case "$task" in IMPLEMENT|FIX|CI_FIX)
    if printf ' %s ' "$(pick FREE_DEFAULT_SIZES '')" | grep -qF " ${free_size} " \
      && printf ' %s ' "$(pick FREE_DEFAULT_REPOS '')" | grep -qiF " ${REPO_FULL_NAME:-/} "; then
      label="engine:opencode-free"; engine=opencode-free
      # dependency work needs installs and builds: a longer cap for the free attempt (OPENCODE_FREE_MAX_SECONDS_DEPS)
      free_cap_override=""; [ -z "$free_deps" ] || free_cap_override="$(pick OPENCODE_FREE_MAX_SECONDS_DEPS 900)"
      echo "Engine ${engine} by default (size ${free_size}, ${REPO_FULL_NAME}${free_deps:+, dependency work, cap ${free_cap_override} s})" | tee -a "$log"
    fi ;;
  esac
fi
mkdir -p "$(dirname "$log")"
# Notes for the status comment on the issue / PR (run-note.sh, read by the run-status Deployment)
run_note() { :; }; run_note_count() { echo 1; }
[ -f /config/run-note.sh ] && source /config/run-note.sh
t_note="$(printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-')"
calls="$(run_note_count "$t_note")"
# At most LLM_SLOTS_<ENGINE> tasks talk to one engine at a time; the rest wait in a FIFO queue (llm-slot.sh).
# Waiting in the queue does not count against the task's timeout.
# A used-up usage limit is kept as Lease llm-block-<engine> (written by run-dispatcher's reconcile container from the
# agents' reports, llm-slot.sh): no task calls that engine before the reset.
llm_slot_acquire() { :; }; llm_slot_release() { :; }; llm_block_until() { echo 0; }; llm_block_set() { :; }
# Every engine call runs in a session of its own (setsid, its id in $engine_sid_file). As soon as the engine's
# timeout(1) returns, its wrapper kills what is left of that session and anything else it left in the container
# (proc-sweep.sh), before the pipe to tee can be held open by a leftover; agent-run.sh does it again before and after
# every engine call. So a process started by the agent never runs on during the build, the regression check or the
# self-review that follow.
proc_kill_session() { :; }; proc_sweep() { :; }
[ -f /config/proc-sweep.sh ] && source /config/proc-sweep.sh
engine_sid_file="$(mktemp)"
# otel_env_for <task> <model>: sets the array otel_env, the OTEL_* variables for the Claude Code process, only when
# FACTORY_OTLP_ENDPOINT is set (empty = off, then the array is empty and `env` changes nothing). The endpoint is the
# in-cluster collector, which holds the Grafana Cloud token and redacts; the agent never gets a token. Native Claude Code
# telemetry: metrics (tokens, cost, active time per model), events (api requests, tool results with duration, errors).
# Prompts, tool arguments and the account e-mail are not exported (switched off explicitly), and the session id stays
# off the metrics (series count on the free Grafana Cloud tier). Cumulative temporality: the Grafana OTLP gateway rejects
# delta counters (HTTP 400 "invalid temporality and type combination").
otel_env_for() {
  otel_env=()
  [ -n "${FACTORY_OTLP_ENDPOINT:-}" ] || return 0
  otel_env=(CLAUDE_CODE_ENABLE_TELEMETRY=1 OTEL_METRICS_EXPORTER=otlp OTEL_LOGS_EXPORTER=otlp
    OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf OTEL_EXPORTER_OTLP_ENDPOINT="$FACTORY_OTLP_ENDPOINT"
    OTEL_LOG_USER_PROMPTS=0 OTEL_LOG_TOOL_DETAILS=0 OTEL_METRICS_INCLUDE_SESSION_ID=false
    OTEL_METRICS_INCLUDE_ACCOUNT_UUID=false OTEL_METRIC_EXPORT_INTERVAL=30000
    OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=cumulative
    OTEL_RESOURCE_ATTRIBUTES="service.name=factory-agent,factory.task=$1,factory.model=$2,factory.pod=${HOSTNAME:-unknown}$(otel_ctx_attrs)")
}
# otel_pipeline / otel_run_id: the pipeline and the PipelineRun of this pod, from its name (Tekton: <pipelinerun>-<task>-pod, the
# PipelineRun is <pipeline>-<generated>), so no pipeline has to pass them. Unknown pod name: "unknown".
# The run is the pod name without "-pod" and without the task part: trailing segments made of letters only ("-review", "-handle-pr-comment");
# the generated suffix has a digit (auto: <number>-<hash>, obs: <id>, others: <id>) and an auto hash made of letters only is kept by the <number>-<12 hex> guard.
# FACTORY_TEL_RUN (the PipelineRun name, set by the pipelines) wins: a long run name makes the pod name cut at 63 characters with a hash
# (pr-comment-agent-conflic7a73...), and the derivation below then gives "unknown" or a cut name. The derivation stays for runs without it.
otel_run_id() { if [ -n "${FACTORY_TEL_RUN:-}" ]; then printf '%s' "$FACTORY_TEL_RUN"; return; fi; printf '%s' "${HOSTNAME:-}" | sed -E 's/-pod$//; :a; /-[0-9]+-[a-f]{12}$/b; s/-[a-z]+$//; ta' | sed -nE '/^(issue-agent|issue-comment-agent|pr-comment-agent|pr-review-agent|requirements-agent|triage-agent)(-auto|-obs)?-[a-z0-9-]+$/p'; }
otel_pipeline() { printf '%s' "${FACTORY_TEL_RUN:-${HOSTNAME:-}}" | sed -nE 's/^(issue-agent|issue-comment-agent|pr-comment-agent|pr-review-agent|requirements-agent|triage-agent)(-auto|-obs)?-[a-z0-9-]+$/\1/p' | head -n1; }
otel_phase() { # <task upper case>
  case "$1" in PLAN) echo plan ;; IMPLEMENT) echo implement ;; FIX|CI_FIX) echo fix ;; REVIEW) echo review ;; *) printf '%s' "$1" | tr '[:upper:]_' '[:lower:]-' ;; esac
}
# Values of resource attributes: no comma, space or equals sign
otel_clean() { printf '%s' "${1:-unknown}" | tr -c 'A-Za-z0-9._/:-' '_' | cut -c1-80; }
# otel_ctx_attrs: ",factory.pipeline=...,factory.phase=...,factory.repo=...,factory.size=...,factory.engine=..." for OTEL_RESOURCE_ATTRIBUTES.
# Low cardinality on purpose (these become metric labels in the collector); the run id and the number go to the task event only.
# The repository is a public-or-private name, never a person; no author, e-mail or title is ever added.
otel_ctx_attrs() {
  local rid pl; rid="$(otel_run_id)"; pl="$(otel_pipeline)"
  printf ',factory.pipeline=%s,factory.phase=%s,factory.repo=%s,factory.size=%s,factory.engine=%s' "$(otel_clean "$pl")" \
    "$(otel_clean "$(otel_phase "$task")")" "$(otel_clean "${FACTORY_TEL_REPO:-${REPO_FULL_NAME:-}}")" "$(otel_clean "$(printf '%s' "${size:-none}" | tr '[:upper:]' '[:lower:]')")" "$(otel_clean "${engine:-unknown}")"
}
# otel_task_event <rc> <seconds> <tools json> <model>: one OTLP log record per finished task to the in-cluster collector (any engine,
# OpenCode too, which has no native telemetry): run id, pipeline, phase, repo, PR or issue number, size, model, result and the
# Bash command class counts of the task (test / build / read / other, from the tool calls kept in $tools_file; the command text itself
# is never exported). Fail-open: 3 s limit, errors are ignored. Off without FACTORY_OTLP_ENDPOINT.
otel_task_event() {
  [ -n "${FACTORY_OTLP_ENDPOINT:-}" ] && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || return 0
  local rid pl cls
  rid="$(otel_run_id)"; pl="$(otel_pipeline)"
  cls="$(jq -cs 'map(select(.tool == "bash") | (.a.c // "")) as $c
    | def n(re): [$c[] | select(test(re))] | length;
    {test: n("(^|[;&| ])(pytest|go test|npm (run )?test|npx (vitest|jest)|vitest|jest|cargo test|make test|phpunit|tox|python3? -m (pytest|unittest))( |$)"),
     build: n("(^|[;&| ])(go (build|vet)|npm (run build|ci|install)|make|docker build|cargo build|tsc|kustomize build|pip3? install|uv (sync|pip)|ruff|mypy|eslint|shellcheck)( |$)"),
     read: n("(^|[;&| ])(sed -n|cat|head|tail|nl|ls|grep|rg|find|wc|git (diff|log|show|status|blame))( |$)"),
     total: ($c | length)}
    | .other = ([.total - .test - .build - .read, 0] | max)' "$tools_file" 2>/dev/null)" || cls=""
  [ -n "$cls" ] || cls='{"test":0,"build":0,"read":0,"other":0,"total":0}'
  jq -cn --arg rid "${rid:-unknown}" --arg pl "$pl" --arg phase "$(otel_phase "$task")" --arg repo "${FACTORY_TEL_REPO:-${REPO_FULL_NAME:-}}" \
    --arg num "${FACTORY_TEL_NUMBER:-${PR_NUMBER:-${ISSUE_NUMBER:-}}}" --arg size "$(printf '%s' "${size:-none}" | tr '[:upper:]' '[:lower:]')" \
    --arg model "$4" --arg engine "${engine:-unknown}" --argjson rc "$1" --argjson s "$2" --argjson c "$cls" --argjson tools "${3:-null}" \
    --arg mh5 "${max_h5:-}" --arg md7 "${max_d7:-}" \
    --arg ts "$(date +%s)000000000" '
    def a(k; v): {key: k, value: (if (v|type) == "number" then {intValue: (v|tostring)} else {stringValue: (v|tostring)} end)};
    {resourceLogs: [{
      resource: {attributes: ([a("service.name"; "factory-agent"), a("factory.run_id"; $rid), a("factory.pipeline"; $pl), a("factory.phase"; $phase),
        a("factory.repo"; $repo), a("factory.size"; $size), a("factory.engine"; $engine), a("factory.model"; $model)]
        + (if $num != "" then [a("factory.number"; $num)] else [] end))},
      scopeLogs: [{scope: {name: "factory.agent-run"}, logRecords: [{
        timeUnixNano: $ts, severityText: "INFO", body: {stringValue: "factory.task"},
        attributes: [a("event.name"; "factory.task"), a("factory.rc"; $rc), a("factory.duration_s"; $s),
          a("factory.result"; (if $rc == 0 then "ok" elif $rc == 124 then "timeout" else "fail" end)),
          a("factory.bash.test"; $c.test), a("factory.bash.build"; $c.build), a("factory.bash.read"; $c.read), a("factory.bash.other"; $c.other),
          a("factory.tools.total"; ($tools.n // 0)), a("factory.tools.lsp"; ($tools.lsp_ok // $tools.by.lsp // 0)), a("factory.tools.lsp_calls"; ($tools.by.lsp // 0)), a("factory.tools.denied"; ($tools.denied // 0))]
          + (if $mh5 != "" then [a("factory.max.five_hour_pct"; ($mh5 | tonumber))] else [] end)
          + (if $md7 != "" then [a("factory.max.seven_day_pct"; ($md7 | tonumber))] else [] end)}]}]}]}' \
    2>/dev/null | curl -q -sS -o /dev/null --connect-timeout 2 --max-time 3 -X POST -H 'Content-Type: application/json' --data-binary @- \
      "${FACTORY_OTLP_ENDPOINT%/}/v1/logs" >/dev/null 2>&1 || true
}
engine_session=(bash -c 'echo $$ > "$0"; lib="$1"; shift; "$@"; rc=$?
  if [ -f "$lib" ]; then source "$lib"; proc_kill_session $$; proc_sweep "engine exit"; fi; exit $rc' "$engine_sid_file" /config/proc-sweep.sh)
command -v setsid >/dev/null && engine_session=(setsid "${engine_session[@]}")
engine_cleanup() {
  local sid; sid="$(cat "$engine_sid_file" 2>/dev/null)"
  proc_kill_session "$sid" "$log"; proc_sweep "after ${task}" "$log"; : > "$engine_sid_file"
}
[ -f /config/llm-slot.sh ] && source /config/llm-slot.sh
# Monthly claude-api budget used up: the Claude subscription (OAuth) takes the place of claude-api, with its own limits
# (CLAUDE_MAX_5H_PCT / CLAUDE_MAX_7D_PCT, then OpenCode / agy), and nothing falls back to claude-api. An engine:claude-api
# label stays (llm-block-claude-api stops it).
if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && declare -F claude_api_budget_spent >/dev/null && claude_api_budget_spent; then
  ROUTER_CLAUDE_ENGINE=claude
  CLAUDE_API_FALLBACK=off
  [ "${LLM_QUOTA_FALLBACK:-}" != claude-api ] || LLM_QUOTA_FALLBACK=claude
  [ -n "${label:-}" ] || [ "$engine" != claude-api ] || engine=claude
  echo "claude-api monthly budget used up: the Claude subscription takes its tasks" | tee -a "$log"
fi
# Seconds of a timeout(1) duration: 90, 90s, 15m, 3h, 1d
secs() { local n="${1%[smhd]}"; case "$1" in *m) echo $((n * 60));; *h) echo $((n * 3600));; *d) echo $((n * 86400));; *) echo "$n";; esac; }
# Seconds the engine may run now: the task's own limit, cut to what is left before AGENT_DEADLINE (epoch seconds),
# which the step sets a few minutes before Tekton's timeout of its TaskRun. The engine then stops on its own
# (exit 124) and the step keeps its changes for verify and the pull request, instead of Tekton killing the pod.
# Waiting for an LLM slot does not count against the limit, but it does count against the deadline.
run_seconds() {
  local s left; s="$(secs "$limit")"
  if [ -n "${AGENT_DEADLINE:-}" ]; then
    left=$(( AGENT_DEADLINE - $(date +%s) )); [ "$left" -lt "$s" ] && s="$left"
  fi
  [ "$s" -gt 0 ] || s=0; echo "$s"
}
# Under a minute left before the deadline: the engine is not started (exit 124, like a timeout)
out_of_time() {
  [ "$(run_seconds)" -ge 60 ] && return 1
  echo "=== ${task}: no time left before the task's deadline, engine not started ===" | tee -a "$log"
  rc=124; return 0
}
# Provider rate limit / overload in the engine's output: the task waits and runs again (LLM_RATE_RETRIES times,
# backoff LLM_RATE_BACKOFF seconds doubled each time, plus jitter), within the task's own time limit.
rate_re='(HTTP|status|error|code)[^0-9]{0,20}429|too many requests|rate[ _-]?limit|overloaded|(HTTP|status|error|code)[^0-9]{0,20}529'
# Provider outage in the engine's output (the run may be resumed later, see `transient`)
provider_re='(HTTP|status|error|code)[^0-9]{0,20}5(0[0-9]|2[0-9])|service unavailable|bad gateway|gateway time-?out|internal server error|ECONNRESET|ECONNREFUSED|ETIMEDOUT|EAI_AGAIN|socket hang up|fetch failed|connection (reset|refused)|network error|EPROTO|TLS handshake (failed|timeout)|SSL routines|ECONNABORTED|EPIPE|UND_ERR_(SOCKET|CONNECT)|other side closed|ENETUNREACH|EHOSTUNREACH'
transient=""
# The login of an engine was refused (claude-api: workload identity token exchange 401, OAuth token revoked): not a usage limit,
# so the last-resort engine must not turn it into `quota` (mm#7563: "resume in 5 d" for a 401 that no reset fixes)
claude_auth_refused=""
auth_refused_re='Token exchange failed|API Error: (401|403)|authentication_error|invalid (api key|bearer token)|OAuth token (has )?(expired|revoked)'
# Tokens and cost of every engine call of this task (one JSON line each: i input, o output, r reasoning, cr cache read,
# cw cache write, usd), summed into `tok` / `usd` of the task's line in agent-tasks.jsonl (run log, post footers).
# Claude Code reports them in its `--output-format json` result, OpenCode in its session database.
usage_file="$(mktemp)"
usage_add() { # i o r cr cw usd
  jq -cn --argjson i "${1:-0}" --argjson o "${2:-0}" --argjson r "${3:-0}" --argjson cr "${4:-0}" --argjson cw "${5:-0}" --argjson usd "${6:-0}" \
    '{i: $i, o: $o, r: $r, cr: $cr, cw: $cw, usd: $usd}' >> "$usage_file" 2>/dev/null || true
}
# Claude Max usage (CLAUDE_USAGE_STREAM=on in routing.env, default off, only the subscription): the task's Claude calls run with
# --output-format stream-json --verbose, whose `rate_limit_event` events carry the usage of the 5-hour and the weekly window
# (rate_limit_info: rateLimitType five_hour / seven_day, utilization, resetsAt). claude_stream_split turns the stream into the
# one JSON result the rest of this script reads (so the answer, the token and cost parsing and every check stay as they are) and
# keeps the last reading of each window in max_h5 / max_d7 (percent, a utilization of at most 1 is a fraction). The readings only
# go to the run log (agent-tasks.jsonl field max), the log and the OTel event; claude_usage_stream sets the block from them (the text warnings of claude_usage may never come).
max_h5=""; max_d7=""; max_h5_reset=""; max_d7_reset=""
claude_stream_split() { # <stream file>: replaces it by the result event (or by the assistant's last text when there is none)
  local f="$1" rd tmp t u ev
  max_h5=""; max_d7=""; max_h5_reset=""; max_d7_reset=""   # readings of an earlier Claude call of this process must not be applied again
  tmp="$(mktemp)"
  # What the stream holds (the names of the event types with their counts, and the keys of a rate_limit_event's info: no values), so a
  # missing reading can be told from a stream that carries none
  ev="$(jq -Rr 'fromjson? | select(type == "object") | try ((.type // "?") + (if .type == "rate_limit_event" then "[" + ((.rate_limit_info // .) | (try keys catch ["<non-object>"]) | join(",")) + "]" else "" end)) catch "?"' "$f" 2>/dev/null | sort | uniq -c | awk '{printf "%s%s=%s", (n++ ? " " : ""), $2, $1}')" || ev=""
  echo "Claude stream events: ${ev:-none}" | tee -a "$log"
  # Claude Code 2.1.333 puts the reading of both windows in rate_limit_info.unifiedWindows.{five_hour,seven_day}.utilization; an event
  # may also name one window itself (rateLimitType + utilization). The last value of each window wins.
  rd="$(jq -Rr 'fromjson? | select(type == "object" and .type == "rate_limit_event") | (.rate_limit_info // .) | select(type == "object")
    | ((.unifiedWindows // {}) | select(type == "object") | to_entries[] | select(.value.utilization? != null) | "\(.key) \(.value.utilization) \(.value.resetsAt // "")"),
      (select(.rateLimitType != null and .utilization != null) | "\(.rateLimitType) \(.utilization) \(.resetsAt // "")")' "$f" 2>/dev/null | awk '{ v[$1] = $2; r[$1] = $3 } END { for (k in v) print k, v[k], r[k] }')" || rd=""
  while read -r t u rs; do
    [[ "$u" =~ ^[0-9]+([.][0-9]+)?$ ]] || continue
    echo "Claude Max usage reading: $t utilization=$u" | tee -a "$log"   # the raw value, to check the fraction / percent guess against real events
    u="$(awk -v u="$u" 'BEGIN { if (u <= 1) u = u * 100; printf "%d", u + 0.5 }')"
    # resetsAt: epoch seconds (a value in milliseconds is cut down); anything else = unknown (claude_usage_apply falls back to the window's length)
    [[ "$rs" =~ ^[0-9]{10,13}$ ]] || rs=""
    [ "${#rs}" -le 10 ] || rs="${rs:0:10}"
    case "$t" in five_hour) max_h5="$u"; max_h5_reset="$rs" ;; seven_day) max_d7="$u"; max_d7_reset="$rs" ;; esac
  done <<<"$rd"
  [ -z "$max_h5$max_d7" ] || echo "Claude Max usage: ${max_h5:-?}% of the 5-hour window, ${max_d7:-?}% of the week" | tee -a "$log"
  if jq -c 'select(type == "object" and .type == "result")' "$f" 2>/dev/null | tail -n 1 > "$tmp" && [ -s "$tmp" ]; then :
  else jq -r 'select(type == "object" and .type == "assistant") | .message.content[]? | select(.type == "text") | .text' "$f" 2>/dev/null | tail -n 40 > "$tmp" || : > "$tmp"; fi
  cat "$tmp" > "$f"; rm -f "$tmp"
}
# usage_claude <json result file>: Claude Code counts thinking tokens inside output_tokens; split them out like OpenCode does.
# `.usage` covers the main conversation only, while total_cost_usd (and `.modelUsage`, per model) also covers sub-agent
# (task tool) and helper-model calls: a run that cost $0.99 showed 95k tokens. So the larger of the two token sums counts,
# taken from modelUsage when it has more (its thinking tokens, which it does not report, stay those of `.usage`).
usage_claude() {
  local row
  row="$(jq -r '(.usage // {}) as $u
    | ($u.output_tokens_details.thinking_tokens // 0) as $think
    | [($u.input_tokens // 0), ($u.output_tokens // 0), ($u.cache_read_input_tokens // 0), ($u.cache_creation_input_tokens // 0)] as $main
    | ([(.modelUsage // {}) | to_entries[] | .value | [(.inputTokens // 0), (.outputTokens // 0), (.cacheReadInputTokens // 0), (.cacheCreationInputTokens // 0)]]
       | if length == 0 then [0,0,0,0] else transpose | map(add) end) as $models
    | (if ($models | add) > ($main | add) then $models else $main end) as $t
    | [$t[0], ([$t[1] - $think, 0] | max), $think, $t[2], $t[3], (.total_cost_usd // 0)] | map(tostring) | join(" ")' "$1" 2>/dev/null)" || return 0
  [ -n "$row" ] && usage_add $row
}
# HOME of the pipeline steps is on the run workspace: what an engine or git loads from it (settings, hooks, MCP servers,
# plugins, agents, commands) can have been left there by code of the repository, and would run with the factory's secrets.
# Removed before every engine call. Skills (agent-home.sh), sessions, databases, caches and the agy login stay.
scrub_engine_home() {
  [ -n "$iso" ] || return 0
  # only a HOME on the workspace: never the home of a person or of a test runner
  case "${HOME:-}" in "${FACTORY_SCRUB_ROOT:-/workspace}"/?*) ;; *) return 0 ;; esac
  local d git_login=""
  # the pipelines' `gh auth setup-git` writes the global gitconfig: its credential helper is written back below
  [ ! -e "$HOME/.gitconfig" ] || git_login=1
  # a link in place of a folder would turn the removal onto another tree
  for d in .config .config/opencode .claude .gemini .local .local/share .local/share/opencode; do
    [ ! -L "$HOME/$d" ] || rm -f -- "$HOME/$d"
  done
  rm -rf -- "$HOME/.curlrc" "$HOME/.gitconfig" "$HOME/.config/git" "$HOME/.opencode" "$HOME/.local/share/opencode/auth.json" \
    "$HOME/.claude.json" "$HOME/.claude/"{settings.json,settings.local.json,CLAUDE.md,hooks,commands,agents,plugins,rules,output-styles} \
    "$HOME/.gemini/"{settings.json,hooks,extensions,GEMINI.md}
  [ ! -d "$HOME/.config/opencode" ] || find "$HOME/.config/opencode" -mindepth 1 -maxdepth 1 ! -name skills -exec rm -rf -- {} +
  [ -z "$git_login" ] || printf '[credential "https://%s"]\n\thelper =\n\thelper = !gh auth git-credential\n' github.com gist.github.com > "$HOME/.gitconfig"
}
# usage_opencode <ms>: the assistant messages OpenCode stored since <ms> (sub-agent sessions included)
usage_opencode() {
  local db="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db" row
  [ -f "$db" ] || return 0
  scrub_engine_home
  row="$(cd / && env OPENCODE_CONFIG=/config/opencode.json ${iso:+OPENCODE_DISABLE_PROJECT_CONFIG=true OPENCODE_DISABLE_EXTERNAL_SKILLS=true} opencode db "select coalesce(sum(json_extract(data,'\$.tokens.input')),0) as i, coalesce(sum(json_extract(data,'\$.tokens.output')),0) as o,
    coalesce(sum(json_extract(data,'\$.tokens.reasoning')),0) as r, coalesce(sum(json_extract(data,'\$.tokens.cache.read')),0) as cr,
    coalesce(sum(json_extract(data,'\$.tokens.cache.write')),0) as cw, coalesce(sum(json_extract(data,'\$.cost')),0) as usd
    from message where json_extract(data,'\$.role') = 'assistant' and time_created >= ${1}" --format json 2>/dev/null \
    | jq -r '.[0] | [.i, .o, .r, .cr, .cw, .usd] | map(tostring) | join(" ")' 2>/dev/null)" || return 0
  [ -n "$row" ] && usage_add $row
}
# oc_iso <seconds> <args...>: run opencode from / with project config and external skills off
oc_iso() {
  local t="$1"; shift
  scrub_engine_home
  (cd / && env OPENCODE_CONFIG=/config/opencode.json OPENCODE_DISABLE_PROJECT_CONFIG=true OPENCODE_DISABLE_EXTERNAL_SKILLS=true timeout "$t" opencode "$@")
}
# Tool calls of every engine call of this task (one JSON line each: tool, st status, ms, a = the arguments that matter:
# f file, o offset, l limit, c command (200 characters), p pattern). They answer "how did the agent spend its turns"
# (reads of the same file, bash instead of lsp) and are summed by tool_summary into `tools` of the task's line in
# agent-tasks.jsonl (run log). OpenCode: the `part` table of its session database; Claude Code: the session
# transcript it writes under $HOME/.claude/projects. Never fails the task (fail-open).
tools_file="$(mktemp)"
denied_file="$(mktemp)"   # one line per tool call that a permission rule or a hook refused (Claude Code transcript), counted as `denied` by tool_summary
tool_args='def sm: (if type == "string" then (fromjson? // {}) else (. // {}) end) as $x
  | ({f: ($x.filePath // $x.file_path // $x.path), o: $x.offset, l: $x.limit, c: ($x.command | if . == null then null else tostring | gsub("(gh[pousr]_|github_pat_|sk-|[Bb]earer )[A-Za-z0-9_.=-]{8,}"; "[redacted]") | .[0:200] end),
      p: ($x.pattern | if . == null then null else tostring | .[0:100] end)} | with_entries(select(.value != null)));'
tool_calls_opencode() { # <ms>
  local db="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db"
  [ -f "$db" ] || return 0
  oc_iso 60 db "select json_extract(data,'\$.tool') as tool, json_extract(data,'\$.state.status') as st, json_extract(data,'\$.state.input') as input,
    (json_extract(data,'\$.state.time.end') - json_extract(data,'\$.state.time.start')) as ms,
    length(json_extract(data,'\$.state.output')) as ob,
    substr(json_extract(data,'\$.state.output'), 1, 120) as head
    from part where json_extract(data,'\$.type') = 'tool' and time_created >= ${1} order by time_created" --format json 2>/dev/null \
    | jq -c "${tool_args}"' .[]? | select(type == "object" and (.tool | type) == "string") | {tool, st, ms, ob, a: (.input | sm), emp: (.st == "error" or ((.head // "") | test("^\\s*(\\[\\s*\\]|\\{\\s*\\}|null|No LSP server|No results|No symbols|No references|No definition)"; "i")) or ((.ob // 1) == 0))}' >> "$tools_file" 2>/dev/null || true
}
tool_calls_claude() { # <marker file older than the run>
  local f
  while IFS= read -r f; do
    jq -c "${tool_args}"' select(.type == "assistant") | .message.content? | arrays | .[] | select(.type == "tool_use")
      | {tool: (.name | ascii_downcase), i: .id, a: (.input | sm)}' "$f" >> "$tools_file" 2>/dev/null || true
    # Refused calls: a tool_result with is_error that carries the text of a permission denial or of our PreToolUse hooks
    jq -c 'select(.type == "user") | .message.content? | arrays | .[] | select(.type == "tool_result" and .is_error == true) | .tool_use_id as $id
      | (.content | if type == "array" then map(.text? // "") | join(" ") else tostring end)
      | select(test("has been denied|requested permissions|not allowed here|Not edited:|Do not retry this command|hook.{0,20}(denied|blocked)"; "i")) | {d: 1, id: $id}' "$f" >> "$denied_file" 2>/dev/null || true
  done < <(find "$HOME/.claude/projects" -name '*.jsonl' -newer "$1" 2>/dev/null)
}
# tool_summary: {n, by: {tool: count} (lsp = all calls, also failed and empty ones), lsp_ok (lsp calls with a non-empty result; Claude Code: all calls, its result is not kept), lsp_empty (error, [], "No LSP server available"; "No diagnostics" is a valid answer and counts as ok), out_chars: {tool: characters of the results kept in the context (OpenCode only)}, bash_reads (bash commands that START with a print of file parts: sed -n, cat, head, tail, nl, od; a filter after a pipe is not one, nor is a write: a redirect or heredoc into a file), bash_read_ex (the first 3 of them, 70 characters each), reads: [{f, n}] (files with a repeated read: a read whose offset/limit range overlaps an earlier read of the same file, so other ranges of one file are not repeats; n = 1 + its repeated reads, so n - 1 counts them; at most 3, the last 50 characters of the path: the summary of record-run must fit in about 2100 B escaped: the termination message of a container is 2457 B, see tekton/task-record-run.yaml)} of tools_file, or null
tool_summary() {
  [ -s "$tools_file" ] || { echo null; return; }
  # Reads: the Read calls and the line ranges that bash prints (sed -n 'A,Bp' file, cat / head / tail / nl file = the whole file) in the order of the
  # session, without the attempts that a hook or a rule refused (their tool_use id is in $denied_file). A repeat is a read whose range overlaps an earlier
  # one of the same file (no offset = from line 0, no limit = 2000 lines), so other ranges of one file are no repeats. repeat_reads = repeated reads,
  # read_calls = all of them (the ratio is repeat_reads / read_calls).
  jq -cs 'def isread: ((.a.c // "") | gsub("[0-9]?>&[0-9]|[0-9]?>/dev/null"; "")
        | gsub("(?s)(?<h><<-?\\s*[\u0027\"]?(?<t>\\w+)[\u0027\"]?[^\\n]*\\n).*?\\n\\k<t>(\\n|$)"; "\(.h)")
        | gsub("\u0027[^\u0027]*\u0027"; "\u0027\u0027") | gsub("\"[^\"]*\""; "\"\"")) as $c
      | ([$c | scan(">>? *([^ ;&|<>]+)") | .[0]]) as $w
      | any($c | scan("(?:^|\\n|[;&] *)(?:sed -n|cat|head|tail|nl|od)((?: +[^;&|\\n]*)?)"); .[0] as $r
          | ($r | test(">|<<") | not) and ([$r | split(" ")[] | select(length > 0 and (startswith("-") | not) and . != "\u0027\u0027" and . != "\"\"")] | any(. as $t | ($w | index($t)) == null)));
    . as $all
    | ($all | map(select(.i as $i | $i == null or ($den | index($i)) == null))
      | [.[] | if .tool == "read" and .a.f != null then {f: .a.f, s: (.a.o // 0), e: ((.a.o // 0) + (.a.l // 2000))}
          elif .tool == "bash" then ((.a.c // "") as $c
            | ([$c | scan("sed -n +[\"\u0027]?([0-9]+),([0-9]+)p[\"\u0027]? +([^ |;&<>\"\u0027]+)")] | map({f: .[2], s: (.[0] | tonumber), e: ((.[1] | tonumber) + 1)}))[],
              ([$c | scan("(?:^|[;&| ])(?:cat|head|tail|nl)(?: +-[^ ]+)* +([^ |;&<>\"\u0027]+\\.[A-Za-z0-9]+)")] | map({f: .[0], s: 0, e: 1000000}))[])
          else empty end]) as $ev
    | ($ev | reduce .[] as $r ({seen: [], rep: []}; (if any(.seen[]; .f == $r.f and .s < $r.e and $r.s < .e) then .rep += [$r.f] else . end) | .seen += [$r]) | .rep) as $rep
    | {n: length, by: (group_by(.tool) | map({(.[0].tool): length}) | add),
    out_chars: ([.[] | select(.ob != null)] | group_by(.tool) | map({(.[0].tool): (map(.ob) | add)}) | add),
    lsp_ok: ([.[] | select(.tool == "lsp" and (.emp | not))] | length), lsp_empty: ([.[] | select(.tool == "lsp" and .emp)] | length),
    bash_reads: ([.[] | select(.tool == "bash" and isread) ] | length),
    bash_read_ex: ([.[] | select(.tool == "bash" and isread) | (.a.c | .[0:70])] | .[0:3]),
    reads: ($rep | group_by(.) | map(. as $f | {f: (.[0] | .[-50:]), n: (length + 1)}) | sort_by(-.n) | .[0:3]),
    repeat_reads: ($rep | length), read_calls: ($ev | length),
    waits: ([.[] | select((.tool | IN("monitor", "taskoutput", "taskstop")) or (.tool == "bash" and ((.a.c // "") | test("(^|[;&| ])sleep "))))] | length)}
    + {denied: $denied}' \
    --argjson den "$(jq -cs '[.[] | .id? // empty]' "$denied_file" 2>/dev/null || echo '[]')" \
    --argjson denied "$(wc -l < "$denied_file" 2>/dev/null | tr -d ' ' | grep -E '^[0-9]+$' || echo 0)" "$tools_file" 2>/dev/null || echo null
}
# Debug record of the task (AGENT_DEBUG in routing.env, on by default; 0 switches it off): what the agent did and thought, kept for
# the run's own look afterwards. Both engines already store the whole session under HOME: OpenCode the message and part rows
# (tool calls and results, reasoning when the provider returns it) in its database, Claude Code a transcript with thinking blocks and
# tool calls. After each engine call it is copied to /workspace/out/debug/<task>-<engine>.jsonl with long strings cut and known
# secrets scrubbed (the values of this step's own secrets, then token shapes); the upload step of record-run scrubs again and puts the
# files into the private bucket of the run log, because the volume is deleted an hour after the run and the repositories are public.
debug_dir=/workspace/out/debug
[ -f /config/debug-scrub.sh ] && source /config/debug-scrub.sh
debug_on() { [ "$(pick AGENT_DEBUG 1)" = 1 ] && [ -d /workspace/out ] && declare -F debug_scrub_patterns >/dev/null; }
debug_scrub() { # stdin -> stdout
  local a=() v name
  for name in OPENCODE_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY GH_TOKEN GITHUB_TOKEN AGY_AUTH AGY_AUTH_2; do
    v="${!name:-}"; [ "${#v}" -ge 8 ] && [[ "$v" != *$'\n'* ]] || continue
    a+=(-e "s|$(printf '%s' "$v" | sed 's/[][\\.*^$|&\/(){}+?]/\\&/g')|[redacted]|g")
  done
  if [ "${#a[@]}" -gt 0 ]; then sed -E "${a[@]}" | debug_scrub_patterns; else debug_scrub_patterns; fi
}
debug_trim() { jq -c 'walk(if type == "string" and length > 6000 then .[0:6000] + "…[cut, " + (length | tostring) + " characters]" else . end)' 2>/dev/null; }
debug_name() { printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-' | tr -cd 'a-z0-9-' | cut -c1-30; }
debug_room() { # <file>: bytes left under the 25 MB cap of the whole file (all sessions and calls of the task)
  local sz; sz="$(stat -c %s "$1" 2>/dev/null || echo 0)"; echo $(( sz < 26214400 ? 26214400 - sz : 0 ))
}
debug_save_opencode() { # <ms>
  debug_on || return 0
  local db="${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db" n tmp sid sids nsess=0 nok=0 start_bytes
  [ -f "$db" ] || return 0
  n="$(debug_name)"; mkdir -p "$debug_dir" 2>/dev/null || return 0
  # The sessions of this call (the agent, and its sub-agents) in full, with `opencode export`: info and every message with its parts (text,
  # reasoning, tool name, input and output). It is written to a FILE and read from there: `opencode export` stops writing after 196608
  # bytes when stdout is a pipe (the process exits before the pipe is flushed), which leaves a cut JSON that jq refuses.
  tmp="$(mktemp -d)" || return 0
  start_bytes="$(stat -c %s "$debug_dir/${n}-opencode.jsonl" 2>/dev/null || echo 0)"
  sids="$(oc_iso 60 db "select distinct session_id from message where time_created >= ${1}" --format json 2>/dev/null \
    | jq -r '.[]?.session_id | select(type == "string" and test("^ses[A-Za-z0-9_-]+$"))' 2>/dev/null)"
  for sid in $sids; do
    nsess=$((nsess + 1))
    if oc_iso 120 export "$sid" > "$tmp/export.json" 2>/dev/null && jq -e '.messages | type == "array"' "$tmp/export.json" >/dev/null 2>&1; then
      nok=$((nok + 1))
      jq -c --arg s "$sid" '{k: "session", s: $s, info: .info}, (.messages[]? | {k: "message", s: $s, info: .info, parts: .parts})' "$tmp/export.json" 2>/dev/null \
        | debug_trim | { head -c "$(debug_room "$debug_dir/${n}-opencode.jsonl")"; echo; } | debug_scrub >> "$debug_dir/${n}-opencode.jsonl" 2>/dev/null || true
    fi
  done
  # No session exported (older/newer OpenCode, a broken export): the rows of the database, the part table in full (data = the part itself), written to a file too
  if [ "$nok" -eq 0 ]; then
    oc_iso 120 db "select 'message' as k, time_created as t, id, session_id as s, data from message where time_created >= ${1}
      union all select 'part', time_created, id, session_id, data from part where time_created >= ${1} order by t" --format json > "$tmp/rows.json" 2>/dev/null || true
    jq -c '.[]? | .data |= (if type == "string" then (fromjson? // .) else . end)' "$tmp/rows.json" 2>/dev/null | debug_trim | { head -c "$(debug_room "$debug_dir/${n}-opencode.jsonl")"; echo; } \
      | debug_scrub >> "$debug_dir/${n}-opencode.jsonl" 2>/dev/null || true
  fi
  # What was saved, so a record without content explains itself: sessions found / exported, lines and bytes, parts by type
  if [ "$(stat -c %s "$debug_dir/${n}-opencode.jsonl" 2>/dev/null || echo 0)" -gt "$start_bytes" ]; then
    tail -c "+$((start_bytes + 1))" "$debug_dir/${n}-opencode.jsonl" | jq -cR 'fromjson? | select(type == "object")' 2>/dev/null \
      | jq -cs --argjson found "$nsess" --argjson exported "$nok" '{k: "debug-summary", sessions_found: $found, sessions_exported: $exported, lines: length,
          parts_by_type: ([.[] | .parts[]? | .type // "?"] | group_by(.) | map({(.[0]): length}) | add)}' 2>/dev/null \
      | debug_scrub >> "$debug_dir/${n}-opencode.jsonl" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  # OpenCode's own log of the call: provider errors, which language servers started
  find "${XDG_DATA_HOME:-$HOME/.local/share}/opencode/log" -name '*.log' -newermt "@$(( ${1} / 1000 ))" 2>/dev/null | sort | tail -n 3 \
    | while IFS= read -r f; do tail -c 1000000 "$f"; done | debug_scrub >> "$debug_dir/${n}-opencode.log" 2>/dev/null || true
}
debug_save_claude() { # <marker file older than the call>
  debug_on || return 0
  local f n; n="$(debug_name)"; mkdir -p "$debug_dir" 2>/dev/null || return 0
  # The whole prompt of the call (repository instructions, task, plan): the transcript's copy is cut at 6000 characters per string, which hides the task
  head -c 300000 "$prompt_file" 2>/dev/null | debug_scrub > "$debug_dir/${n}-prompt-claude.log" 2>/dev/null || true
  while IFS= read -r f; do
    debug_trim < "$f" | head -c 26214400 | debug_scrub >> "$debug_dir/${n}-claude.jsonl" 2>/dev/null || true
  done < <(find "$HOME/.claude/projects" -name '*.jsonl' -newer "$1" 2>/dev/null)
}
# agy (Antigravity CLI) debug record (A6: agy runs had no transcript in R2): debug_save_agy <marker older than the call> <prompt file>
# <raw json output> <stderr file>. Writes the whole prompt (<task>-prompt-agy.log), the result of the call as one jsonl line plus
# the JSON session files agy wrote under HOME during the call (<task>-agy.jsonl; its own transcript when it keeps one), and the
# stderr tail (<task>-agy.log). Credentials of agy (auth, token, key files) are never read; everything goes through debug_scrub.
debug_save_agy() {
  debug_on || return 0
  local n f; n="$(debug_name)"; mkdir -p "$debug_dir" 2>/dev/null || return 0
  head -c 300000 "$2" 2>/dev/null | debug_scrub > "$debug_dir/${n}-prompt-agy.log" 2>/dev/null || true
  { jq -c '{k: "agy-result", result: .}' "$3" 2>/dev/null || { printf '{"k":"agy-raw","text":%s}\n' "$(head -c 200000 "$3" 2>/dev/null | jq -Rs . 2>/dev/null || echo '""')"; }; } \
    | debug_trim | head -c "$(debug_room "$debug_dir/${n}-agy.jsonl")" | debug_scrub >> "$debug_dir/${n}-agy.jsonl" 2>/dev/null || true
  while IFS= read -r f; do
    case "${f#"$HOME"/}" in *[Aa]uth*|*[Tt]oken*|*[Cc]redential*|*[Ss]ecret*|*[Kk]ey*|*/skills/*|*/.agy-usage.json) continue ;; esac
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -le 5000000 ] || continue
    { jq -c --arg p "${f#"$HOME"/}" '{k: "session-file", path: $p, content: .}' "$f" 2>/dev/null \
        || jq -Rcs --arg p "${f#"$HOME"/}" '{k: "session-file", path: $p, text: .}' "$f" 2>/dev/null; } \
      | debug_trim | head -c "$(debug_room "$debug_dir/${n}-agy.jsonl")" | debug_scrub >> "$debug_dir/${n}-agy.jsonl" 2>/dev/null || true
  done < <(find "$HOME/.gemini" "$HOME/.antigravity" "$HOME/.config/agy" "$HOME/.local/share/agy" -type f \( -name '*.json' -o -name '*.jsonl' \) -newer "$1" 2>/dev/null | head -n 40)
  tail -n 100 "$4" 2>/dev/null | debug_scrub >> "$debug_dir/${n}-agy.log" 2>/dev/null || true
}
# Used-up quota of the provider: waiting a few minutes does not help, only its reset (or another engine)
quota_re='usage limit reached|hit your ([a-z0-9-]+ )?limit|limit will reset|turn on extra usage|upgrade to go plus|insufficient (balance|credits?)|quota (exceeded|exhausted)|GoUsageLimitError'
# reset_seconds <text>: seconds until the reset named in a quota message ("resets in 3d 15h", "reset in 2 days
# 4 hours 5 minutes", "retry-after: 3600"), 0 when it names none
credit_secs() { local v="${!1:-3600}"; [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo 3600; }  # seconds of a credit-balance block: a number, else an hour
reset_seconds() {
  local t s=0 n u ra
  t="$(grep -oiE 'resets? in( *[0-9]+ *(d|days?|h|hours?|m|min|minutes?|s|sec|seconds?)\b,?)+' <<<"$1" | head -n 1)"
  while read -r n u; do
    case "$u" in d*) s=$(( s + n * 86400 ));; h*) s=$(( s + n * 3600 ));; m*) s=$(( s + n * 60 ));; s*) s=$(( s + n ));; esac
  done < <(grep -oiE '[0-9]+ *[a-z]+' <<<"$t" | sed -E 's/([0-9]+) *([a-zA-Z]+)/\1 \2/' | tr '[:upper:]' '[:lower:]')
  if [ "$s" -eq 0 ]; then
    ra="$(grep -oiE 'retry[-_ ]?after[^0-9]{0,6}[0-9]+' <<<"$1" | grep -oE '[0-9]+$' | tail -n 1)"; s="${ra:-0}"
  fi
  # Claude Code names the reset as a clock time ("You've hit your limit · resets 6pm (UTC)", "resets Dec 7, 10am") or as
  # an epoch after a bar ("Claude AI usage limit reached|1733500000"); a clock time already past is tomorrow's
  if [ "$s" -eq 0 ]; then
    local now at ts; now="$(date +%s)"; ts=""
    at="$(grep -oE '\|[0-9]{10}\b' <<<"$1" | tail -n 1 | tr -d '|')"
    if [ -n "$at" ]; then ts="$at"
    else
      at="$(sed -nE 's/.*resets? (at |on )?([^·()|]+).*/\2/Ip' <<<"$1" | tail -n 1 | sed -E 's/,/ /g; s/[[:space:].]+$//')"
      [ -z "$at" ] || ts="$(date -u -d "$at" +%s 2>/dev/null)" || ts=""
      if [[ "$ts" =~ ^[0-9]+$ ]] && [ "$ts" -le "$now" ]; then
        if [ "$ts" -lt $(( now - 86400 )) ]; then ts="$(date -u -d "$at next year" +%s 2>/dev/null)" || ts=""
        else ts=$(( ts + 86400 )); fi
      fi
    fi
    if [[ "$ts" =~ ^[0-9]+$ ]] && [ "$ts" -gt "$now" ] && [ "$ts" -le $(( now + 8 * 86400 )) ]; then s=$(( ts - now )); fi
  fi
  echo "$s"
}
# Liveness guard: stall_guard_start before the engine, stall_guard_stop after it. When neither the output file $out,
# the engines' session files nor the repository (the step's working directory) changed for AGENT_STALL_MINUTES,
# it stops the engine's timeout(1) process (a child of this shell) and writes `stalled` to $stall_flag.
# Sooner on a rate limit: OpenCode answers HTTP 429 (also a used-up OpenCode Go limit) by sleeping until the
# provider's Retry-After, hours if need be, and prints nothing; only its own log (~/.local/share/opencode/log)
# shows it. A used-up quota there (OpenCode Go: "weekly usage limit reached. It will reset in 3 days 15 hours") stops
# the engine at once and writes `quota <seconds until the reset>`; a rate-limit line with nothing else moving for
# AGENT_RATE_QUIET_SECONDS (180) writes `rate-limit <Retry-After seconds>` (0 when unknown).
# provider_refusal_text LINE: the engine's log line of a refusal, secrets removed (tokens, keys, bearer headers), at most 1500 characters
provider_refusal_text() {
  printf '%s' "$1" | tr '\n\r' '  ' | sed -E 's/(sk-|ghp_|gho_|ghs_|github_pat_|xox[a-z]-|AIza)[A-Za-z0-9._~+\/=-]+/\1[redacted]/g; s/(basic|bearer)[ ]+[A-Za-z0-9._~+\/=-]+/\1 [redacted]/Ig; s/(authorization|token|api[-_]?key|key|secret|password|passwd)(["'"'"']?[ =:]+["'"'"']?)(basic |bearer )?[^ "'"'"',;&]+/\1\2[redacted]/Ig' | cut -c1-1500
}
# free_block_until PREV_UNTIL NOW [RETRY_AFTER]: the end of a new block of an OpenCode Free egress IP that was just refused. PREV_UNTIL is the end of the IP's
# previous block (0: none). A refusal within FREE_BACKOFF_WINDOW (7200 s) after it is a failed probe: the block doubles (FREE_BLOCK_SECONDS 3600 x 2^step,
# step 0-3, kept in the epoch's last four bits as 12 + step, which an older, unmarked block rarely has); a refusal after a longer quiet spell starts at step 0.
# RETRY_AFTER (seconds, 0 = the provider named no reset): a reset the provider names (60 s - 7 days, a weekly window included) lengthens the block when it is later than the step.
free_block_until() {
  local prev="${1:-0}" now="$2" step=0 base="${FREE_BLOCK_SECONDS:-3600}" win="${FREE_BACKOFF_WINDOW:-7200}"
  [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
  if [ "$prev" -gt 0 ] && [ "$now" -ge "$prev" ] && [ $(( now - prev )) -le "$win" ]; then
    [ $(( prev % 16 )) -ge 12 ] && step=$(( prev % 16 - 12 + 1 )); [ "$step" -le 3 ] || step=3
  fi
  local ra="${3:-0}" end
  [[ "$ra" =~ ^[0-9]+$ ]] || ra=0
  ra=$((10#$ra))
  end=$(( now + base * (1 << step) ))
  if [ "$ra" -ge 60 ] && [ "$ra" -le 604800 ] && [ $(( now + ra + 30 )) -gt "$end" ]; then end=$(( now + ra + 30 )); fi
  echo $(( ((end + 15) / 16) * 16 + 12 + step ))
}
stall_flag="$(mktemp)"; rm -f "$stall_flag"; stall_pid=""
# OpenCode's log directory outlives the call (an earlier step, e.g. the free model that hit its limit, wrote to it, and a
# file can be appended to again), so the guard must read only what this call wrote: oc_log_mark records every log file's
# size at the start of the call, oc_log_new prints only the bytes added after it (a new file whole).
declare -A oc_log_off=()
oc_log_mark() { # $1: log dir
  local f; oc_log_off=()
  [ -d "$1" ] || return 0
  while IFS= read -r -d '' f; do oc_log_off["$f"]="$(stat -c %s "$f" 2>/dev/null || echo 0)"; done < <(find "$1" -type f -print0 2>/dev/null)
}
oc_log_new() { # $1: log dir, $2: ERE; prints the last matching line written since oc_log_mark
  local f off
  [ -d "$1" ] || return 0
  while IFS= read -r -d '' f; do
    off="${oc_log_off[$f]:-0}"
    tail -c "+$(( off + 1 ))" "$f" 2>/dev/null | grep -iE "$2"
  done < <(find "$1" -type f -print0 2>/dev/null) | tail -n 1
}
stall_guard_start() {
  # AGENT_STALL_SECONDS and AGENT_STALL_CHECK_SECONDS only for the test (agents/tests/run-resume-test.sh)
  local mins="${AGENT_STALL_MINUTES:-30}" stamp me=$$ limit_s quiet ocl="$HOME/.local/share/opencode/log" line ra sid sess
  [ "$mins" -gt 0 ] 2>/dev/null || return 0
  limit_s="${AGENT_STALL_SECONDS:-$(( mins * 60 ))}"
  rm -f "$stall_flag"; stamp="$(mktemp)"
  oc_log_mark "$ocl"
  (
    while sleep "${AGENT_STALL_CHECK_SECONDS:-60}"; do
      # A used-up quota is read at EVERY check, also while the engine still writes (2026-12-21: the free model answered "usage limit" within 15 s, its
      # session files kept changing and the quota line was read only ~3 min later, when the activity stopped: the IP got blocked late and the next
      # run was started on it). The rate-limit and stall checks below still need quiet.
      qline=""; [ ! -d "$ocl" ] || qline="$(oc_log_new "$ocl" "$quota_re")"
      # Activity: output (incl. $raw/$err), session files (OpenCode's own log does not count: it is written while it waits), repository (without .git/node_modules)
      if [ -z "$qline" ] && [ -n "$(find ${out:+"$out"} ${raw:+"$raw"} ${err:+"$err"} "$HOME/.claude/projects" "$HOME/.local/share/opencode" . -path "$ocl" -prune -o -name .git -prune -o -name node_modules -prune -o -newer "$stamp" -print -quit 2>/dev/null)" ]; then
        touch "$stamp"; continue
      fi
      quiet=$(( $(date +%s) - $(stat -c %Y "$stamp") ))
      line=""
      if [ -d "$ocl" ]; then
        if [ -z "$qline" ] && [ "$quiet" -ge "${AGENT_RATE_QUIET_SECONDS:-180}" ]; then
          line="$(oc_log_new "$ocl" "${rate_re}|retry-after")"
        fi
      fi
      if [ -n "$qline" ]; then
        echo "Liveness guard: the provider's quota is used up ($(provider_refusal_text "$qline" | cut -c1-200)): stopping the engine" | tee -a "$log"
        # The whole refusal (the line above is cut at 200 characters, before the provider's own words): whether it names a window or a reset time
        echo "Provider refusal (full): $(provider_refusal_text "$qline")" | tee -a "$log"
        echo "quota $(reset_seconds "$qline")" > "$stall_flag"
      elif [ -n "$line" ]; then
        ra="$(grep -oiE 'retry[-_ ]?after[^0-9]{0,6}[0-9]+' <<<"$line" | grep -oE '[0-9]+$' | tail -n 1)"
        echo "Liveness guard: OpenCode waits on the provider's rate limit ($(provider_refusal_text "$line" | cut -c1-200)), quiet for ${quiet}s: stopping the engine" | tee -a "$log"
        echo "rate-limit ${ra:-0}" > "$stall_flag"
      elif [ "$quiet" -ge "$limit_s" ]; then
        echo "Liveness guard: no output and no file change for ${mins} min, stopping the engine (stalled)" | tee -a "$log"
        echo stalled > "$stall_flag"
      else
        continue
      fi
      sid="$(cat "$engine_sid_file" 2>/dev/null)"
      for sig in TERM KILL; do
        for st in /proc/[0-9]*/stat; do
          read -r pid comm _ ppid _ sess _ < "$st" 2>/dev/null || continue
          # The engine's timeout(1): a child of this shell, or in the engine's session (setsid wrapper)
          [ "$comm" = "(timeout)" ] && { [ "$ppid" = "$me" ] || [ "$sess" = "$sid" ]; } && kill -s "$sig" "$pid" 2>/dev/null
        done
        sleep "${AGENT_STALL_CHECK_SECONDS:-20}"
      done
      break
    done
    rm -f "$stamp"
  ) &
  stall_pid=$!
}
stall_guard_stop() {
  [ -n "$stall_pid" ] && { kill "$stall_pid" 2>/dev/null; wait "$stall_pid" 2>/dev/null; stall_pid=""; }
  return 0
}
# classify_failure <output file>: sets `transient` when the engine failed (or answered almost nothing) on a cause
# that may pass: the liveness guard, a rate limit after all retries, a provider outage. A timeout is not transient.
retry_after=0
classify_failure() {
  transient=""; retry_after=0
  if [ -f "$stall_flag" ]; then
    read -r transient retry_after < "$stall_flag"; transient="${transient:-stalled}"
    [[ "${retry_after:-}" =~ ^[0-9]+$ ]] || retry_after=0
    return
  fi
  [ "$rc" -ne 124 ] && { [ "$rc" -ne 0 ] || [ "$(wc -c < "$1")" -lt 500 ]; } || return 0
  if grep -qiE "$quota_re" "$1"; then transient=quota; retry_after="$(reset_seconds "$(grep -iE "$quota_re" "$1" | tail -n 1)")"
  elif grep -qiE "$rate_re" "$1"; then transient=rate-limit
  elif grep -qiE "$provider_re" "$1"; then transient=provider; fi
}
run_opencode() { # $1: note for the header
  local model variant attempt=0 out deadline left wait until_ts now_ts key="${oc_key:-opencode}" block_key="${oc_key:-opencode}" free_env=() free_ip="" legacy_until=0
  local AGENT_STALL_MINUTES="${AGENT_STALL_MINUTES:-30}"
  model="${fc_model_opencode:-$(pick OPENCODE_MODEL '')}"
  variant="${fc_variant:-$(pick OPENCODE_VARIANT '')}"
  # Free model of OpenCode Zen (label engine:opencode-free): no key (the Go key is taken out of the environment), an
  # egress-IP-specific quota Lease, shared Free slots and a short liveness limit. small_model = the same model: titles and summaries must not go to
  # another free model, some of which train on the data. Only a model with zero retention belongs here.
  if [ "$key" = opencode-free ]; then
    model="$(pick OPENCODE_FREE_MODEL opencode/deepseek-v4.1-flash-free)"; variant=""
    AGENT_STALL_MINUTES="$(pick OPENCODE_FREE_STALL_MINUTES 8)"
    free_env=(-u OPENCODE_API_KEY "OPENCODE_CONFIG_CONTENT={\"small_model\":\"${model}\"}")
    free_ip="$(cat "${TMPDIR:-/tmp}/opencode-free-egress-ip" 2>/dev/null || true)"
    if ! [[ "$free_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      free_ip="$(curl -q -4fsS --max-time 8 "$(pick OPENCODE_FREE_EGRESS_IP_URL https://api.ipify.org)" 2>/dev/null | tr -d '[:space:]' || true)"
      [[ "$free_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && printf '%s' "$free_ip" > "${TMPDIR:-/tmp}/opencode-free-egress-ip" 2>/dev/null || true
    fi
    # The dispatcher pins only runs that carried an engine label when the event came in; every other run lands on any
    # node, so without an assignment the measured IP is used as it is (its own block, no routing). With an assignment
    # the pod must leave from that IP. An IP that cannot be measured is unknown: no call, the fallback takes the task.
    if ! [[ "$free_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
      || { [ -n "${OPENCODE_FREE_EXPECTED_EGRESS_IP:-}" ] && [ "$free_ip" != "$OPENCODE_FREE_EXPECTED_EGRESS_IP" ]; }; then
      echo "OpenCode Free egress IP is unknown or does not match the dispatcher assignment; skipping Free and using the fallback" | tee -a "$log"
      rc=75; transient=quota; retry_after=0; ran+=("opencode-free (egress unknown)")
      return 0
    fi
    block_key="opencode-free-${free_ip//./-}"
  fi
  # Compact answer of the lsp tool's documentSymbol (the plugin /config/lsp-compact.js of opencode.json; 32% of the tokens of a plan on
  # OpenCode Go were documentSymbol answers, 8-10k tokens each). OPENCODE_LSP_COMPACT_AB_PERCENT (default 100) is the share of runs
  # that get it, chosen by a hash of the run uid; the rest run with FACTORY_LSP_COMPACT=0 (the plugin does nothing): an A/B on the
  # same task kind. lspc_arm ("on" or "off", set when the call is about to run) goes to the task line of the run log.
  local lspc_pend=on lab="${OPENCODE_LSP_COMPACT_AB_PERCENT:-100}"
  case "$lab" in ''|*[!0-9]*) echo "agent-run.sh: OPENCODE_LSP_COMPACT_AB_PERCENT='$lab' is not a number: the compact answer is off (0)" | tee -a "$log"; lab=0 ;; esac
  if [ "$((16#$(printf '%s' "${FACTORY_RUN_UID:-${HOSTNAME:-run}}:lspc" | sha256sum | cut -c1-8) % 100))" -ge "$lab" ]; then lspc_pend=off; free_env+=("FACTORY_LSP_COMPACT=0"); fi
  # Context ceiling of the paid OpenCode model. The model's window is 1M tokens, so OpenCode never compacts before the end of
  # the task: a long implement session grows to 400-500k tokens and 95% of the tokens are read in turns above 200k
  # (mm#9195, mm#9201, mm#8663; OpenCode's own prune does nothing in a one-prompt run). OPENCODE_CTX_COMPACT_<TASK>=<tokens>
  # (routing.env) sets limit.input of the model to that value: OpenCode compacts (summarises the session) once the context
  # reaches it minus OPENCODE_CTX_COMPACT_RESERVED (default 20000). OPENCODE_CTX_COMPACT_AB_PERCENT (default 100) is the share
  # of runs that get it, chosen by a hash of the run uid (an A/B on the same task kind); ctx_arm ("<tokens>" or "off") goes to
  # the task line of the run log. Not for Free (its window is 200k already). Passed as OPENCODE_CONFIG_CONTENT, which the
  # free engine uses for small_model (the last variable wins).
  # The window and output limits written below are those of OPENCODE_CTX_COMPACT_MODEL (default the paid default model): another model keeps its own.
  # The arm is logged only when the call is about to run (ctx_pend becomes ctx_arm after the usage-limit check).
  ctx_arm=""; local ctx_pend="" ctx_tok; ctx_tok="$(pick OPENCODE_CTX_COMPACT)"
  if [ "$key" != opencode-free ] && [[ "$ctx_tok" =~ ^[0-9]+$ ]] && [ "$ctx_tok" -ge 50000 ] && [ "$model" = "${OPENCODE_CTX_COMPACT_MODEL:-opencode-go/deepseek-v4.1-flash}" ]; then
    local cab="${OPENCODE_CTX_COMPACT_AB_PERCENT:-100}" cres="${OPENCODE_CTX_COMPACT_RESERVED:-20000}"
    case "$cab" in ''|*[!0-9]*) echo "agent-run.sh: OPENCODE_CTX_COMPACT_AB_PERCENT='$cab' is not a number: the context ceiling is off (0)" | tee -a "$log"; cab=0 ;; esac
    [[ "$cres" =~ ^[0-9]+$ ]] || cres=20000
    if [ "$((16#$(printf '%s' "${FACTORY_RUN_UID:-${HOSTNAME:-run}}:ctx" | sha256sum | cut -c1-8) % 100))" -lt "$cab" ]; then
      ctx_pend="$ctx_tok"
      free_env+=("OPENCODE_CONFIG_CONTENT=$(jq -cn --arg p "${model%%/*}" --arg m "${model#*/}" --argjson i "$((ctx_tok + cres))" --argjson r "$cres" \
        '{compaction: {reserved: $r}, provider: {($p): {models: {($m): {limit: {context: 1048576, input: $i, output: 65536}}}}}}')")
    else ctx_pend=off; fi
  fi
  # Usage limit used up (another task saw it): do not call OpenCode before the reset
  until_ts="$(llm_block_until "$block_key")"; now_ts="$(date +%s)"
  if [ "$key" = opencode-free ]; then
    legacy_until="$(llm_block_until opencode-free)"
    [ "$legacy_until" -le "$until_ts" ] || until_ts="$legacy_until"
  fi
  if [[ "$until_ts" =~ ^[0-9]+$ ]] && [ "$until_ts" -gt "$now_ts" ]; then
    echo "=== ${task}: OpenCode usage limit used up until $(date -u -d "@${until_ts}" '+%F %H:%M UTC'): not calling it ===" | tee -a "$log"
    run_note activity "${t_note}: OpenCode usage limit used up until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')"
    rc=75; transient=quota; retry_after=$(( until_ts - now_ts )); ran+=("$key (usage limit used up)")
    return
  fi
  llm_slot_acquire "$key" "$log"
  if out_of_time; then llm_slot_release; return; fi
  ctx_arm="$ctx_pend"; lspc_arm="$lspc_pend"
  oc_start_ms=$(( $(date +%s) * 1000 ))
  deadline=$(( $(date +%s) + $(run_seconds) ))
  # The free model may be slow rather than silent: cap its time when Claude can take over
  local capped="" cap
  if [ "$key" = opencode-free ] && [ -z "$nofb" ] && [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
    # A size M task gets its own, longer cap (OPENCODE_FREE_MAX_SECONDS_M); dependency work keeps its (longer) one
    cap="${free_cap_override:-$(pick OPENCODE_FREE_MAX_SECONDS 360)}"
    [ -n "${free_cap_override:-}" ] || [ "${free_size:-}" != M ] || cap="$(pick OPENCODE_FREE_MAX_SECONDS_M "$cap")"
    [[ "$cap" =~ ^[0-9]+$ ]] || cap=360
    if [ "$cap" -gt 0 ] && [ $(( $(date +%s) + cap )) -lt "$deadline" ]; then deadline=$(( $(date +%s) + cap )); capped=1; fi
  fi
  while :; do
    echo "=== ${task}: opencode ${model}${variant:+ (variant ${variant})}${1:+ $1}$([ "$attempt" -gt 0 ] && echo " (retry ${attempt})") ===" | tee -a "$log"
    run_note activity "$([ "$attempt" -gt 0 ] && echo "${t_note}: retry ${attempt} after a rate limit")" \
      "engine-${t_note}" "opencode ${model##*/}${variant:+ (${variant})}${1:+ $1}" "calls-${t_note}" "$calls"
    left=$(( deadline - $(date +%s) )); [ "$left" -gt 0 ] || left=1
    out="$(mktemp)"
    engine_cleanup
    scrub_engine_home
    stall_guard_start
    # Asynchronous + wait: bash runs a TERM trap at once during wait, not after the foreground engine ends
    [ -n "${engine_rc_file:-}" ] || engine_rc_file="$(mktemp)"
    : > "$engine_rc_file"
    {
      env "${free_env[@]}" OPENCODE_CONFIG=/config/opencode${rev:+-isolated}.json ${iso:+OPENCODE_DISABLE_PROJECT_CONFIG=true OPENCODE_DISABLE_EXTERNAL_SKILLS=true} ${rev:+OPENCODE_EXPERIMENTAL_LSP_TOOL=false} \
        "${engine_session[@]}" timeout "$left" opencode run ${model:+-m "$model"} ${variant:+--variant "$variant"} \
        < "$prompt_file" 2>&1
      echo $? > "$engine_rc_file"
    } | tee -a "$log" "$out" &
    wait $! || true
    rc="$(cat "$engine_rc_file" 2>/dev/null)"; rc=${rc:-1}
    stall_guard_stop
    engine_cleanup
    classify_failure "$out"
    # Stopped by the guard (stalled, or a long rate-limit wait): no retry within the task
    if [ -z "$transient" ] || [ -f "$stall_flag" ]; then rm -f "$out"; break; fi
    if [ "$rc" -ne 124 ] && { [ "$rc" -ne 0 ] || [ "$(wc -c < "$out")" -lt 500 ]; } && grep -qiE "$rate_re" "$out" \
       && [ "$attempt" -lt "${LLM_RATE_RETRIES:-4}" ]; then
      attempt=$((attempt + 1))
      wait=$(( ${LLM_RATE_BACKOFF:-30} * (1 << (attempt - 1)) + RANDOM % 15 ))
      if [ $(( $(date +%s) + wait + 60 )) -lt "$deadline" ]; then
        echo "opencode hit the provider's rate limit (exit ${rc}): retry ${attempt} in ${wait}s" | tee -a "$log"
        run_note activity "${t_note}: opencode rate limit, retry ${attempt} in ${wait}s"
        rm -f "$out"; sleep "$wait"; continue
      fi
    fi
    rm -f "$out"; break
  done
  if [ -n "$capped" ] && [ "$rc" = 124 ] && [ -z "$transient" ]; then transient=slow; fi
  llm_slot_release
  usage_opencode "$oc_start_ms"
  tool_calls_opencode "$oc_start_ms"
  debug_save_opencode "$oc_start_ms"
  used="${key}${model:+ ${model}}"; ran+=("$used")
  # Used-up usage limit: no task calls OpenCode until the reset; when the reset is unknown, one task tries again
  # after LLM_QUOTA_PROBE_SECONDS (an hour)
  if [ "$transient" = quota ]; then
    # Free usage limits are per measured egress IP, so only that IP's Lease is closed; the next PipelineRun is assigned another available IP.
    # The default cooldown is an hour; for opencode-free a reset the provider names (up to 7 days) lengthens it below, never shortens it.
    probe="${LLM_QUOTA_PROBE_SECONDS:-3600}"
    if [ "$key" = opencode-free ]; then
      # Backoff (2026-12-21: free refused every call within 10-24 s for 9+ hours; each hourly probe of each IP cost a step its time and a fallback):
      # a call right after the IP's previous block ended (a failed probe) doubles the block, 1 h -> 2 h -> 4 h -> 8 h; a quiet spell resets it.
      # The step is kept in the last bits of the until (no extra state; seconds of a reset do not matter).
      until_ts="$(free_block_until "${until_ts:-0}" "$(date +%s)" "${retry_after:-0}")"
    else
      [ "$retry_after" -gt 0 ] && probe="$retry_after"
      until_ts=$(( $(date +%s) + probe ))
    fi
    llm_block_set "$block_key" "$until_ts" "usage limit used up"
    echo "OpenCode usage limit used up: no task calls it until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')" | tee -a "$log"
  fi
}
# claude_usage FILE: Claude Code's usage warnings ("You've used 62% of your session limit · resets 3pm",
# "... of your weekly limit · resets Dec 2, 10am") against CLAUDE_MAX_5H_PCT (50) and CLAUDE_MAX_7D_PCT (70): at or
# above it, the usage is reported as used up until the reset (llm_block_set claude; an unknown reset: the window's
# length, 5 h or 24 h), so no task calls Claude before it. The reading goes to the run note (usage-claude-5h / -7d).
# claude_usage_apply WIN PCT RESET: the measured usage of one window against the thresholds. RESET is an epoch (or a date text
# in RESET_TEXT, from a warning); unknown or out of range: the window's length (5 h, 24 h for the week).
claude_usage_apply() {
  local win="$1" pct="$2" until_ts="${3:-}" max soft now_ts tmp_max temp_until
  now_ts="$(date +%s)"
  [[ "$pct" =~ ^[0-9]{1,3}$ ]] || return 0
  if [ "$win" = 5h ]; then max="$(pick CLAUDE_MAX_5H_PCT 50)"; else max="$(pick CLAUDE_MAX_7D_PCT 70)"; fi
  # A temporary threshold (agreed with the owner): CLAUDE_MAX_<5H|7D>_PCT_TEMP applies until the epoch CLAUDE_MAX_PCT_TEMP_UNTIL,
  # then the normal one is back without a change of configuration.
  temp_until="$(pick CLAUDE_MAX_PCT_TEMP_UNTIL 0)"
  if [[ "$temp_until" =~ ^[0-9]+$ ]] && [ "$temp_until" -gt "$now_ts" ]; then
    tmp_max="$(pick "CLAUDE_MAX_$(printf '%s' "$win" | tr '[:lower:]' '[:upper:]')_PCT_TEMP" "")"
    [[ "$tmp_max" =~ ^[0-9]{1,3}$ ]] && max="$tmp_max"
  fi
  if ! [[ "$until_ts" =~ ^[0-9]+$ ]] || [ "$until_ts" -le "$now_ts" ] || [ "$until_ts" -gt $(( now_ts + 8 * 86400 )) ]; then
    if [ "$win" = 5h ]; then until_ts=$(( now_ts + 18000 )); else until_ts=$(( now_ts + 86400 )); fi
  fi
  run_note "usage-claude-${win}" "${pct} ${until_ts}"
  echo "Claude usage: ${pct}% of the ${win} window (threshold ${max}%), resets $(date -u -d "@${until_ts}" '+%F %H:%M UTC')" | tee -a "$log"
  # Mix threshold (below the hard one): above it Claude is "busy" (llm-block-claude-soft until the reset) and agy takes plan and
  # implement first (agy_prefer), Claude only when agy cannot. Keeps Claude's share of the 5 h window / week down.
  soft="$(pick "CLAUDE_MIX_$(printf '%s' "$win" | tr '[:lower:]' '[:upper:]')_PCT" "$([ "$win" = 5h ] && echo 35 || echo 50)")"
  if [ "$pct" -ge "$soft" ] 2>/dev/null; then
    # the later reset of the two windows, as with the hard block below
    [ "$until_ts" -ge "${claude_soft_until:-0}" ] && claude_soft_until="$until_ts"
    llm_block_set claude-soft "$claude_soft_until" "Claude: ${pct}% okna ${win} (próg mieszania ${soft}%)"
  fi
  if [ "$pct" -ge "$max" ] 2>/dev/null; then
    # Both windows over their thresholds: the block runs to the later reset (llm_block_set replaces the earlier report)
    [ "$until_ts" -ge "${claude_hard_until:-0}" ] || until_ts="$claude_hard_until"
    claude_hard_until="$until_ts"
    llm_block_set claude "$until_ts" "Claude: ${pct}% okna ${win} (próg ${max}%)"
    echo "Claude usage threshold reached: no task calls Claude until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')" | tee -a "$log"
  fi
}
# claude_usage_stream: the readings of claude_stream_split (CLAUDE_USAGE_STREAM=on) set the same blocks as the text warnings, with the
# reset time of the reading (resetsAt). Before this only the run log got them, so Max went past 50 % / 70 % unblocked (2026-12-19: 66 % / 79 %).
claude_usage_stream() {
  local now_ts; now_ts="$(date +%s)"
  # A reading whose window has reset by now (the call ran across the reset) is the old window's: no block from it
  if [ -n "$max_h5" ] && ! { [[ "$max_h5_reset" =~ ^[0-9]+$ ]] && [ "$max_h5_reset" -le "$now_ts" ]; }; then claude_usage_apply 5h "$max_h5" "$max_h5_reset"; fi
  if [ -n "$max_d7" ] && ! { [[ "$max_d7_reset" =~ ^[0-9]+$ ]] && [ "$max_d7_reset" -le "$now_ts" ]; }; then claude_usage_apply 7d "$max_d7" "$max_d7_reset"; fi
}
claude_usage() {
  local line pct win reset until_ts now_ts
  now_ts="$(date +%s)"
  while IFS= read -r line; do
    pct="$(sed -nE 's/.*used ([0-9]{1,3}) ?% of (your )?(the )?(session|5-hour|weekly|week).*/\1/Ip' <<<"$line")"
    [ -n "$pct" ] || continue
    if grep -qiE '% of (your )?(the )?(session|5-hour)' <<<"$line"; then win=5h; else win=7d; fi
    reset="$(sed -nE 's/.*resets? (at |on )?([^·()]+).*/\2/Ip' <<<"$line" | sed -E 's/ *\([^)]*\)//; s/,/ /g; s/[[:space:].]+$//')"
    until_ts=""
    [ -n "$reset" ] && until_ts="$(date -u -d "$reset" +%s 2>/dev/null || true)"
    # A clock time already past today is tomorrow's; a date >1 day in the past (Dec -> Jan rollover) is next year's; nothing readable or out of range: the window's length
    if [[ "$until_ts" =~ ^[0-9]+$ ]] && [ "$until_ts" -le "$now_ts" ]; then
      if [ "$until_ts" -lt $(( now_ts - 86400 )) ]; then until_ts="$(date -u -d "$reset next year" +%s 2>/dev/null || true)"
      else until_ts=$(( until_ts + 86400 )); fi
    fi
    claude_usage_apply "$win" "$pct" "$until_ts"
  done < <(grep -oiE "used [0-9]{1,3} ?% of (your )?(the )?(session|5-hour|weekly|week)[^\"]{0,80}" "$1" 2>/dev/null | sort -u)
}
# denied_edits <json result file>: the file edits Claude Code refused in this call (a protected or sensitive file, a deny rule)
# go to /workspace/out/agent-denied, one path per line; no refusal in the last call that may edit (implement, fix): no file.
# verify-build reads it: an agent that cannot write the file it needs is not helped by more fix rounds (needs-human).
# Edits that the LSP gate refused (lsp-gate.sh writes their paths to $FACTORY_LSP_GATE_DIR/refused-paths) are not a protection of the file: they are
# left out (mm run 6716: the gate's refusal made the publish step mark the PR partial and turn off auto-merge). Bash refusals never count (only edit tools).
denied_edits() {
  case "$task" in IMPLEMENT|FIX) ;; *) return 0 ;; esac
  [ -d /workspace/out ] || return 0
  rm -f /workspace/out/agent-denied
  jq -r '(.permission_denials // [])[] | select((.tool_name // "") | IN("Edit", "Write", "MultiEdit", "NotebookEdit"))
    | (.tool_input.file_path // .tool_input.notebook_path // "?") | tostring | gsub("[\r\n]"; " ") | .[0:200]' "$1" 2>/dev/null \
    | { if [ -s "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/refused-paths" ]; then grep -vxFf "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/refused-paths" || true; else cat; fi; } \
    | sort -u > /workspace/out/agent-denied.tmp || true
  if [ -s /workspace/out/agent-denied.tmp ]; then
    mv /workspace/out/agent-denied.tmp /workspace/out/agent-denied
    echo "Claude Code was refused the edit of: $(paste -sd' ' /workspace/out/agent-denied)" | tee -a "$log"
  else rm -f /workspace/out/agent-denied.tmp; fi
}
claude_api_ready() {
  [ -n "${ANTHROPIC_API_KEY:-}" ] && return 0
  [ -n "${ANTHROPIC_IDENTITY_TOKEN_FILE:-}" ] && [ -r "${ANTHROPIC_IDENTITY_TOKEN_FILE}" ] \
    && [ -n "${ANTHROPIC_ORGANIZATION_ID:-}" ] && [ -n "${ANTHROPIC_SERVICE_ACCOUNT_ID:-}" ] \
    && [ -n "${ANTHROPIC_FEDERATION_RULE_ID:-}" ]
}
# claude_api_open: claude-api has credentials AND its block (llm-block-claude-api: the budget, a provider refusal, an unreadable Lease) is not active.
# Every FALLBACK to claude-api asks this, so a blocked claude-api is never entered (mm ci-fix 2026-12-21 00:40Z: fallback -> "usage threshold" -> agy).
# The engine:claude-api label and the router keep claude_api_ready / their own block read.
# claude_api_task_ok: CLAUDE_API_TASKS (routing.env, e.g. "REVIEW CI_FIX"; commas allowed) lists the tasks that may run on claude-api; empty = all. The credit is the plan's
# 100 USD per billing cycle: Max first, claude-api a reserve for the review and the automatic ci-fix (2026-12-26). Every fallback and the router ask this through claude_api_open.
claude_api_task_ok() { local l; l="$(pick CLAUDE_API_TASKS '')"; l="${l//,/ }"; [ -z "${l// /}" ] || [[ " $l " == *" ${task} "* ]]; }
claude_api_open() { claude_api_ready && claude_api_task_ok && [ "$(llm_block_until claude-api)" -le "$(date +%s)" ]; }
run_claude() { # $1: note for the header, $2: "api" for Anthropic API / WIF (claude-api), empty for OAuth subscription. Sets claude_limited when Claude Code hit its limit or was refused.
  local api_mode="${2:-}" eng_name="claude" slot_key="claude" model out raw err until_ts now_ts lsp_root lsp_dir lsp_args=() stream_args=()
  local -a auth_env=(-u ANTHROPIC_API_KEY -u ANTHROPIC_IDENTITY_TOKEN_FILE -u ANTHROPIC_ORGANIZATION_ID -u ANTHROPIC_SERVICE_ACCOUNT_ID -u ANTHROPIC_FEDERATION_RULE_ID -u ANTHROPIC_WORKSPACE_ID)
  if [ "$api_mode" = api ]; then
    eng_name="claude-api"; slot_key="claude-api"
    auth_env=(-u CLAUDE_CODE_OAUTH_TOKEN)
  fi
  claude_limited=""; claude_auth_refused=""
  # Only the tasks that change code run tests in the session (deny-full-suite.sh)
  if policy_has "$task" tests; then targeted_tests=1; else targeted_tests=""; fi
  # Language-server plugins of the image (manifests for gopls, pyright, typescript-language-server): the LSP tool of Claude Code
  # Claude Code expects each --plugin-dir to point directly to a directory containing .claude-plugin/plugin.json.
  # Not in the review of a pull request: typescript-language-server runs the tsserver of the repository's node_modules
  lsp_root="${FACTORY_LSP_PLUGINS:-/opt/factory/lsp-plugins}"
  if [ -z "$rev" ] && [ -d "$lsp_root" ]; then
    if [ -f "$lsp_root/.claude-plugin/plugin.json" ]; then
      lsp_args+=(--plugin-dir "$lsp_root")
    else
      for lsp_dir in "$lsp_root"/*; do
        [ -f "$lsp_dir/.claude-plugin/plugin.json" ] && lsp_args+=(--plugin-dir "$lsp_dir")
      done
    fi
  fi
  # The Read gate (lsp-gate.sh read) follows the policy too: on for every task with the `nav` part, and only where the LSP plugins are loaded
  lsp_plugins=""; [ "${#lsp_args[@]}" -eq 0 ] || lsp_plugins=1
  if policy_has "$task" nav && [ -n "$lsp_plugins" ]; then lsp_read_gate=soft; case "$task" in PLAN) lsp_read_gate=1 ;; esac; else lsp_read_gate=""; fi
  if [ "$api_mode" = api ]; then
    model="${fc_model_claude:-$(pick CLAUDE_API_MODEL "$(pick CLAUDE_MODEL sonnet)")}"
  else
    model="${fc_model_claude:-$(pick CLAUDE_MODEL sonnet)}"
  fi
  # verify-build sets AGENT_MODEL_MIN_SONNET for the self-review of a change of dependencies or build configuration (Haiku missed a Tailwind major upgrade)
  if [ -n "${AGENT_MODEL_MIN_SONNET:-}" ] && [ "${AGENT_ROUTE_TAG:-}" = SELF ]; then case "$model" in *haiku*) model=sonnet ;; esac; fi
  # Reasoning effort of Claude Code (--effort, supported by the pinned 2.1.333), per task and size like the model: FACTORY_CLAUDE_EFFORT_<TASK>[_<SIZE>] (low, medium, high,
  # xhigh, max; empty = the default of Claude Code). FACTORY_CLAUDE_EFFORT_AB_PERCENT (default 100) is the share of runs that get the configured effort, chosen by a hash of
  # the run uid, the rest run on the default: an A/B on the same task kind. effort_arm ("low", ... or "default") goes to the run log line of the task.
  effort="$(pick FACTORY_CLAUDE_EFFORT "")"; effort_arm=""
  case "$effort" in
    low|medium|high|xhigh|max)
      ab_pct="${FACTORY_CLAUDE_EFFORT_AB_PERCENT:-100}"
      case "$ab_pct" in ''|*[!0-9]*) echo "agent-run.sh: FACTORY_CLAUDE_EFFORT_AB_PERCENT='$ab_pct' is not a number: the effort arm is off (0)" | tee -a "$log"; ab_pct=0 ;; esac
      if [ "$((16#$(printf '%s' "${FACTORY_RUN_UID:-${HOSTNAME:-run}}:effort" | sha256sum | cut -c1-8) % 100))" -lt "$ab_pct" ]; then effort_arm="$effort"; else effort_arm="default"; effort=""; fi ;;
    *) effort="" ;;
  esac
  # The subscription is shared with people (Claude Max): above CLAUDE_MAX_5H_PCT of the 5-hour window or
  # CLAUDE_MAX_7D_PCT of the week (claude_usage, Lease llm-block-claude) no task calls Claude before the reset.
  # claude-api does not share the Max window; it only blocks on its own credit/quota lease (llm-block-claude-api).
  until_ts="$(llm_block_until "$slot_key")"; now_ts="$(date +%s)"
  if [[ "$until_ts" =~ ^[0-9]+$ ]] && [ "$until_ts" -gt "$now_ts" ]; then
    echo "=== ${task}: $([ "$api_mode" = api ] && echo claude-api || echo Claude) usage threshold reached until $(date -u -d "@${until_ts}" '+%F %H:%M UTC'): not calling it ===" | tee -a "$log"
    run_note activity "${t_note}: ${eng_name} czeka na limit do $(date -u -d "@${until_ts}" '+%F %H:%M UTC')"
    effort_arm=""   # Claude does not run: the task line must not count it in an effort arm
    claude_limited="usage threshold until $(date -u -d "@${until_ts}" +%FT%TZ)"; rc=75; used="${eng_name} (usage threshold)"; ran+=("$used")
    # A wait for the reset, not a fault of the run: the run may be resumed after it (run-resume.sh)
    transient=quota; retry_after=$(( until_ts - now_ts ))
    return
  fi
  llm_slot_acquire "$slot_key" "$log"
  if out_of_time; then llm_slot_release; return; fi
  # Waiting for a slot can take many minutes: the block (claude-api: the budget) may have been set meanwhile
  if [ "$api_mode" = api ]; then
    until_ts="$(llm_block_until "$slot_key")"; now_ts="$(date +%s)"
    if [[ "$until_ts" =~ ^[0-9]+$ ]] && [ "$until_ts" -gt "$now_ts" ]; then
      llm_slot_release
      echo "=== ${task}: claude-api blocked until $(date -u -d "@${until_ts}" '+%F %H:%M UTC') (set or unreadable while waiting for a slot): not calling it ===" | tee -a "$log"
      effort_arm=""; claude_limited="usage threshold until $(date -u -d "@${until_ts}" +%FT%TZ)"; rc=75; used="${eng_name} (usage threshold)"; ran+=("$used")
      transient=quota; retry_after=$(( until_ts - now_ts ))
      return
    fi
  fi
  echo "=== ${task}: ${eng_name} ${model}${bug:+ (bug)}${1:+ $1} ===" | tee -a "$log"
  run_note activity "" "engine-${t_note}" "${eng_name} ${model}${1:+ $1}" "calls-${t_note}" "$calls"
  out="$(mktemp)"; raw="$(mktemp)"; err="$(mktemp)"; cl_mark="$(mktemp)"
  engine_cleanup
  scrub_engine_home
  stall_guard_start
  # JSON result (answer, usage, cost); the answer goes to the log and $out as the text format did. No result
  # (timeout, crash): whatever the engine printed.
  # Isolated (the default, see $iso): settings of the user level only (not those of the project directory)
  # and only the MCP servers of --mcp-config (none)
  otel_env_for "$task" "$model"
  stream_args=(--output-format json)
  if [ "$api_mode" != api ] && [ "$(pick CLAUDE_USAGE_STREAM off)" = on ]; then stream_args=(--output-format stream-json --verbose); fi
  "${engine_session[@]}" \
    env "${auth_env[@]}" ${otel_env[@]+"${otel_env[@]}"} CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 ENABLE_TOOL_SEARCH=false ENABLE_LSP_TOOL=1 FACTORY_LSP_READ_GATE="$lsp_read_gate" FACTORY_TARGETED_TESTS="$targeted_tests" timeout "$(run_seconds)" claude -p --model "$model" ${effort:+--effort "$effort"} --settings /config/claude-settings.json \
    ${lsp_args[@]+"${lsp_args[@]}"} \
    ${iso:+--setting-sources user --strict-mcp-config} ${stream_args[@]+"${stream_args[@]}"} < "$prompt_file" > "$raw" 2> "$err" &
  wait $!; rc=$?
  stall_guard_stop
  engine_cleanup
  [ "${stream_args[1]:-}" != stream-json ] || claude_stream_split "$raw"
  {
    if jq -e 'type == "object" and .type == "result"' "$raw" >/dev/null 2>&1; then
      jq -r '.result // ("Claude Code ended without an answer: " + (.subtype // "unknown"))' "$raw"
      usage_claude "$raw"
    else
      cat "$raw"
    fi
    cat "$err"
  } 2>&1 | tee -a "$log" "$out"
  # The usage warnings come from Claude Code itself (stderr, or its output when there is no JSON result), never from
  # the model's answer: a task's text quoting "used 99% of your weekly limit" blocks nothing
  if jq -e 'type == "object" and .type == "result"' "$raw" >/dev/null 2>&1; then cp "$err" "$raw.usage"; else cat "$raw" "$err" > "$raw.usage"; fi
  [ "$api_mode" = api ] || claude_usage "$raw.usage"
  [ "$api_mode" = api ] || claude_usage_stream
  denied_edits "$raw"
  rm -f "$raw" "$err" "$raw.usage"
  tool_calls_claude "$cl_mark"; debug_save_claude "$cl_mark"; rm -f "$cl_mark"
  classify_failure "$out"
  llm_slot_release
  used="${eng_name} ${model}"; ran+=("$used")
  # Usage / rate limit of the subscription, overloaded API, refused token
  limit_re='Token exchange failed|usage limit|rate[ _-]?limit|limit reached|hit your ([a-z0-9-]+ )?limit|limit will reset|API Error: (401|403|429|529)|overloaded|authentication_error|invalid (api key|bearer token)|OAuth token (has )?(expired|revoked)|credit balance'
  if [ "$rc" -ne 124 ] && { [ "$rc" -ne 0 ] || [ "$(wc -c < "$out")" -lt 500 ]; } && grep -qiE "$limit_re" "$out"; then
    claude_limited="exit ${rc}"
    if grep -qiE "$auth_refused_re" "$out"; then claude_auth_refused="${eng_name}: login refused"; fi
    # Said as a transient cause (the failure comment names it, the run may be resumed after the reset); a refused token is no such cause
    if [ -z "$transient" ] && ! grep -qiE "$auth_refused_re" "$out"; then
      if grep -qiE 'API Error: (429|529)|overloaded|rate[ _-]?limit' "$out" && ! grep -qiE 'usage limit|hit your ([a-z0-9-]+ )?limit|limit reached|limit will reset' "$out"; then transient=rate-limit
      else transient=quota; retry_after="$(reset_seconds "$(grep -iE 'usage limit|hit your ([a-z0-9-]+ )?limit|limit reached|limit will reset|resets?' "$out" | tail -n 3)")"; fi
    fi
    # Hard usage limit (may arrive without a % usage warning): block Claude so concurrent pods do not keep hitting it
    if [ "$transient" = quota ]; then
      now_ts="$(date +%s)"
      if [[ "${retry_after:-0}" =~ ^[0-9]+$ ]] && [ "$retry_after" -gt 0 ]; then
        until_ts=$(( now_ts + retry_after ))
      elif [ "$api_mode" = api ] && grep -qiE '(reached|hit) your specified API usage limits?' "$out"; then
        # Budget refusal of the provider (Console monthly limit): lasts until the stated date, else the start of the next month (UTC), never 5 h
        until_ts="$(date -u -d "$(grep -oiE 'regain access on [0-9]{4}-[0-9]{2}-[0-9]{2}' "$out" | tail -n1 | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}') 00:00:00" +%s 2>/dev/null || true)"
        if ! [[ "$until_ts" =~ ^[0-9]+$ ]] || [ "$until_ts" -le "$now_ts" ]; then until_ts="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"; fi
      elif [ "$api_mode" = api ] && grep -qiE 'credit balance (is )?too low' "$out"; then
        # The plan's API credit (renewed per billing cycle, nothing carried over) and bought credit are used up; a top-up (auto-reload) ends it at any
        # moment, so only CLAUDE_API_CREDIT_BLOCK_SECONDS (3600): the probe (claude-api-probe) and the next task look again
        until_ts=$(( now_ts + $(credit_secs CLAUDE_API_CREDIT_BLOCK_SECONDS) ))
      elif grep -qiE 'weekly|week' "$out"; then
        until_ts=$(( now_ts + 86400 ))
      else
        until_ts=$(( now_ts + 18000 ))
      fi
      llm_block_set "$slot_key" "$until_ts" "${eng_name} usage limit hit"
      echo "${eng_name} usage limit hit: no task calls ${eng_name} until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')" | tee -a "$log"
    fi
  fi
  rm -f "$out"
}
# agy (Antigravity CLI): --output-format json (answer, status, turns, usage), the login from the secret antigravity-auth
# (agy's file token store, a base64 tar.gz) unpacked into the step's HOME. A used-up quota ("You have exhausted your
# quota on this model", "model X is out of quota until <time>") closes llm-block-agy until that time (1 h otherwise).
agy_quota_re='exhausted your quota|out of quota|individual quota reached|quota exceeded|RESOURCE_EXHAUSTED'
# A refused Claude login is the failure to report when agy cannot take the task either (no reset fixes it)
agy_blocked_auth() { [ -z "$claude_auth_refused" ] || { transient=auth; retry_after=0; echo "=== ${task}: ${claude_auth_refused}; reported as auth, not as quota ===" | tee -a "$log"; }; }
# agy has two independent usage pools (`agy -p /usage` groups): "Gemini Models" and "Claude and GPT models", each with its own 5 h and
# weekly window. Each pool has its own Lease (llm-block-agy-gemini / llm-block-agy-claude, via llm_block_set); llm_block_until agy
# is "both pools closed" (llm-slot.sh), plus the whole-engine Lease llm-block-agy (no login). AGY_POOLS (order = preference).
agy_pool_re() { case "$1" in gemini|gemini2) echo "Gemini" ;; claude) echo "Claude" ;; *) echo "$1" ;; esac; }
# Second agy account (Google AI Plus, secret antigravity-auth-2 -> AGY_AUTH_2): the unit "gemini2" in AGY_POOLS. It has its own login, its own
# usage reading, reserve (AGY_MIN_*_GEMINI2), model (AGY_MODEL_GEMINI2), slots (LLM_SLOTS_AGY2) and Lease (llm-block-agy-gemini-a2). The engine stays
# "agy": while gemini2 is in AGY_POOLS the first account's Gemini Lease is llm-block-agy-gemini-a1 and the pool Lease llm-block-agy-gemini (the one the
# dispatcher and the router read) is written only when BOTH accounts are closed, until the earlier reopening (agy_gemini_sync).
agy_has2() { case " $(pick AGY_POOLS 'gemini claude') " in *" gemini2 "*) return 0 ;; esac; return 1; }
agy_unit_lease() { # unit -> name of its Lease
  case "$1" in gemini2) echo agy-gemini-a2 ;; gemini) if agy_has2; then echo agy-gemini-a1; else echo agy-gemini; fi ;; *) echo "agy-$1" ;; esac
}
agy_gemini_sync() {
  agy_has2 || return 0
  local a b now m; now="$(date +%s)"
  a="$(llm_block_until agy-gemini-a1)"; b="$(llm_block_until agy-gemini-a2)"
  [[ "$a" =~ ^[0-9]+$ ]] && [[ "$b" =~ ^[0-9]+$ ]] && [ "$a" -gt "$now" ] && [ "$b" -gt "$now" ] || return 0
  m="$a"; [ "$b" -lt "$m" ] && m="$b"
  llm_block_set agy-gemini "$m" "both agy Gemini accounts are closed"
}
agy_lease_set() { llm_block_set "$(agy_unit_lease "$1")" "$2" "$3"; agy_gemini_sync; } # unit until reason
# agy_login <account 1|2> <dir>: unpack that account's login into dir. Extracted into a private staging directory first and copied over only
# when it is complete, so a broken archive never overwrites the login that is active in dir.
agy_login() {
  local a st
  if [ "$1" = 2 ]; then a="${AGY_AUTH_2:-}"; else a="${AGY_AUTH:-}"; fi
  st="$(mktemp -d)" || return 1
  if printf '%s' "$a" | base64 -d 2>/dev/null | tar -xz -C "$st" 2>/dev/null && [ -n "$(ls -A "$st" 2>/dev/null)" ]; then
    cp -a "$st"/. "$2"/ 2>/dev/null; local r=$?; rm -rf "$st"; return $r
  fi
  rm -rf "$st"; return 1
}
agy_unit_account() { [ "$1" = gemini2 ] && echo 2 || echo 1; }
# agy_read_usage <account>: `agy -p /usage` JSON of that account (own temporary HOME), empty when unreadable; rc 3 when its login archive is unusable
agy_read_usage() {
  local h u
  h="$(mktemp -d)" || return 3; chmod 700 "$h" || { rm -rf "$h"; return 3; }
  if agy_login "$1" "$h"; then
    u="$(HOME="$h" AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 40 agy -p /usage --output-format json --print-timeout 20s 2>/dev/null)" || u=""
    printf '%s' "$u"
  else
    rm -rf "$h"; return 3 # unusable login archive (not the same as an unreadable usage reading)
  fi
  rm -rf "$h"
}
agy_pool_model() { # $1 pool -> model for --model ("" = agy's default)
  case "$1" in
    gemini) pick AGY_MODEL_GEMINI "$(pick AGY_MODEL '')" ;;
    gemini2) pick AGY_MODEL_GEMINI2 "$(pick AGY_MODEL_GEMINI "$(pick AGY_MODEL '')")" ;;
    claude) pick AGY_MODEL_CLAUDE "claude-sonnet-5-5-medium" ;;
  esac
}
# agy_pool_gate <usage json> <pool>: "<until epoch or 0> <fraction left of the 5 h window> <fraction left of the weekly one>";
# "- - -" when the pool is not in the reading. Under AGY_MIN_5H_PCT / AGY_MIN_WEEKLY_PCT (the reserve for the IDE) until is the
# reset of that window (a 5 h window without a reset time: now + 5 h; a weekly one: now + 1 day), the later of the two.
agy_pool_gate() {
  local u="$1" re g5 gw a b rt5 rtw r5 rw until_ts=0 now_ts P m5 mw
  re="$(agy_pool_re "$2")"
  # Reserve per pool: AGY_MIN_5H_PCT_<POOL> / AGY_MIN_WEEKLY_PCT_<POOL> (e.g. _CLAUDE), else the shared AGY_MIN_5H_PCT / AGY_MIN_WEEKLY_PCT
  P="$(printf '%s' "$2" | tr '[:lower:]-' '[:upper:]_')"
  m5="$(pick "AGY_MIN_5H_PCT_${P}" "$(pick AGY_MIN_5H_PCT 10)")"; mw="$(pick "AGY_MIN_WEEKLY_PCT_${P}" "$(pick AGY_MIN_WEEKLY_PCT 10)")"
  [ -n "$(jq -r --arg re "$re" '[.command.data.groups[]? | select((.name // "") | test($re))] | length | select(. > 0)' <<<"$u" 2>/dev/null)" ] || { echo "- - -"; return; }
  g5="$(jq -r --arg re "$re" '[.command.data.groups[]? | select((.name // "") | test($re)) | .buckets[]? | select(.window == "5h")][0] | "\(.remaining_fraction // "") \(.reset_time // "")"' <<<"$u" 2>/dev/null)"
  gw="$(jq -r --arg re "$re" '[.command.data.groups[]? | select((.name // "") | test($re)) | .buckets[]? | select(.window == "weekly")][0] | "\(.remaining_fraction // "") \(.reset_time // "")"' <<<"$u" 2>/dev/null)"
  a="${g5%% *}"; b="${gw%% *}"
  rt5="${g5#* }"; [ "$rt5" = "$g5" ] && rt5=""
  rtw="${gw#* }"; [ "$rtw" = "$gw" ] && rtw=""
  now_ts="$(date +%s)"
  if [[ "$a" =~ ^[0-9]*\.?[0-9]+$ ]] && awk -v v="$a" -v m="$m5" 'BEGIN{exit !(v*100 < m)}'; then
    [ -n "$rt5" ] && r5="$(date -d "$rt5" +%s 2>/dev/null || echo 0)" || r5=0
    [ "$r5" -gt "$now_ts" ] || r5=$(( now_ts + 18000 ))
    [ "$r5" -gt "$until_ts" ] && until_ts="$r5"
  fi
  if [[ "$b" =~ ^[0-9]*\.?[0-9]+$ ]] && awk -v v="$b" -v m="$mw" 'BEGIN{exit !(v*100 < m)}'; then
    [ -n "$rtw" ] && rw="$(date -d "$rtw" +%s 2>/dev/null || echo 0)" || rw=0
    [ "$rw" -gt "$now_ts" ] || rw=$(( now_ts + 86400 ))
    [ "$rw" -gt "$until_ts" ] && until_ts="$rw"
  fi
  [[ "$a" =~ ^[0-9]*\.?[0-9]+$ ]] || a=1
  [[ "$b" =~ ^[0-9]*\.?[0-9]+$ ]] || b=1
  echo "$until_ts $a $b"
}
# agy_wide_slots <usage json> <5h fraction left> <weekly fraction left>: prints LLM_SLOTS_AGY_WIDE (rc 0) when OpenCode, Claude and claude-api
# are all used up (Leases) and the Gemini pool has at least AGY_WIDE_MIN_5H_PCT / AGY_WIDE_MIN_WEEKLY_PCT % left; rc 1 otherwise
# (no reading = no widening).
agy_wide_slots() {
  local w now_ts e bu
  w="$(pick LLM_SLOTS_AGY_WIDE 0)"; [ "$w" -gt "${LLM_SLOTS_AGY:-0}" ] 2>/dev/null || return 1
  [ -n "$1" ] && [[ "$2" =~ ^[0-9]*\.?[0-9]+$ ]] && [[ "$3" =~ ^[0-9]*\.?[0-9]+$ ]] || return 1
  awk -v a="$2" -v b="$3" -v m5="$(pick AGY_WIDE_MIN_5H_PCT 50)" -v mw="$(pick AGY_WIDE_MIN_WEEKLY_PCT 50)" 'BEGIN{exit !(a*100 >= m5 && b*100 >= mw)}' || return 1
  now_ts="$(date +%s)"
  for e in opencode claude claude-api; do
    bu="$(llm_block_until "$e")"
    [[ "$bu" =~ ^[0-9]+$ ]] && [ "$bu" -gt "$now_ts" ] || return 1
  done
  echo "$w"
}
# agy_earlier A B: the earlier of two reopening times (epoch); 0 or junk means "none known", so the other one wins (0 when neither is known)
agy_earlier() {
  local a="${1:-0}" b="${2:-0}"
  [[ "$a" =~ ^[0-9]+$ ]] || a=0; [[ "$b" =~ ^[0-9]+$ ]] || b=0
  if [ "$a" -eq 0 ]; then echo "$b"; elif [ "$b" -eq 0 ] || [ "$a" -le "$b" ]; then echo "$a"; else echo "$b"; fi
}
# agy_no_pool_block MIN_UNTIL: no agy pool can take the task (every pool below the reserve, used up, or its usage unreadable): close agy
# (Lease llm-block-agy, written by reconcile from the run note). MIN_UNTIL is the nearest reopening time READ from a pool (its Lease, or the
# usage reading): when it is known the block lasts exactly until then (at most AGY_NO_POOL_BLOCK_MAX_SECONDS, 12 h, so an unreadable pool is tried again and a
# bogus date cannot hold agy for long), so the queue does not try agy again while every pool is known to be closed (2026-12-26: a 6 h cap ended at 19:41Z, the
# Gemini pool reopens at 22:44Z, a burst of runs would have failed in between). Only when no time is known (0, past, junk) the block lasts
# AGY_NO_POOL_BLOCK_SECONDS (21600 = 6 h) and one run tests agy again after that. Without the block the router and the dispatcher kept choosing
# agy (its Leases had expired or the Claude pool is only read, never closed) and every review started on it ended rc75 within seconds
# (2026-12-26 09:01-09:46Z, 4 reviews).
# A pool that is not in the usage reading: Lease llm-block-agy-<pool> until now + AGY_POOL_UNREADABLE_SECONDS (6 h); prints that time
agy_pool_unreadable() { # pool now_ts
  local gu=$(( $2 + $(pick AGY_POOL_UNREADABLE_SECONDS 21600) ))
  agy_lease_set "$1" "$gu" "agy ${1} pool not in the usage reading"
  echo "$gu"
}
agy_no_pool_block() {
  local now until="${1:-0}"
  now="$(date +%s)"
  if [[ "$until" =~ ^[0-9]+$ ]] && [ "$until" -gt "$now" ]; then
    [ "$until" -le $(( now + ${AGY_NO_POOL_BLOCK_MAX_SECONDS:-43200} )) ] || until=$(( now + ${AGY_NO_POOL_BLOCK_MAX_SECONDS:-43200} ))
  else
    until=$(( now + ${AGY_NO_POOL_BLOCK_SECONDS:-21600} ))
  fi
  llm_block_set agy "$until" "agy: every pool is below the reserve, used up or unreadable"
  echo "$until"
}
run_agy() { # $1: note for the header
  local model raw err out agy_prompt agy_mark until_ts now_ts t s u ucache="${agy_usage_cache:-$HOME/.agy-usage.json}"
  local pool p bu gu g5f gwf min_until known_until tried="" tried_until=0 obs_min obs_skip=0 a1_ok=1 cur_acct=1 u2="" u2_read=0 u2rc=0 pu blind want
  until_ts="$(llm_block_until agy)"; now_ts="$(date +%s)"
  if [[ "$until_ts" =~ ^[0-9]+$ ]] && [ "$until_ts" -gt "$now_ts" ]; then
    echo "=== ${task}: Antigravity quota used up until $(date -u -d "@${until_ts}" '+%F %H:%M UTC'): not calling agy ===" | tee -a "$log"
    rc=75; transient=quota; retry_after=$(( until_ts - now_ts )); ran+=("agy (quota used up)")
    # Claude was refused its login (401), agy has no quota: the failure is the refused login, which no reset fixes
    agy_blocked_auth
    return
  fi
  # agy is a Go binary built for CPUs with PCLMULQDQ: without it it dies at once with SIGILL ("compiled with pclmul enabled, but this
  # feature is not available on this processor"). The Proxmox CPU types x86-64-v2/v3 (and QEMU "kvm64") hide the flag; `host` or a
  # named model such as Skylake-Server keep it. Not a quota or login fault: the task keeps the failure that sent it here.
  if ! grep -qw pclmulqdq /proc/cpuinfo 2>/dev/null; then
    echo "=== ${task}: this node's CPU has no pclmulqdq (VM CPU type x86-64-v2/v3): agy cannot run here, not calling it ===" | tee -a "$log"
    ran+=("agy (node CPU without pclmulqdq)"); [ "$engine" != agy ] || rc=2
    return
  fi
  mkdir -p "$HOME"
  scrub_engine_home
  if ! agy_login 1 "$HOME" && agy_has2 && [ -n "${AGY_AUTH_2:-}" ]; then
    # the second account can still take the task: only the units of the first one are skipped
    echo "=== ${task}: no usable agy login (secret antigravity-auth): only the second agy account is tried ===" | tee -a "$log"
    a1_ok=0
  elif [ "$a1_ok" = 1 ] && ! agy_login 1 "$HOME"; then
    echo "=== ${task}: no usable agy login (secret antigravity-auth): not calling agy ===" | tee -a "$log"
    # A missing or broken login is the same for every task: close agy for a quarter of an hour, so the router (the review routing
    # reads only the Leases) stops choosing it, instead of losing one review after another (a review has no fallback)
    llm_block_set agy $(( $(date +%s) + ${AGY_NO_LOGIN_BLOCK_SECONDS:-900} )) "no usable agy login"
    rc=2; ran+=("agy (no login)"); return
  fi
  # Usage read: `agy -p /usage --output-format json` is the official, token-free (0 model turns) read of the plan's windows
  # (there is no public quota API, and reading the OAuth token ourselves is forbidden by the terms). The two pools are independent:
  # the first pool of AGY_POOLS that is not closed (Lease llm-block-agy-<pool>) and has more than the reserve left (AGY_MIN_5H_PCT /
  # AGY_MIN_WEEKLY_PCT; the weekly limit is shared with Kamil's IDE) takes the task, with that pool's model. A failed or empty read
  # does not block: the Gemini pool still runs (the quota messages below block it); the Claude pool only runs on a positive reading.
  if [ "$a1_ok" = 0 ]; then
    u=""
  elif [ -f "$ucache" ]; then
    u="$(cat "$ucache")"; rm -f "$ucache"
  else
    u="$(AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 40 agy -p /usage --output-format json --print-timeout 20s 2>/dev/null)" || u=""
  fi
  [ -n "$(jq -r '.command.data.groups // empty' <<<"$u" 2>/dev/null)" ] || u=""
  obs_min="$(pick AGY_OBSERVE_MIN_5H_PCT 25)"
  while :; do
    pool=""; min_until=0; now_ts="$(date +%s)"
    for p in $(pick AGY_POOLS "gemini claude"); do
      case " $tried " in *" $p "*) continue ;; esac
      bu="$(llm_block_until "$(agy_unit_lease "$p")")"
      if [[ "$bu" =~ ^[0-9]+$ ]] && [ "$bu" -gt "$now_ts" ]; then
        { [ "$min_until" -eq 0 ] || [ "$bu" -lt "$min_until" ]; } && min_until="$bu"
        continue
      fi
      # Account of this unit: the first one's login and reading are read above; the second one's login must exist, its reading is read once here
      blind=0; case "$p" in gemini|gemini2) blind=1 ;; esac
      if [ "$(agy_unit_account "$p")" = 2 ]; then
        if [ -z "${AGY_AUTH_2:-}" ]; then
          gu=$(( now_ts + ${AGY_NO_LOGIN_BLOCK_SECONDS:-900} ))
          agy_lease_set "$p" "$gu" "no agy login for the second account (secret antigravity-auth-2)"
          echo "=== ${task}: agy ${p}: no login in the secret antigravity-auth-2: not used until $(date -u -d "@${gu}" '+%F %H:%M UTC') ===" | tee -a "$log"
          { [ "$min_until" -eq 0 ] || [ "$gu" -lt "$min_until" ]; } && min_until="$gu"
          continue
        fi
        if [ "$u2_read" = 0 ]; then
          u2rc=0; u2="$(agy_read_usage 2)" || u2rc=$?; u2_read=1
          [ -n "$(jq -r '.command.data.groups // empty' <<<"$u2" 2>/dev/null)" ] || u2=""
        fi
        if [ "$u2rc" = 3 ]; then # unusable login archive: closed before a slot is taken
          gu=$(( now_ts + ${AGY_NO_LOGIN_BLOCK_SECONDS:-900} ))
          agy_lease_set "$p" "$gu" "no usable agy login (account 2)"
          echo "=== ${task}: agy ${p}: the login in antigravity-auth-2 is unusable: not used until $(date -u -d "@${gu}" '+%F %H:%M UTC') ===" | tee -a "$log"
          { [ "$min_until" -eq 0 ] || [ "$gu" -lt "$min_until" ]; } && min_until="$gu"
          continue
        fi
        pu="$u2"
      else
        [ "$a1_ok" = 1 ] || continue
        pu="$u"
      fi
      if [ -n "$pu" ]; then
        read -r gu g5f gwf <<<"$(agy_pool_gate "$pu" "$p")"
        if [ "$gu" = "-" ]; then
          if [ "$blind" = 0 ]; then
            # A pool that is not in the usage reading is neither used nor known open: its own state "unreadable, try again at T" (Lease llm-block-agy-<pool>) makes
            # the dispatcher and the resume see agy closed with this agent (2026-12-27: the Claude pool was skipped here with no Lease, so agy counted as open
            # for the dispatcher, whose runs ended rc75; at T the half-open state lets ONE run test the pool, not the whole queue)
            gu="$(agy_pool_unreadable "$p" "$now_ts")"
            echo "=== ${task}: Antigravity ${p} pool is not in the usage reading: not used until $(date -u -d "@${gu}" '+%F %H:%M UTC') ===" | tee -a "$log"
            { [ "$min_until" -eq 0 ] || [ "$gu" -lt "$min_until" ]; } && min_until="$gu"
          fi
          [ "$blind" = 1 ] || continue
        else
          echo "=== ${task}: agy ${p} usage left: 5h ${g5f}, weekly ${gwf} (fractions) ===" | tee -a "$log"
          if [ "$gu" -gt "$now_ts" ]; then
            agy_lease_set "$p" "$gu" "agy ${p} usage below the reserve"
            echo "=== ${task}: Antigravity ${p} pool below the reserve: no task calls it until $(date -u -d "@${gu}" '+%F %H:%M UTC') ===" | tee -a "$log"
            { [ "$min_until" -eq 0 ] || [ "$gu" -lt "$min_until" ]; } && min_until="$gu"
            continue
          fi
          if [ "${REVIEW_MODE:-}" = observe ] && awk -v v="$g5f" -v m="$obs_min" 'BEGIN{exit !(v*100 < m)}'; then
            echo "=== ${task}: Antigravity ${p} 5h usage below the observe reserve (${obs_min}%): skipping observe run on it ===" | tee -a "$log"
            obs_skip=1
            { [ "$min_until" -eq 0 ] || [ $(( now_ts + 18000 )) -lt "$min_until" ]; } && min_until=$(( now_ts + 18000 ))
            continue
          fi
        fi
      elif [ "$blind" = 0 ]; then
        continue
      fi
      pool="$p"; break
    done
    if [ -z "$pool" ]; then
      # A pool that ran out during this very call is skipped above (tried) and its reopening time was left out of min_until: add it back,
      # or the block for agy would outlast the nearest pool (CodeRabbit, asf#868)
      [ "$tried_until" -le "$now_ts" ] || min_until="$(agy_earlier "$min_until" "$tried_until")"
      known_until="$min_until"
      [ "$min_until" -gt "$now_ts" ] || min_until=$(( now_ts + ${LLM_QUOTA_PROBE_SECONDS:-3600} ))
      [ -z "$tried" ] || echo "=== ${task}: agy: no pool left after ${tried# } ===" | tee -a "$log"
      echo "=== ${task}: Antigravity: every pool is below the reserve or used up until $(date -u -d "@${min_until}" '+%F %H:%M UTC'): not calling agy ===" | tee -a "$log"
      # Not when an observe run was only kept out by its stricter reserve (AGY_OBSERVE_MIN_5H_PCT): ordinary tasks may still use that pool
      [ "$obs_skip" = 1 ] || agy_no_pool_block "$known_until" > /dev/null
      rc=75; transient=quota; retry_after=$(( min_until - now_ts )); ran+=("agy (usage below the reserve)"); agy_blocked_auth
      return
    fi
    model="$(agy_pool_model "$pool")"
  # Own queue (and slot count) per pool: the Claude pool of agy has a small weekly quota (LLM_SLOTS_AGY_CLAUDE)
  case "$pool" in gemini) slot_engine=agy ;; gemini2) slot_engine=agy2 ;; *) slot_engine="agy-${pool}" ;; esac
  local base_slots="${LLM_SLOTS_AGY:-}" wide
  if [ "$pool" = gemini ] && wide="$(agy_wide_slots "$u" "$g5f" "$gwf")"; then
    LLM_SLOTS_AGY="$wide"; echo "=== ${task}: OpenCode and Claude are used up, agy Gemini pool has room: up to ${wide} agy slots (base ${base_slots:-0}) ===" | tee -a "$log"
  fi
  llm_slot_acquire "$slot_engine" "$log"
  LLM_SLOTS_AGY="$base_slots"
  if out_of_time; then llm_slot_release; return; fi
  # The login of the account that takes the task goes into HOME (the first one was unpacked above)
  want="$(agy_unit_account "$pool")"
  if [ "$want" != "$cur_acct" ]; then
    if agy_login "$want" "$HOME"; then cur_acct="$want"
    else
      llm_slot_release
      echo "=== ${task}: no usable login for agy ${pool} (account ${want}): trying the next unit ===" | tee -a "$log"
      gu=$(( $(date +%s) + ${AGY_NO_LOGIN_BLOCK_SECONDS:-900} ))
      agy_lease_set "$pool" "$gu" "no usable agy login (account ${want})"
      tried="${tried} ${pool}"; tried_until="$(agy_earlier "$tried_until" "$gu")"; continue
    fi
  fi
  echo "=== ${task}: agy ${pool} ${model:-default}${bug:+ (bug)}${1:+ $1} ===" | tee -a "$log"
  run_note activity "" "engine-${t_note}" "agy ${pool} ${model:-default}${1:+ $1}" "calls-${t_note}" "$calls"
  out="$(mktemp)"; raw="$(mktemp)"; err="$(mktemp)"; agy_prompt="$(mktemp)"
  agy_mark="$(mktemp)"
  if [ -n "${base_prompt+x}" ] && declare -F agent_policy_prompt >/dev/null; then
    printf '%s%s' "$base_prompt" "$(agent_policy_prompt "$task" agy)" > "$agy_prompt"
  else
    cp "$prompt_file" "$agy_prompt"
  fi
  # agy has no skill tool: the review skill the prompt tells the engine to load goes into agy's own prompt copy
  if [ "$task" = REVIEW ] && [ -s "$HOME/.claude/skills/code-review/SKILL.md" ] && ! grep -q '^## Review skill (inlined)' "$agy_prompt" 2>/dev/null; then
    { printf '\n\n## Review skill (inlined)\n\n'; cat "$HOME/.claude/skills/code-review/SKILL.md"; } >> "$agy_prompt"
  fi
  engine_cleanup
  stall_guard_start
  # agy-settings.json: tools run without prompts, except commit, push, gh and the web (like the other engines)
  # The prompt goes in a file, not in argv: agy has no stdin prompt and a CLAUDE.md/AGENTS.md + plan prompt can pass the 128 KB
  # per-argument limit (E2BIG). A short instruction names the file $agy_prompt (checked on agy 1.5.25). Same lifecycle as
  # Claude Code: own session, swept before and after, so no background process outlives the call.
  "${engine_session[@]}" \
    env AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true AGY_CLI_DISABLE_AUTO_UPDATE=true timeout "$(run_seconds)" agy -p "Your complete task is in the file ${agy_prompt}. Read the whole file first, then do exactly what it says." ${model:+--model "$model"} \
    --mode auto --settings /config/agy-settings.json --output-format json > "$raw" 2> "$err" &
  wait $!; rc=$?
  stall_guard_stop
  engine_cleanup
  debug_save_agy "$agy_mark" "$agy_prompt" "$raw" "$err"; rm -f "$agy_mark"
  {
    jq -r '.response // empty' "$raw" 2>/dev/null
    jq -r '"agy: status \(.status // "?"), \(.num_turns // "?") turns, \(.duration_seconds // "?") s, usage \(.usage // {} | tostring)\(if .error then ", error: " + (.error | tostring) else "" end)"' "$raw" 2>/dev/null
    tail -n 20 "$err"
  } 2>&1 | tee -a "$log" "$out"
  [ "$rc" -eq 0 ] && [ "$(jq -r '.status // "SUCCESS"' "$raw" 2>/dev/null)" != SUCCESS ] && rc=1
  usage_add "$(jq -r '.usage.input_tokens // .usage.inputTokens // 0' "$raw" 2>/dev/null || echo 0)" \
    "$(jq -r '.usage.output_tokens // .usage.outputTokens // 0' "$raw" 2>/dev/null || echo 0)" 0 0 0 0
  classify_failure "$out"
  # Only the error channels (stderr, JSON .error), not the answer: an answer that quotes "quota exceeded" must not block agy
  t="$({ cat "$err"; jq -r '.error // empty | tostring' "$raw"; } 2>/dev/null | grep -oiE "[^\"]{0,120}(${agy_quota_re})[^\"]{0,120}" | tail -n 1)"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ -n "$t" ]; then
    transient=quota
    s="$(grep -oiE '(until|resets? at) [^.;)"]+' <<<"$t" | head -n 1 | sed -E 's/^(until|resets? at) //I')"
    if [ -n "$s" ] && s="$(date -d "$s" +%s 2>/dev/null)" && [ "$s" -gt "$(date +%s)" ]; then until_ts="$s"
    else until_ts=$(( $(date +%s) + ${LLM_QUOTA_PROBE_SECONDS:-3600} )); fi
    retry_after=$(( until_ts - $(date +%s) ))
    agy_lease_set "$pool" "$until_ts" "quota used up (${pool} pool)"
    echo "Antigravity ${pool} pool quota used up (${t:0:200}): no task calls it until $(date -u -d "@${until_ts}" '+%F %H:%M UTC')" | tee -a "$log"
  fi
  llm_slot_release
  used="agy${model:+ ${model}}"; ran+=("$used")
  rm -f "$out" "$raw" "$err" "$agy_prompt"
  # One pool used up: the other pool of agy (Claude <-> Gemini) takes the task before the caller falls back to another engine
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$transient" = quota ] && [ -n "$t" ]; then
    tried="${tried} ${pool}"; tried_until="$(agy_earlier "$tried_until" "$until_ts")"; transient=""; retry_after=0; rc=0
    echo "=== ${task}: agy ${pool} pool used up: trying the other pool ===" | tee -a "$log"
    continue
  fi
  break
  done
}
# Router (Kamil 2026-12-07: mix the engines' limits by what is left). For a task without a label, a fixed engine or a
# factory.yaml engine, every engine that has credentials and is not blocked gets a score
#   remaining x speed x (ROUTER_HOME_BONUS if it is the engine routing.env names)
# and the best one runs the task (the fallbacks below stay). remaining: OpenCode = 1 - the largest window percent of its
# usage endpoint, agy = the smaller remaining share of `agy -p /usage` (Gemini 5 h / week; 0 under the reserve), both counted as full
# while at least half is left (remaining / 0.5, at most 1), Claude = 0 above the
# hard threshold (llm-block-claude), ROUTER_CLAUDE_SOFT (0.4) above the mix threshold (llm-block-claude-soft), else 1. speed:
# for the tasks on the critical path (ROUTER_CRITICAL) ROUTER_SPEED_<ENGINE>, otherwise 1 (a slower engine costs nothing in
# triage, requirements, the reviews). Decision and reason go to the log and the run log (route).
route_reason=""
router_remaining() { # $1 engine -> fraction 0..1 (0 = unusable), "-" = no credentials
  local e="$1" u r a b agy_home
  case "$e" in
    claude)
      [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || { echo "-"; return; }
      if [ "$(llm_block_until claude)" -gt "$(date +%s)" ]; then echo 0
      elif [ "$(llm_block_until claude-soft)" -gt "$(date +%s)" ]; then echo "$(pick ROUTER_CLAUDE_SOFT 0.4)"; else echo 1; fi ;;
    claude-api)
      claude_api_ready || { echo "-"; return; }
      claude_api_task_ok || { echo "-"; return; }
      if [ "$(llm_block_until claude-api)" -gt "$(date +%s)" ]; then echo 0; else echo 1; fi ;;
    opencode)
      [ -n "${OPENCODE_API_KEY:-}" ] || { echo "-"; return; }
      if [ "$(llm_block_until opencode)" -gt "$(date +%s)" ]; then echo 0; return; fi
      u="$(curl -q -sf --max-time 8 -H "Authorization: Bearer ${OPENCODE_API_KEY}" "${OPENCODE_USAGE_URL:-https://opencode.ai/zen/go/v1/usage}" 2>/dev/null)" || { echo 1; return; }
      r="$(jq -r '[.usage[]? | select(.status != "ok") | 1] | length' <<<"$u" 2>/dev/null)"
      if [ "${r:-0}" -gt 0 ] 2>/dev/null; then echo 0; return; fi
      jq -r '[.usage[]? | (.percent // 0)] | (if length == 0 then 1 else (1 - (max / 100)) end) | (. / 0.5) | if . < 0 then 0 elif . > 1 then 1 else . end' <<<"$u" 2>/dev/null || echo 1 ;;
    agy)
      local ucache="${agy_usage_cache:-$HOME/.agy-usage.json}" pp gu g5f gwf now_ts best=0 x a1ok=1 has2=0 u2r u2rc u2chk empty_json='{}'
      agy_has2 && [ -n "${AGY_AUTH_2:-}" ] && has2=1
      [ -n "${AGY_AUTH:-}" ] || [ "$has2" = 1 ] || { echo "-"; return; }
      if [ "$(llm_block_until agy)" -gt "$(date +%s)" ]; then echo 0; return; fi
      grep -qw pclmulqdq /proc/cpuinfo 2>/dev/null || { echo 0; return; }
      rm -f "$ucache"
      # First account: its login and reading (the second one is read per unit below); with the second account configured a broken first
      # account only drops its own units
      agy_home="$(mktemp -d)" || { echo 0; return; }
      chmod 700 "$agy_home" || { rm -rf "$agy_home"; echo 0; return; }
      if [ -z "${AGY_AUTH:-}" ] || ! agy_login 1 "$agy_home"; then
        rm -rf "$agy_home"; [ "$has2" = 1 ] || { echo 0; return; }
        a1ok=0; u=""
      else
        u="$(HOME="$agy_home" AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 40 agy -p /usage --output-format json --print-timeout 20s 2>/dev/null)" || { rm -rf "$agy_home"; [ "$has2" = 1 ] || { echo 1; return; }; a1ok=0; u=""; }
        rm -rf "$agy_home"
        [ "$a1ok" = 0 ] || printf '%s' "$u" > "$ucache"
      fi
      now_ts="$(date +%s)"
      # The two pools of agy (Gemini, Claude and GPT) are independent: agy is as usable as its best pool that is not closed
      for pp in $(pick AGY_POOLS "gemini claude"); do
        [ "$(llm_block_until "$(agy_unit_lease "$pp")")" -gt "$now_ts" ] && continue
        if [ "$pp" = gemini2 ]; then
          [ -n "${AGY_AUTH_2:-}" ] || continue
          if [ -z "${u2chk:-}" ]; then
            u2rc=0; u2r="$(agy_read_usage 2)" || u2rc=$?; u2chk=1
            [ -n "$(jq -r '.command.data.groups // empty' <<<"$u2r" 2>/dev/null)" ] || u2r=""
          fi
          [ "${u2rc:-0}" -ne 3 ] || continue
          read -r gu g5f gwf <<<"$(agy_pool_gate "${u2r:-$empty_json}" "$pp")"
        elif [ "$a1ok" = 0 ]; then continue
        else read -r gu g5f gwf <<<"$(agy_pool_gate "$u" "$pp")"
        fi
        if [ "$gu" = "-" ]; then
          { [ "$pp" = gemini ] || [ "$pp" = gemini2 ]; } || continue
          g5f=1; gwf=1; gu=0
        fi
        if [ "$gu" -gt "$now_ts" ]; then
          declare -F llm_block_set >/dev/null && agy_lease_set "$pp" "$gu" "agy ${pp} usage below the reserve" >/dev/null
          continue
        fi
        x="$(awk -v a="$g5f" -v b="$gwf" 'BEGIN{ x = (a < b ? a : b) / 0.5; print (x > 1 ? 1 : x) }')"
        best="$(awk -v x="$x" -v y="$best" 'BEGIN{print (x > y ? x : y)}')"
      done
      echo "$best" ;;
  esac
}
router_pick() {
  local e rem speed bonus score best="" bestscore=-1 crit=0 parts="" ce he
  ce="$(pick ROUTER_CLAUDE_ENGINE claude)"
  he="$engine"
  [ -z "${label:-}" ] && [ -z "${AGENT_ENGINE_FIXED:-}" ] && [ "$he" = claude ] && [ "$ce" = claude-api ] && he="claude-api"
  [[ " $(pick ROUTER_CRITICAL 'PLAN IMPLEMENT FIX CI_FIX') " == *" ${task} "* ]] && crit=1
  # ties go to the engine listed first: on the critical path Claude before agy, elsewhere agy before Claude (spare Claude)
  for e in $([ "$crit" = 1 ] && echo "opencode ${ce} agy" || echo "opencode agy ${ce}"); do
    speed=1; [ "$crit" = 1 ] && speed="$(pick "ROUTER_SPEED_$(printf '%s' "$e" | tr '[:lower:]-' '[:upper:]_')" 1)"
    bonus=1; [ "$e" = "$he" ] && bonus="$(pick ROUTER_HOME_BONUS 1.1)"
    # agy's reading costs a call (`/usage`, a login unpack): not made when even a full remaining share cannot beat the best so far
    if [ "$e" = agy ] && ! awk -v s="$speed" -v b="$bonus" -v y="$bestscore" 'BEGIN{exit !(s*b > y)}'; then continue; fi
    rem="$(router_remaining "$e")"; [ "$rem" != "-" ] || continue
    score="$(awk -v r="$rem" -v s="$speed" -v b="$bonus" 'BEGIN{printf "%.3f", r*s*b}')"
    parts="${parts:+${parts} }${e}=${score}(left $(awk -v r="$rem" 'BEGIN{printf "%d", r*100}')%)"
    if awk -v x="$score" -v y="$bestscore" 'BEGIN{exit !(x > y)}'; then best="$e"; bestscore="$score"; fi
  done
  [ -n "$best" ] && awk -v x="$bestscore" 'BEGIN{exit !(x > 0)}' || return 1
  route_reason="${best} ($( [ "$crit" = 1 ] && echo critical || echo not-critical ); ${parts})"
  engine_routed="$best"
}
if [ "$(pick ROUTER off)" = on ] && [ -z "${label:-}" ] && [ -z "$nofb" ] && [ -z "${AGENT_ENGINE_FIXED:-}" ] && [ -z "${fc_engine:-}" ]; then
  engine_routed=""
  if router_pick; then
    [ "$engine_routed" = "$engine" ] || echo "Router: ${task} ${engine} -> ${engine_routed}" | tee -a "$log"
    echo "Router: ${route_reason}" | tee -a "$log"
    engine="$engine_routed"
  else echo "Router: no engine scored above 0, routing.env's ${engine} stays" | tee -a "$log"; fi
fi
if [ -z "${label:-}" ] && [ -z "${AGENT_ENGINE_FIXED:-}" ] && [ "$engine" = claude ] && [ "$(pick ROUTER_CLAUDE_ENGINE claude)" = claude-api ] && claude_api_open; then
  engine="claude-api"
fi
case "$engine" in
  agy)
    run_agy ""
    # agy chosen by routing.env (not by a label): when it cannot take the task (used-up quota or usage below the reserve,
    # no login, a CPU without pclmulqdq) Claude Code takes it, or OpenCode without its token. A label means "agy only".
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ -z "$nofb" ] && [ -z "${label:-}" ] && { [ "$transient" = quota ] || [ "$rc" -eq 75 ] || [ "$rc" -eq 2 ]; }; then
      fallback="agy could not take it (rc ${rc})"
      if [ "$(pick ROUTER_CLAUDE_ENGINE claude)" = claude-api ] && claude_api_open; then
        echo "agy could not take ${task}: falling back to claude-api" | tee -a "$log"
        transient=""; run_claude "(fallback from agy)" api
        if [ -n "$claude_limited" ]; then
          echo "claude-api hit a usage/rate limit or was refused (${claude_limited}): falling back to OpenCode" | tee -a "$log"
          fallback="${fallback}; claude-api limit or refused (${claude_limited})"
          claude_limited=""; effort_arm=""
          run_opencode "(fallback from ${used}: usage limit or refused)"
        fi
      elif [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
        echo "agy could not take ${task}: falling back to Claude Code" | tee -a "$log"
        transient=""; run_claude "(fallback from agy)"
        if [ -n "$claude_limited" ]; then
          echo "Claude Code hit a usage/rate limit or was refused (${claude_limited}): falling back to OpenCode" | tee -a "$log"
          fallback="${fallback}; claude limit or refused (${claude_limited})"
          claude_limited=""; effort_arm=""
          run_opencode "(fallback from ${used}: usage limit or refused)"
        fi
      else
        echo "agy could not take ${task}: falling back to OpenCode" | tee -a "$log"
        transient=""; run_opencode "(fallback from agy)"
      fi
    fi ;;
  opencode-free)
    oc_key=opencode-free; run_opencode ""; oc_key=""
    free_slow=""; [ "$rc" = 124 ] && [ "$transient" = slow ] && { free_slow=1; free_ran_n="${#ran[@]}"; }
    # Refused ("Free usage limit reached"), rate limited, hung or failed: OpenCode Go takes the task first when its limit is not used up
    # (2026-12-19 22:30Z: free refused, Claude and agy blocked, Go free but skipped: 9 issue runs failed as quota), then Claude Haiku.
    if [ -z "$nofb" ] && [ -n "${OPENCODE_API_KEY:-}" ] && [ "$(llm_block_until opencode)" -le "$(date +%s)" ] \
      && { [ -n "$transient" ] || { [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; }; }; then
      echo "The free model could not do ${task} (rc ${rc}${transient:+, ${transient}}): falling back to OpenCode Go" | tee -a "$log"
      fallback="opencode-free ${transient:-rc ${rc}}"; transient=""; retry_after=0; go_tried=1
      run_opencode "(fallback from opencode-free)"
    fi
    # Still failed (or Go is used up): Claude Haiku does the task. Not on a timeout.
    if [ -z "$nofb" ] && { [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || claude_api_open; } && { [ -n "$transient" ] || { [ "$rc" -ne 0 ] && { [ "$rc" -ne 124 ] || [ -n "${go_tried:-}" ]; }; }; }; then
      echo "The free model could not do ${task} (rc ${rc}${transient:+, ${transient}}): falling back to Claude Code" | tee -a "$log"
      fallback="opencode-free ${transient:-rc ${rc}}"; transient=""; retry_after=0
      fc_model_claude="$(pick OPENCODE_FREE_FALLBACK_MODEL haiku)"
      if [ "$(pick ROUTER_CLAUDE_ENGINE claude)" = claude-api ] && claude_api_open; then
        run_claude "(fallback from opencode-free)" api
      elif [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
        run_claude "(fallback from opencode-free)"
        if [ -n "$claude_limited" ] && claude_api_open && [ "$(pick CLAUDE_API_FALLBACK on)" = on ]; then
          echo "Claude Code hit a usage/rate limit or was refused (${claude_limited}): falling back to claude-api" | tee -a "$log"
          fallback="${fallback}; claude limit or refused (${claude_limited})"
          claude_limited=""; effort_arm=""
          run_claude "(fallback from claude)" api
        fi
      else
        run_claude "(fallback from opencode-free)" api
      fi
    fi ;;
  opencode)
    run_opencode ""
    # OpenCode's usage limit is used up (now or by an earlier task): Claude Code takes the task (its slots apply)
    if [ -z "$nofb" ] && [ "$transient" = quota ] && [ "$(pick LLM_QUOTA_FALLBACK claude)" = claude-api ] && claude_api_open; then
      echo "OpenCode usage limit used up: falling back to claude-api" | tee -a "$log"
      fallback="opencode usage limit used up"
      run_claude "(fallback from opencode: usage limit used up)" api
    elif [ -z "$nofb" ] && [ "$transient" = quota ] && [ "$(pick LLM_QUOTA_FALLBACK claude)" = claude ]; then
      if [ "$(pick ROUTER_CLAUDE_ENGINE claude)" = claude-api ] && claude_api_open; then
        echo "OpenCode usage limit used up: falling back to claude-api" | tee -a "$log"
        fallback="opencode usage limit used up"
        run_claude "(fallback from opencode: usage limit used up)" api
      elif [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
        echo "OpenCode usage limit used up: falling back to Claude Code" | tee -a "$log"
        fallback="opencode usage limit used up"
        run_claude "(fallback from opencode: usage limit used up)"
        if [ -n "$claude_limited" ] && claude_api_open && [ "$(pick CLAUDE_API_FALLBACK on)" = on ]; then
          echo "Claude Code hit a usage/rate limit or was refused (${claude_limited}): falling back to claude-api" | tee -a "$log"
          fallback="${fallback}; claude limit or refused (${claude_limited})"
          claude_limited=""; effort_arm=""
          run_claude "(fallback from claude)" api
        fi
      elif claude_api_open; then
        echo "OpenCode usage limit used up: falling back to claude-api" | tee -a "$log"
        fallback="opencode usage limit used up"
        run_claude "(fallback from opencode: usage limit used up)" api
      fi
    fi ;;
  claude)
    if [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -n "$nofb" ]; then
      echo "No CLAUDE_CODE_OAUTH_TOKEN (secret claude-code-oauth) and no fallback for this task: failing" | tee -a "$log"; rc=2
    elif [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then
      if claude_api_open && [ "$(pick CLAUDE_API_FALLBACK on)" = on ]; then
        echo "No CLAUDE_CODE_OAUTH_TOKEN (secret claude-code-oauth): falling back to claude-api" | tee -a "$log"
        fallback="no token"
        run_claude "(fallback from claude: no token)" api
        if [ -n "$claude_limited" ]; then
          echo "claude-api hit a usage/rate limit or was refused (${claude_limited}): falling back to OpenCode" | tee -a "$log"
          fallback="${fallback}; claude-api limit or refused (${claude_limited})"
          claude_limited=""; effort_arm=""
          run_opencode "(fallback from ${used}: usage limit or refused)"
        fi
      else
        echo "No CLAUDE_CODE_OAUTH_TOKEN (secret claude-code-oauth): falling back to OpenCode" | tee -a "$log"
        fallback="no token"
        run_opencode "(fallback from claude: no token)"
      fi
    else
      run_claude ""
      # Usage / rate limit of the subscription, overloaded API, refused token: try claude-api (WIF) first if configured, then OpenCode.
      if [ -n "$claude_limited" ] && [ -n "$nofb" ]; then
        echo "Claude Code hit a usage/rate limit or was refused (${claude_limited}) and no fallback for this task: failing" | tee -a "$log"
        [ "$rc" -ne 0 ] || rc=1
      elif [ -n "$claude_limited" ]; then
        fallback="limit or refused (${claude_limited})"
        claude_limited=""; effort_arm=""
        if claude_api_open && [ "$(pick CLAUDE_API_FALLBACK on)" = on ]; then
          echo "Claude Code hit a usage/rate limit or was refused (${fallback}): falling back to claude-api" | tee -a "$log"
          run_claude "(fallback from ${used}: ${fallback})" api
          if [ -n "$claude_limited" ]; then
            echo "claude-api hit a usage/rate limit or was refused (${claude_limited}): falling back to OpenCode" | tee -a "$log"
            fallback="${fallback}; claude-api limit or refused (${claude_limited})"
            claude_limited=""; effort_arm=""
            run_opencode "(fallback from ${used}: usage limit or refused)"
          fi
        else
          echo "Claude Code hit a usage/rate limit or was refused (${fallback}): falling back to OpenCode" | tee -a "$log"
          run_opencode "(fallback from ${used}: usage limit or refused)"
        fi
      fi
    fi ;;
  claude-api)
    if ! claude_api_ready && [ -n "$nofb" ]; then
      echo "No claude-api WIF credentials (secret claude-api-wif) and no fallback for this task: failing" | tee -a "$log"; rc=2
    elif ! claude_api_ready; then
      echo "No claude-api WIF credentials (secret claude-api-wif): falling back to OpenCode" | tee -a "$log"
      fallback="no claude-api credentials"
      run_opencode "(fallback from claude-api: no credentials)"
    else
      run_claude "" api
      if [ -n "$claude_limited" ] && [ -n "$nofb" ]; then
        echo "claude-api hit a usage/rate limit or was refused (${claude_limited}) and no fallback for this task: failing" | tee -a "$log"
        [ "$rc" -ne 0 ] || rc=1
      elif [ -n "$claude_limited" ]; then
        echo "claude-api hit a usage/rate limit or was refused (${claude_limited}): falling back to OpenCode" | tee -a "$log"
        fallback="limit or refused (${claude_limited})"
        claude_limited=""; effort_arm=""
        run_opencode "(fallback from ${used}: usage limit or refused)"
      fi
    fi ;;
  *)
    echo "Unknown engine '${engine}' for task ${task} (routing.env)" | tee -a "$log"; rc=2 ;;
esac
# Last resort: OpenCode and Claude Code could not take the task (used-up quota, usage limit, refused or missing
# credentials, as the fallbacks above): agy tries it. Not with AGENT_NO_FALLBACK (nofb): a fixed engine, e.g. an independent
# review, must fail instead of running on another one.
if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "${LLM_LAST_RESORT:-}" = agy ] && [ "$engine" != agy ] && [ -z "$nofb" ] && { [ -n "${AGY_AUTH:-}" ] || [ -n "${AGY_AUTH_2:-}" ]; } \
   && { [ "$transient" = quota ] || [ -n "${claude_limited:-}" ] || [ "$rc" -eq 75 ]; }; then
  echo "OpenCode and Claude Code could not take ${task}: last resort agy" | tee -a "$log"
  fallback="${fallback:+${fallback}; }last resort agy"
  effort_arm=""
  run_agy "(last resort)"
fi
# The free model timed out and every other engine was only skipped (used up): `slow`, not `quota` (free_slow_class)
if [ -n "${free_slow:-}" ] && [ "$transient" = quota ] && [ "$rc" -ne 0 ] && free_slow_class "${ran[@]:${free_ran_n:-${#ran[@]}}}"; then
  echo "The free model timed out (slow) and no other engine could take ${task}: a short wait, not the reset of another engine" | tee -a "$log"
  transient=slow; retry_after=0; rc=75
fi
# No fallback and the quota is used up: the task fails even when the engine exited with 0 after a short quota message
if [ -n "$nofb" ] && [ "$transient" = quota ] && [ "$rc" -eq 0 ]; then rc=75; fi
# A used-up limit (the engine's or its provider's) ends the task with 75 whatever the engine's own code was (Claude Code exits 1):
# the callers fail the step on it, the run is parked and resumed after the reset (run-resume.sh) and never ends as a success.
# A time limit (124), a stall and a rate-limit keep their codes.
# (only the quota class: rate-limit is matched loosely in the output and keeps the engine's code, which the callers fail on too)
if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$transient" = quota ]; then rc=75; fi
# The engine that actually ran (after a fallback too), not the one routing chose
[ "$rc" -eq 0 ] || echo "${used:-$engine} exited with ${rc} (timeout or error)" | tee -a "$log"
# 126/127: the engine did not start at all (not executable, not found, an argument over the kernel limit). The callers fail
# the step on these codes instead of going on as if the agent had made no change; report-failure quotes this file.
if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; then
  start_err="$(tail -n 3 "$log" 2>/dev/null | grep -v ' exited with ' | tail -n 2 | cut -c1-300)"
  echo "The engine of task ${task} did not start (exit ${rc}): ${start_err:-no message}" | tee -a "$log"
  [ ! -d /workspace/out ] || printf '%s (exit %s): %s\n' "$(printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-')" "$rc" "${start_err:-no message}" >> /workspace/out/engine-start-failed.txt
fi
[ -z "$transient" ] || echo "Transient failure (${transient}): the run may be resumed automatically" | tee -a "$log"
if [ "$rc" -eq 124 ]; then run_note activity "${t_note}: hit its time limit, the step goes on with what it has"
elif [ "$rc" -ne 0 ]; then run_note activity "${t_note}: engine exited with ${rc}"
else run_note activity ""; fi
# Engine that actually ran each task (after a fallback too), for the pull request description
if [ -n "${used:-}" ] && [ -d /workspace/out ]; then
  printf '%s %s\n' "$(printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-')" "$used" >> /workspace/out/engines.txt 2>/dev/null || true
fi
# One line per agent task for the run log (task record-run hands it to run-pruner, which keeps it in the R2 bucket):
# task, engine chosen by routing/labels, engines that actually ran (a fallback adds one), why it fell back, exit code,
# wall time in seconds (queue for an LLM slot included).
tools_json="$(tool_summary)"
# Status comment: how the task found the code (tool calls, lsp calls, bash calls that print file parts); fail-open
tools_note="$(jq -r 'if . == null or .n == null then "" else "\(.n) tool calls · lsp \(.lsp_ok // .by.lsp // 0)/\(.by.lsp // 0) · bash file reads \(.bash_reads // 0) · refused \(.denied // 0) · waits \(.waits // 0)" end' <<<"${tools_json:-null}" 2>/dev/null || true)"
[ -z "$tools_note" ] || run_note "tools-${t_note}" "$tools_note"
if [ -d /workspace/out ] && command -v jq >/dev/null 2>&1; then
  # tok: tokens of the task's engine calls (i input, o output, r reasoning, cr cache read, cw cache write, t total), usd: cost the engine reports
  tok="$(jq -cs 'if length == 0 then null else {i: (map(.i) | add), o: (map(.o) | add), r: (map(.r) | add), cr: (map(.cr) | add), cw: (map(.cw) | add), usd: (map(.usd) | add)}
    | .t = (.i + .o + .r + .cr + .cw) end' "$usage_file" 2>/dev/null || echo null)"
  # What the engine said last when the task failed (token-like strings redacted): kept in the run log, quoted by report-failure
  err_tail=""
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then
    err_tail="$(grep -v ' exited with \|^Transient failure\|^Claude Code hit a usage' "$log" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 3 | cut -c1-240 \
      | sed -E 's/(gh[pousr]_|github_pat_|sk-|[Bb]earer |sk-ant-)[A-Za-z0-9_.=-]{8,}/[redacted]/g' | head -c 600)" || err_tail=""
  fi
  jq -cn --arg task "$(printf '%s' "$task" | tr '[:upper:]_' '[:lower:]-')" --arg engine "$engine" --arg bug "$bug" --arg err "$err_tail" --arg route "$route_reason" \
    --arg ea "$effort_arm" --arg ca "$ctx_arm" --arg la "$lspc_arm" --arg fb "$fallback" --argjson rc "${rc:-0}" --argjson s "$(( $(date +%s) - t0 ))" --arg tr "$transient" --argjson ra "${retry_after:-0}" \
    --argjson tok "${tok:-null}" --arg mh5 "${max_h5:-}" --arg md7 "${max_d7:-}" \
    --argjson tools "$tools_json" \
    --args '{task: $task, engine: $engine, ran: $ARGS.positional, rc: $rc, s: $s}
      + (if $ea != "" then {effort: $ea} else {} end) + (if $ca != "" then {ctx: $ca} else {} end) + (if $la != "" then {lspc: $la} else {} end)
      + (if $fb != "" then {fallback: $fb} else {} end) + (if $bug != "" then {bug: true} else {} end)
      + (if $tok != null and $tok.t > 0 then {tok: ($tok | del(.usd)), usd: ($tok.usd * 10000 | round / 10000)} else {} end)
      + (if $tools != null then {tools: $tools} else {} end)
      + (if $mh5 != "" or $md7 != "" then {max: ((if $mh5 != "" then {h5: ($mh5 | tonumber)} else {} end) + (if $md7 != "" then {d7: ($md7 | tonumber)} else {} end))} else {} end)
      + (if $tr != "" then {transient: $tr} else {} end) + (if $ra > 0 then {retry_after_s: $ra} else {} end)
      + (if $err != "" then {err: $err} else {} end) + (if $route != "" then {route: $route} else {} end)' \
    "${ran[@]}" >> /workspace/out/agent-tasks.jsonl 2>/dev/null || true
fi
otel_task_event "${rc:-0}" "$(( $(date +%s) - t0 ))" "${tools_json:-null}" "${used:-$engine}" || true
exit "$rc"
