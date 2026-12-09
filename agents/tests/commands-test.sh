#!/usr/bin/env bash
# Test of the `@ai size` commands (planning flow v6, section 1; agents/reconcile/commands.sh, reserved-command.sh):
#  1. the reserved prefix on REAL RE2 (Go regexp, which is RE2; also google-re2 when `import re2` works), the patterns taken
#     from the generated CEL filters of tekton/eventlistener-new-issue.yaml, and the very same strings in jq (Oniguruma);
#  2. the EventListener: the three places of the pattern are generated from the one source, what each filter starts;
#  3. wake_delivery (comment id, creation time, 80 characters) and the input_tick branch;
#  4. the scan: ETag, Bots, persistence in the heartbeat Lease, edits, authorization, reactions, help replies, size writes.
# Needs bash, jq, python3 (PyYAML) and go (or python google-re2).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
source "$repo_root/agents/reconcile/reserved-command.sh"

# ------------------------------------------------------------------------------------------------ 1 + 2: patterns, RE2
python3 "$repo_root/tekton/gen-reserved-command.py" --check && ok "eventlistener-new-issue.yaml is generated from reserved-command.sh" \
  || bad "eventlistener-new-issue.yaml differs from the generator output"
cat > "$w/re2.go" <<'GO'
// Reads [{"p": pattern, "t": text}, ...] on stdin, prints a bool per line: does the RE2 pattern match the text anywhere
// (CEL `matches` is a search, so the patterns are anchored by \A ... \z themselves).
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
)

func main() {
	var in []struct{ P, T string }
	if err := json.NewDecoder(os.Stdin).Decode(&in); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	for _, c := range in {
		re, err := regexp.Compile(c.P)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(2)
		}
		fmt.Println(re.MatchString(c.T))
	}
}
GO
export RE2_GO="$w/re2.go" REPO_ROOT="$repo_root" WORK="$w"
python3 - <<'PY'
import json, os, re, subprocess, sys, yaml

root, work = os.environ["REPO_ROOT"], os.environ["WORK"]
fails = 0
def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += 0 if cond else 1

src = open(root + "/agents/reconcile/reserved-command.sh").read()
RES = re.search(r"^RESERVED_CMD_RE='([^']*)'$", src, re.M).group(1)
SIZE = re.search(r"^SIZE_CMD_RE='([^']*)'$", src, re.M).group(1)
SIZE_LINE = re.search(r"^SIZE_LINE_RE='([^']*)'$", src, re.M).group(1)

# --- the patterns as the EventListener has them: CEL string literal -> regex (a backslash doubled in CEL)
el = next(d for d in yaml.safe_load_all(open(root + "/tekton/eventlistener-new-issue.yaml")) if d and d.get("kind") == "EventListener")
trig = {t["name"]: t for t in el["spec"]["triggers"]}
def flt(name):
    return next(p["value"] for ic in trig[name]["interceptors"] for p in ic.get("params", []) if p["name"] == "filter")
def literals(f):
    return [m.replace("\\\\", "\\") for m in re.findall(r"matches\('((?:\\\\A)[^']*)'\)", f)]
extracted = {n: literals(flt(n)) for n in ("issue-comment", "pr-conversation-comment", "wake")}
check("the reserved pattern appears once in issue-comment, pr-conversation-comment and wake", all(len(v) == 1 for v in extracted.values()))
check("all three EL patterns are identical to RESERVED_CMD_RE of the one source file", all(v == [RES] for v in extracted.values()))
for n in ("pr-review-comment", "pr-review", "issue-triage", "pr-review-request"):
    check(f"{n}: no reserved pattern (P5: only the conversation comments are reserved)", literals(flt(n)) == [])
pat = extracted["issue-comment"][0]

cases = [  # text, reserved?
    ("@ai size l", True), ("@ai  size  l", True), ("@ai size L", True), ("@ai size l\n", True), ("@ai size l\r\n", True),
    ("@ai SIZE L", True), ("@ai Size l", True), ("@ai size", True), ("@ai size xl", True), ("@ai size-l", True),
    ("@ai size l\nmore text", True), ("@ai\tsize m", True), ("@ai sizeé", True),
    ("@ai go", True), ("@ai GO", True), ("@ai Go Ahead", True), ("@ai go!", True), ("@ai go !", True), ("@ai go on.", True),
    ("@ai go now!", True), ("@ai go 0a1b2c3", True), ("@ai go 0A1B2C3", True), ("@ai go defaced", True), ("@ai go\n", True),
    ("@ai go\r\n", True),
    ("@aidevops", False), ("@aidevops size l", False), ("@AI size l", False), ("@ai size l", False), ("@ai size l", False),
    ("> @ai size l", False), ("hi @ai size l", False), (" @ai size l", False), ("@ai go through the logs", False),
    ("@ai go through the logs and fix X", False), ("@ai go ahead and refactor", False), ("@ai go-ahead", False),
    ("@ai gone", False), ("@ai go 0a1b2c", False), ("@ai go 0a1b2c3d", False), ("@ai go 0a1b2cg", False), ("@ai go\nplease", False),
    ("@ai size of the buffer", True), ("@ai fix the size", False), ("@ai triage", False), ("@ai review", False), ("@ai", False),
    ("@ai ſize l", True), ("@ai\u000bsize l", False),
]
# What each filter does with a comment: the part before the reserved exclusion is what the filters had before
def starts_run_issue(t):  # issue-comment: `^@ai(\s|$)` and not `^@ai\s+triage(\s|$)` and not reserved
    return None
