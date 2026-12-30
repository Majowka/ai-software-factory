#!/usr/bin/env bash
# issue-branch.sh (agents/configmap-agent-config.yaml): branch choice of an issue run. gh and git are stubs.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
cp "$repo_root/agents/agent-config/issue-branch.sh" "$w/issue-branch.sh"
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
# Gate for runs that start new work: bare `@ai implement` and an approved-plan `@ai go`
for b in '@ai implement' $'  @AI implement\r' $'text\n@ai implement only the docs'; do
  rival_gate_applies "" "$b" && ok "implement command: ${b@Q}" || bad "implement not matched: ${b@Q}"
done
for b in '@ai how would you implement this?' '@ai implementation notes?' '@ai fix' '@ai go'; do
  rival_gate_applies "" "$b" && bad "matched: $b" || ok "not an implement command: $b"
done
rival_gate_applies "plan-comment-id-1" "@ai go" && ok "go run (approved plan): gated" || bad "go run not gated"
grep -q 'rival_gate_applies "\$APPROVED_PLAN" "\$COMMENT_BODY"' "$c" && ok "comment prepare uses the shared gate" || bad "comment prepare gate"
grep -q '/workspace/rival-gate' "$c" && grep -q 'issue_rival_pr' "$c" && grep -q 'issue_rival_pr' "$p" && ok "pre-publish check wired in both pipelines" || bad "pre-publish wiring"

# Scenario mesh-manager#10169/#10170: label run and `@ai go` run of one issue; the second finds the first one's PR right before publishing
echo '[{"headRefName":"issue-5-x","url":"https://github.com/o/r/pull/1"}]' > "$FIX/prs.json"
[ "$(issue_rival_pr o/r 5 issue-5-x-c77)" = "https://github.com/o/r/pull/1" ] && ok "rival PR of the issue found before publish" || bad "rival not found"
[ -z "$(issue_rival_pr o/r 5 issue-5-x)" ] && ok "own branch is not a rival" || bad "own branch counted"
[ -z "$(issue_rival_pr o/r 55 issue-55-x)" ] && ok "issue-5 PR is not a rival of issue 55" || bad "prefix rival"
echo '[]' > "$FIX/prs.json"
[ -z "$(issue_rival_pr o/r 5 issue-5-x)" ] && ok "no PR: publish goes on" || bad "false rival"
exit $fail
