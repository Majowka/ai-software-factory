#!/usr/bin/env bash
# Engines, models, review and triage from .factory/factory.yaml (factory-overlay.sh in agents/configmap-agent-config.yaml,
# PR D of docs/factory-yaml.md), with a real bundle written by the loader and checked by digest:
# - factory_route: enforce sets engine / models / variant of the task (implement_bug for a bug); observe only logs;
#   a `default` model outside the operator's list for the task is dropped; a changed bundle or no FACTORY_CONFIG = routing.env
# - agent-run.sh end to end with fake engines: the model and variant reach the engine call; labels still win
# - factory_review_settings: union of blocking, the lower fix rounds, advice adds the repository; observe changes nothing;
#   a bundle that cannot be read in enforce holds auto-merge
# - factory_review_focus and factory_split_size / triage_split (M in enforce, L otherwise)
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
key factory-overlay.sh > "$w/config/factory-overlay.sh"
key triage-spec.sh > "$w/config/triage-spec.sh"
key plan-spec.sh > "$w/config/plan-spec.sh"
key agent-run.sh | sed -e "s#/config/#$w/config/#g" -e "s#/workspace/#$w/workspace/#g" > "$w/agent-run.sh"
mkdir -p "$w/config"; key agent-policy.sh > "$w/config/agent-policy.sh"
printf 'AGENT_ENGINE_DEFAULT=opencode\nAGENT_ENGINE_PLAN=claude\nOPENCODE_MODEL=opencode-go/deepseek-v4.1-flash\nCLAUDE_MODEL=sonnet\nCLAUDE_MODEL_PLAN=opus\n' > "$w/config/routing.env"
: > "$w/config/review.env"
opfile() { # <mode>
  printf 'FACTORY_CONFIG_MODE=%s\nFACTORY_ALLOWED_MODELS_CLAUDE="sonnet haiku"\nFACTORY_ALLOWED_MODELS_CLAUDE_PLAN="opus sonnet"\nFACTORY_ALLOWED_MODELS_OPENCODE="opencode-go/deepseek-v4.1-flash opencode-go/other"\nFACTORY_ALLOWED_VARIANTS_OPENCODE="low high max"\nAUTO_REVIEW_BLOCKING=blocker\nAUTO_REVIEW_FIX_ROUNDS=2\n' "$1" > "$w/config/factory-config.env"
}
bundle() { # <config json> -> FACTORY_CONFIG
  rm -rf "$w/factory"
  python3 - "$repo_root/agents/factory-config" "$w/factory" "$1" <<'PY'
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
sha = "a" * 40
meta = {"schema": 1, "repo": "Majowka/demo", "sha": sha, "status": "ok", "errors": [], "warnings": [], "config": json.loads(sys.argv[3])}
print("%s:%s:ok" % (sha, fc.write_bundle(sys.argv[2], meta, None, [])))
PY
}
CFG='{"engines": {"default": "claude", "tasks": {"implement_bug": "opencode", "plan": "claude"},
  "models": {"claude": {"default": "haiku", "plan": "sonnet"}, "opencode": {"default": "opencode-go/other"}},
  "variants": {"opencode": {"implement": "max"}}},
  "review": {"blocking": ["blocker", "major"], "fix_rounds": 1, "advice": true, "focus": "Check the migrations."},
  "triage": {"split_size": "M"}}'
export REPO_FULL_NAME=Majowka/demo

# 1. factory_route
opfile enforce; export FACTORY_CONFIG="$(bundle "$CFG")"
route() { ( source "$w/config/factory-overlay.sh"; factory_route "$1" "${2:-}" "$w/route.log" >/dev/null; printf '%s|%s|%s|%s' "$fc_engine" "$fc_model_claude" "$fc_model_opencode" "$fc_variant" ); }
check "enforce: plan on claude with the plan model (the opencode default applies to every task)" '[ "$(route PLAN)" = "claude|sonnet|opencode-go/other|" ]'
check "enforce: implement takes default engine and models, the task variant" '[ "$(route IMPLEMENT)" = "claude|haiku|opencode-go/other|max" ]'
check "enforce: a bug uses implement_bug, then implement" '[ "$(route IMPLEMENT 1)" = "opencode|haiku|opencode-go/other|max" ]'
printf 'FACTORY_ALLOWED_MODELS_CLAUDE_FIX="sonnet"\n' >> "$w/config/factory-config.env"
check "enforce: a default model outside the operator list of the task is dropped" '[ "$(route FIX)" = "claude||opencode-go/other|" ]'
opfile observe
check "observe: nothing is set" '[ "$(route PLAN)" = "|||" ]'
check "observe: the log says what would change" 'grep -q "Factory configuration (observe): PLAN would use engine claude, claude model sonnet" "$w/route.log"'
opfile enforce; echo x >> "$w/factory/config.json"
check "changed bundle: routing.env" '[ "$(route PLAN)" = "|||" ] && grep -q "bundle changed since it was loaded" "$w/route.log"'
check "no FACTORY_CONFIG: routing.env" '[ "$(FACTORY_CONFIG= route PLAN)" = "|||" ]'
check "no loader in the image: routing.env, said in the log" '[ "$(FACTORY_CONFIG_PY=/nonexistent route PLAN)" = "|||" ] && grep -q "no loader in this image" "$w/route.log"'

