#!/usr/bin/env bash
# Early end of a Claude Max block: the probe (claude-max-probe.sh, claude stubbed) and claude_unblock_tick / llm_block_clear
# (reconcile; Kubernetes API stubbed with files). Needs bash, jq, date.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
now="$(date +%s)"; iso() { date -u -d "@$1" +%FT%TZ; }

# ---- probe ----
mkdir -p "$w/cfg"
cat > "$w/cfg/run-note.sh" <<'N'
run_note() { echo "$*" >> "$NOTES"; }
N
cat > "$w/cfg/llm-slot.sh" <<'N'
llm_block_until() { case "$1" in claude) echo "${HARD:-0}" ;; claude-soft) echo "${SOFT:-0}" ;; esac; }
N
printf 'CLAUDE_MAX_5H_PCT=50\nCLAUDE_MAX_7D_PCT=70\nCLAUDE_MIX_5H_PCT=35\nCLAUDE_MIX_7D_PCT=50\nCLAUDE_MAX_7D_PCT_TEMP=90\nCLAUDE_MAX_PCT_TEMP_UNTIL=%s\n' "$((now - 10))" > "$w/cfg/routing.env"
# stub of curl: logs the arguments and the body, writes the response headers (-D) from $HDRS and answers $CODE
cat > "$w/curl" <<'C'
#!/usr/bin/env bash
out=""; dh=""; args="$*"
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -D) dh="$2"; shift ;; @/*) cat "${1#@}" >> "$ARGS.hdr" ;; esac; shift; done
echo "$args" > "$ARGS"
[ -z "$dh" ] || printf '%s' "${HDRS:-}" > "$dh"
printf '{}' > "$out"; printf '%s' "${CODE:-200}"
C
chmod +x "$w/curl"
# headers of an answer: 5 h and 7 d utilization (fractions)
ev() { printf 'HTTP/2 200\r\nanthropic-ratelimit-unified-5h-utilization: %s\r\nanthropic-ratelimit-unified-5h-reset: %s\r\nanthropic-ratelimit-unified-7d-utilization: %s\r\nanthropic-ratelimit-unified-7d-reset: %s\r\n' "$1" "$((now + 3600))" "$2" "$((now + 86400))"; }
probe() { NOTES="$w/notes"; ARGS="$w/args"; : > "$NOTES"; rm -f "$ARGS" "$ARGS.hdr"; export NOTES ARGS
  CONFIG_DIR="$w/cfg" CURL_BIN="$w/curl" CLAUDE_CODE_OAUTH_TOKEN="${TOK-tok-secret}" DRY_RUN="${DRY:-false}" bash "$root/agents/agent-config/claude-max-probe.sh" > "$w/out" 2>&1; }
HARD=0 SOFT=0 probe
check "no block: no call, no report" '[ ! -e "$w/args" ] && [ ! -s "$w/notes" ]'
export HARD=$((now + 3600)) SOFT=0
TOK= probe
check "no token: no call" '[ ! -e "$w/args" ] && [ ! -s "$w/notes" ]'
HDRS="$(ev 0.10 0.20)" probe
check "block + readings below thresholds: hard ok, soft ok" 'grep -qE "^claude-max-probe [0-9]+ hard=ok soft=ok h5=10 d7=20$" "$w/notes"'
check "one Messages call, max_tokens 1, oauth beta, no token in argv or output" 'grep -q "/v1/messages" "$w/args" && grep -q "\"max_tokens\":1" "$w/args" && grep -q "oauth-2025-04-20" "$w/args" && ! grep -q secret "$w/args" && ! grep -q secret "$w/out" && grep -q "Bearer tok-secret" "$w/args.hdr"'
check "the system prompt is the one identity line" 'grep -q "official CLI for Claude" "$w/args"'
HDRS="$(ev 0.40 0.60)" probe
check "between soft and hard threshold: hard ok, soft over" 'grep -qE " hard=ok soft=over h5=40 d7=60$" "$w/notes"'
HDRS="$(ev 0.60 0.20)" probe
check "5 h window over: both over" 'grep -qE " hard=over soft=over " "$w/notes"'
HDRS="$(ev 0.40 0.85)" probe
check "week 85 % over 70 % (temporary threshold has run out)" 'grep -qE " hard=over soft=over h5=40 d7=85$" "$w/notes"'
printf 'CLAUDE_MAX_5H_PCT=50\nCLAUDE_MAX_7D_PCT=70\nCLAUDE_MAX_7D_PCT_TEMP=90\nCLAUDE_MAX_PCT_TEMP_UNTIL=%s\n' "$((now + 600))" > "$w/cfg/routing.env"
HDRS="$(ev 0.10 0.85)" probe
check "temporary threshold counts while it lasts" 'grep -qE " hard=ok " "$w/notes"'
HDRS="$(printf 'HTTP/2 200\r\nanthropic-ratelimit-unified-5h-utilization: 0.1\r\nanthropic-ratelimit-unified-5h-reset: %s\r\n' "$((now + 60))")" probe
check "a window without reading: nothing reported" '[ ! -s "$w/notes" ]'
HDRS="$(ev 0.10 0.20 | sed "s/-reset: $((now + 86400))/-reset: $((now - 5))/")" probe
check "a window whose reset has passed: nothing reported" '[ ! -s "$w/notes" ]'
HDRS="$(ev 0.10 0.20)" CODE=429 probe
check "limited call (429) with headers: nothing reported" '[ ! -s "$w/notes" ]'
HDRS='' CODE=000 probe
check "no answer: nothing reported" '[ ! -s "$w/notes" ]'
HDRS="$(ev 0.10 0.20)" DRY=true probe
check "DRY_RUN writes nothing" '[ ! -s "$w/notes" ]'

# ---- reconcile: claude_unblock_tick / llm_block_clear ----
L="$w/leases"; mkdir -p "$L" "$w/state" "$w/lb"
NAMESPACE=ns STATE="$w/state" LB_DIR="$w/lb"; MODE=enforce
mode() { echo "$MODE"; }
api() { local m="$1" p="$2" out="$3" data=""; shift 3; while [ $# -gt 0 ]; do [ "$1" = --data ] && data="$2"; shift; done
  [[ "$data" == @* ]] && data="$(cat "${data#@}")"
  case "$m $p" in
    "GET "*labelSelector*) [ -z "${FAIL_LIST:-}" ] || { echo '{}' > "$out"; echo 503; return; }; jq -s '{items: .}' "$L"/run-note-*.json > "$out"; echo 200 ;;
    "GET "*) f="$L/${p##*/}.json"; if [ -f "$f" ]; then cp "$f" "$out"; echo 200; else echo '{}' > "$out"; echo 404; fi ;;
    "PUT "*) echo "$data" > "$L/${p##*/}.json"; echo 200 ;;
    "PATCH "*) [ -z "${FAIL_PATCH:-}" ] || { echo 503; return; }; f="$L/${p##*/}.json"; jq -c --argjson d "$data" '.metadata.annotations |= (. + $d.metadata.annotations | with_entries(select(.value != null)))' "$f" > "$f.n" && mv "$f.n" "$f"; echo 200 ;;
  esac; }
