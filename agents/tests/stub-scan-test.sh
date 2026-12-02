#!/usr/bin/env bash
# Leftover stubs in the agent's diff (stub-scan.sh in agent-config, observe): only added lines of Go, Python and
# TypeScript files outside test files are reported; a clean change writes nothing; STUB_SCAN=off writes nothing.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
cm="$repo_root/agents/configmap-agent-config.yaml"
key() { awk -v k="$1" '$0 == "  " k ": |" { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' "$cm"; }
key stub-scan.sh > "$w/stub-scan.sh"
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

r="$w/repo"; mkdir -p "$r/pkg" "$r/tests" "$r/docs"; cd "$r" || exit 1
git init -q . && git config user.email t@t && git config user.name t
printf 'package pkg\n\n// TODO: implement later (old line, not in the diff)\nfunc Old() {}\n' > pkg/old.go
printf 'def f():\n    raise NotImplementedError\n' > pkg/old.py
git add -A && git commit -qm init
# Tracked change: one stub added next to the old one
printf 'package pkg\n\n// TODO: implement later (old line, not in the diff)\nfunc Old() {}\n\nfunc New() error { return errors.New("not implemented") }\nfunc Panic() { panic("Not Implemented yet") }\n' > pkg/old.go
printf 'def f():\n    raise NotImplementedError\n\ndef g():\n    pass  # TODO\n\ndef h():\n    raise NotImplementedError("h")\n' > pkg/old.py
# New (untracked) files: TS stubs, a mock in production code, and files that must be ignored
printf 'export function a() { throw new Error("Not implemented"); }\n// TODO: implement a()\nconst m = jest.fn();\nconst ok = 1; // fine\n' > pkg/new.ts
printf 'from unittest.mock import MagicMock\nx = 1\n' > pkg/mock_user.py
printf 'package pkg\nfunc T() { panic("not implemented") }\n' > pkg/x_test.go
printf 'def test_a():\n    raise NotImplementedError\n' > tests/test_a.py
printf '// TODO: implement docs\n' > docs/example.ts
printf 'TODO: implement this in a text file\n' > pkg/notes.md
printf 'jest.fn()\n' > pkg/new.test.ts
printf 'package pkg\n' > "pkg/a b.go"; git add "pkg/a b.go"; git commit -qm space
printf 'package pkg\nfunc S() { panic("not implemented") }\n' > "pkg/a b.go"

out="$w/out.md"
STUB_SCAN= bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"; rc=$?
check "returns 0" "[ $rc -eq 0 ]"
check "new Go error reported" "grep -q 'pkg/old.go:6.*not implemented' '$out'"
check "panic reported" "grep -q 'pkg/old.go:7.*not implemented' '$out'"
check "old line not in the diff is not reported" "! grep -q 'pkg/old.go:3' '$out'"
check "old NotImplementedError not reported" "! grep -q 'pkg/old.py:2' '$out'"
check "pass # TODO reported" "grep -q 'pkg/old.py:5.*pass # TODO' '$out'"
check "added NotImplementedError reported" "grep -q 'pkg/old.py:8.*NotImplementedError' '$out'"
check "TS throw in a new file reported" "grep -q 'pkg/new.ts:1.*not implemented' '$out'"
check "TS TODO implement reported" "grep -q 'pkg/new.ts:2.*TODO implement' '$out'"
check "jest.fn in production code reported" "grep -q 'pkg/new.ts:3.*mock' '$out'"
check "mock import reported" "grep -q 'pkg/mock_user.py:1' '$out'"
check "test files, tests dir, docs and markdown ignored" "! grep -qE 'x_test.go|test_a.py|docs/|notes.md|new.test.ts' '$out'"
check "a path with a space is scanned" "grep -q 'pkg/a b.go:2.*not implemented' '$out'"
check "clean line not reported" "! grep -q 'pkg/new.ts:4' '$out'"

git add -A && git commit -qm all
STUB_SCAN= bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"
check "clean tree (nothing added since HEAD) writes no file" "[ ! -e '$out' ]"
printf 'x = 1\n' > pkg/clean.py
STUB_SCAN= bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"
check "a change without stubs writes no file" "[ ! -e '$out' ]"
printf 'def z():\n    raise NotImplementedError\n' > pkg/clean.py
STUB_SCAN=off bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"
check "STUB_SCAN=off writes no file" "[ ! -e '$out' ]"
STUB_SCAN=enforce bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"
check "STUB_SCAN=enforce still only reports" "[ -s '$out' ]"
for i in $(seq 1 25); do echo "raise NotImplementedError" >> pkg/clean.py; done
STUB_SCAN= bash -c "source '$w/stub-scan.sh'; stub_scan '$out'"
check "more than 20 findings are cut with a count" "[ \$(grep -c '^| \`' '$out') -eq 20 ] && grep -q '6 more' '$out'"

[ "$fails" -eq 0 ] && echo "stub-scan-test: all ok" || { echo "stub-scan-test: $fails failed"; exit 1; }
