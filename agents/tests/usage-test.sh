#!/usr/bin/env bash
# Test of the token accounting: agent-run.sh (tokens of Claude Code's JSON result and of OpenCode's session database
# into agent-tasks.jsonl), usage-footer.sh (the footer under factory posts, once per task) and the sums per issue
# (run_log_usage in run-log.sh). Engines are stubs. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }

# --- agent-run.sh -----------------------------------------------------------------------------------------------
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
# Claude Code stub: the --output-format json result (usage of a real 2.x run, thinking inside output_tokens)
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
[[ " $* " == *" --output-format json "* ]] || { echo "stub: no --output-format json" >&2; exit 2; }
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","total_cost_usd":0.00847,"usage":{"input_tokens":3000,"cache_creation_input_tokens":500,"cache_read_input_tokens":8000,"output_tokens":42,"output_tokens_details":{"thinking_tokens":12}}}'
STUB
# OpenCode stub: `opencode db <query> --format json` answers like the real one (checked with 1.19.6)
cat > "$w/bin/opencode" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = db ]; then
  [[ "$2" == *"time_created >= "* ]] || { echo "stub: no time filter" >&2; exit 2; }
  echo '[{"i":200,"o":55,"r":30,"cr":1000,"cw":0,"usd":0}]'; exit 0
fi
echo "opencode did the work"; head -c 600 /dev/zero | tr '\0' x
STUB
chmod +x "$w/bin/claude" "$w/bin/opencode"
run() { # <task>: the line of the run log
  : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"
  (cd "$w/repo" && PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=x AGENT_STALL_MINUTES=0 \
    bash "$w/agent-run.sh" "$1" 60 "$w/log" prompt > "$w/run.out" 2>&1) || true
  tail -n 1 "$w/workspace/out/agent-tasks.jsonl"
}
mkdir -p "$w/home/.local/share/opencode"; : > "$w/home/.local/share/opencode/opencode.db"
l="$(run plan)"
[ "$(jq -c '.tok' <<<"$l")" = '{"i":3000,"o":30,"r":12,"cr":8000,"cw":500,"t":11542}' ] || fail "claude tokens: $l"
[ "$(jq -c '.usd' <<<"$l")" = 0.0085 ] || fail "claude cost: $l"
grep -q '^the plan$' "$w/log" || fail "the answer is not in the log: $(cat "$w/log")"
ok "claude: tokens, cost and the answer from the JSON result"
# sub-agent and helper-model calls are only in modelUsage (and in the cost): the larger token sum counts
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo '{"type":"result","subtype":"success","is_error":false,"result":"done","total_cost_usd":0.99,"usage":{"input_tokens":3000,"cache_creation_input_tokens":500,"cache_read_input_tokens":8000,"output_tokens":42,"output_tokens_details":{"thinking_tokens":12}},"modelUsage":{"claude-sonnet-5-5":{"inputTokens":9000,"outputTokens":1000,"cacheReadInputTokens":150000,"cacheCreationInputTokens":20000,"costUSD":0.9},"claude-haiku-5-5":{"inputTokens":1000,"outputTokens":100,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.09}}}'
STUB
l="$(run plan)"
[ "$(jq -c '.tok' <<<"$l")" = '{"i":10000,"o":1088,"r":12,"cr":150000,"cw":20000,"t":181100}' ] || fail "claude modelUsage tokens: $l"
[ "$(jq -c '.usd' <<<"$l")" = 0.99 ] || fail "claude modelUsage cost: $l"
ok "claude: modelUsage (sub-agents, helper models) counts when it has more tokens than usage"
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
[[ " $* " == *" --output-format json "* ]] || { echo "stub: no --output-format json" >&2; exit 2; }
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","total_cost_usd":0.00847,"usage":{"input_tokens":3000,"cache_creation_input_tokens":500,"cache_read_input_tokens":8000,"output_tokens":42,"output_tokens_details":{"thinking_tokens":12}}}'
STUB
l="$(run implement)"
[ "$(jq -c '.tok' <<<"$l")" = '{"i":200,"o":55,"r":30,"cr":1000,"cw":0,"t":1285}' ] || fail "opencode tokens: $l"
[ "$(jq -c 'has("usd")' <<<"$l")" = true ] || fail "usd missing: $l"
ok "opencode: tokens from the session database"
# a fallback adds both engines' tokens
printf '#!/usr/bin/env bash\nif [ "$1" = db ]; then echo "[{\\"i\\":10,\\"o\\":5,\\"r\\":0,\\"cr\\":0,\\"cw\\":0,\\"usd\\":0}]"; exit 0; fi\necho "Error: 503 Service Unavailable"; exit 1\n' > "$w/bin/opencode"
printf '#!/usr/bin/env bash\necho "Claude AI usage limit reached"; exit 1\n' > "$w/bin/claude"
l="$(run plan)"
[ "$(jq -c '.tok.t' <<<"$l")" = 15 ] || fail "fallback tokens: $l"
rm -f "$w/home/.local/share/opencode/opencode.db"
l="$(run implement)"
[ "$(jq -c 'has("tok")' <<<"$l")" = false ] || fail "tokens without a database: $l"
ok "no tokens known: the line has no tok"

