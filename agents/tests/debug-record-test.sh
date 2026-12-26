#!/usr/bin/env bash
# Test of the debug record of the agent tasks: agent-run.sh copies the session of the engine to out/debug with long strings cut and
# secrets scrubbed (the step's own secret values and token shapes); the upload step of record-run scrubs again and PUTs gzip files into
# the bucket of the run log, only files with the names agent-run.sh writes. Engines and curl are stubs. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }

mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home/.local/share/opencode/log" "$w/home/.claude/projects/p" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
key debug-scrub.sh > "$w/config/debug-scrub.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
: > "$w/home/.local/share/opencode/opencode.db"
echo "provider error 429 ... lsp gopls started" > "$w/home/.local/share/opencode/log/run.log"
touch -d "+1 hour" "$w/home/.local/share/opencode/log/run.log"  # newer than the call whatever the second it starts in
long="$(head -c 9000 /dev/zero | tr '\0' x)"
# The exported session: reasoning, a long tool result, an lsp call, 60 more tool calls (over 196608 bytes in all), the answer
jq -n --arg long "$long" --arg filler "$(head -c 5000 /dev/zero | tr '\0' y)" '{info: {id: "ses_abc1", title: "t"}, messages: [{info: {role: "assistant", id: "m1"}, parts: ([
  {type: "reasoning", text: "think with token sk-ABCDEFGHIJKLMNOPQRSTUV and key SECRETVALUE12345 and agy AGYAUTHSECRET98765"},
  {type: "tool", tool: "read", state: {status: "completed", input: {filePath: "/a.go"}, output: $long}},
  {type: "tool", tool: "lsp", state: {status: "completed", input: {operation: "hover"}, output: "ok"}}]
  + [range(60) | {type: "tool", tool: "bash", state: {status: "completed", input: {command: "ls"}, output: $filler}}]
  + [{type: "text", text: "final answer"}])}]}' > "$w/export.tmp"
[ "$(wc -c < "$w/export.tmp")" -gt 196608 ] || fail "the exported session is too small to show the pipe cut"
# Stub of OpenCode 1.19.6: `db` answers the session query and (as fallback) the rows; `export <id>` prints the session like the real one,
# and like the real one it writes only 196608 bytes when stdout is a pipe (checked with 1.19.6: the process exits before the pipe is flushed)
: > "$w/oc-calls.log"
cat > "$w/bin/opencode" <<STUB
#!/usr/bin/env bash
if [ "\$1" = db ]; then
  printf 'db|cwd=%s|cfg=%s|noproj=%s|noskills=%s|q=%s\n' "\$PWD" "\${OPENCODE_CONFIG:-}" "\${OPENCODE_DISABLE_PROJECT_CONFIG:-}" "\${OPENCODE_DISABLE_EXTERNAL_SKILLS:-}" "\${2:0:30}" >> "$w/oc-calls.log"
  if [[ "\$2" == *"distinct session_id"* ]]; then echo '[{"session_id":"ses_abc1"}]'
  elif [[ "\$2" == *"union all select 'part'"* ]]; then echo '[{"k":"message","t":1,"id":"m1","s":"ses_abc1","data":"{\"role\":\"assistant\"}"}]'
  elif [[ "\$2" == *"from part"* ]]; then echo '[]'
  else echo '[]'; fi
  exit 0
fi
if [ "\$1" = export ]; then
  printf 'export|cwd=%s|cfg=%s|noproj=%s|noskills=%s\n' "\$PWD" "\${OPENCODE_CONFIG:-}" "\${OPENCODE_DISABLE_PROJECT_CONFIG:-}" "\${OPENCODE_DISABLE_EXTERNAL_SKILLS:-}" >> "$w/oc-calls.log"
  [ -z "\${OC_FAIL_EXPORT:-}" ] || exit 1
  [ "\$2" = ses_abc1 ] || exit 1
  echo "Exporting session: \$2" >&2
  if [ -p /dev/stdout ]; then head -c 196608 "$w/export.tmp"; else cat "$w/export.tmp"; fi
  exit 0
