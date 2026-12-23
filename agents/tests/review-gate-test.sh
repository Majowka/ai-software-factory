#!/usr/bin/env bash
# Tests of the independent review before auto-merge (agents/configmap-agent-config.yaml):
#   review-cite.sh   remarks must quote the line they point to, an unverified blocker counts as major
#   review-publish.sh  REVIEW_MODE=auto: auto-merge on without a blocker, off + one fix round (event) with a blocker, hold after
#   review-gate.sh   auto_merge_gate asks for the review on the other engine, AUTO_REVIEW=0 enables auto-merge right away
#   factory-protected.sh  a pull request that changes .factory/ never gets auto-merge (review-publish, auto_merge_gate)
# gh and curl are stubs: they log their calls and answer from fixtures. Needs bash, jq, awk, openssl, python3 (PyYAML).
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"; trap "rm -rf \"$tmp\"" EXIT; [ -n "${KEEP:-}" ] && trap - EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# The scripts, as the ConfigMap mounts them
export AGENT_CONFIG_DIR="$tmp/config"; mkdir -p "$AGENT_CONFIG_DIR"
for key in review-cite.sh review-publish.sh review-gate.sh factory-event.sh review.env factory-protected.sh llm-slot.sh; do
  cp "$repo_root/agents/agent-config/$key" "$AGENT_CONFIG_DIR/$key"
done
# The demo repository is opted in to auto-merge (AUTO_MERGE_REPOS); the tests of the opt-in itself take it out again
sed -i 's|^AUTO_MERGE_REPOS=.*|AUTO_MERGE_REPOS="Majowka/gitops Majowka/demo"|' "$AGENT_CONFIG_DIR/review.env"
grep -q '^AUTO_MERGE_REPOS="Majowka/gitops Majowka/demo"$' "$AGENT_CONFIG_DIR/review.env" || { echo "FAIL review.env has no AUTO_MERGE_REPOS"; exit 1; }

# Stubs: gh answers from $FIX (paths with / replaced by _), applying --jq / -q with the real jq; curl takes the event
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "gh $*" >> "$FIX/calls.log"
jqx=""; path=""; method=GET; input=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --jq|-q) jqx="${args[i+1]}"; i=$((i + 1)) ;;
    -X) method="${args[i+1]}"; i=$((i + 1)) ;;
    --input) input="${args[i+1]}"; i=$((i + 1)) ;;
    --repo|--json|-f|--body|--body-file|--match-head-commit) i=$((i + 1)) ;;
    repos/*) [ -n "$path" ] || path="${args[i]%%\?*}" ;;
  esac
done
if [ -n "${GH_FAIL_PATH:-}" ] && [[ "$path" == *"$GH_FAIL_PATH" ]]; then echo "HTTP 502" >&2; exit 1; fi
if [ -n "${GH_NET_PATH:-}" ] && [[ "$path" == *"$GH_NET_PATH" ]] && [ "$method" = POST ]; then echo 'error connecting to api.github.com' >&2; exit 1; fi
if [ -n "${GH_REFUSE_RC:-}" ] && [[ "$path" == *pulls/7/reviews ]] && [ "$method" = POST ] && [ -f "$input" ] && jq -e '.event == "REQUEST_CHANGES"' "$input" >/dev/null 2>&1; then echo "${GH_REFUSE_MSG:-HTTP 422 Unprocessable Entity: Review Can not request changes on your own pull request}" >&2; exit 1; fi
if [ "$1" = pr ]; then
  case "$2" in
    view) f="$FIX/prview.json" ;;
    merge) exit "${GH_MERGE_RC:-0}" ;;
    comment) exit 0 ;;
  esac
else
  key="$(printf '%s' "$method $path" | tr ' /' '__')"
  if [ "$input" = - ]; then n=$(ls "$FIX" | grep -c '^posted-'); cat > "$FIX/posted-$n-$key.json"
  elif [ -n "$input" ]; then n=$(ls "$FIX" | grep -c '^posted-'); cp "$input" "$FIX/posted-$n-$key.json"; fi
  f="$FIX/$key.json"
fi
[ -f "$f" ] || { [ "$method" = GET ] && f=/dev/null || { echo '{}'; exit 0; }; echo '[]' > "$FIX/empty.json"; f="$FIX/empty.json"; }
if [ -n "$jqx" ]; then jq -r "$jqx" "$f"; else cat "$f"; fi
EOF
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
type=""; sig=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) case "$2" in "X-GitHub-Event: "*) type="${2#*: }" ;; "X-Hub-Signature-256: "*) sig="${2#*: }" ;; esac; shift ;;
  esac
  shift
done
cat > "$FIX/event-$type.json"; printf '%s' "$sig" > "$FIX/event-$type.sig"
# every send is kept (event-<type>.json holds only the last one): type and review_for, one line each
printf '%s %s\n' "$type" "$(jq -r '.review_for // ""' "$FIX/event-$type.json" 2>/dev/null)" >> "$FIX/events.log"
[ -z "${FACTORY_EVENT_FAIL:-}" ] || { printf 500; exit 0; }
printf 202
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH" FACTORY_WEBHOOK_SECRET=test-secret REPO_FULL_NAME=Majowka/demo PR_NUMBER=7 COMMENT_AUTHOR='klaudiuszai[bot]' REVIEW_CHECKS_WAIT=0

# A reviewed checkout and its diff
w="$tmp/w"; mkdir -p "$w/out" "$w/repo/src"
printf 'def total(items):\n    s = 0\n    for i in items:\n        s += i.price\n    return s\n' > "$w/repo/src/orders.py"
cat > "$w/pr.diff" <<'EOF'
diff --git a/src/orders.py b/src/orders.py
--- /dev/null
+++ b/src/orders.py
@@ -0,0 +1,5 @@
+def total(items):
+    s = 0
+    for i in items:
+        s += i.price
+    return s
EOF
HEAD_SHA=0123456789abcdef0123456789abcdef01234567
printf '%s' "$HEAD_SHA" > "$w/head-sha"; echo "claude sonnet" > "$w/review-engine"
printf '### Summary\nx\n\n### Remarks\n1. y\n' > "$w/out/review.md"
export REVIEW_WORKDIR="$w"

# --- review-cite.sh ---
cat > "$tmp/raw.json" <<'EOF'
{"verdict": "request_changes", "findings": [
  {"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "exact"},
  {"severity": "major", "path": "src/orders.py", "line": 1, "quote": "+        s  +=   i.price", "body": "moved, diff marker"},
  {"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s -= i.price", "body": "wrong quote"},
  {"severity": "blocker", "path": "../../etc/passwd", "line": 1, "quote": "root:x:0", "body": "traversal"},
  {"severity": "minor", "path": "src/orders.py", "line": 2, "quote": "", "body": "no quote"}]}
EOF
bash "$AGENT_CONFIG_DIR/review-cite.sh" "$tmp/raw.json" "$w/repo" > "$tmp/cited.json"
check "cite: exact quote verified, blocker kept" '[ "$(jq -r ".findings[0] | \"\(.verified) \(.severity) \(.line)\"" "$tmp/cited.json")" = "true blocker 4" ]'
check "cite: quote 3 lines away, whitespace and + ignored, line moved" '[ "$(jq -r ".findings[1] | \"\(.verified) \(.line)\"" "$tmp/cited.json")" = "true 4" ]'
check "cite: wrong quote demotes the blocker" '[ "$(jq -r ".findings[2] | \"\(.verified) \(.severity)\"" "$tmp/cited.json")" = "false major" ] && jq -r ".findings[2].body" "$tmp/cited.json" | grep -q "^_Unverified"'
check "cite: path outside the checkout is unverified" '[ "$(jq -r ".findings[3] | \"\(.verified) \(.severity)\"" "$tmp/cited.json")" = "false major" ]'
check "cite: no quote is unverified" '[ "$(jq -r ".findings[4].verified" "$tmp/cited.json")" = "false" ]'
check "cite: verdict kept" '[ "$(jq -r .verdict "$tmp/cited.json")" = request_changes ]'

# --- review-publish.sh, mode auto ---
new_fix() { export FIX="$tmp/fix-$1"; rm -rf "$FIX"; mkdir -p "$FIX"
  jq -n --arg h "$HEAD_SHA" '{state: "OPEN", isDraft: false, headRefOid: $h, baseRefName: "master", title: "feat: totals"}' > "$FIX/prview.json"
  echo '{"user": {"type": "Bot", "login": "klaudiuszai[bot]"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
  echo '{"id": 555, "html_url": "https://github.com/Majowka/demo/pull/7#pullrequestreview-555"}' > "$FIX/POST_repos_Majowka_demo_pulls_7_reviews.json"; }
publish() { REVIEW_MODE="$1" IMPLEMENT_ENGINE="${IMPL_ENGINE:-opencode}" REVIEW_CONFIG="$AGENT_CONFIG_DIR/review.env" bash "$AGENT_CONFIG_DIR/review-publish.sh" > "$FIX/out.log" 2>&1; }
posted_body() { jq -r .body "$FIX"/posted-*POST_repos_Majowka_demo_pulls_7_reviews.json; }

new_fix clean
echo '{"verdict": "approve", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "name"}]}' > "$w/out/review.json"
publish auto
check "auto, no blocker: auto-merge pinned to the reviewed commit" 'grep -q "pr merge 7 --repo Majowka/demo --auto --merge --match-head-commit $HEAD_SHA" "$FIX/calls.log"'
check "auto, no blocker: review says auto-merge is on" 'posted_body | grep -q "Auto-merge:\*\* turned on"'
check "auto, no blocker: no fix round" '[ ! -f "$FIX/event-factory_review_fix.json" ]'
check "auto: header names both engines" 'posted_body | grep -q "reviewed by claude sonnet .*written by opencode"'

# Partial change (marker in the PR body, set by pr-body.sh): a clean review is posted, auto-merge stays off
new_fix partial
echo '{"user": {"type": "Bot", "login": "klaudiuszai[bot]"}, "body": "Refs #5\n\n<!-- factory:no-auto-merge -->\n\nsummary"}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish auto
check "auto, partial change (marker), no blocker: auto-merge not enabled, review says a person decides" '! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "partial change" && grep -q "Auto-merge stays off: the pull request is marked partial" "$FIX/out.log"'
# Open threads: a minor/major remark on a covered file and line is cited, not posted again; a blocker stays; no threads file = unchanged
new_fix dedup
echo '[{"id":"PRRT_a","path":"src/orders.py","line":2}]' > "$w/open-threads.md.threads.json"
echo '{"verdict": "approve", "findings": [{"severity": "major", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "dup of the open thread"}]}' > "$w/out/review.json"
publish observe
check "dedup: the covered remark is not an inline comment and the report cites the open thread" '! grep -q "dup of the open thread" "$FIX"/posted-*POST_repos_Majowka_demo_pulls_7_reviews.json 2>/dev/null; grep -q "Open thread src/orders.py:2: still valid, major" "$w/out/review.md" && grep -q "already covered by an open thread" "$FIX/out.log"'
# a covered major that is configured as blocking stays in the findings (the gate still counts it)
new_fix dedup3
printf '### Summary\nx\n\n### Remarks\n1. y\n' > "$w/out/review.md"
echo '[{"id":"PRRT_a","path":"src/orders.py","line":2}]' > "$w/open-threads.md.threads.json"
echo '{"verdict": "approve", "findings": [{"severity": "major", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "Open thread, still valid. dup"}]}' > "$w/out/review.json"
sed -i 's/^AUTO_REVIEW_BLOCKING=.*/AUTO_REVIEW_BLOCKING="blocker major"/' "$AGENT_CONFIG_DIR/review.env"
publish observe
sed -i 's/^AUTO_REVIEW_BLOCKING=.*/AUTO_REVIEW_BLOCKING="blocker"/' "$AGENT_CONFIG_DIR/review.env"
check "dedup: a covered major configured as blocking is not cited away (still counted)" '! grep -q "Open thread src/orders.py" "$w/out/review.md" && [ "$(jq "[.findings[]|select(.severity==\"major\")]|length" "$w/findings.json")" = 1 ]'
rm -f "$w/open-threads.md.threads.json"
# a repeated remark whose line differs from the thread's but whose text starts with "Open thread" is cited too
new_fix dedup2
printf '### Summary\nx\n\n### Remarks\n1. y\n' > "$w/out/review.md"
echo '[{"id":"PRRT_a","path":"src/orders.py","line":90}]' > "$w/open-threads.md.threads.json"
echo '{"verdict": "approve", "findings": [{"severity": "major", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "Open thread, still valid. literal ACL"}]}' > "$w/out/review.json"
publish observe
check "dedup: text starting with Open thread is cited even on another line" 'grep -q "Open thread src/orders.py:2: still valid, major" "$w/out/review.md"'
rm -f "$w/open-threads.md.threads.json"

