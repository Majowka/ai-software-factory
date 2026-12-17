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
cp "$repo_root/agents/agent-config/plan-spec.sh" "$w/cfg/plan-spec.sh"
cp "$repo_root/agents/agent-config/regression-test.sh" "$w/cfg/regression-test.sh"
export AGENT_CONFIG_DIR="$w/cfg" FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$w/bundle"
source "$w/cfg/plan-spec.sh"
source "$w/cfg/regression-test.sh"

bundle() { # SIZE_LINE LABELS_JSON
  python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$1" "${2:-[]}" <<'PY'
import json, os, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
extra = {"size": sys.argv[3] + "\n"} if sys.argv[3] else None
print("%s:%s:absent" % ("a" * 40, fc.write_bundle(sys.argv[2], {"status": "absent", "config": {}, "task": {"key": "o/r#1", "lease": os.environ.get("TEST_LEASE", "ok"), "files": []}}, None, json.loads(sys.argv[4]), extra)))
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

# 3. plan_unavailable_skip: a plan no engine can take does not fail the run (free repository, not size L, flag on)
printf 'FREE_DEFAULT_REPOS=Majowka/mesh-manager\nPLAN_UNAVAILABLE_SKIP=on\n' > "$w/cfg/routing.env"
export PLAN_OUT="$w/out" REPO_FULL_NAME=Majowka/mesh-manager
unskip() { rm -rf "$PLAN_OUT"; plan_unavailable_skip; }
export FACTORY_CONFIG="$(bundle "m human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
unskip && [ -e "$PLAN_OUT/plan-unavailable" ] && ok "size m, free repository, flag on -> no plan, marker written" || fail "m unavailable"
export FACTORY_CONFIG="$(bundle "l human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
unskip && fail "size l skipped" || ok "size l -> the step fails as before"
export FACTORY_CONFIG="$(bundle "m human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
REPO_FULL_NAME=Majowka/other unskip && fail "other repository skipped" || ok "repository outside FREE_DEFAULT_REPOS -> the step fails as before"
# the size cannot be read (no bundle, tampered bundle): fail closed, the step fails as before
( unset FACTORY_CONFIG; unskip ) && fail "no FACTORY_CONFIG skipped" || ok "size cannot be read (no bundle) -> the step fails as before"
export FACTORY_CONFIG="$(bundle "m human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
echo "tampered" >> "$FACTORY_BUNDLE_DIR/size"
unskip && fail "tampered bundle skipped" || ok "tampered size bundle -> the step fails as before"
export FACTORY_CONFIG="$(bundle "m human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
# unsized task: allowed when the Lease was read (ok) or is absent, refused after a Lease read error (the size may have been l)
for ls in ok absent; do
  export FACTORY_CONFIG="$(TEST_LEASE=$ls bundle "" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
  unskip && ok "unsized task, Lease $ls -> skip" || fail "unsized, Lease $ls"
done
export FACTORY_CONFIG="$(TEST_LEASE=error bundle "" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
unskip && fail "Lease read error skipped" || ok "unsized task, Lease read error -> the step fails as before"
# what the failed attempt left is removed before the marker
export FACTORY_CONFIG="$(bundle "m human" '["enhancement"]')
"; FACTORY_CONFIG="$(tr -d '\r' <<<"$FACTORY_CONFIG")"
rm -rf "$PLAN_OUT"; mkdir -p "$PLAN_OUT"; echo partial > "$PLAN_OUT/plan.md"; echo '{}' > "$PLAN_OUT/plan.json"; echo q > "$PLAN_OUT/questions.md"
plan_unavailable_skip && [ ! -e "$PLAN_OUT/plan.md" ] && [ ! -e "$PLAN_OUT/plan.json" ] && [ ! -e "$PLAN_OUT/questions.md" ] && [ -e "$PLAN_OUT/plan-unavailable" ] \
  && ok "partial plan outputs removed before the marker" || fail "partial plan outputs kept"
# the cheap-plan escalation does not run after an accepted skip
grep -q 'if \[ -n "\$SPEC" \] && \[ ! -e /workspace/out/plan-unavailable \]; then' "$repo_root/tekton/pipeline-issue-agent.yaml" && ok "issue-agent: no SPEC escalation after a skip" || fail "SPEC escalation after a skip"
printf 'FREE_DEFAULT_REPOS=Majowka/mesh-manager\nPLAN_UNAVAILABLE_SKIP=off\n' > "$w/cfg/routing.env"
unskip && fail "flag off skipped" || ok "flag off -> the step fails as before"
python3 - "$repo_root" <<'PY' || fails=$((fails + 1))
import sys, yaml
root = sys.argv[1]
for name in ("issue-agent", "issue-comment-agent"):
    p = yaml.safe_load(open(f"{root}/tekton/pipeline-{name}.yaml"))
    task = next(t for t in p["spec"]["tasks"] if t.get("taskSpec") and any(s["name"] == "plan" for s in t["taskSpec"]["steps"]))
    plan = next(s for s in task["taskSpec"]["steps"] if s["name"] == "plan")["script"]
    assert "75) if plan_unavailable_skip; then" in plan, name
print("ok   issue-agent and issue-comment-agent call plan_unavailable_skip on exit 75")
PY
line="$(grep -m1 'plan-unavailable' "$repo_root/agents/agent-config/agent-run.sh" | tr -d '\r' | sed "s#/workspace/out#$w/ws#")"
sz() { ( task="$1" free_size="$2"; eval "$line"; echo "[$free_size]" ); }
mkdir -p "$w/ws"; marker="$w/ws/plan-unavailable"
: > "$marker"
[ "$(sz IMPLEMENT "")" = "[S]" ] && [ "$(sz IMPLEMENT M)" = "[M]" ] && [ "$(sz FIX "")" = "[]" ] && ok "agent-run.sh: marker -> unsized IMPLEMENT counts as S, a size or another task stays" || fail "agent-run.sh size logic with marker"
rm -f "$marker"
[ "$(sz IMPLEMENT "")" = "[]" ] && ok "agent-run.sh: no marker -> unsized IMPLEMENT stays unsized" || fail "agent-run.sh size logic without marker"

[ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
