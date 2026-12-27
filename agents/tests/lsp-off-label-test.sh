#!/usr/bin/env bash
# Label lsp:off: the policy has no LSP part; without it the parts are unchanged.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
unset FACTORY_LSP_OFF
source agents/agent-config/agent-policy.sh
[ "$(policy_parts IMPLEMENT)" = "nav tests deps lessons" ] || { echo "FAIL default parts"; exit 1; }
[ "$(FACTORY_LSP_OFF=1 policy_parts IMPLEMENT)" = "nolsp tests deps lessons" ] || { echo "FAIL parts with lsp:off"; exit 1; }
[ "$(FACTORY_LSP_OFF=1 policy_parts PLAN)" = "nolsp plan" ] || { echo "FAIL plan parts"; exit 1; }
for t in PLAN IMPLEMENT FIX CI_FIX; do
  if FACTORY_LSP_OFF=1 agent_policy_prompt "$t" claude 2>/dev/null | grep -qE 'LSP|documentSymbol|findReferences|This review'; then echo "FAIL $t: LSP or review wording in the prompt"; exit 1; fi
done
# the edit gate of Claude Code: refuses a first edit of a tracked source file, and must not with lsp:off
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
git init -q "$w/r"; echo 'x = 1' > "$w/r/a.py"; git -C "$w/r" add a.py
call() { printf '{"session_id":"s1","tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$w/r/a.py" | FACTORY_LSP_GATE_DIR="$w/gate$1" bash agents/agent-config/lsp-gate.sh gate; }
call 1 | grep -q '"deny"' || { echo "FAIL control: the edit gate did not refuse"; exit 1; }
[ -z "$(FACTORY_LSP_OFF=1 call 2)" ] || { echo "FAIL the edit gate refuses with lsp:off"; exit 1; }
echo "ok   lsp:off removes the LSP rules, the default is unchanged"
# the denial messages of the Bash guard do not send the agent to a tool that does not exist
bg() { printf '{"session_id":"s9","cwd":"%s","tool_input":{"command":"sed -i s/x/y/ a.py"}}' "$w/r" | FACTORY_LSP_GATE_DIR="$w/g9" python3 agents/agent-config/bash-guard.py; }
bg | grep -q 'LSP' || { echo "FAIL control: the bash guard message has no LSP wording"; exit 1; }
! FACTORY_LSP_OFF=1 bg | grep -q 'LSP' || { echo "FAIL the bash guard message names LSP with lsp:off"; exit 1; }
echo "ok   lsp:off denial messages"
