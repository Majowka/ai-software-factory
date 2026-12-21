#!/usr/bin/env bash
# The mesh-manager verify script lists the changed files for a conflict run (base merged and staged) against MERGE_HEAD, not against the
# old fork point: the files develop changed since the fork must not select gates/tests (mm #7172: Tailwind PR, 12 min verify).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
cp "$repo_root/agents/agent-config/verify--majowka--mesh-manager.sh" "$w/script.sh"
awk '/^changed\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' "$w/script.sh" > "$w/changed.sh"
check "changed() extracted" "grep -q MERGE_HEAD $w/changed.sh"
repo="$w/repo"; mkdir -p "$repo/frontend/src" && cd "$repo" && git init -q -b develop && git config user.email t@t && git config user.name t
echo a > frontend/src/a.ts; echo '{}' > frontend/package.json; git add -A; git commit -qm init
git checkout -q -b pr; echo pr > frontend/src/a.ts; git commit -qam pr
git checkout -q develop; echo dev > frontend/package.json; echo n > frontend/src/new.ts; git add -A; git commit -qm dev
git checkout -q pr; git remote add origin "$repo"; git fetch -q origin 2>/dev/null
base_ref=develop; default_ref=develop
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
# PR branch with an upstream (base_ref = the PR branch's own upstream, develop only as default_ref): develop's staged merge is still excluded
git reset -q --hard HEAD~1 2>/dev/null; git checkout -q -B pr2 pr 2>/dev/null
git -c merge.verifySignatures=false merge --no-commit --no-ff develop >/dev/null 2>&1; echo merged > frontend/src/a.ts; git add -A
git branch -q prbase pr 2>/dev/null; base_ref=prbase; default_ref=develop
out="$(changed)"; check "base_ref = PR branch, merge of develop: only the PR's change" "[ \"\$out\" = frontend/src/a.ts ]"
# The agent's own merge commit M is in develop but not in the PR upstream, tree == M (empty MERGE_HEAD diff): the fork-point diff, not an empty list
git merge --abort >/dev/null 2>&1 || true; git reset -q --hard; git clean -qfd; rm -f "$(git rev-parse --git-dir)/MERGE_HEAD"
git checkout -q -B pr3 pr || { echo "FAIL fixture: checkout pr3"; exit 1; }
git -c merge.verifySignatures=false merge -q --no-edit develop >/dev/null 2>&1 || { echo "FAIL fixture: merge of develop"; exit 1; }
m="$(git rev-parse HEAD)"; git branch -q -f develop "$m"
git checkout -q develop && echo later > later.txt && git add -A && git commit -qm later && git checkout -q pr3   # develop moved on: M is an older commit of it
echo "$m" > "$(git rev-parse --git-dir)/MERGE_HEAD"; base_ref=prbase; default_ref=develop
check "fixture: M is an ancestor of develop" "git merge-base --is-ancestor MERGE_HEAD develop"
check "fixture: M is not an ancestor of the PR upstream" "! git merge-base --is-ancestor MERGE_HEAD prbase"
check "fixture: the MERGE_HEAD diff is empty" "[ -z \"\$(git diff --name-only MERGE_HEAD)\" ]"
out="$(changed)"; check "own merge commit in develop, empty MERGE_HEAD diff: fork-point fallback, not empty" "grep -qx frontend/src/new.ts <<<\"\$out\""
rm -f "$(git rev-parse --git-dir)/MERGE_HEAD"
# A real staged merge of the tip of develop that adds nothing of the PR's own: the empty list is right (not the fork-point diff)
git reset -q --hard pr3; git checkout -q -B pr4 pr3; git reset -q --hard develop; git checkout -q -B pr5 pr3
git reset -q --hard "$m"; tip="$(git rev-parse develop)"; echo "$tip" > "$(git rev-parse --git-dir)/MERGE_HEAD"; git read-tree -u --reset "$tip"
out="$(changed)"; check "staged merge of the tip of develop, nothing of the PR's own: empty list" "[ -z \"\$out\" ]"
rm -f "$(git rev-parse --git-dir)/MERGE_HEAD"
[ "$fails" -eq 0 ] || exit 1
