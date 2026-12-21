#!/usr/bin/env bash
# oldest_waiting_s of the dispatcher heartbeat: the age of the oldest waiting PipelineRun counted from its own creation,
# not from ai-factory/requested-at (a resume keeps the original request time), and without runs that wait for a
# not-before. The jq expression is taken from tekton/deployment-run-dispatcher.yaml. Needs jq, python3 with yaml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
python3 -c "import sys,yaml;d=yaml.safe_load(open(sys.argv[1]));print(d['spec']['template']['spec']['containers'][0]['args'][0])" \
  "$repo_root/tekton/deployment-run-dispatcher.yaml" | grep -F 'oldest_waiting="$(jq -rs' | head -1 > "$w/line.txt"
[ -s "$w/line.txt" ] || fail "oldest_waiting line not found"
expr="$(sed -E "s/^ *oldest_waiting=\"\\$\\(jq -rs '(.*)' \/tmp\/runs.jsonl.*/\\1/" "$w/line.txt")"
iso() { date -u -d "@$(( $(date +%s) - $1 ))" +%FT%TZ; }
oldest() { jq -rs "$expr" "$w/runs.jsonl"; }
near() { [ "$1" -ge "$2" ] && [ "$1" -le $(( $2 + 5 )) ] || fail "$3: got $1, want $2..$(( $2 + 5 ))"; }
# resume created 7 s ago of a request made 2212 s ago: waits 7 s
printf '%s\n' "{\"pending\":true,\"done\":false,\"created\":\"$(iso 7)\",\"requested\":\"$(iso 2212)\",\"not_before\":0}" > "$w/runs.jsonl"
near "$(oldest)" 7 "resume counts from its creation"
# an older plain run still wins
printf '%s\n' "{\"pending\":true,\"done\":false,\"created\":\"$(iso 7)\",\"requested\":\"$(iso 2212)\",\"not_before\":0}" "{\"pending\":true,\"done\":false,\"created\":\"$(iso 300)\",\"requested\":\"$(iso 300)\",\"not_before\":0}" > "$w/runs.jsonl"
near "$(oldest)" 300 "oldest plain run"
# waiting for an engine reset is not queue wait; started and finished runs do not count
printf '%s\n' "{\"pending\":true,\"done\":false,\"created\":\"$(iso 4000)\",\"requested\":\"$(iso 4000)\",\"not_before\":$(( $(date +%s) + 3600 ))}" "{\"pending\":false,\"done\":false,\"created\":\"$(iso 9000)\",\"requested\":\"$(iso 9000)\",\"not_before\":0}" > "$w/runs.jsonl"
[ "$(oldest)" = 0 ] || fail "not-before / started run counted: $(oldest)"
# not-before already over: the wait for a slot starts at the not-before, not at the creation (days earlier)
printf '%s\n' "{\"pending\":true,\"done\":false,\"created\":\"$(iso 90000)\",\"requested\":\"$(iso 90000)\",\"not_before\":$(( $(date +%s) - 120 ))}" > "$w/runs.jsonl"
near "$(oldest)" 120 "waiting counts from the past not-before"
: > "$w/runs.jsonl"; [ "$(oldest)" = 0 ] || fail "no runs: $(oldest)"
echo "oldest-waiting tests passed"
