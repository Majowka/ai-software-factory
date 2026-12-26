#!/usr/bin/env bash
# A limit hit must never end a run as a success (telemetry 2026-12-03..06: Claude exited 1 on the plan limit, the pipelines
# printed "Continuing" and 11 runs, 3 of them factory-canary, ended as succeeded). agent-run.sh turns a used-up limit into exit 75
# whatever the engine's own code was and records the transient class for run-resume; every pipeline call fails the step on any exit
# but 0 and 124 (a time limit: the step goes on with what the agent has). Engines are stubs. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
printf 'LLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
stub() { printf '#!/usr/bin/env bash\ncat > /dev/null\n%s\n' "$2" > "$w/bin/$1"; chmod +x "$w/bin/$1"; }
run() { # <task>: the task through agent-run.sh with Claude fixed and no fallback
  : > "$w/log"; rm -f "$w/workspace/out/agent-tasks.jsonl"; rc=0
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 \
    bash "$w/agent-run.sh" "$1" 60 "$w/log" - <<<"prompt" > /dev/null 2>&1) || rc=$?
}
# Claude Code's plan limit: exit 1 and the message on stdout
stub claude 'echo "You'"'"'ve hit your limit · resets 11pm (UTC)"; exit 1'
for t in plan implement fix; do
  run "$t"
  [ "$rc" = 75 ] || fail "$t: a limit hit ends with 75, got $rc ($(tail -n 3 "$w/log"))"
  jq -e '.transient == "quota" and .rc == 75 and .retry_after_s > 0' "$w/workspace/out/agent-tasks.jsonl" > /dev/null \
    || fail "$t: the run log must say transient quota with a reset: $(cat "$w/workspace/out/agent-tasks.jsonl")"
done
ok "Claude limit hit (engine exit 1): agent-run.sh exits 75, transient quota with the reset"
# Weekly / session qualifier ("You've hit your weekly limit · resets 6pm (UTC)") must also match
for qual in weekly session 5-hour; do
  stub claude 'echo "You'"'"'ve hit your '"$qual"' limit · resets 6pm (UTC)"; exit 1'
  run implement
  [ "$rc" = 75 ] || fail "Claude $qual limit hit must exit 75, got $rc ($(tail -n 3 "$w/log"))"
  jq -e '.transient == "quota" and .rc == 75 and .retry_after_s > 0' "$w/workspace/out/agent-tasks.jsonl" > /dev/null \
    || fail "Claude $qual limit must record transient quota with reset: $(cat "$w/workspace/out/agent-tasks.jsonl")"
done
ok "Claude weekly/session limit hit: agent-run.sh exits 75, transient quota with the reset"
# The same message with exit 0 (a short answer that is only the message)
stub claude 'echo "You'"'"'ve hit your limit · resets 11pm (UTC)"; exit 0'
run implement
[ "$rc" = 75 ] || fail "a limit message with exit 0 must not pass: $rc"
ok "limit message with exit 0: 75"
# Hard usage limit without a % warning must still call llm_block_set claude with a future time
cat > "$w/config/llm-slot.sh" <<LS
llm_slot_acquire() { :; }
llm_slot_release() { :; }
llm_block_until() { echo 0; }
llm_block_set() { printf '%s %s %s\n' "\$1" "\$2" "\$3" >> "$w/blocks"; }
LS
: > "$w/blocks"
now_before="$(date +%s)"
stub claude 'echo "You'"'"'ve hit your limit"; exit 1'
run implement
[ "$rc" = 75 ] || fail "hard limit without reset time must exit 75, got $rc"
b_ts="$(awk '$1 == "claude" { print $2 }' "$w/blocks" | tail -n 1)"
[[ "$b_ts" =~ ^[0-9]+$ ]] && [ "$b_ts" -gt "$now_before" ] \
  || fail "hard limit without % warning must call llm_block_set claude with a future time (got '${b_ts:-none}', blocks: $(cat "$w/blocks"))"
