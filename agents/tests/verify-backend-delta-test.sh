#!/usr/bin/env bash
# Delta mode of the mesh-manager backend gate: after a fix on a tree where the gate passed, only the tests the fix affects run.
# Tests the helpers (backend_manifest, backend_delta_files, backend_module_tests, backend_delta_select) of the verify script in
# agents/configmap-agent-config.yaml: what is selected, and that anything shared or unusual falls back to the full gate (exit 1).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP:-}" ] || trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
awk '$0 == "  verify--majowka--mesh-manager.sh: |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm" > "$w/script.sh"
awk '/^# ---- Delta mode of the backend gate/ { on = 1 } on { print } /^gate_backend\(\) \{/ { exit }' "$w/script.sh" | sed '$d' > "$w/funcs.sh"
check "helpers extracted" "grep -q '^backend_delta_select()' $w/funcs.sh && grep -q '^backend_manifest()' $w/funcs.sh"

repo="$w/repo"; mkdir -p "$repo/backend/app/services" "$repo/backend/app/api" "$repo/backend/app/core" "$repo/backend/tests/unit/services" "$repo/backend/tests/unit/api" "$repo/scripts"
cd "$repo" && git init -q && git config user.email t@t && git config user.name t
echo 'def f(): return 1' > backend/app/services/foo.py
echo 'from app.services import foo' > backend/app/api/routes.py
echo 'def g(): return 2' > backend/app/services/lonely.py
echo 'import app.services.foo' > backend/tests/unit/services/test_foo.py
echo 'from app.api import routes' > backend/tests/unit/api/test_routes.py
echo 'x = 1' > backend/app/core/config.py
echo 'x' > backend/requirements_ci.txt
git add -A && git commit -qm init

cat > "$w/drv.sh" <<DRV
set -uo pipefail
ROOT="$repo"
source "$w/funcs.sh"
"\$@"
DRV
sel() { printf '%s\n' "$@" | bash "$w/drv.sh" backend_delta_select; }

out="$(sel backend/tests/unit/services/test_foo.py)"; check "a changed test runs itself" "[ \"\$out\" = tests/unit/services/test_foo.py ]"
out="$(sel backend/app/services/foo.py)"; check "a changed module runs the tests that import it" "grep -qx tests/unit/services/test_foo.py <<<\"\$out\""
check "a changed module also runs the tests of its importers (one level)" "grep -qx tests/unit/api/test_routes.py <<<\"\$out\""
sel backend/app/services/lonely.py >/dev/null; check "a module no test mentions: full gate" "[ \$? -eq 1 ]"
sel backend/app/core/config.py >/dev/null; check "core/ is shared: full gate" "[ \$? -eq 1 ]"
sel backend/requirements_ci.txt >/dev/null; check "requirements: full gate" "[ \$? -eq 1 ]"
sel backend/tests/helpers/factories.py >/dev/null; check "a helper under tests/ (not test_*.py): full gate" "[ \$? -eq 1 ]"
sel backend/tests/conftest.py >/dev/null; check "conftest: full gate" "[ \$? -eq 1 ]"
sel scripts/x.py >/dev/null; check "scripts/: full gate" "[ \$? -eq 1 ]"
sel backend/app/services/__init__.py >/dev/null; check "__init__: full gate" "[ \$? -eq 1 ]"
sel backend/tests/unit/services/test_foo.py backend/app/core/config.py >/dev/null; check "one shared file among test files: full gate" "[ \$? -eq 1 ]"
printf '' | bash "$w/drv.sh" backend_delta_select >/dev/null; check "empty delta: full gate" "[ \$? -eq 1 ]"
many="$(for i in $(seq 1 13); do echo backend/tests/unit/services/test_foo.py; done)"
printf '%s\n' "$many" | bash "$w/drv.sh" backend_delta_select >/dev/null; check "more than 12 files: full gate" "[ \$? -eq 1 ]"

# manifest and delta files
bash "$w/drv.sh" backend_manifest > "$w/m1"
echo 'def f(): return 3' > backend/app/services/foo.py
echo 'new' > backend/tests/unit/services/test_new.py
rm backend/app/services/lonely.py
bash "$w/drv.sh" backend_manifest > "$w/m2"
d="$(bash "$w/drv.sh" backend_delta_files "$w/m1" "$w/m2")"
check "delta files: modified, added and removed paths" "[ \"\$d\" = \"\$(printf 'backend/app/services/foo.py\nbackend/app/services/lonely.py\nbackend/tests/unit/services/test_new.py')\" ]"
bash "$w/drv.sh" backend_delta_files "$w/m2" "$w/m2" | grep -q . ; check "same manifest: no delta" "[ \$? -eq 1 ]"
out="$(printf '%s\n' "$d" | bash "$w/drv.sh" backend_delta_select)"; rc=$?
check "removed module in the delta: full gate" "[ $rc -eq 1 ]"
out="$(printf 'backend/app/services/foo.py\nbackend/tests/unit/services/test_new.py\n' | bash "$w/drv.sh" backend_delta_select)"
check "module + new test: both selected" "grep -qx tests/unit/services/test_new.py <<<\"\$out\" && grep -qx tests/unit/services/test_foo.py <<<\"\$out\""
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