pairs = [(pat, t) for t, _ in cases]

def re2_go(pairs):
    out = subprocess.run(["go", "run", os.environ["RE2_GO"]], input=json.dumps([{"P": p, "T": t} for p, t in pairs]), capture_output=True, text=True)
    if out.returncode: sys.exit("go run failed: " + out.stderr)
    return [l == "true" for l in out.stdout.split()]
def re2_py(pairs):
    import re2
    return [re2.search(p, t) is not None for p, t in pairs]
def jq_match(pairs):
    res = []
    for p, t in pairs:
        o = subprocess.run(["jq", "-n", "--arg", "t", t, "--arg", "p", p, "$t | test($p)"], capture_output=True, text=True)
        res.append(o.stdout.strip() == "true")
    return res

engines = {}
try: engines["go-regexp"] = re2_go(pairs)
except FileNotFoundError: pass
try: engines["google-re2"] = re2_py(pairs)
except ImportError: pass
check("a real RE2 is available (Go regexp or google-re2), Python `re` is not used", bool(engines))
print("     engines: " + ", ".join(engines))
jqr = jq_match(pairs)
for name, res in engines.items():
    for (t, want), got in zip(cases, res):
        check(f"{name}: {t!r} reserved={want}", got == want)
    check(f"{name} and jq (Oniguruma) agree on every case with the same pattern", res == jqr)
for (t, want), got in zip(cases, jqr):
    if got != want: check(f"jq: {t!r} reserved={want}", False)
if len(engines) == 2:
    check("Go regexp and google-re2 agree", engines["go-regexp"] == engines["google-re2"])

# --- the filters on the whole: what starts a run (CEL pieces replayed with RE2)
def run_started(kind, t):
    ps = [("^@ai(\\s|$)", t), (pat, t), ("^@ai\\s+triage(\\s|$)", t), ("^@ai\\s+review(\\s|$)", t)]
    r = re2_go(ps) if "go-regexp" in engines else re2_py(ps)
    start, reserved, triage, review = r
    if kind == "issue-comment": return start and not triage and not reserved
    return start and not review and not reserved
for t, want in (("@ai size l", False), ("@ai go", False), ("@ai go ahead.", False), ("@ai go through the logs and fix X", True),
                ("@ai go ahead and refactor", True), ("@ai please fix", True), ("@ai size of the buffer is wrong, fix it", False),
                ("@ai fix", True), ("@AI size l", False), ("@aidevops size l", False)):
    check(f"issue-comment and pr-conversation-comment: {t!r} starts a run = {want}",
          run_started("issue-comment", t) == want and run_started("pr-conversation-comment", t) == want)
CANARY_BOT = "(body.sender.type != 'Bot' || (body.repository.full_name == 'Majowka/factory-canary' && body.sender.login == 'klaudiuszai[bot]'))"
for n in ("issue-comment", "wake"):
    check(f"{n}: the Bot of the canary (klaudiuszai[bot] in Majowka/factory-canary) is let in", CANARY_BOT in flt(n))
check("the Bot exemption is only in issue-comment and wake: every other filter still drops all Bots",
      all("&& body.sender.type != 'Bot'" in flt(n) and "factory-canary" not in flt(n)
          for n in ("issue-triage", "pr-conversation-comment", "pr-review-comment", "pr-review-request") if "body.sender.type" in flt(n))
      and all(flt(n).count("factory-canary") == 1 for n in ("issue-comment", "wake")))
f = flt("wake")
check("wake: issue_comment created with the reserved prefix, the GUID condition kept, event type listed",
      "== 'issue_comment' ? body.action == 'created' && " + CANARY_BOT + " && body.comment.body.matches(" in f and "X-GitHub-Delivery" in f
      and "issue_comment" in [e for ic in trig["wake"]["interceptors"] for p in ic.get("params", []) if p["name"] == "eventTypes" for e in p["value"]])

# --- the size command itself
size_cases = [("@ai size l", "l"), ("@ai  size  M", "m"), ("@ai SIZE s\r\n", "s"), ("@ai size xl", None), ("@ai size", None),
              ("@ai size l, but", None), ("@ai size l\nmore", None), ("@ai size-l", None), ("@ai ſize l", "l"), ("@ai size ſ", "ſ")]
