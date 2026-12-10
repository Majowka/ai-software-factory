#!/usr/bin/env bash
# Routing by the size of the task (@ai size, planning flow v6): pick() in agent-run.sh looks up <VAR>_<TASK>_BUG, then
# <VAR>_<TASK>_<SIZE>, then <VAR>_<TASK>, then <VAR>; the size comes from the bundle of load-factory-config (checked by digest:
# a changed bundle means no size); without a size the routing is as it was; in a repository whose .factory/factory.yaml is
# enforced the file's model wins. Also the routing.env of the ConfigMap (CLAUDE_MODEL_PLAN_S, CLAUDE_MODEL_TRIAGE).
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm"; }
export AGENT_CONFIG_DIR="$w/config" FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$w/factory"
mkdir -p "$w/config" "$w/bin" "$w/workspace/out"
for f in factory-overlay.sh regression-test.sh plan-spec.sh triage-spec.sh; do key "$f" > "$w/config/$f"; done
key routing.env > "$w/prod-routing.env"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
: > "$w/config/review.env"
printf 'FACTORY_CONFIG_MODE=enforce\nFACTORY_ALLOWED_MODELS_CLAUDE="sonnet haiku opus"\nFACTORY_ALLOWED_MODELS_CLAUDE_PLAN="opus sonnet haiku"\n' > "$w/config/factory-config.env"
for e in opencode claude; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\necho "{\\"type\\":\\"text\\"}"\n' "$e" "$w" > "$w/bin/$e"
done
chmod +x "$w/bin/"*
bundle() { # <size file text or -> <labels, space separated> <config json> [size-scope] -> FACTORY_CONFIG
  rm -rf "$w/factory"
  python3 - "$repo_root/agents/factory-config" "$w/factory" "$1" "$2" "${3:-{\}}" "${4:-}" <<'PY'
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
sha = "a" * 40
meta = {"schema": 1, "repo": "Majowka/demo", "sha": sha, "status": "ok", "errors": [], "warnings": [], "config": json.loads(sys.argv[5])}
extra = {} if sys.argv[3] == "-" else {"size": sys.argv[3] + "\n"}
if sys.argv[6:] and sys.argv[6]:
    extra["size-scope"] = sys.argv[6] + "\n"
print("%s:%s:ok" % (sha, fc.write_bundle(sys.argv[2], meta, None, sys.argv[4].split(), extra)))
PY
}
routing() { # the routing.env of the test (a real ConfigMap file follows below)
  cat > "$w/config/routing.env" <<'EOT'
AGENT_ENGINE_DEFAULT=claude
OPENCODE_MODEL=opencode-go/deepseek-v4.1-flash
CLAUDE_MODEL=sonnet
CLAUDE_MODEL_PLAN=opus
CLAUDE_MODEL_PLAN_S=sonnet
CLAUDE_MODEL_PLAN_M=haiku
CLAUDE_MODEL_IMPLEMENT=sonnet
CLAUDE_MODEL_IMPLEMENT_S=haiku
CLAUDE_MODEL_IMPLEMENT_BUG=opus
EOT
}
run_agent() { : > "$w/calls"; PATH="$w/bin:$PATH" CLAUDE_CODE_OAUTH_TOKEN=x OPENCODE_API_KEY=x bash "$w/agent-run.sh" "$1" 2m "$w/agent.log" prompt > /dev/null 2>&1; }
model() { run_agent "$1"; sed -n 's/^claude .*--model \([^ ]*\).*/\1/p' "$w/calls" | head -n1; }
export REPO_FULL_NAME=Majowka/demo
routing

# 1. the order of the lookup
export FACTORY_CONFIG="$(bundle - "")"
check "no size in the bundle: today's routing (plan opus, implement sonnet)" '[ "$(model plan)" = opus ] && [ "$(model implement)" = sonnet ]'
unset FACTORY_CONFIG
check "no bundle at all (no FACTORY_CONFIG): today's routing" '[ "$(model plan)" = opus ]'
export FACTORY_CONFIG="$(bundle "s human" "")"
check "size s: <VAR>_PLAN_S beats <VAR>_PLAN (sonnet), <VAR>_IMPLEMENT_S beats <VAR>_IMPLEMENT (haiku)" '[ "$(model plan)" = sonnet ] && [ "$(model implement)" = haiku ]'
export FACTORY_CONFIG="$(bundle "m plan" "")"
check "size m (src plan): <VAR>_PLAN_M (haiku); a task without a _M variable keeps <VAR>_<TASK> (implement sonnet)" '[ "$(model plan)" = haiku ] && [ "$(model implement)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "l triage" "")"
check "size l, no _L variable anywhere: <VAR>_<TASK> (plan opus)" '[ "$(model plan)" = opus ]'
export FACTORY_CONFIG="$(bundle "s human" "bug")"
check "bug and size s: <VAR>_<TASK>_BUG comes before _<SIZE> (implement opus); a task without _BUG takes the size (plan sonnet)" '[ "$(model implement)" = opus ] && [ "$(model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "s human" "")"; echo x >> "$w/factory/size"
check "a changed bundle: no size, routing as without one" '[ "$(model plan)" = opus ]'
export FACTORY_CONFIG="$(bundle "xl human" "")"
check "a size outside s, m, l in the bundle is not used" '[ "$(model plan)" = opus ]'

