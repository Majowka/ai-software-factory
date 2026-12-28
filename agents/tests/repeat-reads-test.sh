#!/usr/bin/env bash
# tool_summary of agent-run.sh: a repeated read is a read whose offset/limit range overlaps an earlier read of the same file;
# other ranges of one file (documentSymbol, then Read of the ranges) are no repeats. repeat_reads counts the repeated calls.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
python3 - "$repo_root/agents/agent-config/agent-run.sh" "$w" <<'PY'
import sys, re
s = open(sys.argv[1]).read()
m = re.search(r"^tool_summary\(\) \{\n.*?^\}\n", s, re.S | re.M)
open(sys.argv[2] + "/fn.sh", "w").write(m.group(0))
PY
tools_file="$w/tools.jsonl"; denied_file="$w/denied"; : > "$denied_file"
source "$w/fn.sh"
r() { jq -nc --arg f "$1" --argjson o "${2:-null}" --argjson l "${3:-null}" --arg i "${4:-}" '{tool: "read", a: ({f: $f} + (if $o == null then {} else {o: $o} end) + (if $l == null then {} else {l: $l} end))} + (if $i == "" then {} else {i: $i} end)'; }
b() { jq -nc --arg c "$1" '{tool: "bash", a: {c: $c}}'; }
{ r /w/auth.py 0 100; r /w/auth.py 100 100; r /w/auth.py 200 50; r /w/b.sh; r /w/b.sh; r /w/c.go 10 20; r /w/c.go 15 20; r /w/c.go 15 20; } > "$tools_file"
out="$(tool_summary)"
[ "$(jq -c '.repeat_reads' <<<"$out")" = 3 ] || { echo "FAIL repeat_reads: $out" >&2; exit 1; }
[ "$(jq -c '.read_calls' <<<"$out")" = 8 ] || { echo "FAIL read_calls: $out" >&2; exit 1; }
[ "$(jq -c '.reads' <<<"$out")" = '[{"f":"/w/c.go","n":3},{"f":"/w/b.sh","n":2}]' ] || { echo "FAIL reads: $out" >&2; exit 1; }
# denied attempts are no reads; bash prints of a range count against later Reads of the same range (mm #6520 plan: sed -n 144,185p, then Read of auth.py)
{ b "sed -n '144,185p' /w/auth.py"; r /w/auth.py 150 20; r /w/auth.py 400 20; b "cat /w/x.go | head -5"; r /w/x.go 1 10 d1; r /w/y.go 1 10 d2; r /w/y.go 1 10 d3; } > "$tools_file"
printf '{"d":1,"id":"d1"}\n{"d":1,"id":"d3"}\n' > "$denied_file"
out="$(tool_summary)"
[ "$(jq -c '[.repeat_reads, .read_calls]' <<<"$out")" = '[1,5]' ] || { echo "FAIL denied/bash ranges: $out" >&2; exit 1; }
[ "$(jq -c '.denied' <<<"$out")" = 2 ] || { echo "FAIL denied: $out" >&2; exit 1; }
echo "ok: only reads of an overlapping range count as repeats; refused attempts are left out, bash ranges count"
# denied_lsp: refusals of lsp-gate.sh (a read or an edit before the first LSP call) are counted apart, so an alert can tell them from a refused permission rule
printf '{"d":1,"id":"d1","k":"lsp"}\n{"d":1,"id":"d3","k":"other"}\n{"d":1,"id":"d4","k":"lsp"}\n' > "$denied_file"
out="$(tool_summary)"
[ "$(jq -c '[.denied, .denied_lsp]' <<<"$out")" = '[3,2]' ] || { echo "FAIL denied_lsp: $out" >&2; exit 1; }
printf '{"d":1,"id":"d1","k":"other"}\n' > "$denied_file"; out="$(tool_summary)"
[ "$(jq -c 'has("denied_lsp")' <<<"$out")" = false ] || { echo "FAIL denied_lsp must be absent without lsp-gate refusals: $out" >&2; exit 1; }
python3 - "$repo_root/agents/agent-config" <<'PY2' || { echo "FAIL lsp-gate refusal text vs denied_lsp pattern" >&2; exit 1; }
import os, re, sys
txt = open(os.path.join(sys.argv[1], "lsp-gate.sh")).read()
reasons = re.findall(r'permissionDecisionReason: \((.*?)\)\}\}', txt, re.S)
assert len(reasons) == 2, reasons
for r in reasons:
    assert re.search("LSP call before the first", r, re.I), "lsp-gate refusal does not match the denied_lsp pattern: " + r[:60]
print("ok: both refusals of lsp-gate.sh match the denied_lsp pattern")
PY2
# the refusal text of deny-full-suite.sh must match the pattern that counts tools.denied (agent-run.sh, tool_calls_claude)
python3 - "$repo_root/agents/agent-config" "$w" <<'PY'
import os, sys, re
pat = re.search(r'select\(test\("([^"]+)"; "i"\)\)', open(os.path.join(sys.argv[1], "agent-run.sh")).read()).group(1)
hook = open(os.path.join(sys.argv[1], "deny-full-suite.sh")).read()
reason = re.search(r'permissionDecisionReason: \("(.*?)"\)', hook, re.S)
txt = re.sub(r'" \+ \$\w+ \+ "', " x ", reason.group(0))
assert re.search(pat, txt, re.I), "deny-full-suite refusal does not match the denied pattern: " + pat
print("ok: the refusal of deny-full-suite.sh matches the denied pattern")
PY
