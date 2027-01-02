#!/usr/bin/env bash
# Test of the OpenCode Go quota gate in tekton/deployment-run-dispatcher.yaml (set_gate, check_opencode_usage): the usage
# endpoint closes Lease llm-block-opencode until the latest resetsAt of a window that is not ok (ISO, as agent-run.sh reads
# it) through the shared writer llm-block.sh, never shortens a block (all windows ok: the block runs out by itself), and
# writes nothing when nothing changed. Kubernetes API and curl are stubbed.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
python3 -c "import sys,yaml;d=yaml.safe_load(open(sys.argv[1]));print(d['spec']['template']['spec']['containers'][0]['args'][0])" \
  "$repo_root/tekton/deployment-run-dispatcher.yaml" | awk '/^leases_path=/,/^echo "run-dispatcher: at most/' | sed '$d' > "$w/gate.sh"
NAMESPACE=ns; LEASE="$w/lease.json"; writes=0; LLM_BLOCK_SH="$repo_root/agents/reconcile/llm-block.sh"; LB_DIR="$w/lb"
api() { local m="$1" out="$3" data=""; shift 3
  while [ $# -gt 0 ]; do [ "$1" = --data ] && data="$2"; shift; done
  [[ "$data" == @* ]] && data="$(cat "${data#@}")"
  case "$m" in
    GET) if [ -f "$LEASE" ]; then cp "$LEASE" "$out"; echo 200; else echo '{}' > "$out"; echo 404; fi ;;
    POST) writes=$((writes + 1)); echo "$data" > "$LEASE"; echo 201 ;;
    PUT) writes=$((writes + 1)); echo "$data" > "$LEASE"; echo 200 ;;
  esac; }
curl() { local o=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; shift; done; cp "$w/usage.json" "$o"; }
curl_bearer() { shift; curl "$@"; }
source "$w/gate.sh"
OPENCODE_API_KEY=k
usage() { echo "$1" > "$w/usage.json"; check_opencode_usage > /dev/null; }
until_of() { jq -r '.metadata.annotations["ai-factory/until"]' "$LEASE"; }

