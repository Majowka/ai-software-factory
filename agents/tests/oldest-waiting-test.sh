#!/usr/bin/env bash
# oldest_waiting_s of the dispatcher heartbeat: the age of the oldest waiting PipelineRun counted from its own creation,
# not from ai-factory/requested-at (a resume keeps the original request time), over the runs of the plan only (start /
# hold / mapwait lines, the same set as `waiting`; a run waiting for its not-before is not in the plan). The two lines
# are taken from tekton/deployment-run-dispatcher.yaml. Needs jq, python3 with yaml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
python3 -c "import sys,yaml;d=yaml.safe_load(open(sys.argv[1]));print(d['spec']['template']['spec']['containers'][0]['args'][0])" \
  "$repo_root/tekton/deployment-run-dispatcher.yaml" | grep -E "plan-names.txt$|^ *oldest_waiting=\"\\$\\(jq -rs" | sed "s#/tmp/#$w/#g" > "$w/calc.sh"
[ "$(wc -l < "$w/calc.sh")" = 2 ] || fail "oldest_waiting lines not found: $(cat "$w/calc.sh")"
iso() { date -u -d "@$(( $(date +%s) - $1 ))" +%FT%TZ; }
run() { printf '{"name":"%s","pending":%s,"done":false,"created":"%s","requested":"%s","not_before":0}\n' "$1" "${4:-true}" "$(iso "$2")" "$(iso "$3")"; }
oldest() { bash -c "$(cat "$w/calc.sh"); echo \$oldest_waiting"; }
near() { [ "$1" -ge "$2" ] && [ "$1" -le $(( $2 + 5 )) ] || fail "$3: got $1, want $2..$(( $2 + 5 ))"; }
# resume created 7 s ago of a request made 2212 s ago: waits 7 s
{ run resume 7 2212; } > "$w/runs.jsonl"; echo "start resume x y" > "$w/plan.txt"
near "$(oldest)" 7 "resume counts from its creation"
# an older plain run (held behind a task) still wins
{ run resume 7 2212; run plain 300 300; } > "$w/runs.jsonl"; printf '%s\n' "start resume x y" "hold plain" > "$w/plan.txt"
near "$(oldest)" 300 "oldest held run"
# a run that is not in the plan (waits for not-before / debounce), a started run and a folded run do not count
{ run late 4000 4000; run going 9000 9000 false; run folded 5000 5000; run waitmap 60 60; } > "$w/runs.jsonl"
printf '%s\n' "fold folded other" "mapwait waitmap" > "$w/plan.txt"
near "$(oldest)" 60 "only plan runs count"
: > "$w/runs.jsonl"; : > "$w/plan.txt"; [ "$(oldest)" = 0 ] || fail "no runs: $(oldest)"
# pending_total / oldest_pending_s count EVERY waiting run, also the ones the plan left out (free_only dropped the reviews, not-before, CI wait):
# 2026-12-23: 23 reviews waited 3 h while waiting=0
python3 -c "import sys,yaml;d=yaml.safe_load(open(sys.argv[1]));print(d['spec']['template']['spec']['containers'][0]['args'][0])" \
  "$repo_root/tekton/deployment-run-dispatcher.yaml" | grep -E '^ *(pending_total|oldest_pending)="\$\(jq' | sed "s#/tmp/#$w/#g" > "$w/calc2.sh"
[ "$(wc -l < "$w/calc2.sh")" = 2 ] || fail "pending_total lines not found: $(cat "$w/calc2.sh")"
pend() { bash -c "$(cat "$w/calc2.sh"); echo \$pending_total \$oldest_pending"; }
{ run rev1 11700 11700; run rev2 600 600; run going 9000 9000 false; } > "$w/runs.jsonl"; : > "$w/plan.txt"
set -- $(pend); [ "$1" = 2 ] || fail "pending_total with an empty plan: $1"; near "$2" 11700 "oldest pending with an empty plan"
[ "$(oldest)" = 0 ] || fail "waiting side stays as before (plan only)"
: > "$w/runs.jsonl"; set -- $(pend); [ "$1 $2" = "0 0" ] || fail "no runs: $*"
echo "oldest-waiting tests passed"
