#!/usr/bin/env bash
# claude_stream_split: stream-json of Claude Code -> the one result event + the Max usage of the two windows (CLAUDE_USAGE_STREAM)
set -u
cd "$(dirname "$0")/../.." || exit 1
fail() { echo "FAIL $*"; exit 1; }
ok() { echo "ok   $*"; }
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
src="agents/agent-config/agent-run.sh"
sed -n '/^max_h5=""; max_d7=""; max_h5_reset=/,/^# usage_claude <json result file>/p' "$src" | sed '$d' > "$w/fn.sh"
grep -q claude_stream_split "$w/fn.sh" || fail "claude_stream_split not found in agent-run.sh"
log="$w/log"; : > "$log"
run() { # <stream file> -> sets max_h5 max_d7, rewrites the file
  max_h5=""; max_d7=""; max_h5_reset=""; max_d7_reset=""; source "$w/fn.sh"; claude_stream_split "$1"
}
cat > "$w/s1" <<'J'
{"type":"system","subtype":"init"}
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":0.12,"resetsAt":1797520000}}
{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":0.2,"resetsAt":1797520000}}
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","utilization":31,"resetsAt":1797900000}}
{"type":"result","subtype":"success","result":"done","usage":{"input_tokens":5},"total_cost_usd":0.01}
J
run "$w/s1"
[ "$max_h5" = 20 ] && [ "$max_d7" = 31 ] && ok "last reading of each window (fraction -> percent, percent kept)" || fail "readings: $max_h5 $max_d7"
jq -e '.type == "result" and .result == "done" and .total_cost_usd == 0.01' "$w/s1" >/dev/null && [ "$(wc -l < "$w/s1")" = 1 ] && ok "the file is the result event alone (cost/token parsing unchanged)" || fail "result: $(cat "$w/s1")"
cat > "$w/s4" <<'J'
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","resetsAt":1797520000,"unifiedWindows":{"five_hour":{"utilization":0.07,"resetsAt":1797520000},"seven_day":{"utilization":0.42,"resetsAt":1797900000}}}}
{"type":"result","subtype":"success","result":"done"}
J
run "$w/s4"
[ "$max_h5" = 7 ] && [ "$max_d7" = 42 ] && ok "both windows from unifiedWindows (Claude Code 2.1.333)" || fail "unifiedWindows: $max_h5 $max_d7"
[ "$max_h5_reset" = 1797520000 ] && [ "$max_d7_reset" = 1797900000 ] && ok "resetsAt of each window kept" || fail "resets: $max_h5_reset $max_d7_reset"
cat > "$w/s2" <<'J'
{"type":"assistant","message":{"content":[{"type":"text","text":"Claude usage limit reached"}]}}
J
run "$w/s2"
[ -z "$max_h5$max_d7" ] && grep -q 'usage limit reached' "$w/s2" && ok "no result and no event: the assistant text stays for the limit patterns" || fail "no-result case: $(cat "$w/s2")"
printf 'plain text, not json\n' > "$w/s3"; run "$w/s3"
[ -z "$max_h5$max_d7" ] && ok "garbage input: no reading, no crash" || fail "garbage"
grep -qE '^CLAUDE_USAGE_STREAM=(on|off)$' agents/agent-config/routing.env && ok "flag present (on = pilot, off = the old call)" || fail "CLAUDE_USAGE_STREAM missing in routing.env"
echo "all claude-usage-stream tests passed"