# An approve verdict is held while a review thread is open (not outdated); an outdated one does not hold it
new_fix hold-open
echo '[{"id":"PRRT_a","path":"src/orders.py","line":2,"outdated":false}]' > "$w/open-threads.md.threads.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish observe
check "open thread: approve verdict is held as a comment" 'grep -q "still open: posting as comment" "$FIX/out.log"'
new_fix hold-outdated
echo '[{"id":"PRRT_a","path":"src/orders.py","line":2,"outdated":true}]' > "$w/open-threads.md.threads.json"
publish observe
check "outdated thread: approve verdict is not held (the run reached its findings line, no hold line)" 'grep -q "^Findings: 0 " "$FIX/out.log" && ! grep -q "still open\|could not be read" "$FIX/out.log"'
rm -f "$w/open-threads.md.threads.json"

new_fix partial-unreadable
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
GH_FAIL_PATH=repos/Majowka/demo/pulls/7 publish auto
check "auto, PR body unreadable, no blocker: fail-closed (marker check), auto-merge not enabled" '! grep -q -- "--auto --merge" "$FIX/calls.log" && grep -q "body could not be read" "$FIX/out.log"'
# GitHub unreachable while the review is posted: the step fails with the marker out/net-error (run-resume.sh classes it network),
# no fallback form (comment, no inline) is posted; an HTTP refusal (422) leaves no marker and still falls back (asf#752)
new_fix net-down
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
rm -f "$tmp/net-marker"
GH_NET_PATH=pulls/7/reviews REVIEW_NET_MARKER="$tmp/net-marker" publish auto; net_rc=$?
check "net fault on the review post: exit 1, marker written, no fallback review or comment" '[ "$net_rc" -ne 0 ] && grep -q "^network: " "$tmp/net-marker" && [ "$(ls "$FIX" | grep -c "^posted-")" = 0 ] && grep -q "GitHub unreachable" "$FIX/out.log"'
new_fix net-down-comment
rm -f "$tmp/net-marker"
GH_FAIL_PATH=pulls/7/reviews GH_NET_PATH=issues/7/comments REVIEW_NET_MARKER="$tmp/net-marker" publish auto; net_rc=$?
check "HTTP refusal of every review form, then a net fault on the last-resort comment: marker written, exit 1" '[ "$net_rc" -ne 0 ] && grep -q "^network: gh api comments" "$tmp/net-marker"'
new_fix http-refused
rm -f "$tmp/net-marker"
GH_FAIL_PATH=pulls/7/reviews REVIEW_NET_MARKER="$tmp/net-marker" publish auto
check "an HTTP error (no network message) leaves no marker" '[ ! -e "$tmp/net-marker" ]'

new_fix partial-blocker
echo '{"user": {"type": "Bot", "login": "klaudiuszai[bot]"}, "body": "Refs #5\n\n<!-- factory:no-auto-merge -->"}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish auto
check "auto, partial change, blocker: the review still requests changes and starts the fix round" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = REQUEST_CHANGES ] && [ -f "$FIX/event-factory_review_fix.json" ]'
echo '{"verdict": "approve", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "name"}]}' > "$w/out/review.json"

new_fix own-pr-blocker
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
GH_REFUSE_RC=1 publish auto
check "own PR of the App: REQUEST_CHANGES refused, comment says the verdict is changes needed, GitHub does not allow it, auto-merge held; inline kept" '[ "$(jq -r .event "$FIX"/posted-*reviews.json | tail -n 1)" = COMMENT ] && posted_body | grep -q "verdict is that changes are needed" && posted_body | grep -q "does not let the factory" && ! grep -q -- "--auto --merge" "$FIX/calls.log" && jq -e ".comments | length > 0" "$FIX"/posted-*reviews.json >/dev/null'
new_fix refused-other
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
GH_REFUSE_RC=1 GH_REFUSE_MSG="HTTP 502 Bad Gateway" publish auto
check "REQUEST_CHANGES refused for another reason: still a comment saying changes are needed, without claiming the own-PR rule" 'posted_body | grep -q "verdict is that changes are needed" && ! posted_body | grep -q "does not let the factory"'
new_fix no-remark-verdict
echo '{"verdict": "request_changes", "findings": []}' > "$w/out/review.json"
publish auto
check "auto, verdict request_changes with no remark at all: the review says there is nothing to fix inline, auto-merge stays off" 'posted_body | grep -q "listed no remark to fix" && posted_body | grep -q "Auto-merge:\*\* off" && ! grep -q -- "--auto --merge" "$FIX/calls.log"'
new_fix no-remark-comment-mode
echo '{"verdict": "request_changes", "findings": []}' > "$w/out/review.json"
publish comment
check "comment mode, verdict request_changes with no remark: posted as a comment saying there is nothing to fix inline, not an empty REQUEST_CHANGES" '[ "$(jq -r .event "$FIX"/posted-*reviews.json | tail -n 1)" = COMMENT ] && posted_body | grep -q "listed no remark to fix"'
new_fix own-pr-manual
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
GH_REFUSE_RC=1 GH_FAIL_PATH=pulls/7/reviews publish comment
check "manual review, every review form refused: the report is still posted as a comment (no set -e abort)" 'ls "$FIX"/posted-*issues_7_comments.json >/dev/null 2>&1'
new_fix minor-verdict-rc
echo '{"verdict": "request_changes", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "name"}]}' > "$w/out/review.json"
publish auto
check "auto, request_changes verdict with no verified blocker/major: comment says changes are needed, no contradiction with the gate" 'posted_body | grep -q "verdict is that changes are needed" && ! posted_body | grep -q "A person decides" && posted_body | grep -q "Auto-merge"'
echo '{"verdict": "approve", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 2, "quote": "s = 0", "body": "name"}]}' > "$w/out/review.json"

new_fix optout
sed -i 's|^AUTO_MERGE_REPOS=.*|AUTO_MERGE_REPOS="Majowka/gitops"|' "$AGENT_CONFIG_DIR/review.env"
publish auto
check "auto, no blocker, repo not in AUTO_MERGE_REPOS: no auto-merge enabled, a person merges" '! grep -q -- "--auto --merge" "$FIX/calls.log" && grep -q "pr merge 7 --repo Majowka/demo --disable-auto" "$FIX/calls.log" && posted_body | grep -q "not enabled for this repository"'
sed -i 's|^AUTO_MERGE_REPOS=.*|AUTO_MERGE_REPOS="Majowka/gitops Majowka/demo"|' "$AGENT_CONFIG_DIR/review.env"

new_fix sameengine
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
IMPL_ENGINE=claude publish auto
check "auto, reviewed on the engine that wrote the code: no auto-merge, a person decides" '! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "same engine that wrote the code"'

new_fix human
echo '{"user": {"type": "User", "login": "kamcio2603"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish auto
check "auto, PR of a person, no blocker: no auto-merge enabled and none disabled, review says advice only" '! grep -q "pr merge" "$FIX/calls.log" && posted_body | grep -q "not opened by the factory"'
new_fix human-blocker
echo '{"user": {"type": "User", "login": "kamcio2603"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish auto
check "auto, PR of a person, blocker: review requests changes, no fix round, no auto-merge change" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = REQUEST_CHANGES ] && [ ! -f "$FIX/event-factory_review_fix.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"

new_fix moved
jq '.headRefOid = "ffff"' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
publish auto
check "auto, head moved after the review: no auto-merge" '! grep -q -- "--auto" "$FIX/calls.log"'

new_fix blocker
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish auto
check "auto, blocker: review requests changes" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = REQUEST_CHANGES ]'
check "auto, blocker: auto-merge disabled" 'grep -q "pr merge 7 --repo Majowka/demo --disable-auto" "$FIX/calls.log" && ! grep -q -- "--auto --merge" "$FIX/calls.log"'
check "auto, blocker: fix round event sent, signed" '[ "$(jq -r .review.id "$FIX/event-factory_review_fix.json")" = 555 ] && [ "$(cat "$FIX/event-factory_review_fix.sig")" = "sha256=$(openssl dgst -sha256 -hmac test-secret < "$FIX/event-factory_review_fix.json" | sed "s/^.* //")" ]'
check "auto, blocker: fix round asks @ai fix with the review link" 'jq -r .comment_body "$FIX/event-factory_review_fix.json" | grep -q "^@ai fix the blocker remarks of the independent review https://github.com/Majowka/demo/pull/7#pullrequestreview-555 (automatic round 1 of 1)"'
check "auto, blocker: review carries the fix marker" 'posted_body | grep -q "factory:auto-review-fix"'

new_fix used-up
printf '[{"user": {"type": "Bot"}, "body": "<!-- factory:auto-review-fix --> old"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_reviews.json"
publish auto
check "auto, blocker after the fix round: hold, no new round" '[ ! -f "$FIX/event-factory_review_fix.json" ] && posted_body | grep -q "fix rounds (1) are used up"'

