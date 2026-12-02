#!/usr/bin/env bash
# Self-review fix scope (test #5, 2026-12-01: a comment limited to two Go points, the self-review fix widened the change
# into bridge/ and backend/): verify-build's scope_guard reverts what a fix round changed outside the files of the change,
# their directories and the plan's files, and the prompts tell the reviewer and the fixer about the scope.
# Needs bash, git, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
v = yaml.safe_load(open(root + "/tekton/task-verify-build.yaml"))["spec"]["steps"]
s = "\n".join(x.get("script", "") for x in v)
open(w + "/verify.sh", "w").write(s)
i = s.index("scope_guard() {")
j = s.index("scope_reguard() {")
open(w + "/sr.sh", "w").write(s[j:s.index("\n}\n", j) + 3] if "\n}\n" in s[j:] else "")
open(w + "/sg.sh", "w").write(s[i:s.index("\n        }\n", i) + 10] if "\n        }\n" in s[i:] else s[i:s.index("\n}\n", i) + 3])
PY
grep -q 'scope_guard' "$w/sg.sh" || { bad "scope_guard not found"; exit 1; }
cd "$w" && mkdir r && cd r && git init -q && git config user.email a@b && git config user.name a
mkdir -p go/sub bridge backend docs && for f in go/a.go bridge/x.py backend/y.py docs/p.md; do echo 1 > $f; done
git add -A && git commit -qm init
echo 2 >> go/a.go; git add -A; before="$(git write-tree)"
# the fix round: a test next to the code (ok), a subdirectory (ok), a file the plan names (ok), other components (reverted)
echo n > go/a_test.go; echo n > go/sub/t.go; echo 2 >> docs/p.md; echo 2 >> bridge/x.py; echo n > backend/new.py
mkdir -p "$w/out"; OUT="$w/out"; echo '{"files":["docs/p.md"]}' > "$OUT/plan.json"
source "$w/sg.sh"
reverted="$(scope_guard "$before" | sort | tr '\n' ' ')"
[ "$reverted" = "backend/new.py bridge/x.py " ] && ok "reverted only the out-of-scope files ($reverted)" || bad "reverted: '$reverted'"
[ "$(cat bridge/x.py)" = 1 ] && [ ! -e backend/new.py ] && ok "files back to the state before the fix" || bad "files not restored"
[ -f go/a_test.go ] && [ -f go/sub/t.go ] && grep -q 2 docs/p.md && ok "in-scope edits kept" || bad "in-scope edit lost"
grep -q "Stay within the scope of the task" "$w/verify.sh" && grep -q "Out of scope: the fix can touch" "$w/verify.sh" && ok "review and fix prompts state the scope" || bad "prompts lack the scope"
# renames, non-ASCII names, agent file, manifests
git add -A; git commit -qm r; echo 3 >> go/a.go; git add -A; before="$(git write-tree)"
git mv bridge/x.py bridge/z.py; echo n > backend/é.py; echo n > 'backend/a"b.py'; echo n > .agent-regression-test.txt; echo n > backend/go.sum
reverted="$(scope_guard "$before" | sort | tr '\n' ' ')"
[ "$reverted" = 'backend/a"b.py backend/é.py bridge/x.py bridge/z.py ' ] && [ ! -e 'backend/a"b.py' ] && [ "$(cat bridge/x.py)" = 1 ] && [ ! -e bridge/z.py ] && [ ! -e backend/é.py ] && ok "rename and non-ASCII reverted ($reverted)" || bad "rename/non-ASCII: '$reverted'"
[ -f .agent-regression-test.txt ] && [ -f backend/go.sum ] && ok "agent file and manifest kept" || bad "agent file or manifest lost"
# build-fix attempt: reverted paths may not come back, other edits stay
source "$w/sr.sh"
scope_forbidden=("bridge/x.py" "backend/new.py")
git add -A; git commit -qm c; git add -A; fix_base="$(git write-tree)"
echo n > bridge/x.py; echo n > backend/new.py; echo n > go/fix.go
reverted="$(scope_reguard "$fix_base" | sort | tr '\n' ' ')"
[ "$reverted" = "backend/new.py bridge/x.py " ] && [ -f go/fix.go ] && [ ! -e backend/new.py ] && ok "build fix cannot bring back reverted files; in-scope edit kept" || bad "reguard: '$reverted'"
grep -q "must stay as they are" "$w/verify.sh" && ok "build-fix prompt names the forbidden files" || bad "build-fix prompt lacks forbidden files"
exit $fail