# --- refused file edits (permission_denials of the Claude Code result -> out/agent-denied, implement and fix only) ------
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo '{"type":"result","subtype":"success","is_error":false,"result":"blocked","usage":{"input_tokens":1,"output_tokens":1},"permission_denials":[{"tool_name":"Edit","tool_input":{"file_path":".devcontainer/post-create.sh"}},{"tool_name":"Bash","tool_input":{"command":"gh pr list"}}]}'
STUB
chmod +x "$w/bin/claude"
printf 'AGENT_ENGINE_DEFAULT=claude\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
rm -f "$w/workspace/out/agent-denied"
run fix > /dev/null
[ "$(cat "$w/workspace/out/agent-denied" 2>/dev/null)" = ".devcontainer/post-create.sh" ] || fail "denied edit not recorded: $(cat "$w/workspace/out/agent-denied" 2>&1)"
ok "a refused Edit is recorded in out/agent-denied (the refused Bash call is not)"
printf '#!/usr/bin/env bash\necho '"'"'{"type":"result","subtype":"success","is_error":false,"result":"done","usage":{"input_tokens":1,"output_tokens":1},"permission_denials":[]}'"'"'\n' > "$w/bin/claude"
run implement > /dev/null
[ ! -e "$w/workspace/out/agent-denied" ] || fail "a later call without refusals left the marker"
printf '#!/usr/bin/env bash\necho '"'"'{"type":"result","subtype":"success","is_error":false,"result":"x","usage":{"input_tokens":1,"output_tokens":1},"permission_denials":[{"tool_name":"Edit","tool_input":{"file_path":"a"}}]}'"'"'\n' > "$w/bin/claude"
run review > /dev/null
[ ! -e "$w/workspace/out/agent-denied" ] || fail "a review recorded a refusal"
ok "a call without refusals clears the marker; other tasks (review) do not write it"

# edits that the LSP gate refused (paths in $FACTORY_LSP_GATE_DIR/refused-paths) are not a file protection: left out of out/agent-denied
mkdir -p "$w/gate"; printf '%s\n' "/workspace/repo/client.go" > "$w/gate/refused-paths"
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo '{"type":"result","subtype":"success","is_error":false,"result":"x","usage":{"input_tokens":1,"output_tokens":1},"permission_denials":[{"tool_name":"Edit","tool_input":{"file_path":"/workspace/repo/client.go"}},{"tool_name":"Edit","tool_input":{"file_path":"/workspace/repo/client.go"}}]}'
STUB
FACTORY_LSP_GATE_DIR="$w/gate" run fix > /dev/null
[ ! -e "$w/workspace/out/agent-denied" ] || fail "an edit refused by the LSP gate was recorded as protected: $(cat "$w/workspace/out/agent-denied")"
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo '{"type":"result","subtype":"success","is_error":false,"result":"x","usage":{"input_tokens":1,"output_tokens":1},"permission_denials":[{"tool_name":"Edit","tool_input":{"file_path":"/workspace/repo/client.go"}},{"tool_name":"Edit","tool_input":{"file_path":".devcontainer/post-create.sh"}}]}'
STUB
FACTORY_LSP_GATE_DIR="$w/gate" run fix > /dev/null
[ "$(cat "$w/workspace/out/agent-denied" 2>/dev/null)" = ".devcontainer/post-create.sh" ] || fail "a real protected file next to a gate refusal: $(cat "$w/workspace/out/agent-denied" 2>&1)"
ok "refusals of the LSP gate are not counted as protected files; a real protected file still is"

