#!/usr/bin/env bash
# Tests of agent-commits.sh (agents/configmap-agent-config.yaml): commits the agent made itself go back to a staged change
# on the start head, with the parents it merged in as MERGE_HEAD, so verify checks them and publish commits and pushes them
# (mm PR 6981). Needs bash, git, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
cp "$repo_root/agents/agent-config/agent-commits.sh" "$tmp/agent-commits.sh"
# shellcheck disable=SC1091
source "$tmp/agent-commits.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# A pull request branch `feature` and a base `develop` that conflict in a.txt
setup() {
  rm -rf "$tmp/r"; git init -q -b develop "$tmp/r"; cd "$tmp/r" || exit 1
  printf 'one\n' > a.txt; git add a.txt; git commit -qm base
  git switch -qc feature; printf 'feature\n' > a.txt; printf 'f\n' > f.txt; git add .; git commit -qm feature
  git switch -q develop; printf 'develop\n' > a.txt; printf 'd\n' > d.txt; git add .; git commit -qm develop
  git switch -q feature; START="$(git rev-parse HEAD)"; DEV="$(git rev-parse develop)"
}
gd() { git rev-parse --git-dir; }

# 1. The agent resolved the conflict and finished the merge itself (git merge --continue / git commit)
setup
git merge -q develop >/dev/null 2>&1; printf 'both\n' > a.txt; git add a.txt; git -c core.editor=true merge --continue >/dev/null 2>&1
check "merge committed by the agent: HEAD moved (precondition)" '[ "$(git rev-parse HEAD)" != "$START" ] && [ -z "$(git status --porcelain)" ]'
out="$(agent_commits_unwind "$START")"
check "merge: HEAD back at the start, the merge is staged" '[ "$(git rev-parse HEAD)" = "$START" ] && [ -n "$(git status --porcelain)" ]'
check "merge: MERGE_HEAD names the merged base" '[ "$(cat "$(gd)/MERGE_HEAD")" = "$DEV" ]'
check "merge: says what it did" 'grep -q "committed .* itself" <<<"$out"'
git commit -q --no-verify -m "Merge develop into feature"
check "merge: the commit of publish is a merge with the base as second parent and the resolved tree" '[ "$(git rev-parse HEAD^2)" = "$DEV" ] && [ "$(git rev-parse HEAD^1)" = "$START" ] && [ "$(cat a.txt)" = both ] && [ -f d.txt ]'
check "merge: the branch now contains develop (the conflict is gone on GitHub)" 'git merge-base --is-ancestor "$DEV" HEAD'

# 2. A plain commit of the agent (no merge): a staged change, no MERGE_HEAD
setup
printf 'x\n' > x.txt; git add x.txt; git commit -qm agent
agent_commits_unwind "$START" >/dev/null
check "plain commit: staged change on the start, no MERGE_HEAD" '[ "$(git rev-parse HEAD)" = "$START" ] && git diff --cached --name-only | grep -qx x.txt && [ ! -f "$(gd)/MERGE_HEAD" ]'

# 3. Nothing committed: no-op, a merge the agent left open keeps its MERGE_HEAD
setup
git merge -q develop >/dev/null 2>&1; printf 'both\n' > a.txt; git add a.txt
before="$(cat "$(gd)/MERGE_HEAD")"
check "open merge: nothing printed, MERGE_HEAD kept" '[ -z "$(agent_commits_unwind "$START")" ] && [ "$(cat "$(gd)/MERGE_HEAD")" = "$before" ] && [ "$(git rev-parse HEAD)" = "$START" ]'

# 4. A fast-forward to the base (commits that exist on a remote branch): the head is merged in, not copied
setup
git switch -q develop; git switch -qc behind develop~1 2>/dev/null || git switch -qc behind "$(git rev-parse develop~1)"
START="$(git rev-parse HEAD)"; git update-ref refs/remotes/origin/develop develop; git merge -q --ff-only develop
agent_commits_unwind "$START" >/dev/null
check "fast-forward: MERGE_HEAD is the base head, tree kept" '[ "$(git rev-parse HEAD)" = "$START" ] && [ "$(cat "$(gd)/MERGE_HEAD")" = "$DEV" ] && [ "$(cat a.txt)" = develop ]'

