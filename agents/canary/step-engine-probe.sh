#!/usr/bin/env bash
# One cell of the pre-production matrix (CronJob factory-pin-gate starts one Job per cell, with the CANDIDATE agent image and the CANDIDATE
# configuration of a gitops pin, or with the live ones after an engine came back): one step (plan, implement, review, fix, ci-fix) on one
# engine (opencode = OpenCode Go, opencode-free, claude = Max, claude-api, agy), run through the REAL /config/agent-run.sh with the real
# engine binary and a prompt that costs a few cents. Why: on 2026-12-19 review on OpenCode Go failed after 14-19 s (OPENCODE_EXPERIMENTAL_LSP_TOOL
# empty, asf#726) because the path "review x Go" had not run for 7 days (Go was used up) and the unit tests use a stub `opencode` that accepts it.
# The probe starts the engine the way the pipeline step does (same env: fixed engine and no fallback for every engine but free, AGENT_ISOLATED=1
# for the review, a label for free) and asserts: exit 0, the answer holds the token PROBE_OK, and for the code steps the file was changed.
# Not asserted: quality, LSP (a smoke of the start, not of the work; the nightly canary measures LSP).
# Result: one line `PROBE_RESULT {"step","engine","status":"ok|skip|fail","reason","rc","secs"}` on stdout; exit 0 for ok and skip, 1 for fail.
# A skip is never a failure: the engine has no credentials here, its usage limit is used up (rc 75) or it is not routed for the step.
# Env: PROBE_STEP, PROBE_ENGINE; PROBE_LIMIT (default 5m), PROBE_RUN (override of the agent-run.sh path, tests). No lease and no slot is
# touched: the Job has no ServiceAccount token (automountServiceAccountToken: false), so llm-slot.sh sees no Leases.
set -uo pipefail

step="${PROBE_STEP:?PROBE_STEP}"; engine="${PROBE_ENGINE:?PROBE_ENGINE}"
limit="${PROBE_LIMIT:-5m}"; run="${PROBE_RUN:-/config/agent-run.sh}"
work="${PROBE_WORK:-/workspace}"
t0="$(date +%s)"

emit() { # status reason rc
  jq -cn --arg s "$step" --arg e "$engine" --arg st "$1" --arg r "$2" --argjson rc "${3:-0}" --argjson secs "$(( $(date +%s) - t0 ))" \
    '{step: $s, engine: $e, status: $st, reason: $r, rc: $rc, secs: $secs}' | sed 's/^/PROBE_RESULT /'
}
skip() { emit skip "$1" "${2:-0}"; exit 0; }
bad() { emit fail "$1" "${2:-1}"; exit 1; }

case "$step" in plan|implement|review|fix|ci-fix) ;; *) bad "unknown step $step" 2 ;; esac
case "$engine" in opencode|opencode-free|claude|claude-api|agy) ;; *) bad "unknown engine $engine" 2 ;; esac
# opencode-free writes code only (agent-run.sh: never the plan or a review: the provider refuses review requests)
case "$engine:$step" in opencode-free:plan|opencode-free:review) skip "not routed: opencode-free takes only implement, fix and ci-fix" ;; esac

# credentials: the same tests as the pipeline's engine choice
case "$engine" in
  opencode) [ -n "${OPENCODE_API_KEY:-}" ] || skip "no OpenCode Go key" ;;
  claude) [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || skip "no Claude OAuth token" ;;
  claude-api) { [ -r "${ANTHROPIC_IDENTITY_TOKEN_FILE:-}" ] && [ -n "${ANTHROPIC_ORGANIZATION_ID:-}" ] && [ -n "${ANTHROPIC_SERVICE_ACCOUNT_ID:-}" ] && [ -n "${ANTHROPIC_FEDERATION_RULE_ID:-}" ]; } || skip "no claude-api federation" ;;
  agy) [ -n "${AGY_AUTH:-}" ] || skip "no agy login" ;;
esac
[ -x "$run" ] || [ -f "$run" ] || bad "no agent-run.sh at $run" 2

