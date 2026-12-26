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
  && grep -q 'AGENT_MODEL_MIN_SONNET' "$here/agents/agent-config/agent-run.sh" || { echo "FAIL: task text out of step"; exit 1; }
echo "self-review-diff-test: ok"
# a big change gets the deeper review (Sonnet, 10 minutes, 30 calls) and the prompt has the "outside the diff" check
grep -q 'review_minutes=10; review_calls=30' "$f" && grep -q 'What the diff only touches from outside' "$f" || { echo "FAIL: big-change review missing"; exit 1; }
echo "self-review-diff-test: big-change ok"
# the size count skips lock files, generated code and openapi.json (also at the root), but counts block.py / clock.ts
w="$(mktemp -d)"; ( cd "$w" && git init -q . && git config user.email a@b && git config user.name t && echo x > README && git add . && git commit -qm i \
  && mkdir -p src && for x in block.py src/clock.ts package-lock.json openapi.json src/a.generated.ts uv.lock yarn.lock pnpm-lock.yaml; do seq 1 10 > "$x"; done && git add -A \
  && mkdir -p public/locales/pl src/i18n && seq 1 10 > public/locales/pl/app.json && seq 1 10 > src/i18n/index.ts && git add -A \
  && got="$(git diff --cached --numstat HEAD -- . ':(exclude,glob)**/*.lock' ':(exclude,glob)**/*-lock.json' ':(exclude,glob)**/*-lock.yaml' ':(exclude,glob)**/*.generated.*' ':(exclude,glob)**/openapi.json' ':(exclude,glob)**/locales/**/*.json' ':(exclude,glob)**/i18n/**/*.json' ':(exclude,glob)**/translations/**/*.json' | cut -f3 | sort | tr '\n' ' ')" \
  && [ "$got" = "block.py src/clock.ts src/i18n/index.ts " ] ) || { echo "FAIL: size pathspecs"; exit 1; }
grep -q "':(exclude,glob)\*\*/openapi.json'" "$f" && grep -qF "':(exclude,glob)**/locales/**/*.json'" "$f" || { echo "FAIL: pathspecs not in the task"; exit 1; }
rm -rf "$w"; echo "self-review-diff-test: pathspecs ok"
# a self-review that gave no verdict is reported as not completed (never as a round that ran) and keeps auto-merge off
grep -q 'self-review: NOT COMPLETED' "$f" && grep -q 'review_done=1' "$f" && grep -q 'NOT self-reviewed' "$f" && grep -q 'self-review-failed' "$f" || { echo "FAIL: unfinished self-review is not reported"; exit 1; }
echo "self-review-diff-test: not-completed ok"
# the model of a merge goes by the difference from the automatic merge (conflict resolutions), not by the whole pull request
m="$(mktemp -d)"; ( cd "$m" && git init -q -b develop . && git config user.email a@b && git config user.name t && echo base > c.txt && git add . && git commit -qm base \
  && git checkout -qb pr && seq 1 400 > big.txt && echo pr > c.txt && git add . && git commit -qm pr && git checkout -q develop && echo dev > c.txt && git commit -qam dev \
  && git checkout -q pr && { git merge --no-commit --no-ff develop >/dev/null 2>&1 || true; } && echo both > c.txt && git add -A \
  && auto="$(git merge-tree --write-tree HEAD MERGE_HEAD 2>/dev/null | head -n 1 || true)" \
  && [ "$(git diff --cached --name-only "$auto" | tr '\n' ' ')" = "c.txt " ] \
  && [ "$(git diff --cached --name-only MERGE_HEAD | tr '\n' ' ')" = "big.txt c.txt " ] ) || { echo "FAIL: merge size"; exit 1; }
grep -q 'git merge-tree --write-tree HEAD MERGE_HEAD' "$f" || { echo "FAIL: merge size not in the task"; exit 1; }
rm -rf "$m"; echo "self-review-diff-test: merge size ok"

# a reviewer that answers with the verdict as text (no self-review.md) is read from this round's part of the log, not from an earlier round
f="$here/tekton/task-verify-build.yaml"
grep -q 'review_log_from=' "$f" && grep -q 'gave its verdict as text' "$f" || { echo "FAIL: text verdict fallback missing"; exit 1; }
awk_prog="$(grep -F "awk '{ if (match(\$0, /^[[:space:]]*VERDICT:" "$f" | sed -E "s|.*awk '(.*)' /workspace.*|\1|")"
[ -n "$awk_prog" ] || { echo "FAIL: verdict awk not found"; exit 1; }
lg="$(mktemp)"; printf '%s\n' 'old round' 'VERDICT: fix' '1. [blocker] old' '=== REVIEW ===' 'looked at it' 'VERDICT: ok' 'fine' > "$lg"
got="$(tail -n +4 "$lg" | awk "$awk_prog" | head -n 1)"
[ "$got" = "VERDICT: ok" ] || { echo "FAIL: text verdict: '$got'"; exit 1; }
[ -z "$(printf 'no verdict here\n' | awk "$awk_prog")" ] || { echo "FAIL: verdict from nothing"; exit 1; }
grep -q 'outside its verdict part' "$f" || { echo "FAIL: remarks before the verdict are not guarded"; exit 1; }
# ok followed by unsure leaves nothing; a plain ok is kept
printf '%s\n' 'VERDICT: ok' 'VERDICT: unsure' 'did not read all' > "$lg"
[ -z "$(awk "$awk_prog" "$lg")" ] || { echo "FAIL: ok then unsure kept"; exit 1; }
grep -q 'No "| grep -q" on a pipe' "$f" && ! grep -q 'self-review.log | grep -qiE' "$f" || { echo "FAIL: pipe into grep -q"; exit 1; }
# mm#9005 (PR 9082): the reviewer compared the tree with a newer origin/develop and blocked a release that landed after the run started
grep -q 'never against origin/develop or another remote branch' "$f" && grep -q 'a file that the diff does not touch is not a finding' "$f" || { echo "FAIL: self-review prompt lacks the moving-base rule"; exit 1; }
rm -f "$lg"; echo "self-review-diff-test: text-verdict ok"
