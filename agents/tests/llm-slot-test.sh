#!/usr/bin/env bash
# Test of llm-slot.sh: a slot left by a dead pod (not renewed for an hour) loses its holder, whatever its engine; a live
# or freshly expired slot, and a free one, stay as they are. The Kubernetes API is a stub (_llm_k). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
key() { cat "$repo_root/agents/agent-config/$1"; }

key llm-slot.sh > "$w/llm-slot.sh"
# shellcheck disable=SC1091
source "$w/llm-slot.sh"
export LLM_K_RETRY_SLEEP=0
_llm_k() {
  if [ "$1" = GET ]; then echo "$1 $2" >> "$w/get.log"; cp "$w/slots.json" "$_llm_out"; echo 200; return; fi
  echo "$1 $2 $(jq -c '{h: .spec.holderIdentity, rv: .metadata.resourceVersion}' <<<"${3:-null}")" >> "$w/k.log"; echo '{}' > "$_llm_out"; echo 200
}
at() { date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.000000Z; }
slot() { jq -cn --arg n "llm-slot-${e:-opencode}-$1" --arg h "$2" --arg t "$(at "$3")" \
  '{metadata: {name: $n, resourceVersion: "7"}, spec: ({renewTime: $t, leaseDurationSeconds: 90} + (if $h == "" then {} else {holderIdentity: $h} end))}'; }
_llm_out="$w/out.json"; : > "$w/k.log"
jq -cn --argjson a "$(slot 0 pod-a -10)" --argjson b "$(slot 1 pod-b -600)" --argjson c "$(slot 3 pod-old -345600)" \
  --argjson d "$(slot 4 "" -345600)" --argjson f "$(e=claude slot 2 pod-c -7200)" '{items: [$a, $b, $c, $d, $f]}' > "$w/slots.json"
echo '{"items":["the caller list"]}' > "$_llm_out"
_llm_tidy_slots
[ "$(cat "$w/get.log")" = 'GET ?labelSelector=ai-factory%2Fllm-slot' ] || fail "GET: $(cat "$w/get.log")"
[ "$(cat "$w/k.log")" = 'PUT /llm-slot-opencode-3 {"h":null,"rv":"7"}
PUT /llm-slot-claude-2 {"h":null,"rv":"7"}' ] || fail "PUTs: $(cat "$w/k.log")"
[ "$(jq -c . "$_llm_out")" = '{"items":["the caller list"]}' ] || fail "_llm_out changed: $(cat "$_llm_out")"
ok "slots of every engine not renewed for an hour lose their holder (at their resourceVersion); live, just expired and free ones stay"

: > "$w/k.log"; jq -cn --argjson a "$(slot 0 pod-a -10)" '{items: [$a]}' > "$w/slots.json"; _llm_tidy_slots
[ ! -s "$w/k.log" ] || fail "nothing stale, still: $(cat "$w/k.log")"
ok "nothing stale: no write"

# --- trap chaining and SIGTERM/SIGINT release ---
mkdir -p "$w/sa"
printf 'tok' > "$w/sa/token"; printf 'test-ns' > "$w/sa/namespace"; : > "$w/sa/ca.crt"
cat > "$w/stub.sh" <<'STUB'
_llm_k() {
  local m="$1" p="$2" b="${3:-}" name
  case "$m" in
    POST)
      name="$(jq -r '.metadata.name' <<<"$b")"
      printf '%s\n' "$b" > "$LEASES_DIR/$name.json"
      printf '%s\n' "$b" > "$_llm_out"
      echo "POST /$name" >> "$K_LOG"
      echo 201 ;;
    GET)
      if [[ "$p" == \?labelSelector=* ]]; then
        local pat='*.json'
        case "$p" in
          *llm-queue*) pat='llm-q-*.json' ;;
          *llm-slot*) pat='llm-slot-*.json' ;;
        esac
        local files=() f
        shopt -s nullglob
        for f in "$LEASES_DIR"/$pat; do files+=("$f"); done
        shopt -u nullglob
        if [ "${#files[@]}" -gt 0 ]; then jq -cs '{items: .}' "${files[@]}" > "$_llm_out"; else echo '{"items":[]}' > "$_llm_out"; fi
        echo 200
      else
        name="${p#/}"
        if [ -f "$LEASES_DIR/$name.json" ]; then cp "$LEASES_DIR/$name.json" "$_llm_out"; echo 200; else echo 404; fi
      fi ;;
    PUT)
      name="${p#/}"
      printf '%s\n' "$b" > "$LEASES_DIR/$name.json"
      printf '%s\n' "$b" > "$_llm_out"
      echo "PUT /$name holder=$(jq -r '.spec.holderIdentity // "null"' <<<"$b")" >> "$K_LOG"
      echo 200 ;;
    DELETE)
      name="${p#/}"
      rm -f "$LEASES_DIR/$name.json"
      echo "DELETE /$name" >> "$K_LOG"
      echo 200 ;;
  esac
}
STUB

