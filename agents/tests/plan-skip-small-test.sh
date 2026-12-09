#!/usr/bin/env bash
# Test of skipping the separate plan step for non-bug size S tasks (plan_skip_small, agent_no_plan_context).
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$w/cfg"
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(root + "/agents/configmap-agent-config.yaml"))["data"]
for n in ("plan-spec.sh", "regression-test.sh"):
    open(w + "/cfg/" + n, "w").write(d[n])
PY
export AGENT_CONFIG_DIR="$w/cfg" FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$w/bundle"
source "$w/cfg/plan-spec.sh"
source "$w/cfg/regression-test.sh"

bundle() { # SIZE_LINE LABELS_JSON
  python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$1" "${2:-[]}" <<'PY'
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
extra = {"size": sys.argv[3] + "\n"} if sys.argv[3] else None
print("%s:%s:absent" % ("a" * 40, fc.write_bundle(sys.argv[2], {"status": "absent", "config": {}}, None, json.loads(sys.argv[4]), extra)))
PY
}

# 1. plan_skip_small behavior
export FACTORY_CONFIG="$(bundle "s human" '["enhancement"]')
"
FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
plan_skip_small && ok "size s (human) + enhancement -> skips plan step" || fail "s human enhancement"

export FACTORY_CONFIG="$(bundle "s triage" '["manual"]')
"
FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
plan_skip_small && ok "size s (triage) + non-bug -> skips plan step" || fail "s triage non-bug"

export FACTORY_CONFIG="$(bundle "s human" '["bug"]')
"
FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
plan_skip_small && fail "s bug skipped" || ok "size s + bug -> runs plan step"

for sz in "m human" "l human" ""; do
  export FACTORY_CONFIG="$(bundle "$sz" '["enhancement"]')
"
  FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
  plan_skip_small && fail "size '$sz' skipped" || ok "size '${sz:-empty}' -> runs plan step"
done

export FACTORY_CONFIG="$(bundle "s human" '["enhancement"]')
"
FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
echo "tampered" >> "$FACTORY_BUNDLE_DIR/size"
plan_skip_small && fail "tampered bundle skipped" || ok "tampered size bundle (exit 3) -> runs plan step"

unset FACTORY_CONFIG
echo "enhancement" > "$w/labels"
plan_skip_small && fail "unset FACTORY_CONFIG skipped" || ok "unset FACTORY_CONFIG -> runs plan step"

# 2. agent_no_plan_context preserves triage spec and run history when plan.md is absent
python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" <<'PY' > "$w/fc_hist"
import sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
print("%s:%s:absent" % ("a" * 40, fc.write_bundle(sys.argv[2], {"status": "absent", "config": {}}, None, [], {"size": "s human\n", "history.json": '[{"run":"r1","cls":"verify","gate":"unit"}]'})))
PY
export FACTORY_CONFIG="$(tr -d '\r' < "$w/fc_hist")"
printf '<!-- ai-factory:spec -->\n### Zakres\n- Keep it small\n' > "$w/spec.md"
ctx="$(agent_no_plan_context "$w/spec.md")"
grep -q 'TECHNICAL SPECIFICATION' <<<"$ctx" && grep -q 'Keep it small' <<<"$ctx" && grep -q 'Earlier runs of this task' <<<"$ctx" && grep -q 'in the gate unit' <<<"$ctx" \
  && ok "agent_no_plan_context keeps triage spec and earlier run history" || fail "agent_no_plan_context: $ctx"
ctx_empty="$(agent_no_plan_context)"
grep -q 'Earlier runs of this task' <<<"$ctx_empty" && ! grep -q 'TECHNICAL SPECIFICATION' <<<"$ctx_empty" \
  && ok "agent_no_plan_context works without spec file" || fail "agent_no_plan_context no spec: $ctx_empty"

# 3. Pipeline wiring
python3 - "$repo_root" <<'PY' || fails=$((fails + 1))
import sys, yaml
root = sys.argv[1]
for name in ("issue-agent", "issue-comment-agent"):
    p = yaml.safe_load(open(f"{root}/tekton/pipeline-{name}.yaml"))
    task = next(t for t in p["spec"]["tasks"] if t.get("taskSpec") and any(s["name"] == "plan" for s in t["taskSpec"]["steps"]))
    plan = next(s for s in task["taskSpec"]["steps"] if s["name"] == "plan")["script"]
    agent = next(s for s in task["taskSpec"]["steps"] if s["name"] == "agent")["script"]
    assert "if plan_skip_small; then" in plan
    assert plan.index("rm -f /workspace/gh-token") < plan.index("if plan_skip_small; then") < plan.index("bash /config/agent-run.sh plan")
    assert "agent_no_plan_context" in agent
print("ok   issue-agent and issue-comment-agent skip plan on size S non-bug and keep fallback context")
PY

[ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
