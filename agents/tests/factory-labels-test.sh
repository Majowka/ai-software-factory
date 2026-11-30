#!/usr/bin/env bash
# Labels of the run (regression-test.sh: factory_labels, is_bug): with FACTORY_CONFIG (result of load-factory-config) only
# from the bundle checked by digest, never from /workspace/agent-labels; a changed bundle counts as a bug (stricter verify).
# Without FACTORY_CONFIG (pipelines without the task) the old file. Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$tmp/regression-test.sh" <<'PY'
import sys, yaml
open(sys.argv[2], "w").write(yaml.safe_load(open(sys.argv[1]))["data"]["regression-test.sh"].replace("/workspace/agent-labels", sys.argv[2] + ".agent-labels"))
PY
export FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$tmp/bundle"
bundle() { python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$@" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
print("%s:%s:absent" % ("a" * 40, fc.write_bundle(sys.argv[2], {"status": "absent", "config": {}}, None, sys.argv[3:])))
PY
}
bug() { ( source "$tmp/regression-test.sh"; is_bug ) && echo yes || echo no; }

printf 'bug\n' > "$tmp/regression-test.sh.agent-labels"
export FACTORY_CONFIG="$(bundle enhancement engine:claude)"
check "bundle without bug: not a bug, whatever agent-labels says" '[ "$(bug)" = no ]'
check "bundle labels are returned" '[ "$( source "$tmp/regression-test.sh"; factory_labels | tr "\n" " ")" = "enhancement engine:claude " ]'
export FACTORY_CONFIG="$(bundle Bug)"
: > "$tmp/regression-test.sh.agent-labels"
check "bundle with Bug: a bug, whatever agent-labels says" '[ "$(bug)" = yes ]'
export FACTORY_CONFIG="$(bundle enhancement)"
printf 'enhancement\nengine:opencode\n' > "$FACTORY_BUNDLE_DIR/labels"
check "bundle changed after loading: counts as a bug" '[ "$(bug)" = yes ]'
check "bundle changed after loading: factory_labels exit 3" '( source "$tmp/regression-test.sh"; factory_labels >/dev/null; [ $? = 3 ] )'
unset FACTORY_CONFIG
printf 'regression\n' > "$tmp/regression-test.sh.agent-labels"
check "no FACTORY_CONFIG: the old agent-labels file" '[ "$(bug)" = yes ]'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