new_fix unverified
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s -= i.price", "body": "invented"}]}' > "$w/out/review.json"
publish auto
check "auto, blocker with a wrong quote cannot block: auto-merge on" 'grep -q -- "--auto --merge" "$FIX/calls.log" && [ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'

new_fix verified-major
echo '{"verdict": "request_changes", "findings": [{"severity": "major", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "missing test"}]}' > "$w/out/review.json"
publish auto
check "auto, verdict changes needed with a verified major: REQUEST_CHANGES, auto-merge off" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = REQUEST_CHANGES ] && ! grep -q -- "--auto --merge" "$FIX/calls.log"'
check "auto, verified major: the review says why auto-merge is off" 'jq -r .body "$FIX"/posted-*reviews.json | grep -q "changes are needed (1 verified major"'

new_fix unverified-major
echo '{"verdict": "request_changes", "findings": [{"severity": "major", "path": "src/orders.py", "line": 4, "quote": "s -= i.price", "body": "invented"}]}' > "$w/out/review.json"
publish auto
check "auto, verdict changes needed with an unverified major: stays COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'

new_fix invalid
echo 'not json' > "$w/out/review.json"
publish auto
check "auto, no valid review.json: hold" '! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "no valid list of remarks"'

# Remarks outside the changed lines become inline threads: nearest changed line, else the first changed line, with the real place in the text
new_fix reloc
echo '{"verdict": "comment", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 90, "quote": "x", "body": "far away\n```suggestion\nx\n```"}, {"severity": "minor", "path": "docs/other.md", "line": 7, "quote": "x", "body": "other file"}]}' > "$w/out/review.json"
publish comment
check "off-diff remark: nearest changed line of the same file, text names line 90" 'jq -e "[.comments[]? | select(.path == \"src/orders.py\" and .line == 5 and (.body | contains(\"applies to line 90\")))] | length == 1" "$FIX"/posted-*reviews.json >/dev/null'
check "relocated remark: a suggestion block becomes a plain code block (it would edit the wrong line)" '! jq -r ".comments[]?.body" "$FIX"/posted-*reviews.json | grep -q "suggestion"'
check "off-diff remark in a file the diff does not change: first changed line, text names the file" 'jq -e "[.comments[]? | select(.body | contains(\"docs/other.md:7\"))] | length == 1" "$FIX"/posted-*reviews.json >/dev/null'
# the open-thread dedup looks at the line the remark is about, not at the line it was moved to
new_fix reloc-thread
echo '[{"id":"PRRT_a","path":"src/orders.py","line":4,"outdated":false}]' > "$w/open-threads.md.threads.json"
echo '{"verdict": "comment", "findings": [{"severity": "minor", "path": "src/orders.py", "line": 90, "quote": "x", "body": "new remark far away"}]}' > "$w/out/review.json"
publish comment
check "off-diff remark near an open thread after relocation is still posted (relocated to line 5), not cited as a duplicate" 'jq -e "[.comments[]? | select(.line == 5 and (.body | contains(\"new remark far away\")))] | length == 1" "$FIX"/posted-*reviews.json >/dev/null'
rm -f "$w/open-threads.md.threads.json"
new_fix threads-unreadable
echo "the review threads could not be read" > "$w/open-threads.md.error"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish observe
check "unreadable threads: approve verdict is held as a comment (fail-closed)" 'grep -q "could not be read: posting as comment" "$FIX/out.log"'
rm -f "$w/open-threads.md.error"

new_fix manual
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "x"}]}' > "$w/out/review.json"
publish comment
check "@ai review: no auto-merge change, no fix round" '! grep -q "pr merge" "$FIX/calls.log" && [ ! -f "$FIX/event-factory_review_fix.json" ] && posted_body | grep -q "Requested by @"'

# --- review-publish.sh, mode observe (automatic review, trigger pr-auto-review): logs, writes nothing (REVIEW_AUTO_PUBLISH=0) ---
sed -i 's/^REVIEW_AUTO_PUBLISH=.*/REVIEW_AUTO_PUBLISH=0/' "$AGENT_CONFIG_DIR/review.env"
new_fix observe
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
printf '%s\n' 'REVIEW_APPROVE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
publish observe; rc=$?
sed -i '/^REVIEW_APPROVE_REPOS="Majowka\/demo"$/d' "$AGENT_CONFIG_DIR/review.env"
check "observe: the step succeeds and logs the verdict, the blockers and what it would post" '[ "$rc" = 0 ] && grep -q "^observe: Majowka/demo#7 .*verdict=request_changes blockers=1 .*would=REQUEST_CHANGES" "$FIX/out.log" && grep -q "observe: nothing posted" "$FIX/out.log"'
check "observe: no review, comment, merge change or fix round is written (not even where approving is on)" '! ls "$FIX"/posted-* >/dev/null 2>&1 && ! grep -q "pr merge\|pr comment\|-X POST\|-X PUT\|-X PATCH" "$FIX/calls.log" 2>/dev/null && [ ! -f "$FIX/event-factory_review_fix.json" ]'
new_fix observe-clean
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish observe
check "observe: a clean approve verdict is only logged, never posted" 'grep -q "verdict=approve blockers=0 .*would=COMMENT" "$FIX/out.log" && ! ls "$FIX"/posted-* >/dev/null 2>&1 && ! grep -q "pr merge" "$FIX/calls.log" 2>/dev/null'

# --- mode observe with REVIEW_AUTO_PUBLISH=1: posted as a review, auto-merge and fix rounds untouched ---
sed -i 's/^REVIEW_AUTO_PUBLISH=.*/REVIEW_AUTO_PUBLISH=1/' "$AGENT_CONFIG_DIR/review.env"
new_fix pub-blocker
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish observe
check "auto publish, blocker: REQUEST_CHANGES with the automatic-review header" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = REQUEST_CHANGES ] && posted_body | grep -q "Automatic review of this pull request" && ! posted_body | grep -q "Requested by"'
check "auto publish: auto-merge and fix round untouched" '! grep -q "pr merge" "$FIX/calls.log" && [ ! -f "$FIX/event-factory_review_fix.json" ]'
new_fix pub-clean
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
publish observe
check "auto publish, clean: COMMENT, never APPROVE where approving is off" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
sed -i 's/^REVIEW_AUTO_PUBLISH=.*/REVIEW_AUTO_PUBLISH=0/' "$AGENT_CONFIG_DIR/review.env"

# --- factory-protected.sh: .factory/ in a pull request ---
fp() { ( source "$AGENT_CONFIG_DIR/factory-protected.sh"; factory_protected_touched Majowka/demo 7 ) > "$FIX/fp.out" 2>&1; echo $?; }
new_fix fp-none
echo '[{"filename": "src/x.py"}, {"filename": "docs/factory.md"}, {"filename": "a/.factory/x"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "factory-protected: other paths -> 1" '[ "$(fp)" = 1 ]'
new_fix fp-hit
echo '[{"filename": "src/x.py"}, {"filename": ".factory/factory.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "factory-protected: .factory/factory.yaml -> 0 and the path" '[ "$(fp)" = 0 ] && [ "$(cat "$FIX/fp.out")" = .factory/factory.yaml ]'
new_fix fp-rename
echo '[{"filename": "old-config.yaml", "previous_filename": ".Factory/factory.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "factory-protected: renamed away from .factory (any case) -> 0" '[ "$(fp)" = 0 ]'
new_fix fp-error
check "factory-protected: unreadable file list -> 2" '[ "$(GH_FAIL_PATH=pulls/7/files fp)" = 2 ]'
new_fix fp-cut
jq -n '[range(3000) | {filename: "f\(.)"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "factory-protected: 3000 files (list may be cut) -> 2" '[ "$(fp)" = 2 ]'

amo() { ( source "$AGENT_CONFIG_DIR/factory-protected.sh"; factory_auto_merge_off Majowka/demo 7 ) >/dev/null 2>&1; echo $?; }
new_fix amo-off
echo '{"auto_merge": null}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
check "auto-merge off: disable requested and confirmed -> 0" '[ "$(amo)" = 0 ] && grep -q "pr merge 7 --repo Majowka/demo --disable-auto" "$FIX/calls.log"'
new_fix amo-on
echo '{"auto_merge": {"merge_method": "merge"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
check "auto-merge off: GitHub still shows it on -> 1" '[ "$(GH_MERGE_RC=1 amo)" = 1 ]'
new_fix amo-unknown
echo '{"auto_merge": null}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
check "auto-merge off: state unreadable -> 1" '[ "$(GH_FAIL_PATH=pulls/7 amo)" = 1 ]'

export REVIEW_GATE_OUT="$tmp/gate"; mkdir -p "$REVIEW_GATE_OUT"
new_fix fp-publish
echo '[{"filename": ".factory/verify.sh"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
rm -f "$REVIEW_GATE_OUT/needs-human"
publish auto
check "auto, .factory/ changed, no blocker: hold, auto-merge off" '! grep -q -- "--auto --merge" "$FIX/calls.log" && grep -q "pr merge 7 --repo Majowka/demo --disable-auto" "$FIX/calls.log"'
check "auto, .factory/ changed: the review says why" 'posted_body | grep -q "changes the factory configuration"'
check "auto, .factory/ changed: needs-human reason" '[ "$(cat "$REVIEW_GATE_OUT/needs-human" 2>/dev/null)" = "konfiguracja fabryki" ]'
new_fix fp-publish-error
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
( export GH_FAIL_PATH=pulls/7/files; publish auto )
check "auto, file list unreadable: fail-closed, no auto-merge" '! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "factory configuration"'
new_fix fp-publish-comment
echo '[{"filename": ".factory/verify.sh"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
publish comment
check "@ai review on a .factory/ change: no merge calls (only mode auto acts)" '! grep -q "pr merge" "$FIX/calls.log"'

# --- review-publish.sh: head commit and engine come from the parameters ---
new_fix params
echo '{"verdict": "comment", "findings": []}' > "$w/out/review.json"
( export REVIEW_HEAD_SHA=not-a-sha; publish comment ); rc=$?
check "publish: an invalid REVIEW_HEAD_SHA stops the step before posting" '[ "$rc" != 0 ] && [ ! -f "$FIX"/posted-*reviews.json ] 2>/dev/null'
new_fix params2
OTHER=abcdefabcdefabcdefabcdefabcdefabcdefabcd
REVIEW_HEAD_SHA=$OTHER REVIEW_ENGINE_LABEL=opencode publish comment
check "publish: head and engine of the parameters win over the workspace files" '[ "$(jq -r .commit_id "$FIX"/posted-*reviews.json)" = "$OTHER" ] && posted_body | grep -q "reviewed by opencode"'