# --- Claude usage threshold (CLAUDE_MAX_5H_PCT / CLAUDE_MAX_7D_PCT, stubbed usage reading) ------------------------
key llm-slot.sh > "$w/config/llm-slot.sh"
mkdir -p "$w/tmp"; export TMPDIR="$w/tmp"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\nLLM_RATE_RETRIES=0\nCLAUDE_MAX_5H_PCT=50\nCLAUDE_MAX_7D_PCT=70\n' > "$w/config/routing.env"
printf '#!/usr/bin/env bash\nif [ "$1" = db ]; then echo "[]"; exit 0; fi\necho "opencode did the work"; head -c 600 /dev/zero | tr "\\0" x\n' > "$w/bin/opencode"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
touch "$w/claude-called"
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
cat "$w/warning" >&2 2>/dev/null
exit 0
STUB
chmod +x "$w/bin/opencode" "$w/bin/claude"
echo "You've used 65% of your weekly limit · resets Dec 2, 10am" > "$w/warning"
run plan > /dev/null
[ ! -s "$w/tmp/llm-block-claude" ] || fail "65% of the week (threshold 70%) blocked Claude"
echo "⚠ You've used 62% of your session limit · resets 3pm (Europe/Warsaw)" > "$w/warning"
run plan > /dev/null
u="$(cat "$w/tmp/llm-block-claude" 2>/dev/null || echo 0)"
[ "$u" -gt "$(date +%s)" ] && [ "$u" -le $(( $(date +%s) + 86400 )) ] || fail "62% of the 5-hour window did not block Claude until the reset: $u"
grep -q 'Claude usage: 62% of the 5h window (threshold 50%)' "$w/log" || fail "no usage line: $(cat "$w/log")"
rm -f "$w/claude-called"
l="$(run plan)"
[ ! -e "$w/claude-called" ] || fail "Claude was called above the threshold"
[ "$(jq -c '.ran' <<<"$l")" = '["claude (usage threshold)","opencode"]' ] || fail "no fallback to OpenCode above the threshold: $l $(cat "$w/run.out" "$w/log")"
grep -q 'Claude usage threshold reached until' "$w/log" || fail "no reset time in the log: $(cat "$w/log")"
ok "claude: at 62% of the 5-hour window (threshold 50%) no new Claude call until the reset, the task goes to OpenCode"
# The reading of the stream (rate_limit_event, no text warning at all) blocks Claude too, until the window's own resetsAt
rm -f "$w/tmp/llm-block-claude" "$w/warning" "$w/claude-called"
r5=$(( $(date +%s) + 7200 ))
printf 'CLAUDE_USAGE_STREAM=on\n' >> "$w/config/routing.env"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
touch "$w/claude-called"
echo '{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.66,"resetsAt":$r5},"seven_day":{"utilization":0.79,"resetsAt":$(( r5 + 100000 ))}}}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
exit 0
STUB
run plan > /dev/null
[ "$(cat "$w/tmp/llm-block-claude" 2>/dev/null || echo 0)" -ge "$r5" ] || fail "stream reading 66%/79% did not block Claude: $(cat "$w/tmp/llm-block-claude" 2>&1) $(cat "$w/log")"
[ "$(cat "$w/tmp/llm-block-claude")" -eq $(( r5 + 100000 )) ] || fail "the block is not until the later reset (week): $(cat "$w/tmp/llm-block-claude")"
rm -f "$w/claude-called"
l="$(run plan)"
[ ! -e "$w/claude-called" ] || fail "Claude was called above the threshold (stream reading)"
[ "$(jq -c '.ran' <<<"$l")" = '["claude (usage threshold)","opencode"]' ] || fail "no fallback after a stream reading: $l"
ok "claude: a stream reading above the thresholds (66% / 79%) blocks Claude until the reset of the window, no new call"
# the week resets before the 5-hour window (both over): the blocks run to the later reset, not the last applied one
rm -f "$w/tmp/llm-block-claude" "$w/tmp/llm-block-claude-soft"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo '{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.66,"resetsAt":$r5},"seven_day":{"utilization":0.79,"resetsAt":$(( r5 - 3600 ))}}}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
run plan > /dev/null
[ "$(cat "$w/tmp/llm-block-claude")" -eq "$r5" ] && [ "$(cat "$w/tmp/llm-block-claude-soft")" -eq "$r5" ] || fail "an earlier reset shortened the block: $(cat "$w/tmp/llm-block-claude") $(cat "$w/tmp/llm-block-claude-soft")"
ok "claude: with both windows over, hard and soft block run to the later reset"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo '{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.66,"resetsAt":$r5},"seven_day":{"utilization":0.79,"resetsAt":$r5}}}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
# a reading whose window has already reset blocks nothing (the call ran across the reset)
rm -f "$w/tmp/llm-block-claude"
sed -i "s/\"resetsAt\":[0-9]*/\"resetsAt\":$(( $(date +%s) - 60 ))/g" "$w/bin/claude"
run plan > /dev/null
[ ! -s "$w/tmp/llm-block-claude" ] || fail "an expired reading (resetsAt in the past) blocked Claude"
ok "claude: a stream reading of an already reset window blocks nothing"
# below the thresholds: no block
rm -f "$w/tmp/llm-block-claude"
sed -i "s/\"resetsAt\":[0-9]*/\"resetsAt\":$r5/g" "$w/bin/claude"
sed -i 's/"utilization":0.66/"utilization":0.30/; s/"utilization":0.79/"utilization":0.40/' "$w/bin/claude"
run plan > /dev/null
[ ! -s "$w/tmp/llm-block-claude" ] || fail "30%/40% blocked Claude"
ok "claude: a stream reading below the thresholds blocks nothing"
# a temporary threshold (CLAUDE_MAX_7D_PCT_TEMP until CLAUDE_MAX_PCT_TEMP_UNTIL): 79% of the week passes while it holds, blocks again after it
rm -f "$w/tmp/llm-block-claude" "$w/claude-called"
printf 'CLAUDE_MAX_7D_PCT_TEMP=90\nCLAUDE_MAX_PCT_TEMP_UNTIL=%s\n' "$(( $(date +%s) + 3600 ))" >> "$w/config/routing.env"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo '{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.10,"resetsAt":$r5},"seven_day":{"utilization":0.79,"resetsAt":$(( r5 + 100000 ))}}}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
run plan > /dev/null
[ ! -s "$w/tmp/llm-block-claude" ] || fail "79% of the week blocked Claude under the temporary 90% threshold"
sed -i "s/^CLAUDE_MAX_PCT_TEMP_UNTIL=.*/CLAUDE_MAX_PCT_TEMP_UNTIL=$(( $(date +%s) - 10 ))/" "$w/config/routing.env"
run plan > /dev/null
[ -s "$w/tmp/llm-block-claude" ] || fail "after the temporary threshold ended 79% of the week did not block (70% again)"
ok "claude: temporary weekly threshold 90% holds until its end, then 70% is back by itself"
unset TMPDIR

