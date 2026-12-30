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
. "$repo_root/agents/agent-config/regression-test.sh"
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
mk "$w/b300" 300 frontend/src/A.tsx
[ "$(review_diff_size "$w/b300")" = S ] && ok "300 lines (REVIEW_SMALL_MAX_LINES default): S" || fail "300 lines are small"
mk "$w/b301" 301 frontend/src/A.tsx
[ -z "$(review_diff_size "$w/b301")" ] && ok "301 lines: default" || fail "301 lines are not small"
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
# hunk content that looks like a file header is counted (a removed SQL comment is `--- comment`)
{ printf 'diff --git a/q.sql b/q.sql\n--- a/q.sql\n+++ b/q.sql\n@@ -1,301 +1 @@\n'; for ((i = 0; i < 301; i++)); do echo "--- comment $i"; done; } > "$w/f"
[ -z "$(review_diff_size "$w/f")" ] && ok "301 removed '-- ' lines are counted: default" || fail "header-like content skipped"
# paths with spaces, quoted headers, renames, more manifests, the factory's own code
mkh() { printf '%s\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n+x\n' "$1" > "$w/h"; }
mkh 'diff --git a/auth/login form.py b/auth/login form.py'; [ -z "$(review_diff_size "$w/h")" ] || fail "space in auth path"
mkh 'diff --git "a/caf\303\251/package.json" "b/caf\303\251/package.json"'; [ -z "$(review_diff_size "$w/h")" ] || fail "quoted header"
mkh 'diff --git a/auth/login.py b/src/login.py'; [ -z "$(review_diff_size "$w/h")" ] || fail "rename from auth"
for p in Cargo.toml Cargo.lock pom.xml .gitlab-ci.yml agents/agent-config/agent-run.sh tekton/task.yaml; do
  mkh "diff --git a/$p b/$p"; [ -z "$(review_diff_size "$w/h")" ] || fail "risky $p"
