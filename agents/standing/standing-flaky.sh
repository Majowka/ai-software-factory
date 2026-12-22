#!/usr/bin/env bash
# Standing agent `flaky` (docs/standing-agents.md): finds tests that fail and pass again on the same commit.
# Mints a token narrowed to the repositories of standing-config (actions read, issues write), runs flaky_scan.py and writes
# the heartbeat. No LLM. The level comes from the ConfigMap standing-mode; `off` does nothing (no token either).
set -uo pipefail
AGENT=flaky
NAMESPACE="${NAMESPACE:-$(cat "${SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}/namespace" 2>/dev/null)}"
source "${STANDING_LIB:-/standing/standing-lib.sh}"
SCAN="${FLAKY_SCAN:-/standing/flaky_scan.py}"

start="$(date +%s)"
md="$(standing_mode "$AGENT")"
repos="$(standing_repos "$AGENT")"
n="$(printf '%s\n' "$repos" | grep -c .)"
rc=0 stat=""
if [ "$md" = off ]; then
  echo "$(date -u +%FT%TZ) ${AGENT}: switch is off, nothing to do"
elif [ "$n" -eq 0 ]; then
  echo "$(date -u +%FT%TZ) ${AGENT}: no repository in standing-config"
else
  ids="$(standing_config "$AGENT" | jq -r '[.repos[] | .repo_id // empty] | join(",")')"
  if [ -z "$ids" ] || [ "$(tr ',' '\n' <<<"$ids" | grep -c .)" -ne "$n" ]; then
    echo "$(date -u +%FT%TZ) ${AGENT}: every repository needs a repo_id in standing-config, refusing to run" >&2; rc=1
  else
    GH_TOKEN="$(GH_APP_TOKEN_REPOSITORY_IDS="$ids" GH_APP_TOKEN_PERMISSIONS="actions=read,issues=write,metadata=read" \
      bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}")" || { echo "${AGENT}: could not mint the token" >&2; rc=1; }
    export GH_TOKEN
    if [ "$rc" = 0 ]; then
      # gh-app-token.sh falls back to the full token when GitHub refuses the narrow one: never run with that
      hf="$(umask 077; mktemp)" || { echo "${AGENT}: mktemp failed" >&2; exit 1; }; printf 'Authorization: Bearer %s\n' "$GH_TOKEN" > "$hf"
      seen="$(curl -q -sS --max-time 30 -H @"$hf" -H 'Accept: application/vnd.github+json' \
        "${GITHUB_API:-https://api.github.com}/installation/repositories?per_page=100" | jq -r '.total_count // empty')"; rm -f "$hf"
      if [ "$seen" != "$n" ]; then
        echo "${AGENT}: the token sees ${seen:-?} repositories, expected ${n}: not narrowed, refusing to run" >&2; rc=1
      fi
    fi
    if [ "$rc" = 0 ]; then
      out="$(STANDING_MODE="$md" python3 "$SCAN" 2>&1)" || rc=$?
      printf '%s\n' "$out"   # includes the line `STAT ...`: the one summary line of a pass
      stat="$(printf '%s\n' "$out" | sed -n 's/^STAT //p' | tail -n 1)"
    fi
    unset GH_TOKEN
  fi
fi
extra=()
for kv in $stat; do extra+=("$kv"); done
standing_heartbeat "$AGENT" "$rc" "$(( $(date +%s) - start ))" "$md" "repos=${n}" "${extra[@]}"
exit "$rc"
