#!/usr/bin/env bash
# Standing agent `flaky` (docs/standing-agents.md): finds tests that fail and pass again on the same commit.
# Step A0a: the skeleton only. It reads the switch and the config, logs what it would watch and writes its heartbeat.
# It calls neither GitHub nor an LLM, and creates nothing. The detector itself follows in step A1.
set -euo pipefail
AGENT=flaky
NAMESPACE="${NAMESPACE:-$(cat "${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}/namespace" 2>/dev/null)}"
source "${STANDING_LIB:-/standing/standing-lib.sh}"

start="$(date +%s)"
md="$(standing_mode "$AGENT")"
repos="$(standing_repos "$AGENT")"
n=0
if [ "$md" = off ]; then
  echo "$(date -u +%FT%TZ) ${AGENT}: switch is off, nothing to do"
else
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    n=$((n + 1))
    echo "$(date -u +%FT%TZ) observe: ${AGENT}: would scan ${repo} (mode ${md}; detector not implemented yet)"
  done <<<"$repos"
  [ "$n" -gt 0 ] || echo "$(date -u +%FT%TZ) ${AGENT}: no repository in standing-config"
fi
standing_heartbeat "$AGENT" 0 "$(( $(date +%s) - start ))" "$md" "repos=${n}"
