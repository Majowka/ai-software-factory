#!/usr/bin/env bash
# Test of run-log.sh in agents/configmap-agent-config.yaml: the entry built from a PipelineRun and its TaskRuns
# (record-run summary, fallback, Claude time, result) and appending a day's file on GitHub without duplicates
# (gh is replaced by a fake that keeps files in a temp directory). Needs jq and base64.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
awk '/^  run-log\.sh: \|/ { inside = 1; next } inside && /^  [^ ]/ { inside = 0 } inside { sub(/^    /, ""); print }' \
  "$repo_root/agents/configmap-agent-config.yaml" > "$w/run-log.sh"
source "$w/run-log.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$w/run.json" <<'EOF'
{"metadata":{"name":"issue-agent-run-abc","uid":"u-1","creationTimestamp":"2026-11-28T20:00:00Z"},
 "spec":{"pipelineRef":{"name":"issue-agent"},"params":[{"name":"repo-full-name","value":"o/r"},{"name":"issue","value":"12"},
   {"name":"issue-body","value":"not logged"},{"name":"issue-author","value":"someone"}]},
 "status":{"startTime":"2026-11-28T20:05:00Z","completionTime":"2026-11-28T20:35:10Z","conditions":[{"status":"True","reason":"Succeeded"}]}}
EOF
summary='{"agents":[{"task":"plan","engine":"claude","ran":["claude opus"],"rc":0,"s":120},{"task":"implement","engine":"claude","ran":["claude sonnet","opencode m"],"rc":0,"s":900,"fallback":"limit or refused (exit 1)"},{"task":"fix","engine":"opencode","ran":["opencode m"],"rc":0,"s":60}],"pr_url":"https://github.com/o/r/pull/13"}'
jq -n --arg s "$summary" '{items: [
  {metadata: {name: "t1", labels: {"tekton.dev/pipelineTask": "authorize"}},
   status: {startTime: "2026-11-28T20:05:00Z", completionTime: "2026-11-28T20:05:20Z", conditions: [{status: "True", reason: "Succeeded"}]}},
  {metadata: {name: "t2", labels: {"tekton.dev/pipelineTask": "record-run"}},
   status: {conditions: [{status: "True", reason: "Succeeded"}], results: [{name: "summary", type: "string", value: $s}]}}]}' > "$w/taskruns.json"

e="$(run_log_entry "$w/run.json" "$w/taskruns.json")"
check() { [ "$(jq -c "$1" <<<"$e")" = "$2" ] || fail "$1: expected $2, got $(jq -c "$1" <<<"$e")"; }
check '.result' '"succeeded"'
check '[.repo, .kind, .number, .author]' '["o/r","issue",12,"someone"]'
check '[.queued_s, .duration_s]' '[300,1810]'
check '.claude' '{"tasks":2,"s":1020}'
check '.fallbacks' '1'
check '.pr_url' '"https://github.com/o/r/pull/13"'
check '.tasks' '{"authorize":{"r":"Succeeded","s":20}}'
check 'has("issue-body") or (tostring | test("not logged"))' 'false'

echo '{"items":[{"metadata":{"labels":{"tekton.dev/pipelineTask":"authorize"}},"status":{"conditions":[{"status":"False","reason":"Failed"}]}}]}' > "$w/denied.json"
jq '.status.conditions[0] = {status: "False", reason: "Failed"}' "$w/run.json" > "$w/failed.json"
[ "$(run_log_entry "$w/failed.json" "$w/denied.json" | jq -r .result)" = unauthorized ] || fail "authorize failed: not unauthorized"
jq '.status.conditions[0] = {status: "False", reason: "PipelineRunTimeout"}' "$w/run.json" > "$w/timeout.json"
[ "$(run_log_entry "$w/timeout.json" "$w/denied.json" | jq -r .result)" = timeout ] || fail "timeout"

# Fake gh: contents API on files in $w/gh (sha = sha1 of the content, a stale sha is a 409)
gh() {
  shift
  local raw="" method=GET input="" url="" p cur
  while [ $# -gt 0 ]; do case "$1" in -H) [[ "$2" == *raw* ]] && raw=1; shift 2;; -X) method=$2; shift 2;;
    --input) input=$2; shift 2;; --jq) shift 2;; --silent) shift;; *) url=$1; shift;; esac; done
  case "$url" in *branches*) return 0;; esac
  p="${url#repos/*/*/contents/}"; p="$w/gh/${p%%\?*}"
  if [ "$method" = GET ]; then
    [ -f "$p" ] || { echo "gh: Not Found (HTTP 404)" >&2; return 1; }
    if [ -n "$raw" ]; then cat "$p"; else jq -n --arg s "$(sha1sum < "$p" | cut -c1-40)" '{sha: $s}'; fi
  else
    cur=""; [ -f "$p" ] && cur="$(sha1sum < "$p" | cut -c1-40)"
    [ "$(jq -r '.sha // ""' "$input")" = "$cur" ] || { echo "gh: conflict (HTTP 409)" >&2; return 1; }
    mkdir -p "$(dirname "$p")"; jq -r .content "$input" | base64 -d > "$p"
  fi
}
RUN_LOG_REPO=o/log RUN_LOG_BRANCH=chore/factory-run-log
printf '%s\n' "$e" > "$w/day.jsonl"
run_log_append 2026-11-28 "$w/day.jsonl" >/dev/null
run_log_entry "$w/timeout.json" "$w/denied.json" | jq -c '.uid = "u-2"' >> "$w/day.jsonl"
run_log_append 2026-11-28 "$w/day.jsonl" >/dev/null
run_log_append 2026-11-28 "$w/day.jsonl" >/dev/null
f="$w/gh/runs/2026/11/2026-11-28.jsonl"
[ "$(jq -r .uid "$f" | paste -sd ,)" = "u-1,u-2" ] || fail "day file: $(jq -r .uid "$f" | paste -sd ,)"
echo "run-log test passed"
