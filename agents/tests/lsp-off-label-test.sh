#!/usr/bin/env bash
# Label lsp:off: the policy has no LSP part; without it the parts are unchanged.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
unset FACTORY_LSP_OFF
source agents/agent-config/agent-policy.sh
[ "$(policy_parts IMPLEMENT)" = "nav tests deps lessons" ] || { echo "FAIL default parts"; exit 1; }
[ "$(FACTORY_LSP_OFF=1 policy_parts IMPLEMENT)" = "readonly tests deps lessons" ] || { echo "FAIL parts with lsp:off"; exit 1; }
[ "$(FACTORY_LSP_OFF=1 policy_parts PLAN)" = "readonly plan" ] || { echo "FAIL plan parts"; exit 1; }
if FACTORY_LSP_OFF=1 agent_policy_prompt IMPLEMENT claude 2>/dev/null | grep -q 'one LSP'; then echo "FAIL the prompt still demands LSP"; exit 1; fi
echo "ok   lsp:off removes the LSP rules, the default is unchanged"