# --- usage-footer.sh --------------------------------------------------------------------------------------------
key usage-footer.sh | sed "s#/workspace/out#$w/out#g" > "$w/usage-footer.sh"; source "$w/usage-footer.sh"
mkdir -p "$w/out"
printf '%s\n' '{"task":"plan","engine":"claude","ran":["claude sonnet"],"rc":0,"s":75,"tok":{"i":3000,"o":30,"r":12,"cr":8000,"cw":500,"t":11542},"usd":0.0085}' \
  '{"task":"implement","engine":"opencode","ran":["opencode opencode-go/deepseek-v4.1-flash"],"rc":0,"s":372,"tok":{"i":200,"o":55,"r":30,"cr":1381000,"cw":0,"t":1381285},"usd":0}' \
  '{"task":"review","engine":"opencode","ran":["opencode m"],"rc":0,"s":5}' > "$w/out/agent-tasks.jsonl"
head -n 1 "$w/out/agent-tasks.jsonl" > "$w/out/plan-only.jsonl"
cp "$w/out/agent-tasks.jsonl" "$w/out/all.jsonl"; cp "$w/out/plan-only.jsonl" "$w/out/agent-tasks.jsonl"
f="$(usage_footer plan)"
grep -q '1 \?tokens\|11,542 tokens' <<<"$f" || fail "plan footer: $f"
grep -q 'plan claude sonnet 11,542' <<<"$f" || fail "plan footer task: $f"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f" | jq -c '[.t, .tasks]')" = '[11542,["plan"]]' ] || fail "plan marker: $f"
[ "$(cat "$w/out/usage-reported")" = 1 ] || fail "reported pointer"
cp "$w/out/all.jsonl" "$w/out/agent-tasks.jsonl"
f="$(usage_footer publish)"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f" | jq -c '[.t, .tasks]')" = '[1381285,["implement"]]' ] || fail "publish only the new tasks: $f"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f" | jq -c '[.run.t, .run.tasks]')" = '[1392827,["plan","implement"]]' ] || fail "marker run total (plan included): $f"
grep -q '1,392,827 tokens' <<<"$f" || fail "publish text sums every phase of the run (plan included): $f"
grep -q 'plan claude sonnet 11,542, implement opencode deepseek-v4.1-flash 1,381,285' <<<"$f" || fail "publish text lists the plan and implement tasks: $f"
grep -q 'list-price cost \$0.01' <<<"$f" || fail "publish cost includes the plan: $f"
f2="$(usage_footer publish)"
grep -q 'ai-factory:usage' <<<"$f2" && fail "second call of a stage repeats the marker"
grep -q '1,392,827 tokens' <<<"$f2" || fail "second call of a stage has the text: $f2"
[ -z "$(usage_footer review)" ] || fail "task without tokens: footer expected empty"
ok "footer: tokens per post, each task once, the marker once per stage"

