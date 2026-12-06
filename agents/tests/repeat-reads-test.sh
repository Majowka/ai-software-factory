#!/usr/bin/env bash
# tool_summary of agent-run.sh: a repeated read is a read whose offset/limit range overlaps an earlier read of the same file;
# other ranges of one file (documentSymbol, then Read of the ranges) are no repeats. repeat_reads counts the repeated calls.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$w" <<'PY'
import sys, re, yaml
s = yaml.safe_load(open(sys.argv[1]))["data"]["agent-run.sh"]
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
# the refusal text of deny-full-suite.sh must match the pattern that counts tools.denied (agent-run.sh, tool_calls_claude)
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$w" <<'PY'
import sys, re, yaml
d = yaml.safe_load(open(sys.argv[1]))["data"]
pat = re.search(r'select\(test\("([^"]+)"; "i"\)\)', d["agent-run.sh"]).group(1)
hook = d["deny-full-suite.sh"]
reason = re.search(r'permissionDecisionReason: \("(.*?)"\)', hook, re.S)
txt = re.sub(r'" \+ \$\w+ \+ "', " x ", reason.group(0))
assert re.search(pat, txt, re.I), "deny-full-suite refusal does not match the denied pattern: " + pat
print("ok: the refusal of deny-full-suite.sh matches the denied pattern")
PY