fi
echo "opencode did the work"; head -c 600 /dev/zero | tr '\0' x
STUB
chmod +x "$w/bin/opencode"
run() { # <task>
  : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"
  (cd "$w/repo" && PATH="$w/bin:$PATH" HOME="$w/home" OPENCODE_API_KEY=SECRETVALUE12345 CLAUDE_CODE_OAUTH_TOKEN=x AGY_AUTH=AGYAUTHSECRET98765 AGENT_STALL_MINUTES=0 \
    bash "$w/agent-run.sh" "$1" 60 "$w/log" prompt > "$w/run.out" 2>&1) || true
}
run implement
f="$w/workspace/out/debug/implement-opencode.jsonl"
[ -s "$f" ] || fail "no debug record: $(cat "$w/run.out")"
grep -q SECRETVALUE12345 "$f" && fail "the step's own secret value is in the record"
grep -q AGYAUTHSECRET98765 "$f" && fail "AGY_AUTH value is in the record"
grep -q 'and agy \[redacted\]' "$f" || fail "AGY_AUTH was not replaced with [redacted]"
grep -q 'sk-ABCDEFGHIJKLMNOP' "$f" && fail "a token shape is in the record"
grep -q 'redacted' "$f" || fail "nothing was scrubbed: $(head -c 300 "$f")"
grep -q 'think with token' "$f" || fail "the reasoning part is missing"
grep -q '"tool":"lsp"' "$f" && grep -q '"operation":"hover"' "$f" || fail "the lsp call (tool name and input) is missing"
grep -q 'final answer' "$f" || fail "the last text part is missing (the export was cut)"
[ "$(jq -c 'select(.k == "debug-summary") | [.sessions_found, .sessions_exported, .parts_by_type.tool]' "$f")" = '[1,1,62]' ] \
  || fail "summary line: $(grep debug-summary "$f")"
grep -q 'cut, 9000 characters' "$f" || fail "long string not cut"
[ -s "$w/workspace/out/debug/implement-opencode.log" ] || fail "no engine log"
grep -q "^db|cwd=/|cfg=$w/config/opencode.json|noproj=true|noskills=true|q=select distinct session_id" "$w/oc-calls.log" \
  || fail "debug_save_opencode session db query not isolated: $(cat "$w/oc-calls.log")"
grep -qx "export|cwd=/|cfg=$w/config/opencode.json|noproj=true|noskills=true" "$w/oc-calls.log" \
  || fail "debug_save_opencode export not isolated: $(cat "$w/oc-calls.log")"
: > "$w/oc-calls.log"
OC_FAIL_EXPORT=1 run implement
grep -q "^db|cwd=/|cfg=$w/config/opencode.json|noproj=true|noskills=true|q=select 'message' as k" "$w/oc-calls.log" \
  || fail "debug_save_opencode fallback db query not isolated: $(cat "$w/oc-calls.log")"
ok "opencode: session rows scrubbed (incl. AGY_AUTH) and cut, reasoning kept, db/export isolated from /, engine log saved"

# Claude Code: the transcript written during the call
cat > "$w/bin/claude" <<STUB
#!/usr/bin/env bash
echo '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Bearer abcdefghijklmnopqrstuvwx why"},{"type":"tool_use","name":"Read","input":{"file_path":"/w/a.py"}}]}}' > "$w/home/.claude/projects/p/s.jsonl"
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
chmod +x "$w/bin/claude"
run plan
c="$w/workspace/out/debug/plan-claude.jsonl"
[ -s "$c" ] && grep -q 'why' "$c" && ! grep -q abcdefghijklmnopqrstuvwx "$c" || fail "claude record: $(cat "$c" 2>/dev/null)"
ok "claude: transcript with thinking, bearer value scrubbed"

# agy (A6): the prompt, the result of the call and the session file it wrote, scrubbed; no credential file of agy read
mkdir -p "$w/home/.gemini/antigravity" "$w/agyauth"; echo '{"refresh":"x"}' > "$w/agyauth/token.json"
AGY_AUTH_B64="$(tar -czf - -C "$w/agyauth" token.json | base64 -w0)"
cat > "$w/bin/agy" <<STUB
#!/usr/bin/env bash
case "\$*" in *"-p /usage"*) echo '{}'; exit 0 ;; esac
echo '{"step":"Bearer abcdefghijklmnopqrstuvwx agy step","tool":"read"}' > "$w/home/.gemini/antigravity/session-1.json"
echo '{"refresh_token":"NOTTHISONE"}' > "$w/home/.gemini/antigravity/oauth-token.json"
echo '{"status":"SUCCESS","response":"agy did the work","num_turns":2,"usage":{"input_tokens":5,"output_tokens":3}}'
STUB
chmod +x "$w/bin/agy"
: > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"; rm -rf "$w/workspace/out/debug"
(cd "$w/repo" && PATH="$w/bin:$PATH" HOME="$w/home" AGY_AUTH="$AGY_AUTH_B64" AGENT_ENGINE_FIXED=agy AGENT_STALL_MINUTES=0 \
  bash "$w/agent-run.sh" implement 60 "$w/log" "do the task Bearer abcdefghijklmnopqrstuvwx" > "$w/run.out" 2>&1) || true