# approve (only where review.env allows it): the head is asked again right before posting
export APPROVE_GATE="$repo_root/agents/approve-gate/approve_gate.py"
RUN_OK='{"check_runs": [{"name": "tests", "status": "completed", "conclusion": "success", "started_at": "1", "app": {"id": 15368, "slug": "github-actions"}}]}'
new_fix approve
printf '%s\n' 'REVIEW_APPROVE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "$RUN_OK" > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_check-runs.json"
echo '{"state": "success", "statuses": []}' > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_status.json"
publish comment
check "approve: repo in APPROVE but not in ADVICE (no class gate) -> class B, COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
new_fix approve-zero
printf '%s\n' 'REVIEW_APPROVE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo '{"check_runs": [{"name": "CodeRabbit", "status": "completed", "conclusion": "neutral", "started_at": "1", "app": {"id": 1, "slug": "coderabbitai"}}]}' > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_check-runs.json"
echo '{"state": "pending", "statuses": []}' > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_status.json"
publish comment
check "approve: only a neutral check (no CI) -> COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
check "approve: no approval -> the review says why" 'jq -r .body "$FIX"/posted-*reviews.json | grep -q "Why no approval:\*\* the repository is not set up"'
new_fix approve-no-advice
printf '%s\n' 'REVIEW_AUTOMERGE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "$RUN_OK" > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_check-runs.json"
echo '{"state": "success", "statuses": []}' > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_status.json"
publish comment
check "approve: repo in APPROVE/AUTOMERGE but not in ADVICE -> class B, COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
sed -i '/^REVIEW_AUTOMERGE_REPOS="Majowka\/demo"$/d' "$AGENT_CONFIG_DIR/review.env"
new_fix approve-moved
jq '.headRefOid = "ffff"' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
echo "$RUN_OK" > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_check-runs.json"
echo '{"state": "success", "statuses": []}' > "$FIX/GET_repos_Majowka_demo_commits_${HEAD_SHA}_status.json"
publish comment
check "approve: head moved before posting -> COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
sed -i '/^REVIEW_APPROVE_REPOS="Majowka\/demo"$/d' "$AGENT_CONFIG_DIR/review.env"

# --- approve-gate in review-publish.sh (REVIEW_ADVICE_REPOS) ---
export APPROVE_GATE="$repo_root/agents/approve-gate/approve_gate.py"
# a real clone: the gate asks git for the changed paths of the reviewed commit and compares them with the API list
git_q() { git -c user.name=t -c user.email=t@t -C "$w/repo" "$@" >/dev/null 2>&1; }
git_q init -q -b main; git_q add -A; git_q commit -qm base
BASE_SHA="$(git -C "$w/repo" rev-parse HEAD)"
advice_fix() { new_fix "$1"
  git_q checkout -q --detach "$BASE_SHA"
  for n in $(printf '%s' "$2" | jq -r '.[].filename'); do mkdir -p "$w/repo/$(dirname "$n")"; echo "change $1" >> "$w/repo/$n"; done
  git_q add -A; git_q commit -qm "pr $1"
  PR_HEAD="$(git -C "$w/repo" rev-parse HEAD)"; printf '%s' "$PR_HEAD" > "$w/head-sha"
  jq --arg h "$PR_HEAD" '.headRefOid = $h' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
  jq -n --arg b "$BASE_SHA" '{base: {sha: $b, ref: "main"}, user: {type: "Bot"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
  jq -n --arg b "$BASE_SHA" '{sha: $b}' > "$FIX/GET_repos_Majowka_demo_commits_main.json"  # tip of the base branch (allowlist is read there)
  echo '[]' > "$FIX/GET_repos_Majowka_demo_pulls_7_commits.json"  # no commit of the factory itself in the PR
  echo "$2" > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"; }
sed -i 's/^REVIEW_ADVICE_REPOS=.*/REVIEW_ADVICE_REPOS="Majowka\/demo"/' "$AGENT_CONFIG_DIR/review.env"
echo '{"verdict": "approve", "findings": [], "advice": {"opinion": "raczej tak", "reason": "small"}}' > "$w/out/review.json"

export REVIEW_GATE_OUT="$tmp/gate"; mkdir -p "$REVIEW_GATE_OUT"
advice_fix classb '[{"filename": "tekton/a.yaml", "status": "modified", "additions": 3, "deletions": 0}]'
rm -f "$REVIEW_GATE_OUT/needs-human"
publish auto
check "class B: the needs-human reason is protected paths" '[ "$(cat "$REVIEW_GATE_OUT/needs-human" 2>/dev/null)" = "ścieżki chronione" ]'
check "class B, auto: the gate holds the merge, no auto-merge" '! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "protected paths (class B)"'
check "class B: a separate advice comment with the marker is posted" 'jq -r .body "$FIX"/posted-*POST_repos_Majowka_demo_issues_7_comments.json | grep -q "<!-- factory:advice -->"'
check "class B: the advice comment says it is not an approval" 'jq -r .body "$FIX"/posted-*POST_repos_Majowka_demo_issues_7_comments.json | grep -q "To nie jest zgoda na merge"'
check "class B: the review itself is a comment, not an approval" '[ "$(jq -r .event "$FIX"/posted-*POST_repos_Majowka_demo_pulls_7_reviews.json)" = COMMENT ]'
check "class B: the review does not carry the advice" '! posted_body | grep -q "Opinia"'

advice_fix classc '[{"filename": "src/x.py", "status": "modified", "additions": 3, "deletions": 0}]'
publish auto
check "class C, auto, no blocker: auto-merge as before" 'grep -q -- "--auto --merge" "$FIX/calls.log" && ! ls "$FIX"/posted-*issues_7_comments.json >/dev/null 2>&1'

advice_fix gatefail '[{"filename": "src/x.py", "status": "modified", "additions": 3, "deletions": 0}]'
rm -f "$FIX/GET_repos_Majowka_demo_pulls_7.json" "$REVIEW_GATE_OUT/needs-human"
publish auto
check "gate cannot decide: class B, no auto-merge" '! grep -q -- "--auto --merge" "$FIX/calls.log" && grep -q "treating the pull request as class B" "$FIX/out.log"'
check "gate cannot decide: the review says so (not protected paths) and no advice comment is posted" 'posted_body | grep -q "could not decide the class" && ! posted_body | grep -q "protected paths" && ! ls "$FIX"/posted-*issues_7_comments.json >/dev/null 2>&1'
check "gate cannot decide: the needs-human reason is its own" '[ "$(cat "$REVIEW_GATE_OUT/needs-human" 2>/dev/null)" = "bramka nie zdecydowała" ]'

# class A with the gate: approve needs a successful check (neutral only / no check = comment)
printf '%s\n' 'REVIEW_APPROVE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
echo 'docs/archive/**' > "$FIX/../allow.txt"
cls_a() { advice_fix "$1" '[{"filename": "docs/archive/a.md", "status": "modified", "additions": 3, "deletions": 0}]'
  echo 'docs/archive/**' > "$FIX/GET_repos_Majowka_demo_contents_.github_factory-allowlist.json"
  echo '{"state": "success", "statuses": []}' > "$FIX/GET_repos_Majowka_demo_commits_${PR_HEAD}_status.json"
  echo "$2" > "$FIX/GET_repos_Majowka_demo_commits_${PR_HEAD}_check-runs.json"; }
cls_a classa-ok "$RUN_OK"; echo '{"verdict": "approve", "findings": [], "checked": ["docs/archive/a.md"], "advice": {"opinion": "raczej tak", "reason": "small"}}' > "$w/out/review.json"; publish comment
check "class A, a successful Actions check -> APPROVE" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = APPROVE ]'
# The review is faster than CI: a running check is waited for (stub gate: `checks` says "still running" N times, then asks the real gate)
cat > "$tmp/gate-wait.py" <<PYEOF
import os, subprocess, sys
real = "$repo_root/agents/approve-gate/approve_gate.py"
if len(sys.argv) > 1 and sys.argv[1] == "threads":
    sys.exit(int(os.environ.get("GATE_THREADS_RC", "0")))
if len(sys.argv) > 1 and sys.argv[1] == "checks":
    cnt = os.environ["GATE_COUNT_FILE"]
    n = int(open(cnt).read() or 0) + 1 if os.path.exists(cnt) else 1
    open(cnt, "w").write(str(n))
    mode = os.environ.get("GATE_STUB_MODE", "")
    if mode == "red":
        print("check tests is not green"); sys.exit(1)
    if mode == "running" or n <= int(os.environ.get("GATE_RUNNING_TIMES", "0")):
        print("check kustomize is still running"); sys.exit(1)
sys.exit(subprocess.call([sys.executable, real] + sys.argv[1:]))
PYEOF
wait_case() { # name, mode, running_times, wait, poll
  cls_a "$1" "$RUN_OK"; echo '{"verdict": "approve", "findings": [], "checked": ["docs/archive/a.md"], "advice": {"opinion": "raczej tak", "reason": "small"}}' > "$w/out/review.json"
  rm -f "$FIX/gate-count"
  APPROVE_GATE="$tmp/gate-wait.py" GATE_THREADS_RC="${6:-0}" GATE_COUNT_FILE="$FIX/gate-count" GATE_STUB_MODE="$2" GATE_RUNNING_TIMES="$3" REVIEW_CHECKS_WAIT="$4" REVIEW_CHECKS_POLL="$5" publish comment; }
wait_case wait-ok "" 2 10 1
check "wait: a check still running twice, then green -> APPROVE after 3 asks" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = APPROVE ] && [ "$(cat "$FIX/gate-count")" = 3 ]'
wait_case wait-threads "" 1 10 1 1
check "wait: green after a wait but threads were opened meanwhile -> COMMENT" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ] && grep -q "unresolved review threads (or a request for changes) opened while waiting" "$FIX/out.log"'
wait_case wait-nowait-threads "" 0 10 1 1
check "no wait needed: the thread check is not asked (APPROVE as before)" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = APPROVE ]'
wait_case wait-red red 0 10 1
check "wait: a finished red check ends the wait at once -> COMMENT after 1 ask" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ] && [ "$(cat "$FIX/gate-count")" = 1 ]'
wait_case wait-timeout running 0 2 1
check "wait: still running until the limit -> COMMENT after 2 to 4 asks (the limit is elapsed time)" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ] && [ "$(cat "$FIX/gate-count")" -ge 2 ] && [ "$(cat "$FIX/gate-count")" -le 4 ]'
wait_case wait-poll00 running 0 3 00
check "wait: REVIEW_CHECKS_POLL=00 falls back to the default (no busy loop) -> COMMENT after at most 4 asks" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ] && [ "$(cat "$FIX/gate-count")" -le 4 ]'
cls_a classa-zero '{"check_runs": []}'; publish comment
check "class A, no check at all -> COMMENT, reason logged" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ]'
# REVIEW_REQUIRED_CHECKS of review.env reaches the gate: the required context must be a GitHub Actions run (and the rules must
# require it: here the rules cannot be read, so even a good run is no approval)
printf '%s\n' 'REVIEW_REQUIRED_CHECKS="Majowka/demo:kustomize"' >> "$AGENT_CONFIG_DIR/review.env"
cls_a classa-req "$RUN_OK"; echo '{"verdict": "approve", "findings": [], "checked": ["docs/archive/a.md"], "advice": {"opinion": "raczej tak", "reason": "small"}}' > "$w/out/review.json"; publish comment
check "class A, required context missing (only another check succeeded) -> COMMENT, reason names it" '[ "$(jq -r .event "$FIX"/posted-*reviews.json)" = COMMENT ] && grep -q "required check(s) without a successful GitHub Actions run: kustomize" "$FIX/out.log"'
sed -i '/^REVIEW_REQUIRED_CHECKS=/d' "$AGENT_CONFIG_DIR/review.env"
sed -i '/^REVIEW_APPROVE_REPOS="Majowka\/demo"$/d' "$AGENT_CONFIG_DIR/review.env"