source "$root/agents/reconcile/llm-block.sh"
source "$root/agents/reconcile/llm-unblock.sh"
lease() { jq -n --arg n "llm-block-$1" --arg e "$1" --arg u "$(iso "$2")" --arg s "$3" '{metadata: {name: $n, labels: {"ai-factory/llm-block": $e},
  annotations: {"ai-factory/until": $u, "ai-factory/set-at": $s, "ai-factory/set-by": "reconcile"}}, spec: {}}' > "$L/llm-block-$1.json"; }
note() { jq -n --arg n "$1" --argjson ann "$2" '{metadata: {name: $n, annotations: $ann}}' > "$L/$1.json"; }
tick() { jq -s '{items: .}' "$L"/run-note-*.json > "$w/state/notes.json" 2>/dev/null || echo '{"items":[]}' > "$w/state/notes.json"; claude_unblock_tick > "$w/tickout" 2>&1; }
until_of() { jq -r '.metadata.annotations["ai-factory/until"]' "$L/llm-block-$1.json"; }
fresh="$((now - 120))"
lease claude "$((now + 86400))" "$((now - 7200))"; lease claude-soft "$((now + 86400))" "$((now - 7200))"
note run-note-a "{\"ai-factory/quota-claude\": \"$((now + 86400)) Claude: 72% okna 7d\"}"
note run-note-p "{\"ai-factory/pod\": \"claude-max-probe-29-abc\", \"ai-factory/claude-max-probe\": \"$fresh hard=ok soft=over h5=10 d7=60\"}"
MODE=observe tick
check "observe: logs, lifts nothing" 'grep -q "would be lifted" "$w/tickout" && [ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
tick
check "enforce: the hard block ends now" '[ "$(date -u -d "$(until_of claude)" +%s)" -le "$(date +%s)" ] && grep -q "block lifted" "$w/tickout"'
check "the soft block stays (verdict over)" '[ "$(until_of claude-soft)" = "$(iso $((now + 86400)))" ]'
check "the old quota report is removed from the run note (it would write the block again)" 'jq -e ".metadata.annotations | has(\"ai-factory/quota-claude\") | not" "$L/run-note-a.json" >/dev/null'
check "the lifted block records where it came from" 'jq -e ".metadata.annotations[\"ai-factory/lifted-from\"] != null" "$L/llm-block-claude.json" >/dev/null'
# quota_tick-like rewrite is impossible: a stale report is gone; a later real report still blocks
llm_block_write claude "$((now + 7200))" "again" test; check "a new report after the lift blocks again" '[ "$(until_of claude)" = "$(iso $((now + 7200)))" ]'
# cleanup that fails: the block stays and the reading is still usable next tick
lease claude "$((now + 86400))" "$((now - 7200))"
note run-note-a "{\"ai-factory/quota-claude\": \"$((now + 86400)) x\"}"
note run-note-p "{\"ai-factory/pod\": \"claude-max-probe-29-abc\", \"ai-factory/claude-max-probe\": \"$fresh hard=ok soft=ok h5=10 d7=20\"}"
FAIL_LIST=1 tick
check "run notes cannot be listed: the block stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ] && jq -e ".metadata.annotations | has(\"ai-factory/quota-claude\")" "$L/run-note-a.json" >/dev/null'
FAIL_PATCH=1 tick
check "a report cannot be cleared: the block stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
tick
check "next tick (API back): lifted, report gone" '[ "$(date -u -d "$(until_of claude)" +%s)" -le "$(date +%s)" ] && jq -e ".metadata.annotations | has(\"ai-factory/quota-claude\") | not" "$L/run-note-a.json" >/dev/null'
llm_block_write claude "$((now + 7200))" "again" test
# a block written after the reading stays
note run-note-p "{\"ai-factory/pod\": \"claude-max-probe-29-abc\", \"ai-factory/claude-max-probe\": \"$fresh hard=ok soft=ok h5=10 d7=20\"}"
tick
check "block written after the reading (set-at newer): stays" '[ "$(until_of claude)" = "$(iso $((now + 7200)))" ]'
check "soft block lifted when its verdict is ok" '[ "$(date -u -d "$(until_of claude-soft)" +%s)" -le "$(date +%s)" ]'
# stale and garbled reports
lease claude "$((now + 86400))" "$((now - 7200))"
note run-note-p "{\"ai-factory/claude-max-probe\": \"$((now - 6000)) hard=ok soft=ok h5=10 d7=20\"}"; tick
check "stale reading (older than 90 min): stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
note run-note-p '{"ai-factory/claude-max-probe": "garbage"}'; tick
check "unreadable report: stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
note run-note-p "{\"ai-factory/claude-max-probe\": \"$fresh hard=over soft=over h5=60 d7=60\"}"; tick
check "verdict over: stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
note run-note-p "{\"ai-factory/pod\": \"claude-max-probe-29-abc\", \"ai-factory/claude-max-probe\": \"$fresh hard=ok soft=ok h5=10 d7=20\"}"; MODE=off tick
check "switch off: stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
note run-note-p "{\"ai-factory/pod\": \"pr-comment-agent-x\", \"ai-factory/claude-max-probe\": \"$fresh hard=ok soft=ok h5=10 d7=20\"}"; tick
check "a report from a pod that is not claude-max-probe: stays" '[ "$(until_of claude)" = "$(iso $((now + 86400)))" ]'
# OpenCode Go: only a block that the dispatcher gate wrote
lease opencode "$((now + 86400))" 0
llm_block_clear opencode r run-dispatcher "" run-dispatcher; rc=$?
check "Go: a block written by reconcile is not lifted by the gate" '[ "$rc" = 3 ] && [ "$(until_of opencode)" = "$(iso $((now + 86400)))" ]'
jq '.metadata.annotations["ai-factory/set-by"] = "run-dispatcher"' "$L/llm-block-opencode.json" > "$L/x" && mv "$L/x" "$L/llm-block-opencode.json"
llm_block_clear opencode r run-dispatcher "" run-dispatcher; rc=$?
check "Go: a block written by the gate is lifted" '[ "$rc" = 0 ] && [ "$(date -u -d "$(until_of opencode)" +%s)" -le "$(date +%s)" ]'
llm_block_clear opencode r run-dispatcher; check "an ended block: nothing to lift" '[ "$?" = 3 ]'
llm_block_clear nosuch r x; check "no Lease: nothing to lift" '[ "$?" = 3 ]'

# ---- claude-api: claude_api_unblock_tick (the probe answers 200, the block came from its own refusal) ----
okiso() { date -u -d "@$1" +%FT%TZ; }
apilease() { lease claude-api "$((now + 86400 * 5))" "$1"; jq --arg b "$2" '.metadata.annotations["ai-factory/set-by"] = $b' "$L/llm-block-claude-api.json" > "$L/x" && mv "$L/x" "$L/llm-block-claude-api.json"; }
PB="reconcile (reported by claude-api-probe-29959987-kt2zf)"
apitick() { jq -s '{items: .}' "$L"/run-note-*.json > "$w/state/notes.json" 2>/dev/null || echo '{"items":[]}' > "$w/state/notes.json"; claude_api_unblock_tick > "$w/tickout" 2>&1; }
rm -f "$L"/run-note-*.json
note run-note-q "{\"ai-factory/pod\": \"claude-api-probe-29959987-kt2zf\", \"ai-factory/quota-claude-api\": \"$((now + 86400 * 5)) provider refused the probe\"}"
note run-note-pa "{\"ai-factory/pod\": \"claude-api-probe-29971357-hccnt\", \"ai-factory/claude-api-probe\": \"ok $(okiso "$fresh")\"}"
apilease "$((now - 86400))" "$PB"
MODE=observe apitick
check "claude-api observe: logs, lifts nothing" 'grep -q "would be lifted" "$w/tickout" && [ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
apitick
check "claude-api: probe ok lifts the block that its own refusal wrote" '[ "$(date -u -d "$(until_of claude-api)" +%s)" -le "$(date +%s)" ] && grep -q "block lifted" "$w/tickout"'
check "claude-api: the old refusal report is removed (quota_tick would write the block again)" 'jq -e ".metadata.annotations | has(\"ai-factory/quota-claude-api\") | not" "$L/run-note-q.json" >/dev/null'
# a block of the budget job (or anything else) is not the probe's to lift
apilease "$((now - 86400))" "reconcile (reported by claude-api-budget-29970640-x)"; note run-note-q "{\"ai-factory/quota-claude-api\": \"$((now + 86400 * 5)) budget\"}"
apitick
check "claude-api: a block written from the budget report stays" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
apilease "$((now - 86400))" "$PB"
note run-note-b "{\"ai-factory/pod\": \"claude-api-budget\", \"ai-factory/quota-claude-api\": \"$((now + 86400 * 5)) budget\"}"
apitick
check "claude-api: the report of the budget job (pod claude-api-budget, as budget.py writes it) keeps the block (the month budget is not bypassed)" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
note run-note-b "{\"ai-factory/pod\": \"pr-review-agent-x\", \"ai-factory/quota-claude-api\": \"$((now + 86400 * 5)) refused\"}"
apitick
check "claude-api: a report of a refused agent keeps the block too" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
rm -f "$L/run-note-b.json"
apilease "$((now - 60))" "$PB"
apitick
check "claude-api: a block written after the reading stays" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
apilease "$((now - 86400))" "$PB"
note run-note-pa "{\"ai-factory/pod\": \"claude-api-probe-29971357-hccnt\", \"ai-factory/claude-api-probe\": \"ok $(okiso $((now - 6000)))\"}"; apitick
check "claude-api: a stale ok (older than 90 min) stays" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
for st in "refused $(okiso "$fresh")" "auth $(okiso "$fresh")" "error $(okiso "$fresh")" "ok garbage"; do
  note run-note-pa "{\"ai-factory/pod\": \"claude-api-probe-29971357-hccnt\", \"ai-factory/claude-api-probe\": \"$st\"}"; apitick
  check "claude-api: report '${st%% *}' does not lift" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
done
note run-note-pa "{\"ai-factory/pod\": \"pr-comment-agent-x\", \"ai-factory/claude-api-probe\": \"ok $(okiso "$fresh")\"}"; apitick
check "claude-api: a report from another pod does not lift" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
note run-note-pa "{\"ai-factory/pod\": \"claude-api-probe-29971357-hccnt\", \"ai-factory/claude-api-probe\": \"ok $(okiso "$fresh")\"}"; MODE=off apitick
check "claude-api: switch off stays" '[ "$(until_of claude-api)" = "$(iso $((now + 86400 * 5)))" ]'
exit "$failed"