# --- usage_footer_total: the footer of a description several runs worked on sums them ------------------------------
key usage-footer-total.sh | sed "s#/workspace/out#$w/out#g" > "$w/usage-footer-total.sh"; source "$w/usage-footer-total.sh"
printf '%s\n' '{"task":"plan","engine":"claude","ran":["claude sonnet"],"rc":0,"s":75,"tok":{"t":1000},"usd":0.2}' \
  '{"task":"implement","engine":"claude","ran":["claude sonnet"],"rc":0,"s":300,"tok":{"t":5000},"usd":0.37}' > "$w/out/agent-tasks.jsonl"
: > "$w/old1.md"
HOSTNAME=pr-comment-agent-aaaaa-publish-pod f1="$(HOSTNAME=issue-agent-r1-publish-pod usage_footer_total "$w/old1.md")"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f1" | jq -c '[(.runs | length), .run.t]')" = '[1,6000]' ] || fail "total: first run: $f1"
printf '%s\n' '{"task":"fix","engine":"claude","ran":["claude sonnet"],"rc":0,"s":100,"tok":{"t":2000},"usd":0.31}' > "$w/out/agent-tasks.jsonl"
printf 'text\n%s\n' "$f1" > "$w/old2.md"
f2="$(HOSTNAME=pr-comment-agent-bbbbb-publish-pod usage_footer_total "$w/old2.md")"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f2" | jq -c '[(.runs | length), .run.t, .run.usd]')" = '[2,8000,0.88]' ] || fail "total: second run adds to the first: $f2"
grep -q 'over 2 runs' <<<"$f2" && grep -q 'list-price cost \$0.88' <<<"$f2" && grep -q 'run 1: .*6,000 tokens' <<<"$f2" && grep -q 'run 2: 1m 40s, 2,000 tokens, \$0.31 (fix)' <<<"$f2" || fail "total text: $f2"
printf 'text\n%s\n' "$f2" > "$w/old3.md"
f3="$(HOSTNAME=pr-comment-agent-bbbbb-publish-pod usage_footer_total "$w/old3.md")"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f3" | jq -c '.runs | length')" = 2 ] || fail "total: the same run twice counted twice: $f3"
# a first-run footer of usage_footer (marker with `run` only) is the first entry
printf 'x\n<sub>x</sub>\n<!-- ai-factory:usage {"t":9,"run":{"t":500,"s":50,"usd":0.1,"tasks":["plan","implement"]}} -->\n' > "$w/old4.md"
f4="$(HOSTNAME=pr-comment-agent-ccccc-publish-pod usage_footer_total "$w/old4.md")"
[ "$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' <<<"$f4" | jq -c '[(.runs | length), .run.t]')" = '[2,2500]' ] || fail "total: marker of the first footer: $f4"
ok "footer total: every run of the pull request adds up, a repeated refresh of one run counts once"

