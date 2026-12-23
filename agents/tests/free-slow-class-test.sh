#!/usr/bin/env bash
# free_slow_class of agent-run.sh: the free model timed out (rc 124, slow) and every engine after it was only skipped because it is used up.
# The failure is then `slow` (a short wait), not `quota` until the reset of another engine (2026-12-23, mm#9442: a ci-fix timed out on a free IP,
# Claude and agy were used up, the resume got not-before 25.12 22:43Z and waited for the agy reset). Needs bash only.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
sed -n '/^free_slow_class() {$/,/^}$/p' "$repo_root/agents/agent-config/agent-run.sh" > /tmp/free-slow-class.$$.sh
trap 'rm -f /tmp/free-slow-class.$$.sh' EXIT
[ -s /tmp/free-slow-class.$$.sh ] || fail "free_slow_class not found in agent-run.sh"
source /tmp/free-slow-class.$$.sh
# nothing ran after the free model (e.g. no fallback): slow
free_slow_class || fail "no later entry: expected slow"
# the real case: Claude skipped by its usage threshold, agy by its used-up quota
free_slow_class "claude (usage threshold)" "agy (quota used up)" || fail "only skipped engines: expected slow"
free_slow_class "opencode (usage limit used up)" "agy (usage below the reserve)" || fail "Go and agy used up: expected slow"
# an engine that really ran after the free model keeps the class of its own result
if free_slow_class "claude haiku"; then fail "claude ran: must not be slow"; fi
if free_slow_class "claude (usage threshold)" "opencode deepseek-v4.1-pro"; then fail "Go ran after a skip: must not be slow"; fi
# the dispatcher wiring in agent-run.sh: set after the free attempt, applied before the quota exit code
grep -q 'free_slow=""; \[ "\$rc" = 124 \] && \[ "\$transient" = slow \]' "$repo_root/agents/agent-config/agent-run.sh" || fail "free_slow is not recorded after the free attempt"
grep -q 'transient=slow; retry_after=0; rc=75' "$repo_root/agents/agent-config/agent-run.sh" || fail "slow is not applied at the end"
echo "free-slow-class tests passed"