for t, want in size_cases:
    o = subprocess.run(["jq", "-rn", "--arg", "b", t, "--arg", "re", SIZE, "$b | match($re) | .captures[0].string // empty"], capture_output=True, text=True)
    got = o.stdout.strip().lower() or None
    check(f"size command {t!r} -> {want!r} (anything outside s, m, l is refused by the caller)", got == want)
# a valid size line followed by more text gets the specific hint; the plain forms and typos do not
for t, want in (("@ai size m\nand fix the build", True), ("@ai size m \r\nrest", True), ("@AI size m\nrest", False), ("@ai size m", False),
                ("@ai size m\n", True), ("@ai size m, but\nrest", False), ("@ai size xl\nrest", False), ("@ai size\nm", False)):
    o = subprocess.run(["jq", "-en", "--arg", "b", t, "--arg", "re", SIZE_LINE, "$b | test($re)"], capture_output=True, text=True)
    check(f"size line + text {t!r} -> {want}", (o.stdout.strip() == "true") == want)
print(f"{fails} failure(s) in the pattern checks")
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail=1

# ------------------------------------------------------------------------------------------------ 3 + 4: reconcile side
export STATE_DIR="$w/state" CLOSED_FILE="$w/closed-tasks.txt" OK_FILE="$w/reconcile-ok" TASK_OF_FILE="$w/task-of.txt" RECONCILE_LIB=1 NAMESPACE=ai-factory
export MODE_DIR="$w/mode" BUDGET_FILE="$w/budget.log" FACTORY_REPOS="o/r"
mkdir -p "$MODE_DIR"; : > "$BUDGET_FILE"
source "$repo_root/agents/reconcile/reconcile.sh"
set +e
: > "$TASK_OF_FILE"; rm -f "$BACKOFF_FILE"

# wake_delivery: the comment fields
GUID=11111111-2222-4333-8444-555555555555
jq -n --arg g "$GUID" --arg body "$(printf '@ai size l %.0s' {1..20})" '{guid: $g, event: "issue_comment", action: "created", delivered_at: "2026-12-01T10:00:00Z",
  request: {payload: {action: "created", repository: {full_name: "o/r"}, issue: {number: 5}, sender: {login: "kamil", type: "User"},
    comment: {id: 4242, created_at: "2026-12-01T09:59:58Z", body: $body}}}}' > "$w/delivery.json"
jwt=x; echo '[{"guid":"11111111-2222-4333-8444-555555555555","id":9,"delivered_at":"2026-12-01T10:00:00Z"}]' > "$STATE/deliveries.json"; date +%s > "$STATE/deliveries.at"
app_get() { cp "$w/delivery.json" "$2"; echo 200; }
rec="$(wake_delivery "$GUID" "$(date +%s)")"
[ "$(jq -r '"\(.event) \(.action) \(.task) \(.actor) \(.actor_type) \(.comment_id) \(.comment_created_at)"' <<<"$rec")" = "issue_comment created o/r#5 kamil User 4242 2026-12-01T09:59:58Z" ] \
  && [ "$(jq -r '.comment_head | length' <<<"$rec")" = 80 ] && ok "wake_delivery: comment_id, comment_created_at and 80 characters of the text" || bad "wake_delivery: $rec"
jq -n '{guid: "g2", event: "issues", action: "labeled", delivered_at: "2026-12-01T10:00:00Z", request: {payload: {action: "labeled", repository: {full_name: "o/r"}, issue: {number: 5}, sender: {login: "k", type: "User"}, label: {name: "ai:queued"}}}}' > "$w/delivery.json"
echo '[{"guid":"g2","id":9,"delivered_at":"2026-12-01T10:00:00Z"}]' > "$STATE/deliveries.json"
rec="$(wake_delivery g2 "$(date +%s)")"
[ "$(jq -r 'has("comment_id")' <<<"$rec")" = false ] && ok "wake_delivery: other events carry no comment fields" || bad "wake_delivery labeled: $rec"

# input_tick: issue_comment created -> a scan at once; size:* label events change nothing
WAKE_LOG="$w/wakes.jsonl"; MIRROR_ECHO_FILE="$w/echo.log"; : > "$MIRROR_ECHO_FILE"
{ jq -cn '{delivery: "d1", event: "issue_comment", action: "created", at: "2026-12-01T10:00:00Z", task: "o/r#5", actor: "kamil", actor_type: "User", comment_id: 1, comment_head: "@ai size l"}'
  jq -cn '{delivery: "d2", event: "issues", action: "labeled", at: "2026-12-01T10:00:00Z", task: "o/r#5", actor: "kamil", actor_type: "User", label: "size:l"}'
  jq -cn '{delivery: "d3", event: "issue_comment", action: "created", at: "2026-12-01T10:00:00Z", task: "o/r#6", actor: "bot", actor_type: "Bot", comment_id: 2}'; } > "$WAKE_LOG"