a="$w/workspace/out/debug/implement-agy.jsonl"
[ -s "$a" ] || fail "no agy record: $(cat "$w/run.out")"
grep -q '"k":"agy-result"' "$a" && grep -q 'agy did the work' "$a" || fail "agy result missing: $(head -c 400 "$a")"
grep -q 'agy step' "$a" && grep -q '"k":"session-file"' "$a" || fail "agy session file missing: $(head -c 600 "$a")"
grep -q 'NOTTHISONE' "$a" && fail "a credential file of agy was read"
grep -q abcdefghijklmnopqrstuvwx "$a" && fail "token in the agy record"
[ -s "$w/workspace/out/debug/implement-prompt-agy.log" ] || fail "no agy prompt record"
ok "agy: prompt, result and session file saved, credential files skipped, scrubbed"

# AGENT_DEBUG=0
rm -rf "$w/workspace/out/debug"; echo AGENT_DEBUG=0 >> "$w/config/routing.env"
run implement
[ ! -e "$w/workspace/out/debug" ] || fail "AGENT_DEBUG=0 still wrote a record"
ok "AGENT_DEBUG=0 writes nothing"

# --- upload step of record-run --------------------------------------------------------------------------------------
python3 - "$repo_root/tekton/task-record-run.yaml" "$w/upload.sh" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
step = [s for s in d["spec"]["steps"] if s["name"] == "debug-upload"][0]
open(sys.argv[2], "w").write(step["script"])
PY
sed -i -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" "$w/upload.sh"
key run-log.sh > "$w/config/run-log.sh"
mkdir -p "$w/workspace/out/debug"
echo '{"a":"Bearer abcdefghijklmnopqrstuvwx"}' > "$w/workspace/out/debug/plan-claude.jsonl"
echo x > "$w/workspace/out/debug/evil.txt"; echo y > "$w/workspace/out/debug/Plan-claude.jsonl"
cat > "$w/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${@: -1}"; echo "$url" >> "$CURL_LOG"
file="$(printf '%s\n' "$@" | grep '^@' | head -n 1 | cut -c2-)"
gzip -dc "$file" > "$CURL_LOG.body" 2>/dev/null || true
printf '%s' 200
STUB
chmod +x "$w/bin/curl"
export CURL_LOG="$w/curl.log"; : > "$CURL_LOG"
env PATH="$w/bin:$PATH" RUN_UID=11111111-2222-3333-4444-555555555555 RUN_LOG_URL=https://acc.r2.example/bucket RUN_LOG_ACCESS_KEY_ID=a \
  RUN_LOG_SECRET_ACCESS_KEY=b bash "$w/upload.sh" > "$w/upload.out" 2>&1 || fail "upload step failed: $(cat "$w/upload.out")"
[ "$(wc -l < "$CURL_LOG")" = 1 ] || fail "expected one PUT, got: $(cat "$CURL_LOG")"
# The verify step's own record is uploaded too (and scrubbed), other names stay refused
echo '{"why":"Bearer abcdefghijklmnopqrstuvwx"}' > "$w/workspace/out/debug/verify-attempts.jsonl"; echo z > "$w/workspace/out/debug/verify-attempts.txt"
: > "$CURL_LOG"
env PATH="$w/bin:$PATH" RUN_UID=11111111-2222-3333-4444-555555555555 RUN_LOG_URL=https://acc.r2.example/bucket RUN_LOG_ACCESS_KEY_ID=a \
  RUN_LOG_SECRET_ACCESS_KEY=b bash "$w/upload.sh" > "$w/upload.out" 2>&1 || fail "upload step failed: $(cat "$w/upload.out")"
