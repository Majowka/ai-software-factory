#!/usr/bin/env bash
# OPENCODE_CTX_COMPACT_<TASK> and OPENCODE_CTX_COMPACT_AB_PERCENT of agent-run.sh: the paid OpenCode model gets limit.input (so
# it compacts at that many tokens) through OPENCODE_CONFIG_CONTENT for the share of runs that the hash of the run uid picks;
# the arm is `ctx` of the task line.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin"
for f in agent-run.sh agent-policy.sh; do
  sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" "$repo_root/agents/agent-config/$f" > "$w/${f}.tmp"
done
mv "$w/agent-run.sh.tmp" "$w/agent-run.sh"; mv "$w/agent-policy.sh.tmp" "$w/config/agent-policy.sh"
# the stub records the inline config of `opencode run`; every other call (opencode db ...) prints nothing
printf '#!/usr/bin/env bash\n[ "${1:-}" = run ] || exit 0\nprintf "%%s\\n" "${OPENCODE_CONFIG_CONTENT:-none}" >> %s/cfg\necho ok\n' "$w" > "$w/bin/opencode"
printf '#!/usr/bin/env bash\nshift\n"$@"\n' > "$w/bin/timeout"; chmod +x "$w/bin/"*
run() { # <task> <routing.env content> <run uid>
  : > "$w/cfg"; rm -f "$w/workspace/out/agent-tasks.jsonl"; printf '%s\n' "AGENT_ENGINE_DEFAULT=opencode" "$2" > "$w/config/routing.env"
  PATH="$w/bin:$PATH" FACTORY_RUN_UID="$3" OPENCODE_API_KEY=x AGENT_NO_FALLBACK=1 bash "$w/agent-run.sh" "$1" 2m "$w/log" prompt > /dev/null 2>&1 || true
}
M="OPENCODE_MODEL=opencode-go/deepseek-v4.1-flash"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(jq -r '.provider["opencode-go"].models["deepseek-v4.1-flash"].limit.input' "$w/cfg")" = 220000 ] || fail "limit.input not passed: $(cat "$w/cfg")"
[ "$(jq -r .compaction.reserved "$w/cfg")" = 20000 ] || fail "reserved missing: $(cat "$w/cfg")"
[ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = 200000 ] || fail "run log lacks the ctx arm"
ok "configured task gets the ceiling and the run log arm"
run fix "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(cat "$w/cfg")" = none ] && [ "$(jq -r '.ctx // "none"' "$w/workspace/out/agent-tasks.jsonl")" = none ] || fail "another task got a ceiling: $(cat "$w/cfg")"
ok "a task that is not configured is left alone"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_AB_PERCENT=bogus" run-a
[ "$(cat "$w/cfg")" = none ] && [ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = off ] || fail "a bad percentage must turn the ceiling off"
ok "a bad percentage turns the ceiling off"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=1000" run-a
[ "$(cat "$w/cfg")" = none ] || fail "a ceiling below 50000 must be ignored"
ok "an absurdly low ceiling is ignored"
run implement "OPENCODE_MODEL=opencode-go/some-other-model
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(cat "$w/cfg")" = none ] && [ "$(jq -r '.ctx // "none"' "$w/workspace/out/agent-tasks.jsonl")" = none ] || fail "another model must keep its own limits"
ok "another model is left alone"
on=0; off=0
for i in $(seq 1 24); do
  run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_AB_PERCENT=50" "uid-$i"
  case "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" in 200000) on=$((on+1)) ;; off) off=$((off+1)) ;; esac
done
[ "$on" -gt 3 ] && [ "$off" -gt 3 ] || fail "A/B 50% gave on=$on off=$off"
ok "A/B split: on=$on off=$off"
