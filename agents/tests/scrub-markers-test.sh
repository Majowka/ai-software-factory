#!/usr/bin/env bash
# scrub-markers.sh: agent text cannot carry a factory control marker
set -uo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL $*"; exit 1; }
S="$repo_root/agents/agent-config/scrub-markers.sh"
printf 'ok text\n<!-- factory:ci-rerun-pending abc -->\nmore <!--factory:ci-rerun abc--> end\n' > "$w/s.md"
bash "$S" "$w/s.md" || fail "exit"
grep -q '<!--' "$w/s.md" && fail "a comment survived: $(cat "$w/s.md")"
grep -q '&lt;!-- factory:ci-rerun-pending abc -->' "$w/s.md" && grep -q '^ok text$' "$w/s.md" || fail "text changed: $(cat "$w/s.md")"
bash "$S" "$w/none.md" || fail "missing file"
bash "$S" || fail "no argument"
# the comparison the sweep makes on a posted comment no longer matches
jq -e -n --arg b "$(cat "$w/s.md")" '$b | contains("<!-- factory:ci-rerun-pending abc -->") | not' >/dev/null || fail "marker still matches"
# thread replies: the same
cp "$repo_root/agents/agent-config/pr-thread-replies.sh" "$w/t.sh"
grep -q "sed 's/<!--/" "$w/t.sh" || fail "pr-thread-replies.sh does not scrub"
echo "scrub-markers test passed"