grep -q '/11111111-2222-3333-4444-555555555555/verify-attempts.jsonl.gz$' "$CURL_LOG" || fail "verify-attempts not uploaded: $(cat "$CURL_LOG")"
grep -q 'verify-attempts.txt' "$CURL_LOG" && fail "other verify-attempts name uploaded"
grep -q abcdefghijklmnopqrstuvwx "$CURL_LOG.body" && fail "token in verify-attempts uploaded"
rm -f "$w/workspace/out/debug/verify-attempts.jsonl" "$w/workspace/out/debug/verify-attempts.txt"; : > "$CURL_LOG"
env PATH="$w/bin:$PATH" RUN_UID=11111111-2222-3333-4444-555555555555 RUN_LOG_URL=https://acc.r2.example/bucket RUN_LOG_ACCESS_KEY_ID=a \
  RUN_LOG_SECRET_ACCESS_KEY=b bash "$w/upload.sh" > "$w/upload.out" 2>&1 || fail "upload step failed"
grep -q '/debug/[0-9/]*/11111111-2222-3333-4444-555555555555/plan-claude.jsonl.gz$' "$CURL_LOG" || fail "key: $(cat "$CURL_LOG")"
grep -q abcdefghijklmnopqrstuvwx "$CURL_LOG.body" && fail "token uploaded"
ok "upload: only agent-run.sh's names, scrubbed again, key under the run's uid"
: > "$CURL_LOG"
env PATH="$w/bin:$PATH" RUN_UID=11111111-2222-3333-4444-555555555555 bash "$w/upload.sh" > "$w/upload.out" 2>&1 || fail "no-bucket case failed"
[ ! -s "$CURL_LOG" ] || fail "uploaded without a bucket"
ok "upload: no bucket, nothing happens and the step does not fail"

# --- private keys over several lines (plain-text log) and on one line (jsonl) ------------------------------------------------------
source "$w/config/debug-scrub.sh"
printf 'before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAxxxxxxxxxxxxxxxx\nyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\n-----END RSA PRIVATE KEY-----\nafter one\nafter two\n' | debug_scrub_patterns > "$w/pem.out"
grep -q 'MIIEow\|yyyyyyyy' "$w/pem.out" && fail "key body left in the log: $(cat "$w/pem.out")"
[ "$(cat "$w/pem.out")" = "$(printf 'before\n[redacted private key]\nafter one\nafter two')" ] || fail "text around the key changed: $(cat "$w/pem.out")"
printf '{"o":"-----BEGIN PRIVATE KEY-----\\nAAAAAAAAAAAAAAAAAAAA\\n-----END PRIVATE KEY-----"}\n{"next":"kept"}\n' | debug_scrub_patterns > "$w/pem.out"
grep -q AAAAAAAAAA "$w/pem.out" && fail "key left on a jsonl line: $(cat "$w/pem.out")"
grep -q '"next":"kept"' "$w/pem.out" || fail "the line after a one-line key was swallowed: $(cat "$w/pem.out")"
printf 'x\n-----BEGIN PRIVATE KEY-----\nBBBBBBBBBBBBBBBBBBBB\ncut here, no END\n' | debug_scrub_patterns > "$w/pem.out"
grep -q BBBBBBBBBB "$w/pem.out" && fail "unterminated key left: $(cat "$w/pem.out")"
ok "private keys: several lines, one jsonl line (next line kept), no END line"

# --- the run uid reaches the upload step: $(context.pipelineRun.uid) exists only in a Pipeline, never inside a Task --------------------
python3 - "$repo_root" <<'PY'
import glob, sys, yaml
root = sys.argv[1]
task = open(root + "/tekton/task-record-run.yaml").read()
assert "context.pipelineRun" not in task.replace("# ", "").split("steps:")[1], "a Task step uses a Pipeline variable"
d = yaml.safe_load(task)
assert any(p["name"] == "run-uid" for p in d["spec"]["params"]), "record-run has no param run-uid"
env = {e["name"]: e for s in d["spec"]["steps"] for e in s.get("env", [])}
assert env["RUN_UID"]["value"] == "$(params.run-uid)", env["RUN_UID"]
n = 0
for f in glob.glob(root + "/tekton/pipeline-*.yaml"):
    p = yaml.safe_load(open(f))
    rr = [t for t in p["spec"].get("finally", []) + p["spec"]["tasks"] if t["name"] == "record-run"]
    assert len(rr) == 1, f
    ps = {x["name"]: x["value"] for x in rr[0].get("params", [])}
    assert ps.get("run-uid") == "$(context.pipelineRun.uid)", (f, ps)
    n += 1
assert n == 6, n
PY
ok "every pipeline hands the run uid to record-run as a param"
echo "debug record test passed"