done
mkh 'diff --git a/frontend/src/Alerts.tsx b/frontend/src/Alerts.tsx'; [ "$(review_diff_size "$w/h")" = S ] || fail "plain source file"
ok "spaces, quotes, rename source, Cargo/pom/gitlab-ci, factory code: default; plain source: S"
printf 'diff --git a/logo.png b/logo.png\nBinary files a/logo.png and b/logo.png differ\n' > "$w/h"
[ -z "$(review_diff_size "$w/h")" ] && ok "binary change: default" || fail "binary change got S"
# colour class swaps (mm token refactors) are not counted; anything else on the line is
swap() { # <file> <pairs> <path> <old> <new>
  local i; { printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n' "$3" "$3" "$3" "$3"; for ((i = 0; i < $2; i++)); do printf '%s\n' "-$4"; done; for ((i = 0; i < $2; i++)); do printf '%s\n' "+$5"; done; } > "$1"
}
swap "$w/s1" 200 frontend/src/A.tsx '  <p className="p-2 text-gray-500 dark:text-gray-400">x</p>' '  <p className="p-2 text-muted-foreground">x</p>'
[ "$(diff_mechanical_lines "$w/s1")" = 400 ] && [ "$(review_diff_size "$w/s1")" = S ] && ok "200 class swaps: not counted, S" || fail "class swaps: $(diff_mechanical_lines "$w/s1")"
swap "$w/s2" 200 frontend/src/A.ts "  info: 'bg-blue-100 text-blue-800'," "  info: 'bg-primary/10 text-primary',"
[ "$(diff_mechanical_lines "$w/s2")" = 400 ] && ok "class map in single quotes: swap" || fail "class map"
swap "$w/s3" 200 frontend/src/A.tsx '  <p className="text-gray-500" onClick={save}>x</p>' '  <p className="text-primary" onClick={drop}>x</p>'
[ "$(diff_mechanical_lines "$w/s3")" = 0 ] && [ -z "$(review_diff_size "$w/s3")" ] && ok "a code change on the line counts" || fail "code change skipped"
swap "$w/s4" 200 frontend/src/api.ts "  get('/api/text-old')" "  get('/api/text-new')"
[ "$(diff_mechanical_lines "$w/s4")" = 0 ] && ok "a path string is not a class list" || fail "path swap"
swap "$w/s5" 200 backend/app.py '  x = "text-gray-500"' '  x = "text-primary"'
[ "$(diff_mechanical_lines "$w/s5")" = 0 ] && ok "only .ts/.tsx/.js/.jsx" || fail "python swap"
# only colour classes may differ: layout, size or visibility changes next to them count
for pair in 'hidden text-red-500|block text-red-500' 'p-2 text-gray-500|p-8 text-primary' 'text-sm text-gray-500|text-xl text-primary' 'border-2 border-gray-200|border-4 border-border' 'text-gray-500|text-primary hidden' 'text-left|text-right'; do
  swap "$w/s6" 3 frontend/src/A.tsx "  <p className=\"${pair%|*}\">x</p>" "  <p className=\"${pair#*|}\">x</p>"
  [ "$(diff_mechanical_lines "$w/s6")" = 0 ] || fail "not a colour swap: $pair"
done
ok "layout, size and visibility changes count"
swap "$w/s7" 3 frontend/src/A.tsx '  <p className="p-2 hover:bg-gray-100 border-b border-slate-200 dark:border-slate-700">x</p>' '  <p className="p-2 hover:bg-muted border-b border-border">x</p>'
[ "$(diff_mechanical_lines "$w/s7")" = 6 ] && ok "variants and opacity: colour swap" || fail "variant swap"
# claude-api tier: review_small_max_lines gives REVIEW_SMALL_MAX_LINES_CLAUDE_API (1000) to a review fixed to claude-api, other engines keep 300
awk '/^review_small_max_lines\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$repo_root/agents/agent-config/agent-run.sh" > "$w/fn2.sh"
[ -s "$w/fn2.sh" ] || fail "review_small_max_lines not found"
. "$w/fn2.sh"
[ "$(AGENT_ENGINE_FIXED=claude-api review_small_max_lines)" = 1000 ] && ok "claude-api review: limit 1000" || fail "claude-api limit"
[ "$(AGENT_ENGINE_FIXED=claude review_small_max_lines)" = 300 ] && ok "claude review: limit 300" || fail "claude limit"
[ "$(env -u AGENT_ENGINE_FIXED bash -c ". $w/fn2.sh; review_small_max_lines")" = 300 ] && ok "no fixed engine: limit 300" || fail "unset limit"
[ "$(AGENT_ENGINE_FIXED=claude-api REVIEW_SMALL_MAX_LINES_CLAUDE_API=700 review_small_max_lines)" = 700 ] && ok "claude-api limit is configurable" || fail "configurable"
[ "$(AGENT_ENGINE_FIXED=opencode REVIEW_SMALL_MAX_LINES=200 review_small_max_lines)" = 200 ] && ok "other engine follows REVIEW_SMALL_MAX_LINES" || fail "other engine"
mk "$w/g600" 600 frontend/src/A.tsx
[ -z "$(review_diff_size "$w/g600")" ] && ok "600 lines at the default limit: default" || fail "600 lines at 300"
[ "$(REVIEW_SMALL_MAX_LINES=1000 review_diff_size "$w/g600")" = S ] && ok "600 lines at the claude-api limit: S" || fail "600 lines at 1000"
mk "$w/g1001" 1001 frontend/src/A.tsx
[ -z "$(REVIEW_SMALL_MAX_LINES=1000 review_diff_size "$w/g1001")" ] && ok "1001 lines at the claude-api limit: default" || fail "1001 lines at 1000"
mk "$w/g600r" 600 agents/agent-config/x.sh
[ -z "$(REVIEW_SMALL_MAX_LINES=1000 review_diff_size "$w/g600r")" ] && ok "agents/ path at the claude-api limit: still Sonnet" || fail "risky path at 1000"
mk "$w/g600l" 600 package-lock.json
[ -z "$(REVIEW_SMALL_MAX_LINES=1000 review_diff_size "$w/g600l")" ] && ok "lock file at the claude-api limit: still Sonnet" || fail "lock file at 1000"
echo "review-size-test: all ok"
