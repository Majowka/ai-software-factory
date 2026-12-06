#!/usr/bin/env bash
# FACTORY_CLAUDE_EFFORT_<TASK>[_<SIZE>] and FACTORY_CLAUDE_EFFORT_AB_PERCENT of agent-run.sh: `claude --effort <level>` for the share of runs that the hash of the run uid picks,
# the other arm runs on the default; the arm is `effort` of the task line in agent-tasks.jsonl.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin"
for f in agent-run.sh agent-policy.sh; do
  awk -v f="$f" '$0 ~ "^  " f ": \\|" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$repo_root/agents/configmap-agent-config.yaml" \
    | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/${f}.tmp"
done
mv "$w/agent-run.sh.tmp" "$w/agent-run.sh"; mv "$w/agent-policy.sh.tmp" "$w/config/agent-policy.sh"
printf '#!/usr/bin/env bash\necho "$*" >> %s/calls\necho "{\\"type\\":\\"result\\",\\"result\\":\\"ok\\"}"\n' "$w" > "$w/bin/claude"
printf '#!/usr/bin/env bash\nshift\n"$@"\n' > "$w/bin/timeout"; chmod +x "$w/bin/"*
run() { # <task> <routing.env content> <run uid>
  : > "$w/calls"; rm -f "$w/workspace/out/agent-tasks.jsonl"; printf '%s\n' "AGENT_ENGINE_DEFAULT=claude" "$2" > "$w/config/routing.env"
  PATH="$w/bin:$PATH" FACTORY_RUN_UID="$3" CLAUDE_CODE_OAUTH_TOKEN=x AGENT_NO_FALLBACK=1 bash "$w/agent-run.sh" "$1" 2m "$w/log" prompt > /dev/null 2>&1 || true
}
run implement "FACTORY_CLAUDE_EFFORT_IMPLEMENT=low" run-a
grep -q -- "--effort low" "$w/calls" || fail "effort low not passed: $(cat "$w/calls")"
[ "$(jq -r .effort "$w/workspace/out/agent-tasks.jsonl")" = low ] || fail "run log lacks effort low"
ok "configured effort reaches claude and the run log"
run implement "FACTORY_CLAUDE_EFFORT_IMPLEMENT=bogus" run-a
grep -q -- "--effort" "$w/calls" && fail "an unknown level was passed" || ok "an unknown level is ignored"
run implement "X=1" run-a
! grep -q -- "--effort" "$w/calls" && [ "$(jq -r '.effort // "none"' "$w/workspace/out/agent-tasks.jsonl")" = none ] || fail "no config, but effort was set"
ok "no configuration: Claude Code default, no field"
# A/B: 50% split by the run uid, both arms appear, an arm is stable for one uid
low=0; def=0
for i in $(seq 1 40); do
  run implement $'FACTORY_CLAUDE_EFFORT_IMPLEMENT=low\nFACTORY_CLAUDE_EFFORT_AB_PERCENT=50' "uid-$i"
  case "$(jq -r .effort "$w/workspace/out/agent-tasks.jsonl")" in low) low=$((low + 1)); grep -q -- "--effort low" "$w/calls" || fail "arm low without the flag" ;; default) def=$((def + 1)); ! grep -q -- "--effort" "$w/calls" || fail "default arm got the flag" ;; *) fail "no arm recorded" ;; esac
done
[ "$low" -ge 8 ] && [ "$def" -ge 8 ] || fail "50% split of 40 uids: low $low, default $def"
ok "A/B split by run uid: low $low, default $def of 40"
run implement $'FACTORY_CLAUDE_EFFORT_IMPLEMENT=low\nFACTORY_CLAUDE_EFFORT_AB_PERCENT=0' run-a
[ "$(jq -r .effort "$w/workspace/out/agent-tasks.jsonl")" = default ] || fail "0% must be the default arm"
ok "0%: everything on the default, still recorded"
run implement $'FACTORY_CLAUDE_EFFORT_IMPLEMENT=low\nFACTORY_CLAUDE_EFFORT_AB_PERCENT=50%' run-a
[ "$(jq -r .effort "$w/workspace/out/agent-tasks.jsonl")" = default ] && grep -q "is not a number" "$w/log" || fail "a non-numeric percent must switch the arm off, said in the log"
ok "non-numeric percent: arm off and said in the log"
