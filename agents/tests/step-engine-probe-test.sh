#!/usr/bin/env bash
# Test of agents/canary/step-engine-probe.sh (one cell of the pre-production matrix, CronJob factory-pin-gate). The engine is a STRICT stub: like the real
# OpenCode 1.x it refuses an EMPTY OPENCODE_EXPERIMENTAL_LSP_TOOL (the unit tests of 2026-12-19 used a stub that accepted it, so asf#726 reached
# production). Regression: the agent-run.sh from before asf#726 must make the review cell on OpenCode FAIL, the current one must pass.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
bash -n "$repo_root/agents/canary/step-engine-probe.sh"
mkdir -p "$w/bin" "$w/config"
cp "$repo_root/agents/agent-config/agent-policy.sh" "$w/config/"
printf 'AGENT_ENGINE_DEFAULT=opencode\nLLM_RATE_RETRIES=0\n' > "$w/config/routing.env"
# strict OpenCode stub
cat > "$w/bin/opencode" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = db ]; then echo "[]"; exit 0; fi
if [ "${OPENCODE_EXPERIMENTAL_LSP_TOOL+set}" = set ] && [ -z "$OPENCODE_EXPERIMENTAL_LSP_TOOL" ]; then echo "Error: invalid OPENCODE_EXPERIMENTAL_LSP_TOOL value ''" >&2; exit 1; fi
cat > /dev/null
[ ! -f probe.txt ] || echo 'status: PROBE_OK' > probe.txt
echo "PROBE_OK"; head -c 600 /dev/zero | tr '\0' x
STUB
cat > "$w/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null; echo '{"type":"result","subtype":"success","is_error":false,"result":"PROBE_OK","usage":{"input_tokens":1,"output_tokens":1}}'
STUB
chmod +x "$w/bin/opencode" "$w/bin/claude"
mkrun() { # <agent-run.sh source file> -> path of a copy that reads this test's /config and /workspace
  sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/work/#g" "$1" > "$w/agent-run-$2.sh"; echo "$w/agent-run-$2.sh"
}
probe() { # <run script> <step> <engine> [env...] -> the PROBE_RESULT json
  local run="$1" step="$2" eng="$3"; shift 3
  rm -rf "$w/work"; mkdir -p "$w/work"
  env PATH="$w/bin:$PATH" PROBE_RUN="$run" PROBE_WORK="$w/work" PROBE_STEP="$step" PROBE_ENGINE="$eng" PROBE_TIMEOUT=60 AGENT_STALL_MINUTES=0 "$@" \
    bash "$repo_root/agents/canary/step-engine-probe.sh" 2>"$w/err" | sed -n 's/^PROBE_RESULT //p' || true
}
cur="$(mkrun "$repo_root/agents/agent-config/agent-run.sh" cur)"
# the run script as it was before asf#726: the isolated OpenCode run sets the variable EMPTY (reverted by sed, so the half runs in a shallow clone too)
sed 's/OPENCODE_EXPERIMENTAL_LSP_TOOL=false/OPENCODE_EXPERIMENTAL_LSP_TOOL=/' "$repo_root/agents/agent-config/agent-run.sh" > "$w/old-run.sh"
grep -q "OPENCODE_EXPERIMENTAL_LSP_TOOL=} " "$w/old-run.sh" || fail "the revert of asf#726 did not apply: the line in agent-run.sh changed, update this test"
old="$(mkrun "$w/old-run.sh" old)"

