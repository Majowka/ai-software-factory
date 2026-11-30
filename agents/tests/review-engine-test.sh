#!/usr/bin/env bash
# Test of the fixed engine of a review (agent-run.sh with AGENT_ENGINE_FIXED and AGENT_NO_FALLBACK=1, as the review step of
# pr-review-agent sets them from the result of its prepare task): labels and routing.env do not choose the engine, and no
# other engine takes over when the chosen one has no token, hit its limit or its quota. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml"; }
mkdir -p "$w/config" "$w/workspace/out" "$w/bin" "$w/home" "$w/repo"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
# routing.env says claude, the label of the PR says claude: both must lose against the fixed engine
printf 'AGENT_ENGINE_DEFAULT=claude\nAGENT_ENGINE_REVIEW=claude\nLLM_RATE_RETRIES=0\nLLM_QUOTA_FALLBACK=claude\n' > "$w/config/routing.env"
printf 'engine-review:claude\nengine:claude\n' > "$w/workspace/agent-labels"
long() { head -c 600 /dev/zero | tr '\0' x; }
stub() { printf '#!/usr/bin/env bash\necho "$0" >> "%s/calls"\n%s\n' "$w" "$2" > "$w/bin/$1"; chmod +x "$w/bin/$1"; }
run() { # <env assignments...>: runs the review task, leaves rc in $rc and the calls in $w/calls
  : > "$w/calls"; : > "$w/workspace/out/agent-tasks.jsonl"; : > "$w/log"; rc=0
  (cd "$w/repo" && env PATH="$w/bin:$PATH" HOME="$w/home" CLAUDE_CODE_OAUTH_TOKEN= AGENT_NO_FALLBACK= AGENT_ENGINE_FIXED= "$@" bash "$w/agent-run.sh" review 60 "$w/log" prompt > /dev/null 2>&1) || rc=$?
}
called() { grep -q "/$1\$" "$w/calls"; }

stub opencode "long() { head -c 600 /dev/zero | tr '\\0' x; }; long"
stub claude 'echo "{\"type\":\"result\",\"result\":\"claude ran\"}"'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" = 0 ] && called opencode && ! called claude || fail "fixed opencode, label and routing say claude (rc $rc): $(cat "$w/calls")"
ok "fixed engine beats labels and routing.env"
grep -q "Engine from label" "$w/log" && fail "label was read" || ok "labels are not read"

stub opencode 'echo "Error: weekly usage limit reached. It will reset in 3 hours"; exit 1'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && called opencode && ! called claude || fail "opencode quota must not fall back to claude (rc $rc): $(cat "$w/calls")"
ok "opencode quota: no fallback to claude, the task fails"
# a short quota message with exit 0 counts as a failure too
stub opencode 'echo "usage limit reached. It will reset in 3 hours"'
run AGENT_ENGINE_FIXED=opencode AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && ! called claude || fail "quota message with exit 0 must fail without fallback (rc $rc)"
ok "opencode quota message with exit 0: the task fails"
stub opencode 'echo "Error: weekly usage limit reached. It will reset in 3 hours"; exit 1'
# the same without the no-fallback flag still falls back (other pipelines)
run AGENT_ENGINE_FIXED=opencode CLAUDE_CODE_OAUTH_TOKEN=t
called claude || fail "without AGENT_NO_FALLBACK the quota fallback is gone"
ok "without AGENT_NO_FALLBACK the fallback still works"

stub claude 'echo "Claude AI usage limit reached"; exit 1'
stub opencode "long() { head -c 600 /dev/zero | tr '\\0' x; }; long"
run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1 CLAUDE_CODE_OAUTH_TOKEN=t
[ "$rc" != 0 ] && called claude && ! called opencode || fail "claude limit must not fall back to opencode (rc $rc): $(cat "$w/calls")"
ok "claude limit: no fallback to opencode, the task fails"

run AGENT_ENGINE_FIXED=claude AGENT_NO_FALLBACK=1
[ "$rc" != 0 ] && ! called claude && ! called opencode || fail "claude without a token must fail (rc $rc): $(cat "$w/calls")"
ok "claude without a token: fails, opencode is not called"

run AGENT_ENGINE_FIXED=gemini AGENT_NO_FALLBACK=1
[ "$rc" != 0 ] && [ ! -s "$w/calls" ] || fail "unknown fixed engine must fail"
ok "unknown fixed engine fails"

# --- pipeline pr-review-agent: the trust boundary between its tasks ---
python3 - "$repo_root/tekton/pipeline-pr-review-agent.yaml" <<'PY' || fail "pipeline structure"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
tasks = {t["name"]: t for t in d["spec"]["tasks"]}
assert [t for t in tasks if t in ("prepare", "review", "publish")] == ["prepare", "review", "publish"], list(tasks)
assert tasks["review"]["runAfter"] == ["prepare"] and tasks["publish"]["runAfter"] == ["review"]
# every task is its own pod with its own steps; prepare is the only one with a clone step
for n in ("prepare", "review", "publish"):
    assert len(tasks[n]["taskSpec"]["steps"]) == 1, n
pp = {p["name"]: p["value"] for p in tasks["publish"]["params"]}
for k in ("head-sha", "skip", "engine"):
    assert pp[k] == f"$(tasks.prepare.results.{k})", (k, pp[k])
rp = {p["name"]: p["value"] for p in tasks["review"]["params"]}
for k in ("skip", "engine"):
    assert rp[k] == f"$(tasks.prepare.results.{k})", (k, rp[k])
pub = tasks["publish"]["taskSpec"]["steps"][0]["script"]
for bad in ("/workspace/head-sha", "/workspace/skip", "/workspace/review-engine", "/workspace/pr.diff", "/workspace/ci-failures", "/workspace/repo"):
    assert bad not in pub, f"publish reads {bad}"
rev = tasks["review"]["taskSpec"]["steps"][0]
env = {e["name"]: e.get("value") for e in rev["env"]}
assert env["AGENT_NO_FALLBACK"] == "1" and env["AGENT_ENGINE_FIXED"] == "$(params.engine)"
assert not any(e["name"].startswith("GITHUB_APP") for e in rev["env"]), "the review step must not hold the App key"
prep = tasks["prepare"]["taskSpec"]["steps"][0]["script"]
assert "agent-labels" not in prep, "labels must not feed the engine"
assert ".head.sha" in prep and "^[0-9a-f]{40}$" in prep
print("ok: pipeline: prepare / review / publish are separate pods, publish takes head SHA, skip and engine from prepare")
PY
echo "all review-engine tests passed"