# --- run_log_usage ----------------------------------------------------------------------------------------------
key run-log.sh > "$w/run-log.sh"; source "$w/run-log.sh"
cat > "$w/entries.jsonl" <<'EOF'
{"repo":"o/r","kind":"issue","number":12,"pipeline":"issue-agent","duration_s":100,"pr_url":"https://github.com/o/r/pull/13","tokens":{"i":10,"o":5,"r":1,"cr":100,"cw":0,"t":116,"usd":0.5}}
{"repo":"o/r","kind":"pr","number":13,"pipeline":"pr-review-agent","duration_s":20,"tokens":{"i":1,"o":1,"r":0,"cr":8,"cw":0,"t":10}}
{"repo":"o/r","kind":"pr","number":13,"pipeline":"pr-comment-agent","duration_s":30,"tokens":{"i":2,"o":2,"r":0,"cr":16,"cw":0,"t":20,"usd":0.25}}
{"repo":"o/r","kind":"pr","number":99,"pipeline":"pr-comment-agent","duration_s":5}
{"repo":"o/r","kind":"issue","number":12,"pipeline":"issue-comment-agent","duration_s":7}
EOF
u="$(run_log_usage "$w/entries.jsonl" o/r 12)"
[ "$(jq -c '.[0] | [.task, .runs, .s, .tokens.t, .tokens.usd]' <<<"$u")" = '["o/r#12",4,157,146,0.75]' ] || fail "issue 12: $u"
[ "$(jq -c '.[0].by_pipeline' <<<"$u")" = '{"issue-agent":116,"issue-comment-agent":0,"pr-comment-agent":20,"pr-review-agent":10}' ] || fail "by pipeline: $u"
[ "$(run_log_usage "$w/entries.jsonl" | jq -c 'map(.task)')" = '["o/r#12","o/r#pr99"]' ] || fail "all tasks"
ok "run_log_usage: issue + its pull request runs, orphan pull request on its own"

# --- run-log entry carries the run's tokens ---------------------------------------------------------------------
echo '{"metadata":{"name":"r","uid":"u","creationTimestamp":"2026-11-28T20:00:00Z"},"spec":{"pipelineRef":{"name":"issue-agent"},"params":[{"name":"repo-full-name","value":"o/r"},{"name":"issue","value":"12"}]},"status":{"startTime":"2026-11-28T20:05:00Z","completionTime":"2026-11-28T20:35:10Z","conditions":[{"status":"True"}]}}' > "$w/run.json"
jq -n '{items: [{metadata: {labels: {"tekton.dev/pipelineTask": "record-run"}}, status: {results: [{name: "summary", value: ({agents: [], tokens: {i: 1, o: 2, r: 0, cr: 3, cw: 0, t: 6, usd: 0.1}} | tojson)}]}}]}' > "$w/taskruns.json"
[ "$(run_log_entry "$w/run.json" "$w/taskruns.json" | jq -c .tokens.t)" = 6 ] || fail "entry tokens"
ok "run log entry has tokens"

# --- tool calls of the task (tool_calls_opencode / tool_calls_claude -> `tools` of the line in agent-tasks.jsonl) -------
mkdir -p "$w/home/.local/share/opencode" "$w/home/.claude/projects/p"
: > "$w/home/.local/share/opencode/opencode.db"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
: > "$w/oc-db.log"
cat > "$w/bin/opencode" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = db ]; then
  if [ -n "${OC_DB_LOG:-}" ]; then
    kind="usage"; [[ "$2" == *"from part"* ]] && kind="part"
    printf '%s|cwd=%s|cfg=%s|noproj=%s|noskills=%s\n' "$kind" "$PWD" "${OPENCODE_CONFIG:-}" "${OPENCODE_DISABLE_PROJECT_CONFIG:-}" "${OPENCODE_DISABLE_EXTERNAL_SKILLS:-}" >> "$OC_DB_LOG"
  fi
  if [[ "$2" == *"from part"* ]]; then
    echo '[{"tool":"read","st":"completed","input":"{\"filePath\":\"/w/admin/client.go\",\"offset\":10,\"limit\":50}","ms":12,"ob":1000},
      {"tool":"read","st":"completed","input":{"filePath":"/w/admin/client.go","offset":40},"ms":9},
      {"tool":"bash","st":"completed","input":{"command":"sed -n 1,20p admin/config.go"},"ms":30,"ob":300},{"tool":"lsp","st":"completed","input":{},"ms":5},{"tool":null}]'
  else echo '[{"i":1,"o":1,"r":0,"cr":0,"cw":0,"usd":0}]'; fi
  exit 0
