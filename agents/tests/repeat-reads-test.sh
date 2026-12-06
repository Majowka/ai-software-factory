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
r() { jq -nc --arg f "$1" --argjson o "${2:-null}" --argjson l "${3:-null}" '{tool: "read", a: ({f: $f} + (if $o == null then {} else {o: $o} end) + (if $l == null then {} else {l: $l} end))}'; }
{ r /w/auth.py 0 100; r /w/auth.py 100 100; r /w/auth.py 200 50; r /w/b.sh; r /w/b.sh; r /w/c.go 10 20; r /w/c.go 15 20; r /w/c.go 15 20; } > "$tools_file"
out="$(tool_summary)"
[ "$(jq -c '.repeat_reads' <<<"$out")" = 3 ] || { echo "FAIL repeat_reads: $out" >&2; exit 1; }
[ "$(jq -c '.reads' <<<"$out")" = '[{"f":"/w/c.go","n":3},{"f":"/w/b.sh","n":2}]' ] || { echo "FAIL reads: $out" >&2; exit 1; }
echo "ok: only reads of an overlapping range count as repeats"
