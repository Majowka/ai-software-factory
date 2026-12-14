#!/usr/bin/env bash
# Test of free_block_key (agent-run.sh): the free model's usage-limit block is named after the public IP of the pod.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
eval "$(awk '/^free_block_key\(\) \{/,/^\}/' "$repo_root/agents/agent-config/agent-run.sh")"
fail() { echo "FAIL: $*" >&2; exit 1; }
pick() { echo "$2"; }
curl() { echo "185.242.34.85"; }
[ "$(free_block_key opencode-free)" = opencode-free-185-242-34-85 ] || fail "IP: $(free_block_key opencode-free)"
[ "$(free_block_key opencode)" = opencode ] || fail "other engines keep their name"
curl() { echo "255.255.255.255"; }
k="$(free_block_key opencode-free)"
[[ "$k" =~ ^[a-z0-9-]{1,30}$ ]] || fail "longest IP must pass quota_tick of reconcile.sh: $k"
curl() { echo "<html>error</html>"; }
[ "$(free_block_key opencode-free)" = opencode-free ] || fail "not an IP: the engine's block"
curl() { return 7; }
[ "$(free_block_key opencode-free)" = opencode-free ] || fail "no answer: the engine's block"
echo "ok: free_block_key"
