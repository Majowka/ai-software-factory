#!/usr/bin/env bash
# Test of publish_core_dump_gate (publish-harden.sh): an ELF core dump staged by `git add -A` is dropped (by content, not by name), another file
# above the limit stops the publish, a normal file or a directory/module named `core` is kept (mm#10200, 2026-12-30: backend/core, 432.62 MB).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
awk '/^publish_core_dump_gate\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "$repo_root/agents/agent-config/publish-harden.sh" > "$w/fn.sh"
[ -s "$w/fn.sh" ] || fail "publish_core_dump_gate not found"
. "$w/fn.sh"
export PUBLISH_OUT="$w/out" PUBLISH_MAX_FILE_MB=1
mkdir -p "$w/repo" && cd "$w/repo" && git init -q -b main && git config user.email t@t && git config user.name t
echo base > f.txt && git add -A && git commit -qm base
mkelf() { # <file> <e_type hex little endian, e.g. 0400> <size bytes>
  { printf '\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00'; printf "$(printf '\\x%s\\x%s' "${2:0:2}" "${2:2:2}")"; head -c "$(($3 - 18))" /dev/zero; } > "$1"
}
# 1. a core dump (ET_CORE) of 3 MB next to a normal change: dropped, the rest stays
mkelf core 0400 3145728; echo change >> f.txt; mkdir -p pkg/core && echo "x = 1" > pkg/core/mod.py
git add -A
publish_core_dump_gate > "$w/o1" || fail "a core dump must not stop the publish: $(cat "$w/o1")"
[ ! -e core ] || fail "core dump not deleted"
! git diff --cached --name-only | grep -qx core || fail "core dump still staged"
git diff --cached --name-only | grep -qx f.txt || fail "normal change lost"
git diff --cached --name-only | grep -qx pkg/core/mod.py || fail "a module in a directory named core was dropped"
grep -q "dropped a core dump" "$w/o1" && grep -q "^core 3 MB" "$w/out/core-dumps.txt" || fail "notice/report missing"
ok "ELF core dump dropped; normal change and pkg/core/ module kept"
git commit -qm one
# 2. a big file that is not a core dump (ELF executable, e_type 3): stops the publish
mkelf bin.exe 0300 3145728; git add -A
if publish_core_dump_gate > "$w/o2"; then fail "a big non-core file must stop the publish"; fi
grep -q "STOPPED: bin.exe" "$w/o2" || fail "no clear message: $(cat "$w/o2")"
[ -e bin.exe ] || fail "a big non-core file must not be deleted"
ok "big non-core file: publish stopped with a message, file untouched"
git reset -q; rm -f bin.exe
# 3. a file NAMED core that is small text: kept; a core-sized file with a different name is dropped
echo "not a dump" > core; mkelf crash.123 0400 2097152; git add -A
publish_core_dump_gate > "$w/o3" || fail "small text named core must pass"
[ -f core ] && git diff --cached --name-only | grep -qx core || fail "small file named core was dropped"
! git diff --cached --name-only | grep -qx crash.123 || fail "core dump with another name not dropped"
ok "decided by content and size, not by name"
echo "all publish-core-dump-gate tests passed"
