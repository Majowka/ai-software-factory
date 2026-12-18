#!/usr/bin/env bash
# claude-api-probe.sh: status from the answer of claude (stubbed) and what goes to the run note. Needs bash, date.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
mkdir -p "$w/cfg"
cat > "$w/cfg/run-note.sh" <<'N'
run_note() { echo "$*" >> "$NOTES"; }
N
# stub: prints $STUB_OUT, exits $STUB_RC
printf '#!/usr/bin/env bash\ncat >/dev/null; printf "%%s\\n" "$STUB_OUT"; exit "${STUB_RC:-0}"\n' > "$w/claude"; chmod +x "$w/claude"
printf 'llm_spend_pct() { echo "${SPEND:-95}"; }\n' > "$w/cfg/llm-slot.sh"
run() { NOTES="$w/notes"; : > "$NOTES"; export NOTES; CONFIG_DIR="$w/cfg" CLAUDE_BIN="$w/claude" STUB_OUT="$1" STUB_RC="${2:-0}" DRY_RUN="${3:-false}" bash "$root/agents/agent-config/claude-api-probe.sh" > "$w/out" 2>&1; }
run '{"type":"result","is_error": false,"result":"ok"}'
check "ok: only the status" 'grep -q "^claude-api-probe ok " "$w/notes" && ! grep -q quota "$w/notes"'
run 'API Error: 401 authentication_error' 1
check "auth: status auth, no block" 'grep -q "^claude-api-probe auth " "$w/notes" && ! grep -q quota "$w/notes"'
run 'boom' 1
check "error: status error, no block" 'grep -q "^claude-api-probe error " "$w/notes" && ! grep -q quota "$w/notes"'
run 'You have reached your specified API usage limits. You will regain access on 2999-01-01 at 00:00 UTC.' 1
check "refused with a date: blocked until that date" 'grep -q "^quota-claude-api 32472144000 " "$w/notes" && grep -q "^claude-api-probe refused " "$w/notes"'
run 'You have reached your specified API usage limits.' 1
nm="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%s)"
check "refused without a date: next month" 'grep -q "^quota-claude-api $nm " "$w/notes"'
run 'You have reached your specified API usage limits. You will regain access on 2001-01-01.' 1
check "refused with a past date: next month" 'grep -q "^quota-claude-api $nm " "$w/notes"'
run 'You have reached your specified API usage limits.' 1 true
check "DRY_RUN writes nothing" '[ ! -s "$w/notes" ]'
SPEND=50 run 'You have reached your specified API usage limits.' 1
check "below 90 %: no call, nothing written" '[ ! -s "$w/notes" ] && grep -q "no call" "$w/out"'
[ "$failed" = 0 ] || { echo "failed"; exit 1; }
