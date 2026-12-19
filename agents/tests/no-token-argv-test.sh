#!/usr/bin/env bash
# No GitHub token / App JWT / ServiceAccount token in curl argv (visible in `ps`): the Authorization header goes through
# curl_bearer (-H @file). Scans every agent script and the tekton/*.yaml inline scripts.
cd "$(dirname "$0")/../.." || exit 1
bad="$(grep -rnE --include='*.sh' --include='*.yaml' -e '-H "Authorization: Bearer \$(\{?(token|tok|jwt|GH_TOKEN|GITHUB_TOKEN|header)\b|\(cat )' agents tekton | grep -v '^agents/tests/')"
[ -z "$bad" ] && echo "ok   no token in curl argv" || { echo "FAIL token in curl argv:"; echo "$bad"; exit 1; }
