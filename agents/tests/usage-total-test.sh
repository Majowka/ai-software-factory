#!/usr/bin/env bash
# Test of agents/run-status/usage-total.sh: the running token total in the status comment (a run counts once, the total
# survives a restart through the marker in the comment, runs without tokens are not counted). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
STATE="$w/state"; mkdir -p "$STATE/targets"
find_comment() { cp "$w/found.json" "$STATE/found.json"; }   # the status comment of the fake GitHub
echo '{}' > "$w/found.json"
source "$repo_root/agents/run-status/usage-total.sh"
rec() { # <run> <tokens json or empty>: its record-run TaskRun
  jq -cn --arg r "$1" --arg tk "$2" '{run: $r, task: "record-run", summary: ({agents: []} + (if $tk != "" then {tokens: ($tk | fromjson)} else {} end) | tojson)}'; }
{ rec run-a '{"i":10,"o":5,"r":1,"cr":100,"cw":0,"t":116,"usd":0.5}'; rec run-b '{"i":1,"o":1,"r":0,"cr":8,"cw":0,"t":10,"usd":0.25}'; rec run-old ''; } > "$STATE/taskruns.jsonl"
target() { jq -cn --argjson f "$1" '{finished: $f}'; }
body() { printf '<!-- ai-factory:run-status -->\nstatus\n' > "$STATE/body.md"; }

body; usage_total o_r_12 o/r 12 "$(target '["run-old"]')"
[ "$(cat "$STATE/body.md")" = "$(printf '<!-- ai-factory:run-status -->\nstatus')" ] || fail "no tokens yet: the body must stay as it is"
body; usage_total o_r_12 o/r 12 "$(target '["run-a","run-old"]')"
grep -q 'Tokens spent on #12 so far: \*\*116\*\* in 2 run(s)' "$STATE/body.md" || fail "first total: $(cat "$STATE/body.md")"
body; usage_total o_r_12 o/r 12 "$(target '["run-a","run-old"]')"
grep -q '\*\*116\*\*' "$STATE/body.md" || fail "the same run counted twice: $(cat "$STATE/body.md")"
body; usage_total o_r_12 o/r 12 "$(target '["run-a","run-b","run-old"]')"
grep -q '\*\*126\*\* in 3 run(s)' "$STATE/body.md" || fail "second run: $(cat "$STATE/body.md")"
grep -q 'list-price cost \$0.75' "$STATE/body.md" || fail "cost: $(cat "$STATE/body.md")"
marker="$(sed -n 's/^<!-- ai-factory:usage-total \(.*\) -->$/\1/p' "$STATE/body.md")"
[ "$(jq -c '[.t, .cr, .runs]' <<<"$marker")" = '[126,108,["run-old","run-a","run-b"]]' ] || fail "marker: $marker"
# restart: no local state, the total comes from the comment
rm -f "$STATE/targets/"*.usage
jq -n --arg b "$(cat "$STATE/body.md")" '{id: 1, body: $b}' > "$w/found.json"
body; usage_total o_r_12 o/r 12 "$(target '["run-a","run-b","run-old"]')"
grep -q '\*\*126\*\* in 3 run(s)' "$STATE/body.md" || fail "after a restart: $(cat "$STATE/body.md")"
# GitHub may return CRLF after a comment is edited in its UI.
rm -f "$STATE/targets/"*.usage
jq -n --arg b "$(sed 's/$/\r/' "$STATE/body.md")" '{id: 1, body: $b}' > "$w/found.json"
body; usage_total o_r_12 o/r 12 "$(target '["run-a","run-b","run-old"]')"
grep -q '\*\*126\*\* in 3 run(s)' "$STATE/body.md" || fail "after CRLF comment: $(cat "$STATE/body.md")"
# comments that cannot be read
rm -f "$STATE/targets/"*.usage; find_comment() { return 1; }
body; usage_total o_r_12 o/r 12 "$(target '[]')" && fail "unreadable comments must return 1"
echo "usage-total test passed"