sed -i 's/^REVIEW_ADVICE_REPOS=.*/REVIEW_ADVICE_REPOS=""/' "$AGENT_CONFIG_DIR/review.env"
printf '%s' "$HEAD_SHA" > "$w/head-sha"

# --- review-gate.sh ---
export REVIEW_GATE_OUT="$tmp/gate"; mkdir -p "$REVIEW_GATE_OUT"
printf 'plan claude opus\nimplement opencode opencode-go/deepseek-v4.1-flash\nreview opencode x\n' > "$REVIEW_GATE_OUT/engines.txt"
new_fix gate
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: opencode implementation is reviewed by claude" '[ "$(jq -r .review_engine "$FIX/event-factory_review.json")" = claude ] && [ "$(jq -r .implement_engine "$FIX/event-factory_review.json")" = opencode ]'
check "gate: auto_merge_gate sends review_for empty" '[ "$(jq -r ".review_for" "$FIX/event-factory_review.json")" = "" ]'
check "gate: event names PR and head" '[ "$(jq -r ".pull_request | \"\(.number) \(.head_short)\"" "$FIX/event-factory_review.json")" = "7 0123456789ab" ]'
check "gate: auto-merge not enabled yet" '! grep -q "pr merge" "$FIX/calls.log"'
check "gate: issue summary says it waits for the review" 'grep -q "waits for an independent review" "$REVIEW_GATE_OUT/summary.md"'

# Partial change / remarks left: the independent review is requested all the same, auto-merge is never enabled by the gate
new_fix gate-only
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 review-only ) > "$FIX/out.log" 2>&1
check "gate review-only: the review event is sent, auto-merge is not enabled" '[ -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
check "gate review-only: summary says the review is requested and auto-merge stays off" 'grep -q "Independent review" "$REVIEW_GATE_OUT/summary.md" && grep -q "Auto-merge stays off" "$REVIEW_GATE_OUT/summary.md" && ! grep -q "waits for an independent review" "$REVIEW_GATE_OUT/summary.md"'
new_fix gate-only-off
sed -i 's/^AUTO_REVIEW=1/AUTO_REVIEW=0/' "$AGENT_CONFIG_DIR/review.env"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 review-only ) > "$FIX/out.log" 2>&1
check "gate review-only, AUTO_REVIEW=0: no review, and above all no direct auto-merge" '[ ! -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
sed -i 's/^AUTO_REVIEW=0/AUTO_REVIEW=1/' "$AGENT_CONFIG_DIR/review.env"
new_fix gate-only-draft
jq '.isDraft = true' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 review-only ) > "$FIX/out.log" 2>&1
check "gate review-only: draft -> no review event (as without the flag)" '[ ! -f "$FIX/event-factory_review.json" ]'

printf 'implement claude sonnet\n' > "$REVIEW_GATE_OUT/engines.txt"
new_fix gate-claude
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: claude implementation is reviewed by opencode" '[ "$(jq -r .review_engine "$FIX/event-factory_review.json")" = opencode ]'

# A draft: pr-review-agent would skip it, so no review is requested and the comment says what to do (no reviewer named)
new_fix gate-draft
jq '.isDraft = true' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: draft pull request -> no review event, no auto-merge" '[ ! -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
check "gate: draft pull request -> summary says so and does not claim a requested review" 'grep -q "while this pull request is a draft" "$REVIEW_GATE_OUT/summary.md" && ! grep -q "requested from\|waits for an independent review" "$REVIEW_GATE_OUT/summary.md"'
new_fix gate-draft-rereview
jq '.isDraft = true' "$FIX/prview.json" > "$FIX/p" && mv "$FIX/p" "$FIX/prview.json"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "0123456789abcdef0123456789abcdef01234567" ) > "$FIX/out.log" 2>&1
check "rereview: draft pull request -> no review event" '[ ! -f "$FIX/event-factory_review.json" ]'
# OpenCode with a used-up limit: the reviewer that is named is the fallback engine that really runs
printf 'implement claude sonnet\n' > "$REVIEW_GATE_OUT/engines.txt"
new_fix gate-quota
: > "$REVIEW_GATE_OUT/summary.md"
export TMPDIR="$tmp/tmpdir"; mkdir -p "$TMPDIR"; echo $(( $(date +%s) + 3600 )) > "$TMPDIR/llm-block-opencode"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: OpenCode usage limit used up -> the summary names claude as the reviewer" 'grep -q "by \*\*claude\*\*" "$REVIEW_GATE_OUT/summary.md"'
printf 'LLM_QUOTA_FALLBACK=none\n' > "$AGENT_CONFIG_DIR/routing.env"
new_fix gate-quota-none
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: usage limit used up and LLM_QUOTA_FALLBACK=none -> no fallback, reviewer stays opencode" 'grep -q "by \*\*opencode\*\*" "$REVIEW_GATE_OUT/summary.md"'
printf 'LLM_QUOTA_FALLBACK=claude\nLLM_QUOTA_FALLBACK_REVIEW=none\n' > "$AGENT_CONFIG_DIR/routing.env"
new_fix gate-quota-task-none
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: LLM_QUOTA_FALLBACK_REVIEW=none beats the global fallback" 'grep -q "by \*\*opencode\*\*" "$REVIEW_GATE_OUT/summary.md"'
rm -f "$AGENT_CONFIG_DIR/routing.env"
rm -f "$TMPDIR/llm-block-opencode"
printf 'implement claude sonnet\n' > "$REVIEW_GATE_OUT/engines.txt"
new_fix gate-noquota
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: no usage limit -> the summary names opencode" 'grep -q "by \*\*opencode\*\*" "$REVIEW_GATE_OUT/summary.md"'
printf 'plan claude opus\nimplement opencode opencode-go/deepseek-v4.1-flash\nreview opencode x\n' > "$REVIEW_GATE_OUT/engines.txt"

new_fix gate-off
sed -i 's/^AUTO_REVIEW=1/AUTO_REVIEW=0/' "$AGENT_CONFIG_DIR/review.env"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: AUTO_REVIEW=0 enables auto-merge right away" 'grep -q "pr merge https://github.com/Majowka/demo/pull/7 --auto --merge" "$FIX/calls.log" && [ ! -f "$FIX/event-factory_review.json" ]'
new_fix gate-off-automerge-repo
printf '%s\n' 'REVIEW_AUTOMERGE_REPOS="Majowka/demo"' >> "$AGENT_CONFIG_DIR/review.env"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate: AUTO_REVIEW=0 in a REVIEW_AUTOMERGE_REPOS repo: no auto-merge (no class gate)" '! grep -q "pr merge" "$FIX/calls.log" && grep -q "stays off" "$FIX/out.log"'
sed -i '/^REVIEW_AUTOMERGE_REPOS="Majowka\/demo"$/d' "$AGENT_CONFIG_DIR/review.env"
sed -i 's/^AUTO_REVIEW=0/AUTO_REVIEW=1/' "$AGENT_CONFIG_DIR/review.env"

# Not opted in (AUTO_MERGE_REPOS): no review request, no auto-merge, in both modes of AUTO_REVIEW
sed -i 's|^AUTO_MERGE_REPOS=.*|AUTO_MERGE_REPOS="Majowka/gitops"|' "$AGENT_CONFIG_DIR/review.env"
new_fix gate-optout
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, repo not in AUTO_MERGE_REPOS: independent review is still requested, no auto-merge" '[ -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
sed -i 's/^AUTO_REVIEW=1/AUTO_REVIEW=0/' "$AGENT_CONFIG_DIR/review.env"
new_fix gate-optout-nr
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, repo not in AUTO_MERGE_REPOS, AUTO_REVIEW=0: still no auto-merge" '! grep -q "pr merge" "$FIX/calls.log"'
sed -i 's/^AUTO_REVIEW=0/AUTO_REVIEW=1/' "$AGENT_CONFIG_DIR/review.env"
sed -i 's|^AUTO_MERGE_REPOS=.*|AUTO_MERGE_REPOS="Majowka/gitops Majowka/demo"|' "$AGENT_CONFIG_DIR/review.env"