# 2. agent-run.sh with fake engines: what reaches the engine call
for e in opencode claude; do
  cat > "$w/bin/$e" <<EOS
#!/usr/bin/env bash
echo "$e \$*" >> "$w/calls"
echo '{"type":"text"}'
EOS
done
chmod +x "$w/bin/"*
export FACTORY_CONFIG="$(bundle "$CFG")"
run_agent() { : > "$w/calls"; PATH="$w/bin:$PATH" CLAUDE_CODE_OAUTH_TOKEN=x OPENCODE_API_KEY=x bash "$w/agent-run.sh" "$1" 2m "$w/agent.log" prompt > /dev/null 2>&1; }
run_agent implement
check "agent-run (enforce): implement runs claude with model haiku" 'grep -q "^claude .*--model haiku" "$w/calls"'
check "agent-run (enforce): the log names the file" 'grep -q "Factory configuration: IMPLEMENT uses engine claude" "$w/agent.log"'
printf 'engine-implement:opencode\n' > "$w/workspace/agent-labels"
run_agent implement
check "agent-run: a label still wins; the file's opencode model and variant are used" 'grep -q "^opencode run .*-m opencode-go/other --variant max" "$w/calls"'
rm -f "$w/workspace/agent-labels"
opfile observe
run_agent implement
check "agent-run (observe): routing.env as before" 'grep -q "^opencode run .*-m opencode-go/deepseek-v4.1-flash" "$w/calls" && ! grep -q "^claude" "$w/calls"'

# 3. factory_review_settings
review() { ( AUTO_REVIEW_BLOCKING=blocker; AUTO_REVIEW_FIX_ROUNDS=2; REVIEW_ADVICE_REPOS="Other/repo"
  source "$w/config/factory-overlay.sh"; factory_review_settings > "$w/review.log"
  printf '%s|%s|%s|%s' "$AUTO_REVIEW_BLOCKING" "$AUTO_REVIEW_FIX_ROUNDS" "$REVIEW_ADVICE_REPOS" "$FACTORY_REVIEW_HOLD" ); }
opfile enforce
check "review (enforce): union of blocking, lower fix rounds, advice for the repository" '[ "$(review)" = "blocker major|1|Other/repo Majowka/demo|" ]'
opfile observe
check "review (observe): review.env unchanged, logged" '[ "$(review)" = "blocker|2|Other/repo|" ] && grep -q "(observe): review" "$w/review.log"'
opfile enforce; echo x >> "$w/factory/config.json"
check "review (enforce), changed bundle: auto-merge held" '[ "$(review)" = "blocker|2|Other/repo|factory configuration: the review settings could not be read" ]'
check "review (enforce), no loader in the image: auto-merge held" '[ "$(FACTORY_CONFIG_PY=/nonexistent review)" = "blocker|2|Other/repo|factory configuration: the review settings could not be read" ]'
opfile observe
check "review (observe), changed bundle: no hold" '[ "$(review)" = "blocker|2|Other/repo|" ]'
export FACTORY_CONFIG="$(bundle '{"review": {"fix_rounds": 3}}')"; opfile enforce
check "review: fix rounds above the operator stay at the operator's" '[ "$(review)" = "blocker|2|Other/repo|" ]'

# 4. focus and triage split
export FACTORY_CONFIG="$(bundle "$CFG")"
focus() { ( source "$w/config/factory-overlay.sh"; factory_review_focus 2>/dev/null ); }
check "focus (enforce)" '[ "$(focus)" = "Check the migrations." ]'
opfile observe
check "focus (observe): nothing" '[ -z "$(focus)" ]'
split() { ( source "$w/config/triage-spec.sh"; TRIAGE_SIZE="$1"; TRIAGE_GOALS=1; triage_split 2>/dev/null && echo yes || echo no ); }
check "triage (observe): M is not split" '[ "$(split M)" = no ] && [ "$(split L)" = yes ]'
opfile enforce
check "triage (enforce, split_size M): M is split, S is not" '[ "$(split M)" = yes ] && [ "$(split S)" = no ]'
check "triage without a factory configuration: L only" '[ "$(FACTORY_CONFIG= split M)" = no ] && [ "$(FACTORY_CONFIG= split L)" = yes ]'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; echo "--- agent log:"; tail -n 20 "$w/agent.log"; exit 1; fi
echo "all tests passed"
