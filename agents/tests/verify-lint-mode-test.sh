#!/usr/bin/env bash
# VERIFY_MODE=lint of the mesh-manager verify script: the lint steps of the go and bridge gates (one shared definition) run on
# the changed packages / files only, a finding is exit 1, nothing to lint is exit 0, and `describe` tells the agent how to run it.
# Needs bash, git.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
awk '$0 == "  verify--majowka--mesh-manager.sh: |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm" > "$w/mm.sh"
check "script extracted" "grep -q '^go_lint()' $w/mm.sh"

mkdir -p "$w/bin"
# fake tools record their arguments; GL_FAIL=1 makes golangci-lint report a finding
for t in go uv; do printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\nexit 0\n' "$t" "$w" > "$w/bin/$t"; done
printf '#!/usr/bin/env bash\necho "golangci-lint $*" >> "%s/calls"\n[ -n "${GL_FAIL:-}" ] && { echo "bridge-go/x/x.go:3: Error return value of recv.Close is not checked (errcheck)"; exit 1; }\nexit 0\n' "$w" > "$w/bin/golangci-lint"
chmod +x "$w/bin/"*
export PATH="$w/bin:$PATH"
home="$w/home"; mkdir -p "$home/.cache/verify-venv/mesh-manager-bridge/bin"
for t in flake8 bandit; do printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\nexit 0\n' "$t" "$w" > "$home/.cache/verify-venv/mesh-manager-bridge/bin/$t"; done
chmod +x "$home/.cache/verify-venv/mesh-manager-bridge/bin/"*

r="$w/repo"; mkdir -p "$r/bridge-go/x" "$r/bridge-go/y" "$r/bridge/pkg" "$r/bridge/tests"
cd "$r" && git init -q -b develop && git config user.email t@t && git config user.name t
echo "module m" > bridge-go/go.mod; echo "package x" > bridge-go/x/x.go; echo "package y" > bridge-go/y/y.go
echo "x = 1" > bridge/pkg/a.py; echo "x = 1" > bridge/tests/t.py; echo hello > README.md
git add -A && git commit -qm base
run_lint() { ( cd "$r" && HOME="$home" VERIFY_OUT="$w/out" VERIFY_MODE=lint bash "$w/mm.sh" ); }

: > "$w/calls"
echo "x = 2" >> README.md
out="$(run_lint 2>&1)"; rc=$?
check "nothing to lint: exit 0, no tool called" "[ $rc -eq 0 ] && [ ! -s $w/calls ] && grep -q 'lint: clean' <<<\"\$out\""

: > "$w/calls"
echo "// c" >> bridge-go/x/x.go
out="$(run_lint 2>&1)"; rc=$?
check "changed Go file: only its package is vetted and linted" "[ $rc -eq 0 ] && grep -q '^golangci-lint run --timeout=5m --concurrency=2 ./x\$' $w/calls && ! grep -q '\./y' $w/calls && ! grep -q 'tests\|flake8' $w/calls"
check "changed Go file: the three go vet variants run" "[ \$(grep -c '^go vet' $w/calls) -eq 3 ] && grep -q 'go vet -tags openwrt ./x' $w/calls"

out="$(GL_FAIL=1 run_lint 2>&1)"; rc=$?
check "a golangci-lint finding: exit 1, finding shown, told to fix" "[ $rc -eq 1 ] && grep -q 'errcheck' <<<\"\$out\" && grep -q 'fix them before you finish' <<<\"\$out\""

: > "$w/calls"; git checkout -q bridge-go
echo "x = 3" >> bridge/pkg/a.py; echo "x = 3" >> bridge/tests/t.py
out="$(run_lint 2>&1)"; rc=$?
check "changed bridge files: flake8 on both, Bandit only on production code, no Go tool" "[ $rc -eq 0 ] && grep -q '^flake8 pkg/a.py tests/t.py ' $w/calls && grep -q '^bandit -q bridge/pkg/a.py -x' $w/calls && ! grep -q '^go\|golangci' $w/calls"

: > "$w/calls"; git checkout -q bridge
echo "go 1.27" >> bridge-go/go.mod
out="$(run_lint 2>&1)"; rc=$?
check "go.mod changed: the whole module is linted" "grep -q '^golangci-lint run --timeout=5m --concurrency=2 ./...\$' $w/calls"

# golangci-lint missing from the image: skipped with a note, not a finding (PATH without any golangci-lint, real or fake)
: > "$w/calls"; mkdir -p "$w/sys"
for f in /usr/bin/* /bin/*; do b="$(basename "$f")"; case "$b" in golangci-lint|go) ;; *) [ -e "$w/sys/$b" ] || ln -s "$f" "$w/sys/$b" ;; esac; done
for t in go uv; do ln -sf "$w/bin/$t" "$w/sys/$t"; done
out="$(cd "$r" && PATH="$w/sys" HOME="$home" VERIFY_OUT="$w/out" VERIFY_MODE=lint "$(command -v bash)" "$w/mm.sh" 2>&1)"; rc=$?
check "golangci-lint not installed: exit 0, skipped, no fix-it-now message" "[ $rc -eq 0 ] && grep -q 'not installed here, skipped' <<<\"\$out\" && ! grep -q 'fix them' <<<\"\$out\" && ! grep -q '^go ' $w/calls"

# the gate uses the same functions (no second copy of the lint commands)
check "gate_go and the bridge gate call the shared lint functions" "grep -A3 '^gate_go()' $w/mm.sh | grep -q 'go_lint' && grep -A5 '^gate_bridge()' $w/mm.sh | grep -q 'bridge_lint'"
check "only go_lint holds the golangci-lint call" "[ \$(grep -c 'golangci-lint run' $w/mm.sh) -eq 1 ]"

out="$(cd "$r" && HOME="$home" VERIFY_MODE=describe bash "$w/mm.sh")"
check "describe tells the agent to run the lint mode" "grep -q 'VERIFY_MODE=lint bash /config/verify--majowka--mesh-manager.sh' <<<\"\$out\""
[ -n "${DBG:-}" ] && { echo "$out"; cat "$w/calls"; }
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
