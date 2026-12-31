#!/usr/bin/env bash
# The paths that end a run without a change write their no_change_class, and "Not pushed" quotes the rejected push, not a later fetch
set -u
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
t="$repo_root/tekton"
fail() { echo "FAIL: $*" >&2; exit 1; }
has() { grep -qF -- "$2" "$t/$1" || fail "$1: missing: $2"; }

# every pipeline that can end with an answer or no diff names its class
has pipeline-issue-agent.yaml 'echo agent-no-diff > /workspace/out/no-change-class'
has pipeline-issue-agent.yaml 'echo publish-empty > /workspace/out/no-change-class'
has pipeline-issue-comment-agent.yaml 'echo reply-only > /workspace/out/no-change-class'
has pipeline-pr-comment-agent.yaml 'echo review-nothing > /workspace/out/no-change-class'
# issue-comment-agent: the class is written before the reply and only without a pull request (pr-url.txt)
f="$t/pipeline-issue-comment-agent.yaml"
l1="$(grep -n 'echo reply-only' "$f" | head -1 | cut -d: -f1)"; l2="$(grep -n '=== Replying on the issue ===' "$f" | head -1 | cut -d: -f1)"
[ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] || fail "reply-only must be written before the reply ($l1, $l2)"
sed -n "${l1}p" "$f" | grep -q 'pr-url.txt' || fail "reply-only must depend on the pull request url"

# pr-comment-agent: the quoted error is the last rejected push (PUSH_ERR), set before the loop, kept over a fetch and a merge
f="$t/pipeline-pr-comment-agent.yaml"
for needle in 'PUSH_ERR="$PUSH_OUT"' 'PUSH_ERR="$FETCH_OUT"' 'git_error_tail "$PUSH_ERR" 6' 'git_error_tail "${PUSH_ERR:-${PUSH_OUT:-}}" 6'; do
  grep -qF -- "$needle" "$f" || fail "pr-comment-agent: missing: $needle"
done
if grep -n 'PUSH_OUT="$(git fetch' "$f" >/dev/null; then fail "a fetch must not overwrite PUSH_OUT"; fi
first="$(grep -n 'PUSH_ERR="\$PUSH_OUT"$' "$f" | head -1 | cut -d: -f1)"; loop="$(grep -n 'for _try in 1 2 3' "$f" | head -1 | cut -d: -f1)"
[ -n "$first" ] && [ "$first" -lt "$loop" ] || fail "PUSH_ERR of the first push must be set before the loop ($first, $loop)"
# every rejected retry inside the loop records its own output (not only the first push before the loop)
inloop="$(grep -n 'PUSH_OK=0; PUSH_ERR="\$PUSH_OUT"' "$f" | head -1 | cut -d: -f1)"
[ -n "$inloop" ] && [ "$inloop" -gt "$loop" ] || fail "a rejected retry must set PUSH_ERR inside the loop ($inloop, $loop)"
fetchl="$(grep -n 'PUSH_ERR="\$FETCH_OUT"' "$f" | head -1 | cut -d: -f1)"
[ -n "$fetchl" ] && [ "$fetchl" -gt "$loop" ] || fail "a failed fetch must set PUSH_ERR inside the loop ($fetchl, $loop)"
echo "no-change-class paths OK"