echo enforce > "$MODE_DIR/input"; echo enforce > "$MODE_DIR/commands"; rm -f "$STATE/input.offset" "$STATE/input.seen" "$STATE/cmd.scan-now"
gh_token() { token=x; }; list_runs() { :; }
input_tick > "$w/it.out" 2>&1
[ -e "$STATE/cmd.scan-now" ] && grep -q "o/r#5 size:l: a size label does not set the size" "$w/it.out" && ok "input_tick: a reserved comment asks for a scan now, a size:* label event is ignored" || bad "input_tick: $(cat "$w/it.out")"
rm -f "$STATE/cmd.scan-now"; rm -f "$STATE/input.offset" "$STATE/input.seen"; jq -cn '{delivery: "d4", event: "issue_comment", action: "created", task: "o/r#6", actor: "bot", actor_type: "Bot"}' > "$WAKE_LOG"
input_tick > /dev/null 2>&1
[ ! -e "$STATE/cmd.scan-now" ] && ok "input_tick: a Bot's comment asks for no scan" || bad "bot comment woke the scan"

# Stubs: the Kubernetes API (heartbeat Lease and task Leases as files), GitHub (comments page, permissions, writes)
HB="$w/hb.json"; echo '{"metadata":{"annotations":{}}}' > "$HB"; mkdir -p "$w/leases"; : > "$w/k8s.log"
kapi() { # METHOD PATH OUT [args]
  local m="$1" p="$2" o="$3" f name; shift 3
  echo "$m $p" >> "$w/k8s.log"
  case "$p" in
    */leases/reconcile-heartbeat)
      case "$m" in
        GET) cp "$HB" "$o"; echo 200 ;;
        PATCH) while [ $# -gt 0 ]; do [ "$1" = --data ] && jq -c -s '.[0] * .[1]' "$HB" <(echo "$2") > "$HB.new" && mv "$HB.new" "$HB"; shift; done; echo '{}' > "$o"; echo 200 ;;
      esac ;;
    */leases/task-*) name="${p##*/}"; f="$w/leases/$name"
      case "$m" in GET) if [ -f "$f" ]; then cp "$f" "$o"; echo 200; else echo '{}' > "$o"; echo 404; fi ;;
        PUT) while [ $# -gt 0 ]; do [ "$1" = --data ] && cp "${2#@}" "$f"; shift; done; echo '{}' > "$o"; echo 200 ;; esac ;;
    */leases) while [ $# -gt 0 ]; do [ "$1" = --data ] && cp "${2#@}" "$w/leases/$(jq -r .metadata.name "${2#@}")"; shift; done; echo '{}' > "$o"; echo 201 ;;
    *) echo '{}' > "$o"; echo 200 ;;
  esac
}
api() { kapi "$@"; }
lease_ann() { jq -r --arg a "ai-factory/$2" '.metadata.annotations[$a] // ""' "$w/leases/$(task_lease_name "$1")" 2>/dev/null; }
declare -A perm=([kamil]=write [eve]=read)
comments="$w/comments.json"; replies="$w/replies.json"; echo '[]' > "$replies"
etag_hits=0; list_calls=0
gapi_get() { # PATH ETAG OUT HEADERS
  case "$1" in
    */collaborators/*/permission) echo "perm" >> "$w/gh.log"; jq -cn --arg p "${perm[${1%/permission}]:-none}" '{permission: $p}' > "$3"
      p="${1%/permission}"; jq -cn --arg p "${perm[${p##*/}]:-none}" '{permission: $p}' > "$3"; : > "$4"; echo 200 ;;
    repos/o/r/issues/comments\?*) echo "list $1 etag=$2" >> "$w/gh.log"; list_calls=$((list_calls + 1))
      if [ -n "$2" ] && [ "$2" = '"c1"' ] && [ ! -e "$w/changed" ]; then echo 304; return; fi
      printf 'HTTP/2 200\r\nETag: "c1"\r\n%s\r\n' "$([ -e "$w/more-pages" ] && echo 'Link: <https://api.github.com/x?page=2>; rel="next"')" > "$4"; cp "$comments" "$3"; echo 200 ;;
    repos/o/r/pulls/41) echo 502 ;;
    repos/o/r/pulls/40) jq -cn '{head: {ref: "issue-7-fix-x", repo: {full_name: "o/r"}}, body: "", user: {login: "klaudiuszai[bot]", type: "Bot"}}' > "$3"; : > "$4"; echo 200 ;;
    repos/o/r/issues/*/comments\?*) echo "replies $1" >> "$w/gh.log"; cp "$replies" "$3"; : > "$4"; echo 200 ;;
    *) echo 404 ;;
  esac
}
gapi_post() { printf 'post %s %s\n' "$1" "$2" >> "$w/gh.log"; echo '{}' > "$3"; echo 201; }
gapi_req() { printf 'req %s %s\n' "$1" "$2" >> "$w/gh.log"; echo '{}' > "$4"; echo 200; }
com() { # id login type body updated issue [created]
  jq -cn --argjson id "$1" --arg l "$2" --arg t "$3" --arg b "$4" --arg u "$5" --arg i "$6" --arg c "${7:-$5}" \
    '{id: $id, user: {login: $l, type: $t}, body: $b, updated_at: $u, created_at: $c, issue_url: "https://api.github.com/repos/o/r/issues/\($i)"}'; }
T() { date -u -d "@$(( $(date +%s) - $1 ))" +%FT%TZ; }
echo "o/r#12 o/r#30" > "$TASK_OF_FILE"
rm -f "$STATE"/perm-* "$STATE"/cmd-* "$STATE/cmd.scan-now" "$BACKOFF_FILE"; : > "$BUDGET_FILE"
{ com 101 kamil User '@ai size L' "$(T 300)" 5
  com 102 eve User '@ai size l' "$(T 290)" 5
  com 103 kamil User '@ai size xl' "$(T 280)" 7
  com 104 bot[bot] Bot '@ai size s' "$(T 270)" 5
  com 105 kamil User '@ai go through the logs and fix X' "$(T 260)" 5
  com 106 kamil User '@ai size m' "$(T 250)" 12
  com 107 kamil User '@ai size' "$(T 240)" 7
  com 108 kamil User '@ai go' "$(T 230)" 8
  com 109 kamil User 'zwykły komentarz' "$(T 220)" 5; } | jq -s . > "$comments"

# observe: nothing is written
echo observe > "$MODE_DIR/commands"; CMD_SCAN_EVERY=1; cmd_ticks=0; : > "$w/gh.log"
out="$(cmd_scan 2>&1)"
! grep '^post\|^req' "$w/gh.log" | grep -qv 'reactions {"content":"eyes"}' && ! grep -q 'PATCH\|leases/task' "$w/k8s.log" && [ "$(echo "$out" | grep -c 'would handle')" = 6 ] \
  && [ "$(grep -c 'reactions {"content":"eyes"}' "$w/gh.log")" = 6 ] \
  && ok "commands observe: logs the 6 reserved comments of people, only an eyes reaction on each (no comment, no label, no Lease)" || bad "observe: $out $(cat "$w/gh.log")"
: > "$w/gh.log"; cmd_ticks=0; cmd_scan >/dev/null 2>&1
[ "$(grep -c 'reactions' "$w/gh.log")" = 0 ] && ok "commands observe: the eyes reaction once per comment" || bad "observe repeats the reaction: $(cat "$w/gh.log")"

echo enforce > "$MODE_DIR/commands"; : > "$w/gh.log"; : > "$w/k8s.log"; cmd_ticks=0; rm -f "$STATE"/cmd-etag-* "$STATE"/cmd-help-*
: > "$STATE/runs.jsonl"   # no runs known: a go is not deferred
out="$(cmd_scan 2>&1)"; echo "$out" | sed 's/^/     | /'
[ "$(lease_ann o/r#5 size | jq -r '"\(.v) \(.src) \(.comment_id)"')" = "l human 101" ] && ok "size: @ai size L by a person with write -> ai-factory/size {v: l, src: human, comment_id}" || bad "size lease: $(lease_ann o/r#5 size)"
grep -q 'post repos/o/r/issues/comments/101/reactions {"content":"+1"}' "$w/gh.log" && grep -q 'post repos/o/r/issues/5/labels {"labels":\["size:l"\]}' "$w/gh.log" \
  && grep -q 'req DELETE repos/o/r/issues/5/labels/size%3As' "$w/gh.log" && grep -q 'req DELETE repos/o/r/issues/5/labels/size%3Am' "$w/gh.log" \
  && ! grep -q 'issues/5/labels/size%3Al' "$w/gh.log" && ok "size: reaction +1, label size:l written by the bot, the other size labels removed" || bad "size reactions: $(cat "$w/gh.log")"
grep -q 'post repos/o/r/issues/comments/102/reactions {"content":"-1"}' "$w/gh.log" && ! grep -q 'issues/5/comments ' "$w/gh.log" && [ -z "$(lease_ann o/r#5 size | grep '"comment_id":102')" ] \
  && ok "no write access: reaction -1 only, no comment, no size" || bad "unauthorized: $(cat "$w/gh.log")"
grep -q 'post repos/o/r/issues/comments/103/reactions {"content":"confused"}' "$w/gh.log" \
  && [ "$(grep -c 'post repos/o/r/issues/7/comments ' "$w/gh.log")" = 1 ] && grep -q 'issues/7/comments {"body":"<!-- ai-factory:cmd-reply 103 -->' "$w/gh.log" \
  && ok "malformed size command: reaction confused and one help reply with the marker" || bad "help: $(cat "$w/gh.log")"
grep -q 'post repos/o/r/issues/comments/107/reactions {"content":"confused"}' "$w/gh.log" && echo "$out" | grep -q "comment 107: help reply limited" \
  && ok "help replies: one per task and author in 10 minutes (the second one only gets the reaction)" || bad "help limit: $out"
grep -q 'issues/comments/10[45]/' "$w/gh.log" && bad "a Bot's comment or an ordinary instruction was handled" || ok "a Bot's comment and an ordinary instruction (@ai go through the logs) are left alone"
[ "$(lease_ann o/r#30 size | jq -r .v)" = m ] && ! [ -f "$w/leases/$(task_lease_name o/r#12)" ] && ok "a size on a pull request goes to the task it belongs to (o/r#30)" || bad "PR mapping"
grep -q 'issues/8/comments {"body":"<!-- ai-factory:cmd-reply 108 -->.*Brak planu' "$w/gh.log" && ok "go with no plan to approve: one reply (details in go-test.sh)" || bad "go help: $(cat "$w/gh.log")"
[ "$(grep -c 'list repos/o/r/issues/comments?since=' "$w/gh.log")" = 1 ] && grep -q 'sort=updated' "$w/gh.log" && grep -q "etag=$" "$w/gh.log" \
  && ok "scan: one GET per repository of FACTORY_REPOS (since, sort=updated)" || bad "scan GETs: $(grep list "$w/gh.log")"
hb_since="$(jq -r '.metadata.annotations["ai-factory/cmd-scan-at"]' "$HB")"; hb_handled="$(jq -r '.metadata.annotations["ai-factory/cmd-handled"]' "$HB")"
[ -n "$hb_since" ] && [ "$(echo "$hb_handled" | wc -w)" = 7 ] && ok "state: cmd-scan-at and 7 handled (the go instruction too) (comment id : updated_at : hash) in the heartbeat Lease annotations" || bad "heartbeat state: $hb_since $hb_handled"

# a restart (empty memory), the same comments: nothing is repeated
: > "$w/gh.log"; : > "$w/k8s.log"; cmd_ticks=0; cmd_since=""; cmd_handled=""
cmd_scan > /dev/null 2>&1
! grep -q '^post\|^req' "$w/gh.log" && ! grep -q '^PATCH' "$w/k8s.log" && ok "restart: handled comments are read back from the Lease, no reaction, reply or write twice, no Lease write without a change" || bad "restart repeated: $(cat "$w/gh.log") $(cat "$w/k8s.log")"
# ETag: a scan that finds the same (nothing advanced since) is answered 304
echo '[]' > "$comments"; cmd_ticks=0; : > "$w/gh.log"; cmd_scan > /dev/null 2>&1; cmd_ticks=0; cmd_scan > /dev/null 2>&1
grep -q 'etag="c1"' "$w/gh.log" && ok "scan: the ETag of the last answer is sent again while since does not move (an empty answer does not move it)" || bad "etag: $(cat "$w/gh.log")"

# edits: a changed text runs again, a touched one (updated_at only) does not; at = updated_at of the change (P7)
E1="$(T 100)"; E2="$(T 50)"
{ com 101 kamil User '@ai size s' "$E1" 5 "$(T 300)"; } | jq -s . > "$comments"; : > "$w/gh.log"; cmd_ticks=0; touch "$w/changed"
cmd_scan > /dev/null 2>&1
[ "$(lease_ann o/r#5 size | jq -r '"\(.v) \(.comment_id)"')" = "s 101" ] && [ "$(lease_ann o/r#5 size | jq -r .at)" = "$E1" ] \
  && ok "edit: an edited command runs again, at is the updated_at of the edit" || bad "edit: $(lease_ann o/r#5 size)"
{ com 101 kamil User '@ai  SIZE  S' "$E2" 5 "$(T 300)"; } | jq -s . > "$comments"; : > "$w/gh.log"; cmd_ticks=0
cmd_scan > /dev/null 2>&1
! grep -q '^post\|^req' "$w/gh.log" && [ "$(lease_ann o/r#5 size | jq -r .at)" = "$E1" ] && ok "edit: the same text (case and spacing aside) with a new updated_at does nothing" || bad "touched edit: $(cat "$w/gh.log")"
# A -> B -> A: only the last executed text counts, so going back to A is a new command (not "the same as once before")
E3="$(T 40)"; E4="$(T 30)"
{ com 101 kamil User '@ai size m' "$E3" 5 "$(T 300)"; } | jq -s . > "$comments"; cmd_ticks=0; cmd_scan > /dev/null 2>&1
{ com 101 kamil User '@ai size s' "$E4" 5 "$(T 300)"; } | jq -s . > "$comments"; cmd_ticks=0; cmd_scan > /dev/null 2>&1
[ "$(lease_ann o/r#5 size | jq -r '"\(.v) \(.at)"')" = "s $E4" ] && ok "edit: s -> m -> s runs the last edit again (only the last executed entry is compared)" || bad "A-B-A: $(lease_ann o/r#5 size)"
# an older command does not overwrite a newer one
{ com 120 kamil User '@ai size m' "$(T 400)" 5; } | jq -s . > "$comments"; : > "$w/gh.log"; cmd_ticks=0
out="$(cmd_scan 2>&1)"
[ "$(lease_ann o/r#5 size | jq -r .v)" = s ] && echo "$out" | grep -q "is older than the size it has" && grep -q 'comments/120/reactions {"content":"+1"}' "$w/gh.log" \
  && ok "an older command never overwrites a newer size (the person still gets +1)" || bad "older: $out $(lease_ann o/r#5 size)"

# a valid size line followed by other text: no size is set, the help reply says to send it alone
{ com 140 kamil User $'@ai size m\nand fix the build' "$(T 25)" 9; } | jq -s . > "$comments"; : > "$w/gh.log"; cmd_ticks=0; rm -f "$STATE"/cmd-help-*
cmd_scan > /dev/null 2>&1
grep -q 'comments/140/reactions {"content":"confused"}' "$w/gh.log" && grep -q 'issues/9/comments {"body":"<!-- ai-factory:cmd-reply 140 -->' "$w/gh.log" && grep -q 'osobnym komentarzem' "$w/gh.log" \
  && [ -z "$(lease_ann o/r#9 size 2>/dev/null)" ] && ok "size line + text: the help reply names the fix (the size alone in its own comment), no size is set" || bad "size+text: $(cat "$w/gh.log")"

# no write access cached / API error on permission: retried at the next scan (not handled)
input_can_write() { return 2; }
{ com 130 kamil User '@ai size l' "$(T 20)" 6; } | jq -s . > "$comments"; : > "$w/gh.log"; cmd_ticks=0
cmd_scan > /dev/null 2>&1
! grep -q '^post' "$w/gh.log" && ! echo "$(jq -r '.metadata.annotations["ai-factory/cmd-handled"]' "$HB")" | grep -q '^130:\| 130:' && ok "a GitHub error on the permission check: not handled, tried again" || bad "perm error handled"
unset -f input_can_write; source "$repo_root/agents/reconcile/input.sh"; source "$repo_root/agents/reconcile/commands.sh"
# budget: no writes left -> the command waits (nothing lost)
GH_WRITE_BUDGET=0; : > "$w/gh.log"; cmd_ticks=0
cmd_scan > /dev/null 2>&1
! grep -q '^post\|^req' "$w/gh.log" && [ "$(lease_ann o/r#6 size | jq -r .v)" = l ] && [ -e "$STATE/cmd.scan-now" ] \
  && ok "budget_take: with no GitHub writes left the size is in the Lease at once, the label and reaction wait, the next tick scans again" || bad "budget: $(cat "$w/gh.log") $(lease_ann o/r#6 size)"
rm -f "$STATE/cmd.scan-now"
GH_WRITE_BUDGET=300; : > "$w/gh.log"
cmd_scan > /dev/null 2>&1
grep -q 'post repos/o/r/issues/6/labels {"labels":\["size:l"\]}' "$w/gh.log" && grep -q 'comments/130/reactions {"content":"+1"}' "$w/gh.log" \
  && ok "budget back: the retried scan posts the label and the reaction" || bad "budget retry: $(cat "$w/gh.log")"
# a pull request with no live run (not in TASK_OF_FILE): the size goes to the Lease of its issue, the one load-factory-config reads
: > "$w/gh.log"; jq --arg s "$(date -u -d '-1 hour' +%FT%TZ)" '.metadata.annotations["ai-factory/cmd-scan-at"] = $s' "$HB" > "$HB.t" && mv "$HB.t" "$HB"
{ com 140 kamil User '@ai size s' "$(T 15)" 40; } | jq -s . > "$comments"; cmd_ticks=0; touch "$w/changed"
cmd_scan > /dev/null 2>&1
[ "$(lease_ann o/r#7 size | jq -r .v)" = s ] && [ -z "$(lease_ann o/r#40 size)" ] && ok "a size on a pull request outside TASK_OF_FILE goes to the Lease of its issue (o/r#7), not of the pull request" || bad "PR resolve: $(lease_ann o/r#7 size) / $(lease_ann o/r#40 size)"
# an error that is not a 404 on the pull request lookup: the command waits (nothing in the Lease of the PR), an issue (404) is its own task
: > "$w/gh.log"; jq --arg s "$(date -u -d '-1 hour' +%FT%TZ)" '.metadata.annotations["ai-factory/cmd-scan-at"] = $s' "$HB" > "$HB.t" && mv "$HB.t" "$HB"
{ com 141 kamil User '@ai size m' "$(T 11)" 41; com 142 kamil User '@ai size l' "$(T 10)" 43; } | jq -s . > "$comments"; cmd_ticks=0; touch "$w/changed"
cmd_scan > /dev/null 2>&1
[ -z "$(lease_ann o/r#41 size)" ] && [ "$(lease_ann o/r#43 size | jq -r .v)" = l ] && [ -e "$STATE/cmd.scan-now" ] \
  && ok "task lookup: an HTTP error (502) waits for the next scan without blocking the later comment, an issue (404) is its own task" || bad "task lookup errors: 41=$(lease_ann o/r#41 size) 43=$(lease_ann o/r#43 size)"
rm -f "$STATE/cmd.scan-now"
{ com 130 kamil User '@ai size l' "$(T 20)" 6; } | jq -s . > "$comments"
# cut short by MAX_PAGES: since moves only to where the scan stopped
jq --arg s "$(date -u -d '-1 hour' +%FT%TZ)" '.metadata.annotations["ai-factory/cmd-scan-at"] = $s' "$HB" > "$HB.t" && mv "$HB.t" "$HB"
rm -f "$STATE"/cmd-etag-*; touch "$w/more-pages"; CMD_MAX_PAGES=1; cmd_ticks=0; before="$(jq -r '.metadata.annotations["ai-factory/cmd-scan-at"]' "$HB")"
cmd_scan > "$w/cut.out" 2>&1
grep -q "more than 1 pages" "$w/cut.out" && [ "$(jq -r '.metadata.annotations["ai-factory/cmd-scan-at"]' "$HB")" != "$before" ] && ok "MAX_PAGES: a cut-short scan is reported and continues where it stopped" || bad "max pages: $(cat "$w/cut.out")"
[ -e "$STATE/cmd.scan-now" ] && [ -z "$(ls "$STATE"/cmd-etag-* 2>/dev/null)" ] \
  && ok "MAX_PAGES: Link rel=next saves no page-1 ETag, the next tick scans again (scan-now)" || bad "multi-page etag/scan-now: $(ls "$STATE" | tr '\n' ' ')"
rm -f "$w/more-pages" "$STATE/cmd.scan-now"
# every tick is not a scan: CMD_SCAN_EVERY
CMD_SCAN_EVERY=5; cmd_ticks=1; : > "$w/gh.log"; cmd_scan; cmd_scan
[ ! -s "$w/gh.log" ] && ok "scan cadence: not on every tick (CMD_SCAN_EVERY)" || bad "cadence"
echo off > "$MODE_DIR/commands"; : > "$w/gh.log"; cmd_ticks=0; cmd_scan; [ ! -s "$w/gh.log" ] && ok "commands off: no scan" || bad "off scanned"

# task-lease.sh keeps the Leases that carry the new keys
for k in size plan history cmd-pending; do
  grep -q "not-before|size|plan|history|cmd-pending" "$repo_root/agents/reconcile/task-lease.sh" && ok "task-lease.sh: ai-factory/$k counts as task state" || bad "state pattern misses $k"
done

# the canary Bot: only klaudiuszai[bot] in Majowka/factory-canary counts, every other Bot and repository stays ignored
cmd_bot_ok 'klaudiuszai[bot]' Majowka/factory-canary && ok "cmd_bot_ok: klaudiuszai[bot] in Majowka/factory-canary" || bad "cmd_bot_ok canary"
! cmd_bot_ok 'klaudiuszai[bot]' Majowka/mesh-manager && ! cmd_bot_ok 'klaudiuszai[bot]' o/r && ! cmd_bot_ok 'other[bot]' Majowka/factory-canary \
  && ! cmd_bot_ok 'klaudiuszai[bot]' Majowka/factory-canary-x && ok "cmd_bot_ok: not in another repository, not another Bot, no prefix match" || bad "cmd_bot_ok too wide"
{ com 201 'klaudiuszai[bot]' Bot '@ai size s' "$(T 60)" 5
  com 202 'other[bot]' Bot '@ai size s' "$(T 50)" 5
  com 203 kamil User '@ai size m' "$(T 40)" 5; } | jq -s . > "$w/canary-comments.json"
gapi_get_orig="$(declare -f gapi_get)"
gapi_get() { case "$1" in repos/*/issues/comments\?*) : > "$4"; cp "$w/canary-comments.json" "$3"; echo 200 ;; *) echo 404 ;; esac; }
for r in Majowka/factory-canary Majowka/mesh-manager; do
  : > "$STATE/cmd.items.jsonl"; cmd_seen=0 cmd_fail=0 cmd_cand=""; cmd_since="$(T 600)"; cmd_scan_repo "$r" >/dev/null 2>&1
  echo "$r $(jq -r .id "$STATE/cmd.items.jsonl" | tr '\n' ' ')" >> "$w/canary-seen"
done
[ "$(cat "$w/canary-seen")" = "$(printf 'Majowka/factory-canary 201 203 \nMajowka/mesh-manager 203 ')" ] \
  && ok "scan: the canary Bot's command is read in Majowka/factory-canary only (another Bot and another repository: dropped)" || bad "bot scan: $(cat "$w/canary-seen")"
eval "$gapi_get_orig"

[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
