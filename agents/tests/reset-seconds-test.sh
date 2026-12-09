#!/usr/bin/env bash
# reset_seconds of agent-run.sh reads the reset of Claude Code's usage-limit messages (clock time, epoch) as well as OpenCode's.
set -uo pipefail
cd "$(dirname "$0")/../.."
src="$(awk '/^    reset_seconds\(\) \{/{on=1} on{print} on&&/^    \}/{exit}' agents/configmap-agent-config.yaml | sed 's/^    //')"
[ -n "$src" ] || { echo "reset_seconds not found"; exit 1; }
eval "$src"
fail=0
check() { # name, condition
  if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}
now="$(date +%s)"
r="$(reset_seconds "Claude AI usage limit reached|$((now + 3600))")"
check "epoch after a bar" '[ "$r" -ge 3590 ] && [ "$r" -le 3600 ]'
r="$(reset_seconds "You've hit your limit · resets 11pm (UTC)")"
check "clock time is within a day" '[ "$r" -gt 0 ] && [ "$r" -le 86400 ]'
check "relative time still works" '[ "$(reset_seconds "It will reset in 3 days 15 hours")" = 313200 ]'
check "no reset named: 0" '[ "$(reset_seconds "something failed")" = 0 ]'
exit "$fail"
