#!/usr/bin/env bash
# engine_pace.py (plan R step 2): table tests of the one pace rule: Go (weekly, monthly), claude-api (day), start of a window,
# unreadable input (fail open), several engines over the pace and an empty list of candidates.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
py="$here/../agent-config/engine_pace.py"
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
now=$(date -u -d '2026-12-29T12:00:00Z' +%s)
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
usage() { printf '{"usage":{"weekly":{"percent":%s,"resetsAt":"%s"},"monthly":{"percent":%s,"resetsAt":"%s"},"rolling":{"percent":9,"resetsAt":"2026-12-29T15:00:00Z"}}}' "$1" "$2" "$3" "$4" > "$w/u.json"; }
go() { python3 -I "$py" go "$w/u.json" --now "$now"; }
api() { python3 -I "$py" api --limit "$1" --spent "$2" --today "$3" --end "$4" --now "$now"; }
# live numbers of 2026-12-29: weekly 49 % (reset 2027-01-04 00:00Z), monthly 90 % (reset 2027-01-19 21:56Z)
usage 49 2027-01-04T00:00:00.000Z 90 2027-01-19T21:56:00.000Z
check "Go 29.12 (weekly 49 % in 1.5 of 7 days, monthly 90 % in 10 of 31): 0" '[ "$(go)" = 0.0000 ]'
usage 10 2027-01-04T00:00:00.000Z 20 2027-01-19T21:56:00.000Z
check "Go with room (10 % of the week, 20 % of the month): 1" '[ "$(go)" = 1.0000 ]'
usage 10 2027-01-04T00:00:00.000Z 90 2027-01-19T21:56:00.000Z
check "the monthly window alone decides (the minimum): 0" '[ "$(go)" = 0.0000 ]'
usage 27 2027-01-04T00:00:00.000Z 20 2027-01-19T21:56:00.000Z   # week: 21.4 % passed, 27 % used = burn 1.26
check "burn between 1.0 and 1.5 gives a score in between (0.48)" '[ "$(go)" = 0.4800 ]'
# start of a window: the weekly reset was 1 h ago (resetsAt in 7 days minus 1 h, < 5 % of the week): the absolute rule
usage 4 2027-01-05T11:00:00Z 4 2027-01-19T21:56:00.000Z
check "start of the week, 4 % used: 1 (no stampede, no false alarm)" '[ "$(go)" = 1.0000 ]'
usage 12 2027-01-05T11:00:00Z 4 2027-01-19T21:56:00.000Z
check "start of the week, 12 % used in the first 5 %: 0" '[ "$(go)" = 0.0000 ]'
# a window without a reading, bad JSON, no file: fails open
printf '{"usage":{}}' > "$w/u.json"; check "no window: 1" '[ "$(go)" = 1.0000 ]'
printf 'not json' > "$w/u.json"; check "bad JSON: 1 and a line on stderr" '[ "$(go 2>&1 >/dev/null | grep -c "unreadable input")" = 1 ] && [ "$(go 2>/dev/null)" = 1.0000 ]'
check "no file: 1" '[ "$(python3 -I "$py" go "$w/none.json" --now "$now" 2>/dev/null)" = 1.0000 ]'
# claude-api: credit 100 USD, 17.48 spent of which up to 6.5 today, cycle ends 2027-01-25 (28 days with today): pace = (98 - spent before today) / 28
check "claude-api today under the pace (pace 2.99 USD/day): 1" '[ "$(api 100 17.48 2.5 2027-01-25)" = 1.0000 ]'
check "claude-api today twice the pace: 0" '[ "$(api 100 17.48 6.5 2027-01-25)" = 0.0000 ]'
check "claude-api between: 0.5180" '[ "$(api 100 17.48 4.5 2027-01-25)" = 0.5180 ]'
check "NaN input: 1 (fail open)" '[ "$(api 100 17.48 NaN 2027-01-25)" = 1.0000 ]'
check "claude-api the last day: the whole rest may be spent" '[ "$(api 100 50 5 2026-12-29)" = 1.0000 ]'
check "claude-api end date passed: 0 (nothing left to pace)" '[ "$(api 100 50 5 2020-01-01)" = 0.0000 ]'
check "claude-api no credit left: 0" '[ "$(api 100 99 1 2027-01-25)" = 0.0000 ]'
check "claude-api unreadable number: 1" '[ "$(api x y z 2027-01-25 2>/dev/null)" = 1.0000 ]'
# several engines over the pace and an empty list of candidates: the caller takes the highest score above 0, none: its last resort
usage 49 2027-01-04T00:00:00.000Z 90 2027-01-19T21:56:00.000Z
a="$(go)"; b="$(api 100 17.48 6.5 2027-01-25)"
check "all engines over the pace: every score 0 (the caller falls to the last resort, not to a block)" '[ "$a" = 0.0000 ] && [ "$b" = 0.0000 ]'
# observe wiring: the dispatcher logs the score of Go (observe only), the key is in routing.env, the file is in the ConfigMap
root="$(cd "$here/../.." && pwd)"
check "dispatcher logs engine-pace under ENGINE_PACE=observe" 'grep -q "run-dispatcher engine-pace engine=go score=" "$root/tekton/deployment-run-dispatcher.yaml" && grep -q "^ENGINE_PACE=observe" "$root/agents/agent-config/routing.env"'
check "engine_pace.py is in agent-config-ops (the dispatcher mounts agent-config and agent-config-ops)" 'awk "/name: agent-config-ops/{f=1} /name: agent-config-guards/{f=0} f" "$root/agents/agent-config/kustomization.yaml" | grep -q "engine_pace.py"'
[ "$fail" = 0 ] && echo "engine-pace test passed"
exit "$fail"
