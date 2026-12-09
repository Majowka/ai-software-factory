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
git -c merge.verifySignatures=false merge --no-commit --no-ff develop >/dev/null 2>&1 || { echo "FAIL merge fixture: git merge failed"; exit 1; }
check "merge fixture created" "git rev-parse -q --verify MERGE_HEAD >/dev/null"
check "MERGE_HEAD is develop" "[ \"\$(git rev-parse MERGE_HEAD)\" = \"\$(git rev-parse develop)\" ]"
echo merged > frontend/src/a.ts; git add -A
out="$(changed)"; check "staged merge: only the PR's own change, not develop's" "[ \"\$out\" = frontend/src/a.ts ]"
# MERGE_HEAD = the agent's own merge commit (not a base commit): the fork-point diff stays (package.json of develop and the PR's file)
git merge-base --is-ancestor MERGE_HEAD develop || exit 1
git commit -qm merged; own="$(git rev-parse HEAD)"; echo "$own" > "$(git rev-parse --git-dir)/MERGE_HEAD"
out="$(changed)"; check "MERGE_HEAD not on the base branch: fork-point fallback" "[ -n \"\$out\" ]"
rm -f "$(git rev-parse --git-dir)/MERGE_HEAD"
[ "$fails" -eq 0 ] || exit 1