r="$(probe "$cur" review opencode OPENCODE_API_KEY=x)"
[ "$(jq -r .status <<<"$r")" = ok ] || fail "review on OpenCode with the current agent-run.sh: $r $(cat "$w/err")"
ok "review x OpenCode passes with the current agent-run.sh"
r="$(probe "$old" review opencode OPENCODE_API_KEY=x)"
[ "$(jq -r .status <<<"$r")" = fail ] || fail "REGRESSION asf#726 not caught: $r"
ok "review x OpenCode FAILS with the agent-run.sh from before asf#726 (empty OPENCODE_EXPERIMENTAL_LSP_TOOL)"
r="$(probe "$cur" implement opencode OPENCODE_API_KEY=x)"
[ "$(jq -r .status <<<"$r")" = ok ] || fail "implement on OpenCode: $r $(cat "$w/err")"
ok "implement x OpenCode passes and the file was changed"
# skips are not failures
r="$(probe "$cur" review opencode)"; [ "$(jq -r .status <<<"$r")" = skip ] || fail "no key: $r"
r="$(probe "$cur" review opencode-free)"; [ "$(jq -r .status <<<"$r")" = skip ] || fail "free review: $r"
r="$(probe "$cur" plan claude)"; [ "$(jq -r .status <<<"$r")" = skip ] || fail "no claude token: $r"
ok "missing credentials and unrouted cells are skips"
# a stub that answers without PROBE_OK, and one that exits 75
printf '#!/usr/bin/env bash\nif [ "$1" = db ]; then echo "[]"; exit 0; fi\ncat >/dev/null; echo "nothing useful"; head -c 600 /dev/zero | tr "\\0" x\n' > "$w/bin/opencode"
r="$(probe "$cur" plan opencode OPENCODE_API_KEY=x)"; [ "$(jq -r .status <<<"$r")" = fail ] || fail "answer without PROBE_OK: $r"
ok "an answer without PROBE_OK fails"
# free model: its quota used up (per egress IP) is a skip even when a fallback engine then did the work; another reason to fall back fails
cat > "$w/run-free.sh" <<'RUN'
#!/usr/bin/env bash
cat >/dev/null
echo "OpenCode usage limit used up: no task calls it until 2026-12-20 00:45 UTC"
echo "The free model could not do IMPLEMENT (rc 143, quota): falling back to Claude Code"
echo PROBE_OK
RUN
r="$(probe "$w/run-free.sh" implement opencode-free)"; [ "$(jq -r .status <<<"$r")" = skip ] || fail "free quota must be a skip: $r"
sed -i 's/^echo "OpenCode usage limit.*$//; s/(rc 143, quota)/(rc 1, error)/' "$w/run-free.sh"
r="$(probe "$w/run-free.sh" implement opencode-free)"; [ "$(jq -r .status <<<"$r")" = fail ] || fail "a non-quota fallback of free must fail: $r"
ok "opencode-free: quota used up is a skip, any other fallback is a failure"
# the free cell must not see the credentials of any paid engine (a fallback to OpenCode Go / Claude / claude-api would spend them)
cat > "$w/run-env.sh" <<'RUN'
#!/usr/bin/env bash
cat >/dev/null
echo "seen:${OPENCODE_API_KEY:-}${ANTHROPIC_API_KEY:-}${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_IDENTITY_TOKEN_FILE:-}${ANTHROPIC_ORGANIZATION_ID:-}${ANTHROPIC_SERVICE_ACCOUNT_ID:-}${ANTHROPIC_FEDERATION_RULE_ID:-}${AGY_AUTH:-}:end"
echo PROBE_OK
RUN
printf 'x' > "$w/idtoken"
probe "$w/run-env.sh" implement opencode-free OPENCODE_API_KEY=go ANTHROPIC_API_KEY=k CLAUDE_CODE_OAUTH_TOKEN=cl ANTHROPIC_IDENTITY_TOKEN_FILE="$w/idtoken" ANTHROPIC_ORGANIZATION_ID=o ANTHROPIC_SERVICE_ACCOUNT_ID=s ANTHROPIC_FEDERATION_RULE_ID=f AGY_AUTH=a >/dev/null
grep -q 'seen::end' "$w/work/out/probe-implement-opencode-free.out" || fail "the free cell saw credentials of a paid engine: $(cat "$w/work/out/probe-implement-opencode-free.out" 2>/dev/null)"
ok "opencode-free cell runs without any paid engine's credentials"
echo "all step-engine-probe tests passed"
