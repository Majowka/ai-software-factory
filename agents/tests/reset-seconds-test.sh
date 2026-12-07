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

# claude_usage: Dec -> Jan year rollover (must never write an already-expired block)
cu_src="$(awk '/^    claude_usage\(\) \{/{on=1} on{print} on&&/^    \}/{exit}' agents/configmap-agent-config.yaml | sed 's/^    //')"
[ -n "$cu_src" ] || { echo "claude_usage not found"; exit 1; }
eval "$cu_src"
cu_tmp="$(mktemp -d)"; trap 'rm -rf "$cu_tmp"' EXIT
pick() { printf '%s' "${2:-}"; }
run_note() { :; }
llm_block_set() { printf '%s %s\n' "$1" "$2" >> "$cu_tmp/blocks"; }
log="$cu_tmp/log"
fake_year="$(command date -u +%Y)"
fake_now="$(command date -u -d "${fake_year}-12-28 12:00:00" +%s)"
expected_jan2="$(command date -u -d "$((fake_year + 1))-01-02 10:00:00" +%s)"
date() {
  if [ "$#" -eq 1 ] && [ "$1" = "+%s" ]; then echo "$fake_now"; else command date "$@"; fi
}
: > "$cu_tmp/blocks"
printf "You've used 80%% of your weekly limit · resets Jan 2 10am\n" > "$cu_tmp/u1"
claude_usage "$cu_tmp/u1" >/dev/null
u1="$(awk '$1 == "claude" { print $2 }' "$cu_tmp/blocks" | tail -n 1)"
check "claude_usage Dec->Jan rollover (Jan 2 10am) writes next year future block" \
  '[ -n "$u1" ] && [ "$u1" -gt "$fake_now" ] && [ "$u1" -le $(( fake_now + 8 * 86400 )) ] && [ "$u1" -eq "$expected_jan2" ]'
: > "$cu_tmp/blocks"
printf "You've used 80%% of your weekly limit · resets Jan 2, 10am\n" > "$cu_tmp/u2"
claude_usage "$cu_tmp/u2" >/dev/null
u2="$(awk '$1 == "claude" { print $2 }' "$cu_tmp/blocks" | tail -n 1)"
check "claude_usage Dec->Jan rollover with comma (Jan 2, 10am) writes next year future block" \
  '[ -n "$u2" ] && [ "$u2" -gt "$fake_now" ] && [ "$u2" -le $(( fake_now + 8 * 86400 )) ] && [ "$u2" -eq "$expected_jan2" ]'
: > "$cu_tmp/blocks"
printf "You've used 80%% of your weekly limit · resets 2020-01-01 10:00\n" > "$cu_tmp/u3"
claude_usage "$cu_tmp/u3" >/dev/null
u3="$(awk '$1 == "claude" { print $2 }' "$cu_tmp/blocks" | tail -n 1)"
check "claude_usage never writes an expired block (until_ts <= now)" \
  '[ -n "$u3" ] && [ "$u3" -gt "$fake_now" ] && [ "$u3" -le $(( fake_now + 8 * 86400 )) ]'
r_jan2="$(reset_seconds "You've hit your limit · resets Jan 2, 10am")"
check "reset_seconds Dec->Jan rollover (Jan 2, 10am)" \
  '[ "$r_jan2" -eq $(( expected_jan2 - fake_now )) ]'
unset -f date
exit "$fail"