fi
echo "opencode did the work"; head -c 600 /dev/zero | tr '\0' x
STUB
chmod +x "$w/bin/opencode"
l="$(OC_DB_LOG="$w/oc-db.log" run implement)"
[ "$(jq -c '.tools.n' <<<"$l")" = 4 ] || fail "tool count: $l"
[ "$(jq -c '.tools.by' <<<"$l")" = '{"bash":1,"lsp":1,"read":2}' ] || fail "tools by kind: $l"
[ "$(jq -c '.tools.reads' <<<"$l")" = '[{"f":"/w/admin/client.go","n":2}]' ] || fail "files read twice: $l"
[ "$(jq -c '.tools.out_chars' <<<"$l")" = '{"bash":300,"read":1000}' ] || fail "result sizes: $l"
[ "$(jq -c '.tools.bash_reads' <<<"$l")" = 1 ] || fail "sed -n in bash not counted: $l"
grep -qx "part|cwd=/|cfg=$w/config/opencode.json|noproj=true|noskills=true" "$w/oc-db.log" \
  || fail "tool_calls_opencode not isolated: $(cat "$w/oc-db.log")"
while IFS= read -r row; do
  case "$row" in
    *"|cwd=/|cfg=$w/config/opencode.json|noproj=true|noskills=true") ;;
    *) fail "opencode db call not isolated: $row" ;;
  esac