# 5. A bad start: no-op
setup
printf 'x\n' > x.txt; git add x.txt; git commit -qm agent; h="$(git rev-parse HEAD)"
agent_commits_unwind "" >/dev/null; agent_commits_unwind "nonsense" >/dev/null
check "no start sha: nothing changes" '[ "$(git rev-parse HEAD)" = "$h" ]'

# 6. Under set -euo pipefail (publish) it never fails
setup
check "set -e: survives" '( set -euo pipefail; agent_commits_unwind "$START" >/dev/null; echo ok ) | grep -qx ok'

# 7. mm PR 7279: the merge is staged (MERGE_HEAD) but the tree lost what the base changed: restored, the rest kept
setup
git switch -q develop; printf 'd2\n' > e.txt; printf 'keep\n' > k.txt; git add .; git commit -qm develop2; DEV="$(git rev-parse develop)"
git switch -q feature
git merge -q develop >/dev/null 2>&1; printf 'both\n' > a.txt; git add a.txt; git -c core.editor=true merge --continue >/dev/null 2>&1
agent_commits_unwind "$START" >/dev/null
printf 'mine\n' > f.txt; git checkout -q HEAD -- d.txt e.txt 2>/dev/null; rm -f d.txt e.txt   # the fix agent put the base files back
printf 'edited\n' > k.txt                                                                    # a real edit of a base file stays
out="$(agent_commits_unwind "$START")"
check "revert: MERGE_HEAD kept, files of the base restored" '[ -f d.txt ] && [ -f e.txt ] && [ "$(cat "$(gd)/MERGE_HEAD")" = "$DEV" ]'
check "revert: real edits and resolutions untouched" '[ "$(cat k.txt)" = edited ] && [ "$(cat f.txt)" = mine ] && [ "$(cat a.txt)" = both ]'
check "revert: says which files" 'grep -q "merge integrity: 2 file" <<<"$out"'
git add -A; git commit -q --no-verify -m m
check "revert: the pushed commit has the base files" 'git diff --quiet "$DEV" HEAD -- d.txt e.txt'
# No merge staged: nothing to repair
setup
check "no merge: repair is a no-op" '[ -z "$(merge_integrity_repair "$START")" ]'

# Long history (mm: 4775 first-parent commits): "rev-list | grep -q" died of SIGPIPE under pipefail and the merge of the base was lost
rm -rf "$tmp/r"; git init -q -b develop "$tmp/r"; cd "$tmp/r" || exit 1
for i in $(seq 1 20000); do printf 'commit refs/heads/develop\nmark :%s\ncommitter t <t@t> %s +0000\ndata 1\nx\n' "$i" "$((1700000000 + i))"; [ "$i" = 1 ] || printf 'from :%s\n' "$((i - 1))"; printf '\n'; done | git fast-import --quiet
git reset -q --hard develop
printf 'one\n' > a.txt; git add a.txt; git commit -qm base
git switch -qc feature; printf 'feature\n' > a.txt; git add .; git commit -qm feature
git switch -q develop; printf 'develop\n' > a.txt; git add .; git commit -qm develop
git switch -q feature; START="$(git rev-parse HEAD)"; DEV="$(git rev-parse develop)"
git merge -q develop >/dev/null 2>&1; printf 'both\n' > a.txt; git add a.txt; git -c core.editor=true merge --continue >/dev/null 2>&1
agent_commits_unwind "$START" >/dev/null
check "long history: MERGE_HEAD is the base tip, not the agent's merge" '[ "$(cat "$(gd)/MERGE_HEAD")" = "$DEV" ] && [ -n "$(git diff --cached --name-only "$DEV")" ]'

[ "$fails" = 0 ] && echo "all passed" || { echo "${fails} failed"; exit 1; }
