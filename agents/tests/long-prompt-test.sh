#!/usr/bin/env bash
# Long prompts (mm #6985: a PR conversation with CI logs; "setsid: Argument list too long", exit 126, then the run ended as
# Completed with no comment). A prompt over 200 KiB reaches both engines whole on stdin and never as an argument; the
# pipelines hand it to agent-run.sh on stdin too; an engine that does not start (exit 126/127) is named correctly, recorded for
# report-failure and fails the step. Engines are stubs. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
printf 'LLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
# 250 KiB, more than the kernel's limit of one argument (MAX_ARG_STRLEN, 128 KiB), with a marker at both ends
prompt="$(printf 'START-OF-PROMPT\n'; head -c 256000 /dev/zero | tr '\0' x; printf '\nEND-OF-PROMPT')"
[ "${#prompt}" -gt 204800 ] || fail "test prompt too short"
# The stubs keep their stdin and the size of their arguments
stub() { printf '#!/usr/bin/env bash\necho "$0" >> "%s/calls"\nprintf "%%s" "$*" | wc -c > "%s/argv-bytes"\ncat > "%s/stdin"\n%s\n' "$w" "$w" "$w" "$2" > "$w/bin/$1"; chmod +x "$w/bin/$1"; }
stub claude 'echo "{\"type\":\"result\",\"result\":\"claude ran\"}"'
stub opencode 'head -c 600 /dev/zero | tr "\\0" x'
run() { # <engine> [env...]: the implement task with the long prompt on stdin, as the pipelines call it
  local engine="$1"; shift
  : > "$w/calls"; rm -f "$w/stdin" "$w/argv-bytes" "$w/workspace/out/engine-start-failed.txt"; : > "$w/log"; rc=0
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ENGINE_FIXED="$engine" AGENT_NO_FALLBACK=1 "$@" \
    bash "$w/agent-run.sh" implement 60 "$w/log" - <<<"$prompt" > /dev/null 2>&1) || rc=$?
}
for engine in claude opencode; do
  run "$engine"
  [ "$rc" = 0 ] || fail "$engine with a 250 KiB prompt: rc $rc, log: $(tail -n 5 "$w/log")"
  grep -q '^START-OF-PROMPT' "$w/stdin" && grep -q 'END-OF-PROMPT' "$w/stdin" || fail "$engine did not get the whole prompt on stdin"
  [ "$(wc -c < "$w/stdin")" -ge 256000 ] || fail "$engine got a cut prompt: $(wc -c < "$w/stdin") bytes"
  [ "$(cat "$w/argv-bytes")" -lt 4096 ] || fail "$engine got the prompt in its arguments ($(cat "$w/argv-bytes") bytes)"
  ok "$engine: a 250 KiB prompt arrives whole on stdin, not in argv"
done
# The old form still works for a short prompt given as the argument
: > "$w/log"; (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN=t AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 \
  bash "$w/agent-run.sh" implement 60 "$w/log" "short prompt" > /dev/null 2>&1 < /dev/null) || fail "short prompt as argument"
[ "$(head -n 1 "$w/stdin")" = "short prompt" ] && ok "a prompt given as the argument still reaches the engine on stdin" || fail "short prompt: $(cat "$w/stdin")"

# An engine that cannot start: exit 126, named correctly, recorded for report-failure
# (an interpreter that does not exist: exec fails like it did with the too long argument; timeout(1) says 127)
# Only the stubs and the system tools on PATH, so no real claude elsewhere on PATH takes over
printf '#!/nonexistent/interpreter\n' > "$w/bin/claude"; chmod +x "$w/bin/claude"
run claude PATH="$w/bin:/usr/bin:/bin"
[ "$rc" = 127 ] || fail "claude cannot start: rc $rc, log: $(tail -n 5 "$w/log")"
grep -q '^claude .* exited with 127' "$w/log" && ! grep -q '^opencode exited' "$w/log" || fail "the message must name claude: $(grep 'exited with' "$w/log")"
grep -q "^implement (exit 127): " "$w/workspace/out/engine-start-failed.txt" && grep -qiE "failed to (run|execute)|no such file" "$w/workspace/out/engine-start-failed.txt" || fail "engine-start-failed.txt: $(cat "$w/workspace/out/engine-start-failed.txt" 2>/dev/null)"
ok "an engine that does not start: exit 127, the log names claude, engine-start-failed.txt for report-failure"

# The pipelines: no agent-run.sh call passes a prompt variable as an argument, and every call that goes on after a failure
# stops on 126/127
calls="$(grep -h 'bash /config/agent-run.sh' "$repo_root"/tekton/*.yaml)"
[ "$(grep -c . <<<"$calls")" -ge 10 ] || fail "agent-run.sh calls not found"
! grep -E 'agent-run\.sh [^<]*"\$\{?[A-Z_]*PROMPT' <<<"$calls" || fail "a prompt is passed as an argument"
grep -v -- '- <<<"\$[A-Z_]*PROMPT"' <<<"$calls" && fail "a call does not read its prompt from stdin" || true
# (the review's retry loop catches the code in RC, tries the next engine and in the end exits with that code)
grep '||' <<<"$calls" | grep -v '|| RC=\$?' | grep -v '126|127) echo "The agent engine did not start' && fail "a call goes on after an engine that did not start" || true
ok "pipelines: prompts go to agent-run.sh on stdin, an engine that did not start fails the step"

# The same in a step: the caller snippet fails on 126 and goes on after an ordinary failure
snippet="$(grep -h 'bash /config/agent-run.sh implement 65m' "$repo_root/tekton/pipeline-issue-agent.yaml" | sed 's/^ *//')"
for code in 126 1 124 0; do
  printf '#!/usr/bin/env bash\ncat > /dev/null; exit %s\n' "$code" > "$w/config/agent-run.sh"
  out="$(PROMPT="a prompt" bash -c "set -u; ${snippet//\/config\//$w/config/}; echo after" 2>&1)" && src=0 || src=$?
  case "$code" in
    126|1) [ "$src" = 1 ] && ! grep -q after <<<"$out" || fail "$code must fail the step: $out" ;;
    *) [ "$src" = 0 ] && grep -q after <<<"$out" || fail "exit $code must go on: $out" ;;
  esac
done
ok "caller: any exit but 0 and 124 fails the step, a time limit goes on"
echo "long-prompt-test: all passed"
