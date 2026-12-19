#!/usr/bin/env bash
# No GitHub token / App JWT in curl argv (visible in `ps`): the Authorization header goes through curl_bearer (-H @file).
cd "$(dirname "$0")/../.." || exit 1
bad="$(grep -nE 'curl .*-H "Authorization: Bearer \$\{?(token|tok|jwt|GH_TOKEN|GITHUB_TOKEN)\b|-H "Authorization: Bearer \$\{header\}' \
  agents/reconcile/*.sh agents/webhook-replay/*.sh agents/run-status/*.sh agents/standing/*.sh agents/agent-config/gh-app-token.sh)"
[ -z "$bad" ] && echo "ok   no token in curl argv" || { echo "FAIL token in curl argv:"; echo "$bad"; exit 1; }