ok "Claude hard limit without % warning calls llm_block_set claude with a future time"
# Fallback from Claude to OpenCode: non-quota OpenCode failure must not trigger last resort agy and effort_arm must be cleared
stub claude 'echo "You'"'"'ve hit your limit"; exit 1'
stub opencode 'echo "opencode crashed"; exit 1'
stub agy 'echo agy-called >> "'"$w"'/agy-called"; echo "{\"status\":\"SUCCESS\",\"response\":\"ok\"}"'
printf 'x' > "$w/auth"; tar -czf "$w/a.tgz" -C "$w" auth 2>/dev/null; agy_auth="$(base64 -w0 "$w/a.tgz")"
: > "$w/log"; rm -f "$w/workspace/out/agent-tasks.jsonl" "$w/agy-called"; rc=0
(cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK= \
  LLM_LAST_RESORT=agy AGY_AUTH="$agy_auth" FACTORY_CLAUDE_EFFORT=high FACTORY_CLAUDE_EFFORT_AB_PERCENT=100 \
  bash "$w/agent-run.sh" implement 60 "$w/log" - <<<"prompt" > /dev/null 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "non-quota opencode fallback failure must keep rc 1, got $rc ($(tail -n 5 "$w/log"))"
[ ! -s "$w/agy-called" ] && ! grep -q "last resort agy" "$w/log" \
  || fail "stale claude_limited must not trigger last resort agy ($(cat "$w/log"))"
jq -e '((.fallback // "") | contains("last resort agy") | not) and ((.effort // "") == "")' "$w/workspace/out/agent-tasks.jsonl" > /dev/null \
  || fail "effort_arm must be cleared and no last resort agy on fallback: $(cat "$w/workspace/out/agent-tasks.jsonl")"
ok "Claude->OpenCode fallback clears claude_limited and effort_arm (no spurious last resort agy)"
rm -f "$w/config/llm-slot.sh"
# An ordinary success and a time limit keep their codes
stub claude 'echo "{\"type\":\"result\",\"result\":\"$(head -c 700 /dev/zero | tr "\\0" x)\"}"; exit 0'
run implement; [ "$rc" = 0 ] || fail "a normal run must exit 0, got $rc"
stub claude 'sleep 5'
: > "$w/log"; rc=0
(cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 \
  bash "$w/agent-run.sh" implement 1 "$w/log" - <<<"prompt" > /dev/null 2>&1) || rc=$?
[ "$rc" = 124 ] || fail "a time limit keeps 124, got $rc"
ok "success stays 0, a time limit stays 124"
# A log that only mentions a rate limit is no used-up quota: the engine's code stays
stub claude 'echo "the task is about rate limiting; test_rate_limit failed"; exit 3'
run implement; [ "$rc" = 3 ] || fail "a log that mentions a rate limit keeps the engine code: $rc"
ok "rate-limit wording alone does not become 75"
# Another failure of the engine is not a limit: its code stays (the pipelines fail the step on it)
stub claude 'echo "something else broke"; exit 3'
run implement; [ "$rc" = 3 ] || fail "an ordinary failure keeps its code: $rc"
ok "ordinary engine failure keeps its code"

# claude-api budget refusal of the provider: blocked until the stated date, without a date (or with a past one) until the
# start of the next month (UTC), never for the 5 h of a subscription limit
cat > "$w/config/llm-slot.sh" <<LS
llm_slot_acquire() { :; }
llm_slot_release() { :; }
llm_block_until() { echo 0; }
llm_block_set() { printf '%s %s %s\n' "\$1" "\$2" "\$3" >> "$w/blocks"; }
LS
refused="API Error: 400 You have reached your specified API usage limits."
api_block() { # <text after the refusal>: prints the epoch claude-api gets blocked until
  : > "$w/blocks"; : > "$w/log"; rc=0
  stub claude "echo '$refused $1'; exit 1"
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" ANTHROPIC_API_KEY=k AGENT_ENGINE_FIXED=claude-api AGENT_NO_FALLBACK=1 \
    bash "$w/agent-run.sh" implement 60 "$w/log" - <<<"prompt" > /dev/null 2>&1) || rc=$?
  awk '$1 == "claude-api" { print $2 }' "$w/blocks" | tail -n 1
}
next_month="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"
day="$(date -u -d '+20 days' +%F)"
got="$(api_block "You will regain access on $day at 00:00 UTC.")"
[ "$got" = "$(date -u -d "$day 00:00:00" +%s)" ] || fail "claude-api refusal with a future date: block until $day, got '${got:-none}' ($(tail -n 5 "$w/log"))"
ok "claude-api budget refusal: blocked until the stated date"
got="$(api_block "")"
[ "$got" = "$next_month" ] || fail "claude-api refusal without a date: next month ($next_month), got '${got:-none}' ($(tail -n 5 "$w/log"))"
ok "claude-api budget refusal without a date: blocked until the start of the next month"
got="$(api_block "You will regain access on 2020-01-01 at 00:00 UTC.")"
[ "$got" = "$next_month" ] || fail "claude-api refusal with a past date: next month ($next_month), got '${got:-none}' ($(tail -n 5 "$w/log"))"
ok "claude-api budget refusal with a past date: blocked until the start of the next month"
# No credit left (HTTP 400, the plan's API credit of the billing cycle used up): blocked for about an hour, not 5 h and not until the 1st
refused="API Error: 400 Your credit balance is too low to access the Anthropic API."
got="$(api_block "Please go to Plans & Billing.")"
now="$(date +%s)"
{ [ -n "$got" ] && [ "$got" -gt $(( now + 3000 )) ] && [ "$got" -le $(( now + 3700 )) ]; } || fail "claude-api credit balance too low: block for about 1 h, got '${got:-none}' ($(tail -n 5 "$w/log"))"
ok "claude-api credit balance too low: blocked for about an hour"
rm -f "$w/config/llm-slot.sh"

# Pipelines: no agent-run.sh call that goes on after a failure lets an exit other than 0 and 124 (nor 75 of a plan) pass
calls="$(grep -h 'bash /config/agent-run.sh' "$repo_root"/tekton/pipeline-*.yaml "$repo_root"/tekton/task-verify-build.yaml | grep '||')"
[ "$(grep -c . <<<"$calls")" -ge 10 ] || fail "agent-run.sh calls not found"
bad="$(grep -v -e 'case $arc in 124) ;; 126|127) .*\*) echo "The agent exited with $arc' -e 'agent-run.sh plan .*75) echo' -e 'agent-run.sh plan .*75) if plan_unavailable_skip; then echo .*else echo .*exit 1; fi ;; esac' -e '|| RC=\$?$' <<<"$calls" || true)"
[ -z "$bad" ] || fail "a call lets a failed agent pass: $bad"
ok "pipelines: every agent call fails the step on an exit but 0 and 124 (a plan also on 75)"
