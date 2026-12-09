#!/usr/bin/env bash
# The mesh-manager verify script lists the changed files for a conflict run (base merged and staged) against MERGE_HEAD, not against the
# old fork point: the files develop changed since the fork must not select gates/tests (mm #7172: Tailwind PR, 12 min verify).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cm="$repo_root/agents/configmap-agent-config.yaml"
awk '$0 == "  verify--majowka--mesh-manager.sh: |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm" > "$w/script.sh"
awk '/^changed\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' "$w/script.sh" > "$w/changed.sh"
check "changed() extracted" "grep -q MERGE_HEAD $w/changed.sh"
repo="$w/repo"; mkdir -p "$repo/frontend/src" && cd "$repo" && git init -q -b develop && git config user.email t@t && git config user.name t
echo a > frontend/src/a.ts; echo '{}' > frontend/package.json; git add -A; git commit -qm init
git checkout -q -b pr; echo pr > frontend/src/a.ts; git commit -qam pr
git checkout -q develop; echo dev > frontend/package.json; echo n > frontend/src/new.ts; git add -A; git commit -qm dev
git checkout -q pr; git remote add origin "$repo"; git fetch -q origin 2>/dev/null
base_ref=develop
source "$w/changed.sh"
out="$(changed)"; check "no merge: the diff from the fork point (the PR only)" "[ \"\$out\" = frontend/src/a.ts ]"
git merge --no-commit --no-ff develop >/dev/null 2>&1 || true
echo merged > frontend/src/a.ts; git add -A
out="$(changed)"; check "staged merge: only the PR's own change, not develop's" "[ \"\$out\" = frontend/src/a.ts ]"
[ "$fails" -eq 0 ] || exit 1
