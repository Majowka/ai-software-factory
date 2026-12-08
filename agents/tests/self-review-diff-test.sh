#!/usr/bin/env bash
# Self-review of verify-build (tekton/task-verify-build.yaml): after a staged merge of the base branch the diff holds only the
# changes of the pull request (against MERGE_HEAD), and the prompt asks for the whole diff and the dependency checks.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)/.."
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT; cd "$t"
git init -q -b develop . ; git config user.email a@b; git config user.name t
echo a > a.txt; echo b > b.txt; git add .; git commit -qm base
git checkout -qb pr; echo pr >> a.txt; git commit -qam pr
git checkout -q develop; echo dev >> b.txt; git commit -qam dev
git checkout -q pr; git merge --no-commit --no-ff develop >/dev/null
diff_base=HEAD; git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 && diff_base=MERGE_HEAD
d="$(git diff --cached "$diff_base" --name-only)"
[ "$d" = "a.txt" ] || { echo "FAIL: diff holds '$d', want only a.txt"; exit 1; }
f="$here/tekton/task-verify-build.yaml"
grep -q 'diff_base=MERGE_HEAD' "$f" && grep -q 'VERDICT: unsure' "$f" && grep -q 'AGENT_MODEL_MIN_SONNET' "$f" \
  && grep -q 'AGENT_MODEL_MIN_SONNET' "$here/agents/configmap-agent-config.yaml" || { echo "FAIL: task text out of step"; exit 1; }
echo "self-review-diff-test: ok"
# a big change gets the deeper review (Sonnet, 10 minutes, 30 calls) and the prompt has the "outside the diff" check
grep -q 'review_minutes=10; review_calls=30' "$f" && grep -q 'What the diff only touches from outside' "$f" || { echo "FAIL: big-change review missing"; exit 1; }
echo "self-review-diff-test: big-change ok"
