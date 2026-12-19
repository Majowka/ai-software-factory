#!/usr/bin/env bash
# gate_go of the mesh-manager verify: the temp files of the Go tests (t.TempDir reads GOTMPDIR) go to the RAM disk,
# the temp files of the build do not.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
eval "$(sed -n '/^gate_go() {$/,/^}$/p' "$repo_root/agents/agent-config/verify--majowka--mesh-manager.sh" | tr -d '\r')"
go_lint() { :; }
go() { echo "GOTMPDIR=${GOTMPDIR-} $*" >> "$w/calls"; }
mkdir -p "$w/bridge-go" "$w/ram"
(cd "$w" && unset GOTMPDIR && VERIFY_TEST_TMPDIR="$w/ram" gate_go) || fail "gate_go with a RAM disk"
[ "$(grep -c -- "test -exec env GOTMPDIR=$w/ram TMPDIR=$w/ram " "$w/calls")" = 2 ] || fail "test binaries not on the RAM disk: $(cat "$w/calls")"
grep -q "^GOTMPDIR=$w/ram" "$w/calls" && fail "the build must not use the RAM disk: $(cat "$w/calls")"
rm "$w/calls"
(cd "$w" && VERIFY_TEST_TMPDIR="$w/none" gate_go) || fail "gate_go without a RAM disk"
grep -q -- "-exec" "$w/calls" && fail "-exec without a RAM disk: $(cat "$w/calls")"
echo "verify go tmpdir OK"
