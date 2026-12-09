#!/usr/bin/env bash
# issue-branch.sh (agents/configmap-agent-config.yaml): branch choice of an issue run. gh and git are stubs.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1:3]
d = next(x for x in yaml.safe_load_all(open(root + "/agents/configmap-agent-config.yaml")) if x and x.get("kind") == "ConfigMap" and "issue-branch.sh" in x.get("data", {}))["data"]
open(w + "/issue-branch.sh", "w").write(d["issue-branch.sh"])
PY
mkdir -p "$w/bin"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
cat "$FIX/prs.json"
STUB
cat > "$w/bin/git" <<'STUB'
#!/usr/bin/env bash
# git ls-remote --exit-code --heads origin refs/heads/<b>
b="${!#}"; b="${b#refs/heads/}"
grep -qxF "$b" "$FIX/remote.txt"
STUB
chmod +x "$w/bin/gh" "$w/bin/git"
export PATH="$w/bin:$PATH" FIX="$w/fix"; mkdir -p "$FIX"
source "$w/issue-branch.sh"

echo '[]' > "$FIX/prs.json"; : > "$FIX/remote.txt"
[ "$(issue_branch_pick o/r 5 issue-5-x)" = "issue-5-x" ] && ok "free name is kept" || bad "free name"

echo issue-5-x > "$FIX/remote.txt"
[ "$(issue_branch_pick o/r 5 issue-5-x)" = "issue-5-x-r2" ] && ok "leftover branch: -r2" || bad "r2"

printf 'issue-5-x\nissue-5-x-r2\n' > "$FIX/remote.txt"
[ "$(issue_branch_pick o/r 5 issue-5-x)" = "issue-5-x-r3" ] && ok "two leftovers: -r3" || bad "r3"

{ echo issue-5-x; for i in $(seq 2 25); do echo "issue-5-x-r$i"; done; } > "$FIX/remote.txt"; echo '[]' > "$FIX/prs.json"
r="$(issue_branch_pick o/r 5 issue-5-x)"
case "$r" in issue-5-x-r[0-9][0-9][0-9][0-9][0-9][0-9]*) ok "after the cap: unique suffix ($r)" ;; *) bad "cap: $r" ;; esac

echo '[{"headRefName":"issue-5-other","url":"https://github.com/o/r/pull/9"},{"headRefName":"issue-55-x","url":"https://github.com/o/r/pull/10"}]' > "$FIX/prs.json"
r="$(issue_branch_pick o/r 5 issue-5-x)"
[ "$r" = "SKIP https://github.com/o/r/pull/9" ] && ok "open PR of the issue: skip (issue-55 does not match issue-5)" || bad "skip: $r"

echo '[{"headRefName":"issue-55-x","url":"u"}]' > "$FIX/prs.json"; : > "$FIX/remote.txt"
[ "$(issue_branch_pick o/r 5 issue-5-x)" = "issue-5-x" ] && ok "other issue's PR ignored" || bad "prefix"

p="$repo_root/tekton/pipeline-issue-agent.yaml"
grep -q 'issue_branch_pick' "$p" && grep -q 'touch /workspace/skip' "$p" && ok "pipeline wiring" || bad "pipeline wiring"

c="$repo_root/tekton/pipeline-issue-comment-agent.yaml"
grep -q 'issue_branch_pick' "$c" && ok "comment pipeline wiring" || bad "comment pipeline wiring"
re="$(grep -o "grep -qiE '[^']*implement[^']*'" "$c" | head -n1 | cut -d"'" -f2)"
for b in '@ai implement' $'  @AI implement\r' $'text\n@ai implement only the docs'; do
  printf '%s\n' "$b" | tr -d '\r' | grep -qiE "$re" && ok "implement command: ${b@Q}" || bad "implement not matched: ${b@Q}"
done
for b in '@ai how would you implement this?' '@ai implementation notes?' '@ai fix'; do
  printf '%s\n' "$b" | grep -qiE "$re" && bad "matched: $b" || ok "not an implement command: $b"
done
exit $fail
