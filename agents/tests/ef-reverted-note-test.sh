#!/usr/bin/env bash
# The empty-fix reply says when a self-review fix round left the branch unchanged (mm#8861, 2026-12-21)
set -u
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
f="$repo_root/tekton/pipeline-pr-comment-agent.yaml"
fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
grep -q "fix round left the branch unchanged" "$f" && ok "note present" || bad "note present"
re='self-review: [0-9]+ round\(s\), [1-9][0-9]* fix round'
grep -qF 'self-review: [0-9]+ round\(s\), [1-9][0-9]* fix round' "$f" && ok "uses the verify-note pattern" || bad "pattern"
# the pattern matches what task-verify-build.yaml writes
printf 'x; self-review: 2 round(s), 1 fix round(s).\n' | grep -Eq 'self-review: [0-9]+ round\(s\), [1-9][0-9]* fix round' && ok "matches 1 fix round" || bad "match"
printf 'x; self-review: 1 round(s), 0 fix round(s).\n' | grep -Eq 'self-review: [0-9]+ round\(s\), [1-9][0-9]* fix round' && bad "0 fix rounds must not match" || ok "0 fix rounds do not match"
[ "$fail" = 0 ] && echo "all ok"; exit "$fail"