# 1. Exiting while holding a slot releases it AND still runs the previous EXIT trap
mkdir -p "$w/c1/leases"; : > "$w/c1/k.log"; : > "$w/c1/events.log"
LEASES_DIR="$w/c1/leases" K_LOG="$w/c1/k.log" EVENTS="$w/c1/events.log" W="$w" LLM_SLOTS_OPENCODE=1 LLM_SLOT_SA_DIR="$w/sa" LLM_SLOT_RENEW_SECONDS=60 bash -euo pipefail -c '
  source "$W/llm-slot.sh"
  source "$W/stub.sh"
  trap '\''echo prev-exit-ran >> "$EVENTS"'\'' EXIT
  llm_slot_acquire opencode "$W/c1/run.log" >/dev/null
'
[ -f "$w/c1/leases/llm-slot-opencode-0.json" ] || fail "c1: slot never acquired"
[ "$(jq -r '.spec.holderIdentity // ""' "$w/c1/leases/llm-slot-opencode-0.json")" = "" ] || fail "c1: slot not released on EXIT"
[ "$(cat "$w/c1/events.log")" = "prev-exit-ran" ] || fail "c1: previous EXIT trap did not run: $(cat "$w/c1/events.log")"
ok "EXIT while holding a slot releases the slot and chains the previous EXIT trap"

# 2. Normal llm_slot_release restores the previous EXIT trap
mkdir -p "$w/c2/leases"; : > "$w/c2/k.log"; : > "$w/c2/events.log"
LEASES_DIR="$w/c2/leases" K_LOG="$w/c2/k.log" EVENTS="$w/c2/events.log" W="$w" LLM_SLOTS_OPENCODE=1 LLM_SLOT_SA_DIR="$w/sa" LLM_SLOT_RENEW_SECONDS=60 bash -euo pipefail -c '
  source "$W/llm-slot.sh"
  source "$W/stub.sh"
  trap '\''echo prev-exit-restored >> "$EVENTS"'\'' EXIT
  llm_slot_acquire opencode "$W/c2/run.log" >/dev/null
  llm_slot_release
'
[ -f "$w/c2/leases/llm-slot-opencode-0.json" ] || fail "c2: slot never acquired"
[ "$(jq -r '.spec.holderIdentity // ""' "$w/c2/leases/llm-slot-opencode-0.json")" = "" ] || fail "c2: slot not released"
[ "$(cat "$w/c2/events.log")" = "prev-exit-restored" ] || fail "c2: previous EXIT trap not restored after llm_slot_release: $(cat "$w/c2/events.log")"
ok "llm_slot_release restores the previous EXIT trap"

