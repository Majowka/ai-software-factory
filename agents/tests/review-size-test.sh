#!/usr/bin/env bash
# Test of review_diff_size (agent-run.sh): a small, low-risk diff of a pull request gets size S, so the independent review
# runs on CLAUDE_MODEL_REVIEW_S (Haiku); a big diff, many files or a risky path keep the default (Sonnet).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
awk '/^review_diff_size\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$repo_root/agents/agent-config/agent-run.sh" > "$w/fn.sh"
[ -s "$w/fn.sh" ] || fail "review_diff_size not found"
. "$w/fn.sh"
mk() { # <file> <changed lines> <path...>
  local f="$1" n="$2"; shift 2; : > "$f"
  local p i
  for p in "$@"; do
    printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n' "$p" "$p" "$p" "$p" >> "$f"
  done
  for ((i = 0; i < n; i++)); do echo "+line $i" >> "$f"; done
}
mk "$w/a" 40 frontend/src/A.tsx frontend/src/B.tsx
[ "$(review_diff_size "$w/a")" = S ] && ok "40 lines, 2 files: S" || fail "small diff"
mk "$w/b" 400 frontend/src/A.tsx
[ -z "$(review_diff_size "$w/b")" ] && ok "400 lines: default" || fail "big diff"
mk "$w/c" 10 a/1 a/2 a/3 a/4 a/5 a/6 a/7
[ -z "$(review_diff_size "$w/c")" ] && ok "7 files: default" || fail "many files"
for p in frontend/package.json backend/auth/login.py .github/workflows/ci.yml backend/migrations/001.py Dockerfile.prod frontend/package-lock.json; do
  mk "$w/d" 5 "$p"
  [ -z "$(review_diff_size "$w/d")" ] || fail "risky path $p"
done
ok "manifest, auth, CI, migration, Dockerfile, lock: default"
: > "$w/e"; [ -z "$(review_diff_size "$w/e")" ] && ok "empty diff: default" || fail "empty"
[ -z "$(review_diff_size "$w/missing")" ] && ok "no diff file: default" || fail "missing"
echo "review-size-test: all ok"