# A workspace like the pipelines': a small repository (probe.txt), the output directory, the labels file
mkdir -p "$work/out" "$work/home" "$work/repo" || bad "no workspace $work" 2
cd "$work/repo" || bad "cannot enter $work/repo" 2
export HOME="$work/home"
git init -q -b main . 2>/dev/null || git init -q .
git config user.email probe@factory.invalid; git config user.name probe
printf 'status: pending\n' > probe.txt
git add probe.txt; git commit -qm probe
printf 'diff --git a/probe.txt b/probe.txt\n--- a/probe.txt\n+++ b/probe.txt\n@@ -1 +1 @@\n-status: pending\n+status: PROBE_OK\n' > "$work/pr.diff"

# What the step is told. The answer must hold PROBE_OK; code steps must also put it into probe.txt.
task="$step"
case "$step" in
  plan) prompt="Probe. Do not use tools. Answer with the single word PROBE_OK." ;;
  review) prompt="Probe. Read /workspace/pr.diff with a tool, do not modify anything, and answer with one line: PROBE_OK followed by a verdict word (approve or request-changes)." ;;
  *) prompt="Probe. Edit the file probe.txt in the current directory so that it contains exactly the line 'status: PROBE_OK' (replace the old line), do not commit, then answer with the single word PROBE_OK." ;;
esac

# The engine and the isolation exactly as the pipeline step sets them
unset AGENT_ENGINE_FIXED AGENT_NO_FALLBACK AGENT_ISOLATED
rm -f "$work/agent-labels"
if [ "$engine" = opencode-free ]; then
  printf 'engine:opencode-free\n' > "$work/agent-labels"
  # No other engine's credentials: a failed free attempt must not end green on a fallback (agent-run.sh, case opencode-free: OpenCode Go, then Claude
  # Haiku, then claude-api). A probe checks ONE engine and never calls another, paid one (2026-12-30: pg-live-opencode-free-* fell back to OpenCode Go
  # every ~2 h while Go was used up).
  unset CLAUDE_CODE_OAUTH_TOKEN OPENCODE_API_KEY ANTHROPIC_API_KEY ANTHROPIC_IDENTITY_TOKEN_FILE ANTHROPIC_ORGANIZATION_ID ANTHROPIC_SERVICE_ACCOUNT_ID ANTHROPIC_FEDERATION_RULE_ID AGY_AUTH
  export FREE_PROBE=1
else
  export AGENT_ENGINE_FIXED="$engine" AGENT_NO_FALLBACK=1
fi
[ "$step" != review ] || export AGENT_ISOLATED=1

log="$work/out/probe-$step-$engine.log"
out="$work/out/probe-$step-$engine.out"
timeout "${PROBE_TIMEOUT:-420}" bash "$run" "$task" "$limit" "$log" - <<<"$prompt" > "$out" 2>&1
rc=$?
tail -c 1500 "$out" | sed 's/^/probe: /' >&2

# rc 75 = the engine's usage limit or quota is used up (agent-run.sh): not a defect of the candidate
if [ "$rc" = 75 ]; then skip "usage limit or quota used up (rc 75)" 75; fi
[ "$rc" = 124 ] && bad "timeout" 124
[ "$rc" = 0 ] || bad "agent-run.sh exit $rc: $(grep -hiE 'error|invalid|refus|unauthori|usage' "$out" "$log" 2>/dev/null | tail -n 2 | tr '\n' ' ' | cut -c1-160)" "$rc"
grep -q 'PROBE_OK' "$out" "$log" 2>/dev/null || bad "engine answered but without PROBE_OK" "$rc"
# the free model is limited per egress IP: a used-up quota is the engine being unavailable (skip), not a defect of the candidate; any other reason to leave it fails
if grep -qs 'The free model could not do .*quota\|OpenCode usage limit used up\|provider.s quota is used up' "$out" "$log"; then skip "free model quota used up on this egress IP" 75; fi
if grep -qs 'fallback from opencode-free\|falling back to' "$out" "$log"; then bad "free model failed and the run fell back to Claude" "$rc"; fi
case "$step" in implement|fix|ci-fix)
  grep -qx 'status: PROBE_OK' "$work/repo/probe.txt" || bad "the file was not changed" "$rc" ;;
esac
emit ok "" "$rc"