new_fix gate-nosecret
( unset FACTORY_WEBHOOK_SECRET; source "$AGENT_CONFIG_DIR/review-gate.sh"; set -euo pipefail; auto_merge_gate https://github.com/Majowka/demo/pull/7; echo survived ) > "$FIX/out.log" 2>&1
check "gate: no secret: auto-merge off, step goes on" 'grep -q survived "$FIX/out.log" && ! grep -q "pr merge" "$FIX/calls.log" && tail -n 2 "$REVIEW_GATE_OUT/summary.md" | grep -q "Auto-merge is off"'

new_fix gate-factory
echo '[{"filename": ".factory/factory.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, .factory/ changed: no review request, no auto-merge" '[ ! -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'
check "gate, .factory/ changed: PR comment and issue summary say a person merges" 'grep -q "pr comment https://github.com/Majowka/demo/pull/7" "$FIX/calls.log" && grep -q "changes the factory configuration" "$REVIEW_GATE_OUT/summary.md"'
new_fix gate-factory-off
echo '[{"filename": ".factory/factory.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
sed -i 's/^AUTO_REVIEW=1/AUTO_REVIEW=0/' "$AGENT_CONFIG_DIR/review.env"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, AUTO_REVIEW=0 and .factory/ changed: still no auto-merge" '! grep -q "pr merge" "$FIX/calls.log"'
sed -i 's/^AUTO_REVIEW=0/AUTO_REVIEW=1/' "$AGENT_CONFIG_DIR/review.env"
new_fix gate-factory-error
( export GH_FAIL_PATH=pulls/7/files; source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, file list unreadable: fail-closed" '[ ! -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log"'

# --- rereview_after_push: pr-comment-agent pushed to an existing PR, the new head gets its own review ---
NEW_HEAD=fedcba9876543210fedcba9876543210fedcba98
printf 'implement claude sonnet\n' > "$REVIEW_GATE_OUT/engines.txt"; : > "$REVIEW_GATE_OUT/summary.md"
new_fix rereview
( source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD" ) > "$FIX/out.log" 2>&1
check "rereview: event for the pushed head, not the old one" '[ "$(jq -r ".pull_request | \"\(.number) \(.head_sha) \(.head_short)\"" "$FIX/event-factory_review.json")" = "7 $NEW_HEAD fedcba987654" ]'
check "rereview: reviewer is the other engine than the one that pushed" '[ "$(jq -r .review_engine "$FIX/event-factory_review.json")" = opencode ] && [ "$(jq -r .implement_engine "$FIX/event-factory_review.json")" = claude ]'
check "rereview: event is signed, auto-merge untouched, reply says so" '[ -s "$FIX/event-factory_review.sig" ] && ! grep -q "pr merge" "$FIX/calls.log" && grep -q "Independent review\*\* of the new head" "$REVIEW_GATE_OUT/summary.md"'

check "rereview: a plain push sends review_for empty (the field is always there for the trigger binding)" '[ "$(jq -r "has(\"review_for\") and .review_for == \"\"" "$FIX/event-factory_review.json")" = true ]'

new_fix rereview-person
( export REVIEW_FOR=person-fix; source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD" ) > "$FIX/out.log" 2>&1
check "rereview: a push from a person's @ai fix is marked person-fix" '[ "$(jq -r .review_for "$FIX/event-factory_review.json")" = person-fix ]'
new_fix rereview-junk
( export REVIEW_FOR=anything; source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD" ) > "$FIX/out.log" 2>&1
check "rereview: any other REVIEW_FOR is sent as empty" '[ "$(jq -r .review_for "$FIX/event-factory_review.json")" = "" ]'

new_fix rereview-nohead
( source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "" ) > "$FIX/out.log" 2>&1
check "rereview: no head given -> head read from the PR" '[ "$(jq -r .pull_request.head_sha "$FIX/event-factory_review.json")" = "$HEAD_SHA" ]'

new_fix rereview-off
sed -i 's/^AUTO_REVIEW=1/AUTO_REVIEW=0/' "$AGENT_CONFIG_DIR/review.env"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD" ) > "$FIX/out.log" 2>&1
check "rereview: AUTO_REVIEW=0 -> no event" '[ ! -f "$FIX/event-factory_review.json" ]'
sed -i 's/^AUTO_REVIEW=0/AUTO_REVIEW=1/' "$AGENT_CONFIG_DIR/review.env"

new_fix rereview-factory
echo '[{"filename": ".factory/factory.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD" ) > "$FIX/out.log" 2>&1
check "rereview: .factory/ changed -> no event (a person reviews)" '[ ! -f "$FIX/event-factory_review.json" ]'

new_fix rereview-nosecret
: > "$REVIEW_GATE_OUT/summary.md"
( unset FACTORY_WEBHOOK_SECRET; source "$AGENT_CONFIG_DIR/review-gate.sh"; set -euo pipefail; rereview_after_push https://github.com/Majowka/demo/pull/7 "$NEW_HEAD"; echo survived ) > "$FIX/out.log" 2>&1
check "rereview: no secret -> step goes on, reply asks for @ai review" 'grep -q survived "$FIX/out.log" && grep -q "No independent review of the new head" "$REVIEW_GATE_OUT/summary.md"'

# --- factory_hold: the repository's .factory/factory.yaml in mode enforce (PR C2) ---
export FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$tmp/bundle"
fbundle() { python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$1" <<'PY2'
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
meta = {"schema": 1, "repo": "Majowka/demo", "sha": "a" * 40, "status": "ok", "errors": [], "warnings": [], "config": json.loads(sys.argv[3])}
print("%s:%s:ok" % ("a" * 40, fc.write_bundle(sys.argv[2], meta, None, [])))
PY2
}
fh() { ( source "$AGENT_CONFIG_DIR/factory-protected.sh"; factory_hold Majowka/demo 7 ) > "$FIX/fh.out" 2>&1; echo $?; }
printf 'FACTORY_CONFIG_MODE=enforce\n' > "$AGENT_CONFIG_DIR/factory-config.env"
new_fix fh-protected
echo '[{"filename": "src/x.py"}, {"filename": "deploy/prod.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
export FACTORY_CONFIG="$(fbundle '{"protected_paths": ["deploy/"]}')"
check "factory_hold (enforce): a path under protected_paths -> 0 with the reason" '[ "$(fh)" = 0 ] && grep -q "protected path deploy/prod.yaml (protected_paths: deploy/)" "$FIX/fh.out"'
echo '[{"filename": "src/x.py"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "factory_hold (enforce): other paths -> 1" '[ "$(fh)" = 1 ]'
export FACTORY_CONFIG="$(fbundle '{"auto_merge": false}')"
check "factory_hold (enforce): auto_merge false -> 0" '[ "$(fh)" = 0 ] && grep -q "auto_merge: false" "$FIX/fh.out"'
echo x >> "$FACTORY_BUNDLE_DIR/config.json"
check "factory_hold (enforce): bundle changed during the run -> 0 (fail-closed)" '[ "$(fh)" = 0 ] && grep -q "changed during the run" "$FIX/fh.out"'
printf 'FACTORY_CONFIG_MODE=observe\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "factory_hold (observe): the bundle is not used -> 1" '[ "$(fh)" = 1 ]'
printf 'FACTORY_CONFIG_MODE=enforce\n' > "$AGENT_CONFIG_DIR/factory-config.env"
export FACTORY_CONFIG="$(fbundle '{"protected_paths": ["deploy/"]}')"
new_fix fh-publish
echo '[{"filename": "deploy/prod.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
rm -f "$REVIEW_GATE_OUT/needs-human"
publish auto
check "auto, repository protected path, no blocker: hold, no auto-merge" '! grep -q -- "--auto --merge" "$FIX/calls.log"'
check "auto, repository protected path: the review names the rule" 'posted_body | grep -q "keeps it off for this pull request (protected path deploy/prod.yaml"'
check "repository protected path: no approval" 'grep -q "No approval: protected path deploy/prod.yaml" "$FIX/out.log"'
check "auto, repository protected path: needs-human reason" '[ "$(cat "$REVIEW_GATE_OUT/needs-human" 2>/dev/null)" = "reguły repo (.factory/factory.yaml)" ]'
new_fix fh-gate
echo '[{"filename": "deploy/prod.yaml"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
: > "$REVIEW_GATE_OUT/summary.md"
( source "$AGENT_CONFIG_DIR/review-gate.sh"; auto_merge_gate https://github.com/Majowka/demo/pull/7 ) > "$FIX/out.log" 2>&1
check "gate, repository protected path: no review request, no auto-merge, summary names the rule" '[ ! -f "$FIX/event-factory_review.json" ] && ! grep -q "pr merge" "$FIX/calls.log" && grep -q "factory.yaml\`) keeps it off" "$REVIEW_GATE_OUT/summary.md"'
unset FACTORY_CONFIG FACTORY_CONFIG_PY FACTORY_BUNDLE_DIR
rm -f "$AGENT_CONFIG_DIR/factory-config.env"

# --- diff gate (D1, observe): factory_gate_reasons and factory_diff_gate; factory_hold stays as it is ---
export FACTORY_CONFIG_PY="$repo_root/agents/factory-config/factory_config.py" FACTORY_BUNDLE_DIR="$tmp/bundle-dg" APPROVE_GATE_PY="$repo_root/agents/approve-gate/approve_gate.py"
dgbundle() { python3 - "$repo_root/agents/factory-config" "$FACTORY_BUNDLE_DIR" "$1" <<'PY2'
import json, sys; sys.path.insert(0, sys.argv[1]); import factory_config as fc
meta = {"schema": 1, "repo": "Majowka/demo", "sha": "a" * 40, "status": "ok", "errors": [], "warnings": [], "config": json.loads(sys.argv[3])}
print("%s:%s:ok" % ("a" * 40, fc.write_bundle(sys.argv[2], meta, None, [])))
PY2
}
new_fix dg
printf 'FACTORY_CONFIG_MODE=observe\nDIFF_GATE=observe\nDIFF_GATE_REPOS="Majowka/demo"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
echo 'docs/archive/**' > "$FIX/GET_repos_Majowka_demo_contents_.github_factory-allowlist.json"
gr() { printf '%s\n' "$@" | ( source "$AGENT_CONFIG_DIR/factory-protected.sh"; factory_gate_reasons Majowka/demo master ) | tr '\n' ' '; }
unset FACTORY_CONFIG
check "gate reasons: ordinary paths -> none" '[ "$(gr src/a.py docs/readme.txt)" = "" ]'
check "gate reasons: no paths -> none" '[ "$(gr)" = "" ]'
check "gate reasons: .factory/ -> factory (and classB, it is in B_PREFIXES)" '[ "$(gr .factory/factory.yaml src/a.py)" = "factory classB " ]'
check "gate reasons: .FACTORY/ in any case -> factory" '[ "$(gr .Factory/x)" = "factory classB " ]'
check "gate reasons: class B path -> classB" '[ "$(gr src/a.py scripts/x.sh)" = "classB " ]'
check "gate reasons: tekton/ and agents/ -> classB" '[ "$(gr tekton/pipeline.yaml)" = "classB " ] && [ "$(gr agents/x.py)" = "classB " ]'
check "gate reasons: root *.md and CLAUDE.md -> classB (the same code as approve-gate)" '[ "$(gr README.md)" = "classB " ] && [ "$(gr src/CLAUDE.md)" = "classB " ]'
check "gate reasons: allowlist of the base branch, path on it -> none" '[ "$(gr docs/archive/a.md)" = "" ]'
check "gate reasons: a rename between B and allowlist counts both sides -> classB" '[ "$(gr docs/archive/new.md agents/old.py)" = "classB " ]'
check "gate reasons: repeated paths are one file" '[ "$(gr src/a.py src/a.py src/a.py)" = "" ]'
apy="$APPROVE_GATE_PY"; export APPROVE_GATE_PY="$tmp/missing.py"
check "gate reasons: approve_gate.py absent from the image -> no classB, no failure" '[ "$(gr scripts/x.sh)" = "" ]'
export APPROVE_GATE_PY="$apy"
files50="$(seq -f 'src/f%g.py' 1 50)"; files51="$(seq -f 'src/f%g.py' 1 51)"
check "gate reasons: 50 files (the default limit) -> none" '[ "$(gr $files50)" = "" ]'
check "gate reasons: 51 files -> count" '[ "$(gr $files51)" = "count " ]'
printf 'DIFF_GATE_MAX_FILES=3\n' >> "$AGENT_CONFIG_DIR/factory-config.env"
check "gate reasons: DIFF_GATE_MAX_FILES=3, 4 files -> count, 3 files -> none" '[ "$(gr a b c d)" = "count " ] && [ "$(gr a b c)" = "" ]'
check "gate reasons: several reasons keep a fixed order" '[ "$(gr .factory/x scripts/a b c)" = "factory classB count " ]'
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS="Majowka/demo"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
export FACTORY_CONFIG="$(dgbundle '{"protected_paths": ["docs/"]}')"
check "gate reasons: protected_paths of factory.yaml -> protected (also in mode observe)" '[ "$(gr docs/x.md)" = "protected " ]'
check "gate reasons: path outside protected_paths -> none" '[ "$(gr src/a.py)" = "" ]'
export FACTORY_CONFIG="$(dgbundle '{"auto_merge": false}')"
check "gate reasons: auto_merge false alone is not a path reason" '[ "$(gr src/a.py)" = "" ]'
echo x >> "$FACTORY_BUNDLE_DIR/config.json"
check "gate reasons: bundle changed -> no protected reason, no failure" '[ "$(gr docs/x.md)" = "" ]'
export FACTORY_CONFIG="$(dgbundle '{"protected_paths": ["docs/"]}')"

# factory_diff_gate on a real git repository: staged change, renames, target/, base branch vs head of the PR before the run
g="$tmp/dgrepo"; mkdir -p "$g"; export DIFF_GATE_OUT="$tmp/dgout"; mkdir -p "$DIFF_GATE_OUT"
gg() { git -C "$g" -c user.name=t -c user.email=t@t "$@"; }
gg init -q -b master; mkdir -p "$g/scripts" "$g/src"; echo a > "$g/scripts/old.sh"; echo a > "$g/src/a.py"; gg add -A; gg commit -qm base
dgate() { rm -f "$DIFF_GATE_OUT/diff-gate.json"; ( cd "$g" && source "$AGENT_CONFIG_DIR/factory-protected.sh" && factory_diff_gate Majowka/demo master "$@" ) > "$FIX/dg.log" 2>&1; echo $?; }
dgj() { jq -c . "$DIFF_GATE_OUT/diff-gate.json" 2>/dev/null; }
gg mv scripts/old.sh src/new.sh; mkdir -p "$g/src/target"; echo x > "$g/src/target/out.bin"; echo y > "$g/src/b.py"; gg add -A  # target/ staged on purpose: the gate leaves it out
check "diff gate: rename out of scripts/ counts both sides (classB); target/ is not counted" '[ "$(dgate master)" = 0 ] && [ "$(dgj)" = "{\"mode\":\"observe\",\"reasons\":[\"classB\"],\"files\":3}" ]'
check "diff gate: the log says would hold, reasons and files" 'grep -q "would hold: classB (3 files)" "$FIX/dg.log"'
check "diff gate: the staged change is untouched (target/ included, the gate only reads)" '[ "$(gg diff --cached --name-only --no-renames | wc -l)" = 4 ]'
check "diff gate: a ref that does not resolve falls back to HEAD" '[ "$(dgate nope)" = 0 ] && [ "$(dgj)" = "{\"mode\":\"observe\",\"reasons\":[\"classB\"],\"files\":3}" ]'
gg checkout -qb pr; gg commit -qm "pr: moves script"; pre="$(gg rev-parse HEAD)"; echo z > "$g/src/c.py"; gg add -A
check "diff gate, PR delta: against the head before the run the earlier B path is not counted -> none" '[ "$(dgate "$pre")" = 0 ] && [ "$(dgj)" = "{\"mode\":\"observe\",\"reasons\":[],\"files\":1}" ]'
check "diff gate, PR delta: no reasons says so" 'grep -q "no reason to hold (1 files)" "$FIX/dg.log"'
echo 'echo hi' > "$g/scripts/new.sh"; gg add -A
check "diff gate, PR delta: a new B path in the run -> classB" '[ "$(dgate "$pre")" = 0 ] && [ "$(dgj)" = "{\"mode\":\"observe\",\"reasons\":[\"classB\"],\"files\":2}" ]'
check "diff gate, base branch: everything since the base counts" '[ "$(dgate master)" = 0 ] && jq -e ".reasons == [\"classB\"] and .files == 5" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null'
mkdir -p "$g/.factory"; echo "version: 1" > "$g/.factory/factory.yaml"; gg add -A
check "diff gate: .factory/ -> factory and classB, only enums" '[ "$(dgate "$pre")" = 0 ] && jq -e ".reasons == [\"classB\",\"factory\"] or .reasons == [\"factory\",\"classB\"]" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null'
check "diff gate: the file has only mode, reasons and files" '[ "$(jq -c "keys" "$DIFF_GATE_OUT/diff-gate.json")" = "[\"files\",\"mode\",\"reasons\"]" ]'
printf 'DIFF_GATE=enforce\nDIFF_GATE_REPOS="*"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: enforce acts like observe and says it waits for D2" '[ "$(dgate "$pre")" = 0 ] && grep -q "enforce is not implemented yet (waits for D2)" "$FIX/dg.log" && [ "$(jq -r .mode "$DIFF_GATE_OUT/diff-gate.json")" = enforce ]'
printf 'DIFF_GATE=off\nDIFF_GATE_REPOS="*"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: off -> nothing written" '[ "$(dgate "$pre")" = 0 ] && [ ! -f "$DIFF_GATE_OUT/diff-gate.json" ]'
printf 'DIFF_GATE=bogus\nDIFF_GATE_REPOS="*"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: unknown mode -> off" '[ "$(dgate "$pre")" = 0 ] && [ ! -f "$DIFF_GATE_OUT/diff-gate.json" ]'
printf 'DIFF_GATE_REPOS="Majowka/demo"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: no DIFF_GATE line -> observe by default" '[ "$(dgate "$pre")" = 0 ] && [ "$(jq -r .mode "$DIFF_GATE_OUT/diff-gate.json")" = observe ]'
# gates of factory.yaml (observe): the ids go to diff-gate.json, the reason `gate` is added, nothing else changes
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS="Majowka/demo"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
export FACTORY_CONFIG="$(dgbundle '{"gates": [{"id": "dep-major", "when": {"dependency_major": true}}, {"id": "api", "when": {"paths": ["openapi/**"]}}]}')"
git -C "$g" reset -q; git -C "$g" checkout -q -- . 2>/dev/null; git -C "$g" clean -fdq
git -C "$g" show HEAD:src/a.py >/dev/null; pre2="$(gg rev-parse HEAD)"
printf '{\n  "dependencies": {\n    "react": "^18.2.0"\n  }\n}\n' > "$g/package.json"; gg add -A; gg commit -qm pkg; pre2="$(gg rev-parse HEAD)"
printf '{\n  "dependencies": {\n    "react": "^19.0.0"\n  }\n}\n' > "$g/package.json"; gg add -A
check "diff gate, gates: major bump in package.json -> reason gate and gates [dep-major]" '[ "$(dgate "$pre2")" = 0 ] && jq -e ".reasons == [\"gate\"] and .gates == [\"dep-major\"]" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null && grep -q "gates fired: dep-major" "$FIX/dg.log"'
printf '{\n  "dependencies": {\n    "react": "^18.3.0"\n  }\n}\n' > "$g/package.json"; gg add -A
check "diff gate, gates: minor bump -> no gates key at all" '[ "$(dgate "$pre2")" = 0 ] && jq -e "has(\"gates\") | not" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null'
mkdir -p "$g/openapi"; echo x > "$g/openapi/v1.yaml"; gg add -A
check "diff gate, gates: path gate fires" '[ "$(dgate "$pre2")" = 0 ] && jq -e ".gates == [\"api\"]" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null'
echo x >> "$FACTORY_BUNDLE_DIR/config.json"
check "diff gate, gates: bundle changed -> no gates, no failure" '[ "$(dgate "$pre2")" = 0 ] && jq -e "has(\"gates\") | not" "$DIFF_GATE_OUT/diff-gate.json" >/dev/null'
export FACTORY_CONFIG="$(dgbundle '{"protected_paths": ["docs/"]}')"
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS="Majowka/other, majowka/DEMO"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: DIFF_GATE_REPOS list, any case, comma separated" '[ "$(dgate "$pre")" = 0 ] && [ -f "$DIFF_GATE_OUT/diff-gate.json" ]'
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS="Majowka/other"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: repository not on the list -> nothing written" '[ "$(dgate "$pre")" = 0 ] && [ ! -f "$DIFF_GATE_OUT/diff-gate.json" ]'
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS=""\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: empty DIFF_GATE_REPOS -> nothing written" '[ "$(dgate "$pre")" = 0 ] && [ ! -f "$DIFF_GATE_OUT/diff-gate.json" ]'
printf 'DIFF_GATE=observe\nDIFF_GATE_REPOS="*"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
check "diff gate: not a git repository -> exit 0, nothing written" '( cd "$tmp" && source "$AGENT_CONFIG_DIR/factory-protected.sh" && factory_diff_gate Majowka/demo master ) >/dev/null 2>&1 && [ ! -f "$DIFF_GATE_OUT/diff-gate.json" ]'

# Golden: factory_hold and the protected check keep their codes and messages while the diff gate exists
printf 'FACTORY_CONFIG_MODE=enforce\nDIFF_GATE=observe\nDIFF_GATE_REPOS="*"\n' > "$AGENT_CONFIG_DIR/factory-config.env"
new_fix dg-golden
echo '[{"filename": "src/x.py"}, {"filename": ".factory/factory.yaml", "previous_filename": "src/y.py"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
export FACTORY_CONFIG="$(dgbundle '{"protected_paths": ["deploy/"]}')"
check "golden factory_hold: .factory/ -> 0, every line starts with 'factory configuration: '" '[ "$(fh)" = 0 ] && [ "$(cat "$FIX/fh.out")" = "factory configuration: .factory/factory.yaml" ]'
check "golden factory_hold: unreadable file list -> 0 with the fixed message" '[ "$(GH_FAIL_PATH=pulls/7/files fh)" = 0 ] && [ "$(cat "$FIX/fh.out")" = "factory configuration: file list of the pull request unreadable" ]'
echo '[{"filename": "scripts/x.sh"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"
check "golden factory_hold: a class B path alone is not a hold (approve-gate's business) -> 1" '[ "$(fh)" = 1 ]'
check "golden factory_hold: a path of protected_paths -> 0 with the reason (unchanged text)" '{ echo "[{\"filename\": \"deploy/p.yaml\"}]" > "$FIX/GET_repos_Majowka_demo_pulls_7_files.json"; [ "$(fh)" = 0 ] && grep -q "^protected path deploy/p.yaml (protected_paths: deploy/)$" "$FIX/fh.out"; }'
unset FACTORY_CONFIG FACTORY_CONFIG_PY FACTORY_BUNDLE_DIR APPROVE_GATE_PY DIFF_GATE_OUT
rm -f "$AGENT_CONFIG_DIR/factory-config.env"

# comment-agent filter: a human comment with the advice marker stays, the bot's own advice comment is dropped
flt='map(select((.user.type == "Bot" and ((.body // "") | contains("<!-- factory:advice -->"))) | not) | .user.login)'
got="$(echo '[{"user":{"type":"Bot","login":"bot"},"body":"x <!-- factory:advice -->"},{"user":{"type":"User","login":"human"},"body":"<!-- factory:advice --> hi"},{"user":{"type":"Bot","login":"b2"},"body":"plain"}]' | jq -c "$flt")"
check "comment filter: bot advice dropped, human and other bot comments kept" '[ "$got" = "[\"human\",\"b2\"]" ]'

# review_impl_engine: the engine of the last code-writing task, also in a pull request comment run (ci-fix, no implement)
eng() { printf '%s\n' "$@" > "$tmp/engines.txt"; ( source "$AGENT_CONFIG_DIR/review-gate.sh"; review_impl_engine "$tmp/engines.txt" ); }
check "impl engine: a comment run (ci-fix on claude) is not reported as opencode" '[ "$(eng "ci-fix claude" "review claude")" = claude ]'
check "impl engine: implement then fix: the last code-writing task counts" '[ "$(eng "implement opencode" "fix claude")" = claude ]'
check "impl engine: no code-writing task: the old default opencode" '[ "$(eng "plan claude")" = opencode ]'

# Review by the free model (last resort, REVIEW_ON_FREE): advice only, never an approval, never a request for changes, no auto-merge, no fix round,
# no needs-human: the paid review of the same commit is queued behind it (review_for after-free), once
new_fix free-clean; rm -f "$REVIEW_GATE_OUT/needs-human"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "opencode-free" > "$w/review-engine"
publish auto
check "free review, clean: a comment (no approval), auto-merge off, the review says a free model made it" '[ "$(jq -r .event "$FIX"/posted-*reviews.json | tail -n 1)" = COMMENT ] && ! grep -q -- "--auto --merge" "$FIX/calls.log" && posted_body | grep -q "Reviewed by a free model" && posted_body | grep -q "advice only"'
check "free review, clean: exactly one paid review of the same head is queued (review_for after-free), the comment says so" '[ "$(jq -r .review_for "$FIX/event-factory_review.json")" = after-free ] && [ "$(jq -r .pull_request.head_sha "$FIX/event-factory_review.json")" = "$HEAD_SHA" ] && [ "$(grep -c "^factory_review " "$FIX/events.log")" = 1 ] && [ "$(grep -c "^factory_review after-free$" "$FIX/events.log")" = 1 ] && posted_body | grep -q "queued and replaces this comment"'
check "free review, clean: no needs-human label for the task" '[ ! -e "$REVIEW_GATE_OUT/needs-human" ]'
new_fix free-blocker; rm -f "$REVIEW_GATE_OUT/needs-human"
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish auto
check "free review, blocker: still a comment (never REQUEST_CHANGES), no fix round, inline remarks kept, no needs-human" '[ "$(jq -r .event "$FIX"/posted-*reviews.json | tail -n 1)" = COMMENT ] && [ ! -f "$FIX/event-factory_review_fix.json" ] && jq -e ".comments | length > 0" "$FIX"/posted-*reviews.json >/dev/null && posted_body | grep -q "Reviewed by a free model" && [ ! -e "$REVIEW_GATE_OUT/needs-human" ]'
# the paid review after the engine is back: a normal review, no new follow-up, nothing marked needs-human, it replaces the free comment
# a free review next to an earlier paid verdict leaves it alone (no dismissal, no fold)
new_fix free-keeps-paid; rm -f "$REVIEW_GATE_OUT/needs-human"
printf '[{"id": 90, "state": "CHANGES_REQUESTED", "user": {"type": "Bot"}, "body": "<!-- factory:review -->\\npaid verdict"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_reviews.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"; echo "opencode-free" > "$w/review-engine"
publish auto
check "free review: an earlier paid review is neither dismissed nor folded" '! grep -q "dismissals" "$FIX/calls.log" && ! ls "$FIX"/posted-*PUT_* >/dev/null 2>&1'
new_fix free-then-paid; rm -f "$REVIEW_GATE_OUT/needs-human"
# an earlier free-model comment of the factory is there: the paid review folds it away (superseded text), it is the only one touched
printf '[{"id": 100, "state": "COMMENTED", "user": {"type": "Bot"}, "body": "<!-- factory:review -->\\n**Reviewed by a free model** advice only"}]' > "$FIX/GET_repos_Majowka_demo_pulls_7_reviews.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "claude sonnet" > "$w/review-engine"
publish auto
check "after the free review the engine is back: exactly one paid review, it queues no further review and sets no needs-human" '[ ! -e "$FIX/events.log" ] && [ ! -e "$REVIEW_GATE_OUT/needs-human" ] && grep -q "pr merge 7 --repo Majowka/demo --auto --merge" "$FIX/calls.log" && ! posted_body | grep -q "free model"'
check "after the free review the paid review replaces the free comment (PUT of the earlier review with the superseded text)" 'grep -q "Superseded review 100" "$FIX/out.log" && jq -r .body "$FIX"/posted-*PUT_repos_Majowka_demo_pulls_7_reviews_100.json | grep -q "Superseded by \[a newer automated review\]" && jq -r .body "$FIX"/posted-*PUT_repos_Majowka_demo_pulls_7_reviews_100.json | grep -q "free model"'
# the follow-up could not be queued: the task goes to a person after all
new_fix free-nofollow; rm -f "$REVIEW_GATE_OUT/needs-human"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "opencode-free" > "$w/review-engine"
FACTORY_EVENT_FAIL=1 publish auto
check "free review, the paid review could not be queued: needs-human names the free model, the comment says it" 'grep -q "recenzja modelem free" "$REVIEW_GATE_OUT/needs-human" && posted_body | grep -q "could not be queued"'
# closed or newer head: nothing queued, nothing marked
new_fix free-newhead; rm -f "$REVIEW_GATE_OUT/needs-human"
jq -n '{state: "OPEN", isDraft: false, headRefOid: "ffffffffffffffffffffffffffffffffffffffff", baseRefName: "master", title: "t"}' > "$FIX/prview.json"
publish auto
check "free review, the head moved on: no paid review queued behind it, no needs-human" '[ ! -e "$FIX/event-factory_review.json" ] && [ ! -e "$REVIEW_GATE_OUT/needs-human" ]'
echo "claude sonnet" > "$w/review-engine"
# the state of the pull request cannot be read (not the same as closed or moved): the task goes to a person, not a silent skip
new_fix free-unreadable; rm -f "$REVIEW_GATE_OUT/needs-human" "$FIX/prview.json"
echo '{"verdict": "approve", "findings": []}' > "$w/out/review.json"
echo "opencode-free" > "$w/review-engine"
publish auto
check "free review, pull request unreadable: no paid review queued, needs-human, the comment does not promise one" '[ ! -e "$FIX/events.log" ] && [ -s "$REVIEW_GATE_OUT/needs-human" ] && ! posted_body | grep -q "is queued"'
# one-pod review (no secret, an outbox): the request is left for send-event, nothing is sent from the review pod
new_fix free-outbox; rm -f "$REVIEW_GATE_OUT/needs-human"; ob="$tmp/outbox.json"; : > "$ob"
FACTORY_EVENT_OUTBOX="$ob" publish auto
check "free review, one-pod: after-free request left in the outbox (kind, head, engine), nothing sent, no needs-human" '[ ! -e "$FIX/events.log" ] && [ "$(jq -r "[.kind, .head, .impl] | join(\" \")" "$ob")" = "after-free $HEAD_SHA opencode" ] && [ ! -e "$REVIEW_GATE_OUT/needs-human" ]'
check "send-event: the outbox request becomes one factory_review after-free event for the run's own pull request" '( export REPO_FULL_NAME=Majowka/demo PR_NUMBER=7 FACTORY_WEBHOOK_SECRET=test-secret; . "$AGENT_CONFIG_DIR/factory-event.sh"; factory_send_after_free "$(cat "$ob")" ) >/dev/null 2>&1 && [ "$(cat "$FIX/events.log")" = "factory_review after-free" ] && [ "$(jq -r .pull_request.number "$FIX/event-factory_review.json")" = 7 ]'
check "send-event: a free implementation engine (opencode-free) is accepted, the review goes to a paid engine" 'rm -f "$FIX/events.log"; ( export REPO_FULL_NAME=Majowka/demo PR_NUMBER=7 FACTORY_WEBHOOK_SECRET=test-secret; . "$AGENT_CONFIG_DIR/factory-event.sh"; factory_send_after_free "{\"head\":\"$HEAD_SHA\",\"impl\":\"opencode-free\"}" ) >/dev/null 2>&1 && [ "$(jq -r .review_engine "$FIX/event-factory_review.json")" != opencode-free ]'
check "send-event: a head that is not a commit id is refused" '! ( export REPO_FULL_NAME=Majowka/demo PR_NUMBER=7 FACTORY_WEBHOOK_SECRET=test-secret; . "$AGENT_CONFIG_DIR/factory-event.sh"; factory_send_after_free "{\"head\":\"x\",\"impl\":\"opencode\"}" ) >/dev/null 2>&1'
# a person's pull request keeps its own note (their auto-merge setting is not touched), a failed classification never leaves a fix round
new_fix free-human; rm -f "$REVIEW_GATE_OUT/needs-human"
echo '{"user": {"type": "User", "login": "kamcio2603"}}' > "$FIX/GET_repos_Majowka_demo_pulls_7.json"
echo '{"verdict": "request_changes", "findings": [{"severity": "blocker", "path": "src/orders.py", "line": 4, "quote": "s += i.price", "body": "price can be None"}]}' > "$w/out/review.json"
publish auto
check "free review of a person's PR: their auto-merge is not touched (no pr merge), the person note stays, no fix round" '! grep -q "pr merge" "$FIX/calls.log" && [ ! -f "$FIX/event-factory_review_fix.json" ] && posted_body | grep -q "not opened by the factory"'
echo "claude sonnet" > "$w/review-engine"

# review of a pull request that closed while it ran: publish ends cleanly (exit 0), never as a failure
check "publish: closed pull request ends the publish step without failure" 'grep -q "Pull request is closed; the review is not published" "$repo_root/tekton/pipeline-pr-review-agent.yaml"'
check "publish: closed pull request also covers the last-resort comment" 'grep -q "closed ]; then" "$repo_root/agents/agent-config/review-publish.sh" || grep -q "= closed \]" "$repo_root/agents/agent-config/review-publish.sh"'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