done < "$w/oc-db.log"
ok "opencode: tool calls from the session database, reads of the same file counted, db isolated from /"
# Claude Code: tool_use blocks of the session transcript written during the run
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo '{"type":"assistant","message":{"content":[{"type":"text","text":"x"},{"type":"tool_use","name":"Read","input":{"file_path":"/w/a.py"}},{"type":"tool_use","name":"Read","input":{"file_path":"/w/a.py"}},{"type":"tool_use","name":"Bash","input":{"command":"ls"}},{"type":"tool_use","name":"Bash","input":{"command":"go test ./... && sleep 5"}},{"type":"tool_use","name":"Monitor","input":{}}]}}' > "$w/home/.claude/projects/p/s.jsonl"
echo '{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"Permission to use Bash with command cat a.go has been denied."},{"type":"tool_result","is_error":true,"content":[{"type":"text","text":"Printing a source file through bash is not allowed here (cat a.go). Do not retry this command."}]},{"type":"tool_result","is_error":true,"content":"exit code 1: no such file"},{"type":"tool_result","content":"ok"}]}}' >> "$w/home/.claude/projects/p/s.jsonl"
echo '{"type":"result","subtype":"success","is_error":false,"result":"the plan","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
chmod +x "$w/bin/claude"
l="$(run plan)"
[ "$(jq -c '.tools.by' <<<"$l")" = '{"bash":2,"monitor":1,"read":2}' ] || fail "claude tools: $l"
[ "$(jq -c '[.tools.waits, .tools.denied]' <<<"$l")" = '[2,2]' ] || fail "claude waits (sleep, Monitor) and refused calls: $l"
[ "$(jq -c '.tools.reads[0]' <<<"$l")" = '{"f":"/w/a.py","n":2}' ] || fail "claude reads: $l"
ok "claude: tool calls from the session transcript"
rm -f "$w/home/.local/share/opencode/opencode.db"
l="$(run implement)"
[ "$(jq -c 'has("tools")' <<<"$l")" = false ] || fail "tools without a database: $l"
ok "no tool calls known: the line has no tools"
# a token in a bash command never reaches the run log
printf '#!/usr/bin/env bash\nif [ "$1" = db ]; then if [[ "$2" == *"from part"* ]]; then echo '"'"'[{"tool":"bash","st":"completed","input":{"command":"curl -H \\"Authorization: Bearer abcdefgh12345678\\" https://x"},"ms":1}]'"'"'; else echo "[]"; fi; exit 0; fi\necho ok; head -c 600 /dev/zero | tr "\\0" x\n' > "$w/bin/opencode"
: > "$w/home/.local/share/opencode/opencode.db"
l="$(run implement)"
grep -q abcdefgh12345678 <<<"$l" && fail "token in the run log line: $l"
[ "$(jq -c '.tools.bash_reads' <<<"$l")" = 0 ] || fail "curl counted as a file read: $l"
ok "tokens in bash commands are redacted"
# OpenCode starts no language server unless `lsp` is true (opencode.ai/docs/lsp: "If `lsp` is omitted, all LSP servers are disabled")
key opencode.json | jq -e '.lsp.typescript.command[0] == "typescript-language-server" and .lsp.typescript.initialization.tsserver.path == "/opt/factory/typescript/lib" and .permission.lsp == "allow"' >/dev/null || fail "opencode.json: typescript LSP override missing"
ok "opencode.json enables the language servers"
# Claude Code gets the LSP plugins of the image (--plugin-dir) and may call the LSP tool
key claude-settings.json | jq -e '.permissions.allow | index("LSP") != null' >/dev/null || fail "claude-settings.json: LSP not allowed"
for f in "$repo_root"/agents/lsp-plugins/*/.claude-plugin/plugin.json; do jq -e '.name and (.lspServers | length > 0)' "$f" >/dev/null || fail "bad LSP plugin manifest $f"; done
mkdir -p "$w/lsp-plugins/x/.claude-plugin" "$w/lsp-plugins/y/.claude-plugin" "$w/lsp-root/.claude-plugin"
echo '{"name":"x"}' > "$w/lsp-plugins/x/.claude-plugin/plugin.json"; echo '{"name":"y"}' > "$w/lsp-plugins/y/.claude-plugin/plugin.json"
echo '{"name":"r"}' > "$w/lsp-root/.claude-plugin/plugin.json"
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo "\$*" > "$w/claude-args"
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
chmod +x "$w/bin/claude"
FACTORY_LSP_PLUGINS="$w/lsp-plugins" run plan > /dev/null
grep -q -- "--plugin-dir $w/lsp-plugins/x" "$w/claude-args" && grep -q -- "--plugin-dir $w/lsp-plugins/y" "$w/claude-args" || fail "no --plugin-dir: $(cat "$w/claude-args")"
FACTORY_LSP_PLUGINS="$w/lsp-root" run plan > /dev/null
grep -q -- "--plugin-dir $w/lsp-root " "$w/claude-args" && [ "$(grep -o -- '--plugin-dir' "$w/claude-args" | wc -l)" = 1 ] || fail "root plugin: $(cat "$w/claude-args")"
FACTORY_LSP_PLUGINS="$w/none" run plan > /dev/null
grep -q -- "--plugin-dir" "$w/claude-args" && fail "--plugin-dir without the directory"
ok "claude: LSP plugins loaded with --plugin-dir, LSP tool allowed"
# The review of a pull request (AGENT_ISOLATED) runs no code from the repository's node_modules: no language servers, no LSP plugins
key opencode-isolated.json | jq -e '.lsp == false' >/dev/null || fail "opencode-isolated.json: lsp is not off"
[ "$(key opencode.json | jq -cS 'del(.lsp)')" = "$(key opencode-isolated.json | jq -cS 'del(.lsp)')" ] || fail "opencode-isolated.json differs from opencode.json by more than lsp"
FACTORY_LSP_PLUGINS="$w/lsp-plugins" AGENT_ISOLATED=1 run plan > /dev/null
grep -q -- "--plugin-dir" "$w/claude-args" && fail "--plugin-dir in an isolated run: $(cat "$w/claude-args")"
ok "isolated run: no language servers for OpenCode, no --plugin-dir for Claude Code"
# the review does not even see the lsp tool (it would answer with empty results while the servers are off)
printf '#!/usr/bin/env bash\nif [ "$1" = db ]; then echo "[]"; exit 0; fi\necho "LSP_TOOL=[${OPENCODE_EXPERIMENTAL_LSP_TOOL-unset}]" > "%s/oc-env"\necho ok; head -c 600 /dev/zero | tr "\\0" x\n' "$w" > "$w/bin/opencode"
chmod +x "$w/bin/opencode"
OPENCODE_EXPERIMENTAL_LSP_TOOL=true AGENT_ISOLATED=1 run implement > /dev/null
grep -qx 'LSP_TOOL=\[false\]' "$w/oc-env" || fail "isolated run still has the lsp tool: $(cat "$w/oc-env")"
OPENCODE_EXPERIMENTAL_LSP_TOOL=true run implement > /dev/null
grep -qx 'LSP_TOOL=\[true\]' "$w/oc-env" || fail "normal run lost the lsp tool: $(cat "$w/oc-env")"
ok "isolated run: OPENCODE_EXPERIMENTAL_LSP_TOOL emptied, normal run keeps it"
echo "usage test passed"
