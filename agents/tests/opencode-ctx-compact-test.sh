#!/usr/bin/env bash
# OPENCODE_CTX_COMPACT_<TASK> of agent-run.sh: the paid OpenCode model gets limit.input (so it compacts at that many tokens)
# through OPENCODE_CONFIG_CONTENT; OPENCODE_CTX_COMPACT_LOW / _LOW_PERCENT: a lower ceiling for a share of the runs (also Free), arm = `ctx` of the task line.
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
  PATH="$w/bin:$PATH" TMPDIR="$w" FACTORY_RUN_UID="$3" OPENCODE_API_KEY=x AGENT_NO_FALLBACK=1 bash "$w/agent-run.sh" "$1" 2m "$w/log" prompt > /dev/null 2>&1 || true
}
M="OPENCODE_MODEL=opencode-go/deepseek-v4.1-flash"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(jq -r '.provider["opencode-go"].models["deepseek-v4.1-flash"].limit.input' "$w/cfg")" = 220000 ] || fail "limit.input not passed: $(cat "$w/cfg")"
[ "$(jq -r .compaction.reserved "$w/cfg")" = 20000 ] || fail "reserved missing: $(cat "$w/cfg")"
ok "configured task gets the ceiling"
run fix "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(cat "$w/cfg")" = none ] || fail "another task got a ceiling: $(cat "$w/cfg")"
ok "a task that is not configured is left alone"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=1000" run-a
[ "$(cat "$w/cfg")" = none ] || fail "a ceiling below 50000 must be ignored"
ok "an absurdly low ceiling is ignored"
run implement "OPENCODE_MODEL=opencode-go/some-other-model
OPENCODE_CTX_COMPACT_IMPLEMENT=200000" run-a
[ "$(cat "$w/cfg")" = none ] || fail "another model must keep its own limits"
ok "another model is left alone"

run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_LOW=100000
OPENCODE_CTX_COMPACT_LOW_PERCENT=100" run-a
[ "$(jq -r '.provider["opencode-go"].models["deepseek-v4.1-flash"].limit.input' "$w/cfg")" = 120000 ] && [ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = 100000 ] || fail "LOW at 100% not applied: $(cat "$w/cfg")"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_LOW=100000
OPENCODE_CTX_COMPACT_LOW_PERCENT=0" run-a
[ "$(jq -r '.provider["opencode-go"].models["deepseek-v4.1-flash"].limit.input' "$w/cfg")" = 220000 ] && [ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = 200000 ] || fail "LOW at 0% must keep 200k: $(cat "$w/cfg")"
run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_LOW=1000
OPENCODE_CTX_COMPACT_LOW_PERCENT=bogus" run-a
[ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = 200000 ] || fail "a bad LOW or percentage must keep 200k"
ok "LOW ceiling: 100% = 100k arm, 0% and bad values keep 200k"
on=0; off=0
for i in $(seq 1 24); do
  run implement "$M
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_LOW=100000
OPENCODE_CTX_COMPACT_LOW_PERCENT=50" "uid-$i"
  case "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" in 100000) on=$((on+1)) ;; 200000) off=$((off+1)) ;; esac
done
[ "$on" -gt 3 ] && [ "$off" -gt 3 ] || fail "50% split gave low=$on base=$off"
ok "50% split: low=$on base=$off"
# Free: no ceiling of its own; only the LOW arm gets one, with small_model kept
printf '1.2.3.4' > "$w/opencode-free-egress-ip"
for pct in 100 0; do
  run implement "AGENT_ENGINE_IMPLEMENT=opencode-free
OPENCODE_CTX_COMPACT_IMPLEMENT=200000
OPENCODE_CTX_COMPACT_LOW=100000
OPENCODE_CTX_COMPACT_LOW_PERCENT=$pct" run-a
  if [ "$pct" = 100 ]; then
    [ "$(jq -r '.provider.opencode.models["deepseek-v4.1-flash-free"].limit.input' "$w/cfg")" = 120000 ] && [ "$(jq -r .small_model "$w/cfg")" = opencode/deepseek-v4.1-flash-free ] \
      && [ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = 100000 ] || fail "Free LOW arm: $(cat "$w/cfg")"
  else
    [ "$(jq -r '.small_model' "$w/cfg")" = opencode/deepseek-v4.1-flash-free ] && [ "$(jq -r '.provider // "none"' "$w/cfg")" = none ] \
      && [ "$(jq -r .ctx "$w/workspace/out/agent-tasks.jsonl")" = off ] || fail "Free control arm: $(cat "$w/cfg")"
  fi
done
ok "Free: the LOW arm gets the ceiling (small_model kept), the control arm none"
