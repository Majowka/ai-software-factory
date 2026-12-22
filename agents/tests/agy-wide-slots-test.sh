#!/usr/bin/env bash
# agy_wide_slots (agent-run.sh): agy takes LLM_SLOTS_AGY_WIDE slots only while OpenCode, Claude and claude-api are all used up and the
# Gemini pool has enough left; the blocks and the usage are stubs.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
eval "$(sed -n '/^agy_wide_slots() {/,/^}/p' "$repo_root/agents/agent-config/agent-run.sh")"
pick() { local v="${!1:-}"; printf '%s' "${v:-$2}"; }
blocked=""
llm_block_until() { case " $blocked " in *" $1 "*) echo $(( $(date +%s) + 3600 )) ;; *) echo 0 ;; esac; }
LLM_SLOTS_AGY=2; LLM_SLOTS_AGY_WIDE=6; AGY_WIDE_MIN_5H_PCT=50; AGY_WIDE_MIN_WEEKLY_PCT=50
blocked="opencode claude claude-api"
[ "$(agy_wide_slots '{"x":1}' 0.97 0.9)" = 6 ] && ok "all three used up, pool nearly full: 6 slots" || fail "wide"
agy_wide_slots '{"x":1}' 0.4 0.9 >/dev/null && fail "5h below 50%" || ok "5h below the share: base slots"
agy_wide_slots '{"x":1}' 0.9 0.3 >/dev/null && fail "weekly below" || ok "weekly below the share: base slots"
agy_wide_slots '' 0.9 0.9 >/dev/null && fail "no reading" || ok "no usage reading: base slots"
blocked="opencode claude"
agy_wide_slots '{"x":1}' 0.9 0.9 >/dev/null && fail "claude-api usable" || ok "claude-api usable: base slots"
blocked="claude claude-api"
agy_wide_slots '{"x":1}' 0.9 0.9 >/dev/null && fail "opencode usable" || ok "OpenCode usable: base slots"
blocked="opencode claude claude-api"; LLM_SLOTS_AGY_WIDE=0
agy_wide_slots '{"x":1}' 0.9 0.9 >/dev/null && fail "off" || ok "LLM_SLOTS_AGY_WIDE=0: off"
echo "agy-wide-slots-test: passed"