# 3. SIGTERM and SIGINT while holding a slot release it immediately and still run the earlier EXIT cleanup
python3 - "$w" <<'PY'
import json, os, signal, subprocess, sys, time
w = sys.argv[1]
for name, sig, want_rc in (("SIGTERM", signal.SIGTERM, 143), ("SIGINT", signal.SIGINT, 130)):
    d = os.path.join(w, f"sig-{name}")
    leases = os.path.join(d, "leases")
    os.makedirs(leases, exist_ok=True)
    k_log = os.path.join(d, "k.log")
    events = os.path.join(d, "events.log")
    ready = os.path.join(d, "ready")
    open(k_log, "w").close(); open(events, "w").close()
    env = os.environ.copy()
    env.update({"LLM_SLOTS_OPENCODE": "1", "LLM_SLOT_SA_DIR": w + "/sa", "LLM_SLOT_RENEW_SECONDS": "60", "LEASES_DIR": leases, "K_LOG": k_log, "EVENTS": events, "READY": ready, "W": w})
    script = '''
      source "$W/llm-slot.sh"
      source "$W/stub.sh"
      trap 'echo prev-exit-sig >> "$EVENTS"' EXIT
      llm_slot_acquire opencode "$W/sig.log" >/dev/null
      echo ready > "$READY"
      sleep 30 &
      wait $!
    '''
    def reset_sigs():
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
    p = subprocess.Popen(["bash", "-euo", "pipefail", "-c", script], env=env, preexec_fn=reset_sigs)
    deadline = time.time() + 5
    while not os.path.exists(ready) and time.time() < deadline:
        time.sleep(0.05)
    assert os.path.exists(ready), f"{name}: child did not acquire slot in time"
    t0 = time.time()
    p.send_signal(sig)
    rc = p.wait(timeout=5)
    elapsed = time.time() - t0
    assert rc == want_rc, f"{name}: expected exit {want_rc}, got {rc}"
    assert elapsed < 3, f"{name}: took {elapsed:.2f}s to release"
    slot_doc = json.load(open(os.path.join(leases, "llm-slot-opencode-0.json")))
    assert not slot_doc["spec"].get("holderIdentity"), f"{name}: slot still held: {slot_doc}"
    ev = open(events).read().splitlines()
    assert ev == ["prev-exit-sig"], f"{name}: expected earlier EXIT trap once, got {ev}"
print("ok: SIGTERM and SIGINT release the slot immediately and still run the earlier EXIT cleanup")
PY

# 4. SIGTERM while a setsid engine runs asynchronously (cmd & wait): exits 143, releases the slot, removes temp files
python3 - "$w" <<'PY'
import json, os, signal, subprocess, sys, time
w = sys.argv[1]
d = os.path.join(w, "sig-engine"); leases = os.path.join(d, "leases"); os.makedirs(leases, exist_ok=True)
k_log = os.path.join(d, "k.log"); events = os.path.join(d, "events.log"); ready = os.path.join(d, "ready"); tmpf = os.path.join(d, "tmpfile"); pidf = os.path.join(d, "engine.pid")
open(k_log, "w").close(); open(events, "w").close()
env = os.environ.copy()
env.update({"LLM_SLOTS_OPENCODE": "1", "LLM_SLOT_SA_DIR": w + "/sa", "LLM_SLOT_RENEW_SECONDS": "60", "LEASES_DIR": leases, "K_LOG": k_log, "EVENTS": events, "READY": ready, "TMPF": tmpf, "PIDF": pidf, "W": w})
script = '''
  source "$W/llm-slot.sh"
  source "$W/stub.sh"
  cleanup() { if declare -F llm_slot_release >/dev/null; then llm_slot_release; fi; rm -f "$TMPF"; }
  trap cleanup EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  : > "$TMPF"
  llm_slot_acquire opencode "$W/sig.log" >/dev/null
  setsid bash -c 'echo $$ > "$PIDF"; exec sleep 30' &
  echo ready > "$READY"
  wait $!; rc=$?
  echo "engine returned $rc" >> "$EVENTS"
'''
def reset_sigs():
    signal.signal(signal.SIGINT, signal.SIG_DFL); signal.signal(signal.SIGTERM, signal.SIG_DFL)