usage '{"usage":{"rolling":{"status":"ok","percent":10,"resetsAt":"2026-11-30T05:00:00.123Z"}}}'
[ ! -f "$LEASE" ] && [ "$writes" = 0 ] || fail "all ok and no Lease: nothing should be written"
usage '{"usage":{"rolling":{"status":"ok","percent":10,"resetsAt":"2026-11-30T05:00:00.123Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2099-12-07T00:00:00.500Z"}}}'
[ "$(until_of)" = 2099-12-07T00:00:00Z ] || fail "closed: until $(until_of)"
[ "$(jq -r '.metadata.labels["ai-factory/llm-block"]' "$LEASE")" = opencode ] || fail "label"
n="$writes"; usage "$(cat "$w/usage.json")"; [ "$writes" = "$n" ] || fail "unchanged gate written again"
usage '{"usage":{"weekly":{"status":"ok","percent":0,"resetsAt":"2099-12-14T00:00:00Z"}}}'
[ "$(until_of)" = 2099-12-07T00:00:00Z ] && [ "$writes" = "$n" ] || fail "an ok answer shortened the block: until $(until_of)"
usage '{"usage":{"rolling":{"status":"rate-limited","percent":100,"resetsAt":"2099-12-01T00:00:00Z"}}}'
[ "$(until_of)" = 2099-12-07T00:00:00Z ] && [ "$writes" = "$n" ] || fail "an earlier resetsAt shortened the block: until $(until_of)"
usage '{"usage":{"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2099-12-08T00:00:00Z"}}}'
[ "$(until_of)" = 2099-12-08T00:00:00Z ] && [ "$(jq -r '.metadata.annotations["ai-factory/set-by"]' "$LEASE")" = run-dispatcher ] || fail "a later block: until $(until_of)"
n="$writes"
echo '{"error":"x"}' > "$w/usage.json"; check_opencode_usage > /dev/null 2>&1; [ "$writes" = "$n" ] || fail "bad answer changed the gate"
# A resume waiting for its not-before (reset of the engine that failed last) starts as soon as an engine can take it (llm_cap not 0)
d="$repo_root/tekton/deployment-run-dispatcher.yaml"
grep -q 'select((.not_before // 0) <= now or ($engok == 1' "$d" || fail "dispatcher: a waiting resume must not wait for not-before while an engine is usable"
grep -q 'llm_known=1' "$d" && grep -q -- '--argjson engok "$(\[ "${llm_known:-0}" = 1 \] && \[ "${llm_cap:-}" != 0 \] && echo 1 || echo 0)"' "$d" || fail "dispatcher: engok is 1 only when the leases were read and llm_cap is not 0"
grep -q 'select((.not_before // 0) <= now or ($engok == 1 and ((.quota_resume | not) or (($freeonly == 0 or (.pipe == "pr-comment-agent" and (.name | startswith("pr-ci-fix-")))) and ($now - (.created | fromdateiso8601)) >= ($qgap \* (\[.quota_n, 1\] | max))$' "$d" || fail "dispatcher: a resume after a usage limit waits RESUME_QUOTA_MIN_GAP before an early start"
grep -qF 'and (.pipe != "pr-review-agent" or ((.quota_n // 0) < 2 and (.quota_inst // 0) == 0) or ($now - (.created | fromdateiso8601)) >= $rgap)))))' "$d" || fail "dispatcher: a review resume that already failed on a limit is started early only every RESUME_REVIEW_RETRY_GAP"
grep -q 'quota_inst: ((.metadata.labels\["ai-factory/resume-instant"\]' "$d" && grep -q -- '--argjson rgap' "$d" || fail "dispatcher: quota_inst / rgap missing"
grep -q 'quota_resume: ((.metadata.labels\["ai-factory/failure-class"\] // "") == "quota")' "$d" && grep -q -- '--argjson qgap' "$d" || fail "dispatcher: quota_resume / qgap missing"
qsel='[.[] | select((.not_before // 0) <= now or ($engok == 1 and ((.quota_resume | not) or (($freeonly == 0 or (.pipe == "pr-comment-agent" and (.name | startswith("pr-ci-fix-")))) and ($now - (.created | fromdateiso8601)) >= ($qgap * ([.quota_n, 1] | max))
                      and (.pipe != "pr-review-agent" or ((.quota_n // 0) < 2 and (.quota_inst // 0) == 0) or ($now - (.created | fromdateiso8601)) >= $rgap))))) | .name]'
qin='[{"name":"quota-new","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T11:00:00Z"},{"name":"quota-old","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T10:50:00Z"},{"name":"other-new","not_before":99999999999,"quota_resume":false,"created":"2026-12-17T11:00:00Z"},{"name":"quota-n3-young","not_before":99999999999,"quota_resume":true,"quota_n":3,"created":"2026-12-17T10:55:00Z"},{"name":"quota-n3-old","not_before":99999999999,"quota_resume":true,"quota_n":3,"created":"2026-12-17T10:45:00Z"}]'
got="$(jq -c --argjson engok 1 --argjson freeonly 0 --argjson now 1797505300 --argjson qgap 300 --argjson rgap 21600 "$qsel" <<<"$qin")"
[ "$got" = '["quota-old","other-new","quota-n3-old"]' ] || fail "quota resume gap: $got"
# Only OpenCode free usable (freeonly 1): a limit resume does not start before its not-before; other waiting runs still may
got="$(jq -c --argjson engok 1 --argjson freeonly 1 --argjson now 1797505300 --argjson qgap 300 --argjson rgap 21600 "$qsel" <<<"$qin")"
[ "$got" = '["other-new"]' ] || fail "quota resume with only free usable: $got"
# ... except an automatic ci-fix run (pr-ci-fix-*; a plain comment and `@ai fix` plan first, which free cannot do): free takes it, so after the gap it starts before its not-before (2026-12-23: 5 fix resumes waited 2 days for the agy reset)
fin='[{"name":"pr-ci-fix-old","pipe":"pr-comment-agent","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T10:50:00Z"},{"name":"pr-ci-fix-young","pipe":"pr-comment-agent","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T11:00:00Z"},{"name":"pr-comment-agent-plain","pipe":"pr-comment-agent","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T10:50:00Z"},{"name":"issue-old","pipe":"issue-comment-agent","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T10:50:00Z"},{"name":"review-old","pipe":"pr-review-agent","not_before":99999999999,"quota_resume":true,"created":"2026-12-17T10:50:00Z"}]'
got="$(jq -c --argjson engok 1 --argjson freeonly 1 --argjson now 1797505300 --argjson qgap 300 --argjson rgap 21600 "$qsel" <<<"$fin")"
[ "$got" = '["pr-ci-fix-old"]' ] || fail "pr-comment quota resume with only free usable: $got"
got="$(jq -c --argjson engok 0 --argjson freeonly 1 --argjson now 1797505300 --argjson qgap 300 --argjson rgap 21600 "$qsel" <<<"$fin")"
[ "$got" = '[]' ] || fail "no engine usable (engok 0): a resume waits for its not-before: $got"
# A review resume whose earlier resume already ended on a limit (asf#969: 7 resumes in 80 min) waits 6 h between early starts; the first one and other pipelines do not
rin='[{"name":"r-first","pipe":"pr-review-agent","quota_n":1},{"name":"r-second","pipe":"pr-review-agent","quota_n":2},{"name":"r-instant","pipe":"pr-review-agent","quota_n":1,"quota_inst":1},{"name":"r-old","pipe":"pr-review-agent","quota_n":2,"created":"2026-12-17T04:00:00Z"},{"name":"r-due","pipe":"pr-review-agent","quota_n":5,"not_before":1},{"name":"fix","pipe":"pr-comment-agent","quota_n":2}]'
rin="$(jq -c 'map({not_before:99999999999,quota_resume:true,created:"2026-12-17T10:00:00Z"} + .)' <<<"$rin")"
got="$(jq -c --argjson engok 1 --argjson freeonly 0 --argjson now 1797505300 --argjson qgap 300 --argjson rgap 21600 "$qsel" <<<"$rin")"
[ "$got" = '["r-first","r-old","r-due","fix"]' ] || fail "review resume retry gap: $got"
sel='[.[] | select((.not_before // 0) <= now or $engok == 1) | .name]'
for e in 0 1; do
  got="$(jq -c --argjson engok "$e" "$sel" <<<'[{"name":"future","not_before":99999999999},{"name":"past","not_before":1}]')"
  want='["past"]'; [ "$e" = 1 ] && want='["future","past"]'
  [ "$got" = "$want" ] || fail "not-before filter engok=$e: $got"
done
# The leases could not be read (or the answer is not a list): the gate closes for the round instead of "every engine usable"
grep -q 'llm_cap=0; llm_why="the llm-block leases could not be read' "$d" || fail "dispatcher: an unreadable lease list must close the gate (llm_cap 0)"
grep -q "jq -e '.items | type == \"array\"' /tmp/llmblock.json" "$d" || fail "dispatcher: the lease answer must be checked to be a list"
echo "all quota-gate tests passed"
# Gauge: one engine-usage line per window (also all ok), go_<window>_pct for the heartbeat, cleared when the answer is missing
out="$(echo '{"usage":{"rolling":{"status":"ok","percent":20.4},"weekly":{"status":"ok","percent":10}}}' > "$w/usage.json"; check_opencode_usage)"
grep -q 'run-dispatcher engine-usage engine=go window=rolling percent=20.4 status=ok' <<<"$out" || fail "no engine-usage line: $out"
check_opencode_usage > /dev/null
[ "$go_pct" = "go_rolling_pct=20 go_weekly_pct=10" ] || fail "go_pct: [$go_pct]"
OPENCODE_API_KEY=""; check_opencode_usage > /dev/null; [ -z "$go_pct" ] || fail "go_pct kept without a key: [$go_pct]"
echo "gauge tests passed"
# pace_pct: weekly usage / share of the week that has passed (only the weekly window, only with a resetsAt within 7 days)
r_half="$(date -u -d '+3 days 12 hours' +%Y-%m-%dT%H:%M:%SZ)"
echo "{\"usage\":{\"rolling\":{\"status\":\"ok\",\"percent\":5,\"resetsAt\":\"$r_half\"},\"weekly\":{\"status\":\"ok\",\"percent\":60,\"resetsAt\":\"$r_half\"}}}" > "$w/usage.json"; OPENCODE_API_KEY=k
out="$(check_opencode_usage)"
pace="$(grep -o 'window=weekly.* pace_pct=[0-9]*' <<<"$out" | sed 's/.*pace_pct=//')"
[ -n "$pace" ] && [ "$pace" -ge 118 ] && [ "$pace" -le 122 ] || fail "pace_pct at half week with 60%: [$pace] $out"
grep -q 'window=rolling .*pace_pct' <<<"$out" && fail "pace_pct only for the weekly window: $out"
echo '{"usage":{"weekly":{"status":"ok","percent":60,"resetsAt":"2099-01-01T00:00:00Z"}}}' > "$w/usage.json"
out="$(check_opencode_usage)"; grep -q 'pace_pct' <<<"$out" && fail "no pace_pct when the reset is over 7 days away: $out"
echo '{"usage":{"weekly":{"status":"ok","percent":60}}}' > "$w/usage.json"
out="$(check_opencode_usage)"; grep -q 'resets_at=unknown' <<<"$out" && ! grep -q pace_pct <<<"$out" || fail "no pace_pct without resetsAt: $out"
# an empty or unparsable resetsAt costs only the pace field: the line of the weekly window and of the windows after it stay
echo '{"usage":{"weekly":{"status":"ok","percent":60,"resetsAt":""},"rolling":{"status":"ok","percent":10}}}' > "$w/usage.json"
out="$(check_opencode_usage)"; grep -q 'window=weekly percent=60' <<<"$out" && grep -q 'window=rolling' <<<"$out" && ! grep -q pace_pct <<<"$out" || fail "empty resetsAt hides the log lines: $out"
echo "pace tests passed"