# 2. .factory/factory.yaml in enforce wins over the size routing
export FACTORY_CONFIG="$(bundle "s human" "" '{"engines": {"models": {"claude": {"plan": "haiku"}}}}')"
check "enforce: the repository's model beats routing.env with its size (plan haiku, not sonnet)" '[ "$(model plan)" = haiku ]'
printf 'FACTORY_CONFIG_MODE=observe\n' > "$w/config/factory-config.env"
check "observe: the file is only logged, the size routing applies (plan sonnet)" '[ "$(model plan)" = sonnet ]'

# 3. the real routing.env of the ConfigMap
cp "$w/prod-routing.env" "$w/config/routing.env"; printf 'FACTORY_CONFIG_MODE=enforce\n' > "$w/config/factory-config.env"
check "routing.env: CLAUDE_MODEL_PLAN_S=sonnet, CLAUDE_MODEL_IMPLEMENT_S=haiku and CLAUDE_MODEL_TRIAGE=haiku are set" 'grep -qx "CLAUDE_MODEL_PLAN_S=sonnet" "$w/prod-routing.env" && grep -qx "CLAUDE_MODEL_IMPLEMENT_S=haiku" "$w/prod-routing.env" && grep -qx "CLAUDE_MODEL_TRIAGE=haiku" "$w/prod-routing.env"'
export FACTORY_CONFIG="$(bundle - "")"
check "routing.env, no size: plan on claude sonnet (a size that comes after the run started must not buy Opus: mm #6747, #6965)" '[ "$(model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "s human" "")"
check "routing.env, size s: plan on claude sonnet" '[ "$(model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle - "")"
check "routing.env, pr-comment-agent plan without size (AGENT_ROUTE_TAG=PR): sonnet" '[ "$(AGENT_ROUTE_TAG=PR model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "l human" "")"
check "routing.env, pr-comment-agent plan, size l inherited from the issue (mm #6985): sonnet, not opus" '[ "$(AGENT_ROUTE_TAG=PR model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "l human" "" "{}" run)"
check "routing.env, pr-comment-agent plan, a person sized the pull request l: opus" '[ "$(AGENT_ROUTE_TAG=PR model plan)" = opus ]'
check "routing.env, the issue plan of a task sized l on the issue: stays opus" '[ "$(model plan)" = opus ]'
export FACTORY_CONFIG="$(bundle "l human" "" "{}" run)"; echo x >> "$w/factory/size-scope"
check "routing.env, a changed bundle: no size, the fix plan is sonnet" '[ "$(AGENT_ROUTE_TAG=PR model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "l human" "")"
check "routing.env, size l: plan stays opus" '[ "$(model plan)" = opus ]'
export FACTORY_CONFIG="$(bundle "m human" "")"
check "routing.env, size m: plan on sonnet (only l keeps opus)" '[ "$(model plan)" = sonnet ]'
check "routing.env, pr-comment-agent plan sized m: sonnet" '[ "$(AGENT_ROUTE_TAG=PR model plan)" = sonnet ]'
export FACTORY_CONFIG="$(bundle - "engine-triage:claude")"
check "routing.env: triage on Claude uses haiku" '[ "$(model triage)" = haiku ]'
export FACTORY_CONFIG="$(bundle "s human" "engine-review:claude")"
check "routing.env: self-review (AGENT_ROUTE_TAG=SELF) of a size s task uses haiku" '[ "$(AGENT_ROUTE_TAG=SELF model review)" = haiku ]'
check "routing.env: the independent review (no route tag) of a size s pull request: haiku" '[ "$(model review)" = haiku ]'
export FACTORY_CONFIG="$(bundle "m human" "engine-review:claude")"
check "routing.env: the independent review of a size m pull request keeps sonnet" '[ "$(model review)" = sonnet ]'
export FACTORY_CONFIG="$(bundle "m human" "engine-review:claude")"
check "routing.env: self-review of a size m task is haiku too (verify-build raises it for big diffs)" '[ "$(AGENT_ROUTE_TAG=SELF model review)" = haiku ]'
export FACTORY_CONFIG="$(bundle "l human" "engine-review:claude")"
check "routing.env: self-review of a size l task: haiku" '[ "$(AGENT_ROUTE_TAG=SELF model review)" = haiku ]'
export FACTORY_CONFIG="$(bundle "s human" "engine-implement:claude")"
check "routing.env, size s: implement on Claude uses haiku" '[ "$(model implement)" = haiku ]'
export FACTORY_CONFIG="$(bundle "m human" "engine-implement:claude")"
check "routing.env, size m: implement on Claude stays sonnet" '[ "$(model implement)" = sonnet ]'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; tail -n 20 "$w/agent.log"; exit 1; fi
echo "all tests passed"