p = subprocess.Popen(["bash", "-euo", "pipefail", "-c", script], env=env, preexec_fn=reset_sigs)
deadline = time.time() + 5
while not os.path.exists(ready) and time.time() < deadline: time.sleep(0.05)
assert os.path.exists(ready), "engine case: not ready"
time.sleep(0.3)
p.send_signal(signal.SIGTERM)
rc = p.wait(timeout=5)
assert rc == 143, f"engine case: expected 143, got {rc}"
doc = json.load(open(os.path.join(leases, "llm-slot-opencode-0.json")))
assert not doc["spec"].get("holderIdentity"), f"engine case: slot still held: {doc}"
assert not os.path.exists(tmpf), "engine case: temp file not removed"
assert "engine returned" not in open(events).read(), "engine case: continued after TERM"
try:
    os.kill(int(open(pidf).read()), signal.SIGKILL)  # the stub engine must not outlive the test
except Exception:
    pass
print("ok: SIGTERM during an asynchronous setsid engine exits 143, releases the slot and cleans up")
PY

# --- llm_spend_pct (asf#620): share of the monthly claude-api budget from Lease claude-api-spend; 0 when unreadable (fail open) ---
mkdir -p "$w/sa"; echo tok > "$w/sa/token"; echo ca > "$w/sa/ca.crt"; echo ai-factory > "$w/sa/namespace"
_llm_sa="$w/sa"; _llm_api="http://k8s.invalid"
curl() { # stub: -o FILE is the body, the status is printed (the -w format); SPEND_CODE and SPEND_BODY set the answer
  local f="" a; while [ $# -gt 0 ]; do [ "$1" = -o ] && f="$2"; shift; done
  printf '%s' "${SPEND_BODY:-}" > "$f"; printf '%s' "${SPEND_CODE:-200}"
}
sp() { SPEND_CODE="$1" SPEND_BODY="$2" llm_spend_pct; }
[ "$(sp 200 '{"metadata":{"annotations":{"ai-factory/pct":"49.9"}}}')" = 49 ] || fail "decimal 49.9 -> 49"
[ "$(sp 200 '{"metadata":{"annotations":{"ai-factory/pct":"50.0"}}}')" = 50 ] || fail "50.0 -> 50"
[ "$(sp 200 '{"metadata":{"annotations":{}}}')" = 0 ] || fail "missing annotation -> 0"
[ "$(sp 200 '{"metadata":{"annotations":{"ai-factory/pct":"abc"}}}')" = 0 ] || fail "non-numeric -> 0"
[ "$(sp 404 '{"kind":"Status"}')" = 0 ] || fail "HTTP 404 -> 0"
[ "$(sp 500 '{"metadata":{"annotations":{"ai-factory/pct":"90"}}}')" = 0 ] || fail "HTTP 500 -> 0 (body ignored)"
unset -f curl
ok "llm_spend_pct: integer part of the pct annotation, 0 for a missing or non-numeric value and for an API error"

# --- llm_block_until claude-api fails closed (mm#8653, 2026-12-20: Lease unreadable -> claude-api called despite the block) ---
export LLM_BLOCK_RETRY_SLEEP=0 TMPDIR="$w"
rm -f "$w"/llm-block-*
cnt="$w/curl-count"; : > "$cnt"
curl() { # stub: BLK_CODES = space separated HTTP codes, one per call (the last repeats); BLK_BODY the body of a 200
  local f="" n; while [ $# -gt 0 ]; do [ "$1" = -o ] && f="$2"; shift; done
  echo x >> "$cnt"; n="$(wc -l < "$cnt")"
  set -- $BLK_CODES; [ "$n" -le $# ] && eval "c=\${$n}" || eval "c=\${$#}"
  printf '%s' "${BLK_BODY:-}" > "$f"; printf '%s' "$c"
}
blk() { : > "$cnt"; BLK_CODES="$1" BLK_BODY="${2:-}" llm_block_until "${3:-claude-api}" 2>/dev/null; }
now="$(date +%s)"
fut="$(date -u -d "@$((now + 172800))" +%Y-%m-%dT%H:%M:%SZ)"; body200="{\"metadata\":{\"annotations\":{\"ai-factory/until\":\"$fut\"}}}"
v="$(blk '200' "$body200")"
[ "$v" -gt "$now" ] && [ "$(wc -l < "$cnt")" = 1 ] || fail "readable block: $v / $(wc -l < "$cnt") calls"
[ "$(blk 404)" = 0 ] && [ "$(wc -l < "$cnt")" = 1 ] || fail "404 (no Lease) is no block, no retry"
v="$(blk '500 000 200' "$body200")"
[ "$v" -gt "$((now + 86400))" ] && [ "$(wc -l < "$cnt")" = 3 ] || fail "retry until readable: $v / $(wc -l < "$cnt") calls"
v="$(blk '500')"; [ "$v" -gt "$now" ] && [ "$v" -le "$((now + 700))" ] && [ "$(wc -l < "$cnt")" = 3 ] || fail "unreadable (3 x 500) must block ~600 s: $v / $(wc -l < "$cnt") calls"
v="$(blk '000')"; [ "$v" -gt "$now" ] || fail "unreadable (timeout) must block: $v"
v="$(LLM_BLOCK_UNREADABLE_SECONDS=0 blk '500')"; [ "$v" = 0 ] || fail "LLM_BLOCK_UNREADABLE_SECONDS=0: unreadable is no block (0), got $v"
v="$(blk '500' '' opencode)"; [ "$v" = 0 ] && [ "$(wc -l < "$cnt")" = 1 ] || fail "other engines stay fail-open: $v"
# claude_api_budget_spent stays fail-open: an unreadable Lease must not hand tasks to the subscription or override a fixed engine
printf 'CLAUDE_API_SPENT_ENGINE=claude\n' > "$w/routing.env"
! BLK_CODES=500 AGENT_CONFIG_DIR="$w" claude_api_budget_spent 2>/dev/null || fail "claude_api_budget_spent must NOT hold when the Leases are merely unreadable"
BLK_CODES=200 BLK_BODY="$body200" AGENT_CONFIG_DIR="$w" claude_api_budget_spent 2>/dev/null || fail "claude_api_budget_spent holds with a readable active block"
unset -f curl
ok "llm_block_until claude-api: 3 tries, an unreadable Lease blocks it for ~600 s (404 = no block); other engines unchanged; budget_spent stays fail-open"

# --- _llm_curl: a GET that got no answer / 502-504 is repeated, a write never; curl's own 000 is not doubled ---
ccnt="$w/curl-n"
curl() { # stub of curl: CC_CODES = space separated codes, one per call (the last repeats); "000" exits 7 like curl with no answer
  local n; n="$(( $(cat "$ccnt" 2>/dev/null || echo 0) + 1 ))"; echo "$n" > "$ccnt"
  local c=($CC_CODES) code; code="${c[$(( n > ${#c[@]} ? ${#c[@]} - 1 : n - 1 ))]}"
  printf '%s' "$code"; [ "$code" != 000 ] || return 7
}
cc() { rm -f "$ccnt"; CC_CODES="$1" _llm_curl "$2" "$w/cc.out" 5 http://k8s.invalid/x; }
[ "$(cc '000 503 200' GET)" = 200 ] && [ "$(cat "$ccnt")" = 3 ] || fail "GET: no answer, 503, then 200 must end in 200 after 3 calls: $(cat "$ccnt")"
[ "$(cc 000 GET)" = 000 ] && [ "$(cat "$ccnt")" = 3 ] || fail "GET with no answer: exactly 000 (not 000000) after LLM_K_TRIES=3 calls: $(cat "$ccnt")"
[ "$(cc 503 PUT)" = 503 ] && [ "$(cat "$ccnt")" = 1 ] || fail "PUT must not be repeated"
[ "$(cc 000 POST)" = 000 ] && [ "$(cat "$ccnt")" = 1 ] || fail "POST with no answer: exactly 000, one call"
[ "$(cc '404 200' GET)" = 404 ] && [ "$(cat "$ccnt")" = 1 ] || fail "404 is an answer, no repeat"
[ "$(LLM_K_HANG_MAX=-1 cc '000 200' GET)" = 000 ] && [ "$(cat "$ccnt")" = 1 ] || fail "an attempt that hung longer than LLM_K_HANG_MAX is not repeated"
unset -f curl
ok "_llm_curl: GET repeated on 000/502-504 (3 calls at most), writes and hung attempts not, 000 printed once"
