#!/usr/bin/env bash
# pr-open-work.sh (agents/configmap-agent-config.yaml): the open review work that a bare `@ai fix` takes next to the failed CI
# checks: unresolved review threads (humans and bots) and the latest review that requests changes. gh is a stub with fixtures.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

cp "$repo_root/agents/agent-config/pr-open-work.sh" "$w/pr-open-work.sh"
mkdir -p "$w/bin"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *graphql*) cat "$FIX/threads.json" ;;
  *"/reviews"*) cat "$FIX/reviews.json" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$w/bin/gh"
export PATH="$w/bin:$PATH" FIX="$w/fix"; mkdir -p "$FIX"
run() { bash "$w/pr-open-work.sh" o/r 7 "$w/out.md" > "$w/stdout" 2> "$w/stderr"; }

# 1. 13 threads: 2 open (a human, the factory reviewer), 1 resolved; a CHANGES_REQUESTED review with a body
cat > "$FIX/threads.json" <<'J'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
 {"isResolved":false,"isOutdated":false,"path":"a/b.go","line":12,"originalLine":12,"comments":{"nodes":[{"author":{"login":"kamcio2603"},"body":"nil check missing"},{"author":{"login":"dev"},"body":"why?"}]}},
 {"isResolved":false,"isOutdated":true,"path":"c.py","line":null,"originalLine":40,"comments":{"nodes":[{"author":{"login":"klaudiuszai[bot]"},"body":"blocker: leaks the lock"}]}},
 {"isResolved":true,"isOutdated":false,"path":"done.go","line":1,"originalLine":1,"comments":{"nodes":[{"author":{"login":"x"},"body":"RESOLVED-THREAD"}]}}]}}}}}
J
cat > "$FIX/reviews.json" <<'J'
[{"user":{"login":"klaudiuszai[bot]"},"state":"CHANGES_REQUESTED","body":"Blocker: lock leak","submitted_at":"2026-12-06T10:00:00Z"},
 {"user":{"login":"human"},"state":"CHANGES_REQUESTED","body":"old request","submitted_at":"2026-12-05T10:00:00Z"},
 {"user":{"login":"human"},"state":"APPROVED","body":"","submitted_at":"2026-12-06T09:00:00Z"},
 {"user":{"login":"third"},"state":"COMMENTED","body":"just a remark","submitted_at":"2026-12-06T11:00:00Z"}]
J
run
grep -q 'a/b.go:12' "$w/out.md" && grep -q 'nil check missing' "$w/out.md" && grep -q 'dev: why?' "$w/out.md" && ok "an unresolved human thread with its replies" || bad "human thread: $(cat "$w/out.md")"
grep -q 'c.py:40 (outdated' "$w/out.md" && grep -q 'klaudiuszai\[bot\]: blocker: leaks the lock' "$w/out.md" && ok "the thread of the factory's own reviewer, outdated one marked, originalLine used" || bad "bot thread"
! grep -q 'RESOLVED-THREAD' "$w/out.md" && grep -q 'Unresolved review threads (2)' "$w/out.md" && ok "a resolved thread is left out" || bad "resolved thread"
grep -q 'requests changes: klaudiuszai\[bot\]' "$w/out.md" && grep -q 'Blocker: lock leak' "$w/out.md" && ok "the body of the latest review that requests changes" || bad "review body"
! grep -q 'old request' "$w/out.md" && ! grep -q 'just a remark' "$w/out.md" && ok "a request that the reviewer later approved, and a plain COMMENTED review, are not open work" || bad "stale reviews"

# 2. only the review body (no threads)
echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}' > "$FIX/threads.json"
run; grep -q 'Lock leak\|Blocker: lock leak' "$w/out.md" && ! grep -q 'Unresolved review threads' "$w/out.md" && ok "a requested-changes review alone is open work" || bad "review only"

# 3. nothing open: empty file (the pipeline then says "nothing to fix")
echo '[]' > "$FIX/reviews.json"
run; [ ! -s "$w/out.md" ] && ok "no threads and no request: empty report" || bad "empty: $(cat "$w/out.md")"

# 3b. a request older than OPEN_WORK_REVIEWS_SINCE (answered by a later commit) is not open work; a newer one still is
cat > "$FIX/reviews.json" <<'J'
[{"user":{"login":"klaudiuszai[bot]"},"state":"CHANGES_REQUESTED","body":"Blocker: lock leak","submitted_at":"2026-12-06T10:00:00Z"}]
J
OPEN_WORK_REVIEWS_SINCE="2026-12-06T12:00:00Z" run; [ ! -s "$w/out.md" ] && ok "a request older than the queued comment is not open work" || bad "since filter: $(cat "$w/out.md")"
OPEN_WORK_REVIEWS_SINCE="2026-12-06T09:00:00Z" run; grep -q 'lock leak' "$w/out.md" && ok "a request newer than the bound still counts" || bad "since newer"

# 4. API errors never fail the step and leave the report empty
printf 'not json' > "$FIX/threads.json"; printf 'not json' > "$FIX/reviews.json"
run && [ ! -s "$w/out.md" ] && grep -q 'threads could not be read' "$w/out.md.error" && grep -q 'reviews could not be read' "$w/out.md.error" \
  && ok "unreadable API answers: exit 0, empty report, the failure is written to <out>.error (the pipeline then says it could not read the state)" || bad "api error"
echo '[]' > "$FIX/reviews.json"; echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}' > "$FIX/threads.json"
run; [ ! -e "$w/out.md.error" ] && ok "a readable empty state leaves no error file" || bad "error file on a clean read"

# 5. the pipeline uses it only for a bare `@ai fix`
p="$repo_root/tekton/pipeline-pr-comment-agent.yaml"
grep -q 'if \[ "\$REQUEST" = "@ai fix" \]; then' "$p" && grep -q 'pr-open-work.sh' "$p" && grep -q 'no unresolved review threads' "$p" && grep -q 'open-work.md.error' "$p" && grep -q "### Needs the owner" "$p" && grep -q 'OPEN_WORK_REVIEWS_SINCE' "$p" && ok "pipeline: bare @ai fix reads the open work, \`@ai fix ci\` does not, 'nothing to fix' names all three sources" || bad "pipeline wiring"

# 6. thread ids for the replies, and the replies script (gh stub records calls)
cat > "$FIX/threads.json" <<'J'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
 {"id":"PRRT_a","isResolved":false,"isOutdated":false,"path":"a/b.go","line":12,"originalLine":12,"comments":{"nodes":[{"author":{"login":"dev"},"body":"nil check"}]}},
 {"id":"PRRT_b","isResolved":false,"isOutdated":false,"path":"c.py","line":3,"originalLine":3,"comments":{"nodes":[{"author":{"login":"dev"},"body":"rename"}]}}]}}}}}
J
echo '[]' > "$FIX/reviews.json"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *graphql*reviewThreads*) cat "$FIX/threads.json" ;;
  *"/reviews"*) cat "$FIX/reviews.json" ;;
  *graphql*) echo "$*" >> "$FIX/calls.log" ;;
  *) exit 1 ;;
esac
STUB
run; grep -q '\[thread PRRT_a\] a/b.go:12' "$w/out.md" && jq -e 'map(.id) == ["PRRT_a","PRRT_b"]' "$w/out.md.threads.json" >/dev/null && ok "report names thread ids; threads.json lists them" || bad "thread ids"
cp "$repo_root/agents/agent-config/pr-thread-replies.sh" "$w/pr-thread-replies.sh"
cat > "$FIX/replies.json" <<'J'
[{"thread":"PRRT_a","status":"fixed","reply":"added the nil check in b.go"},
 {"thread":"PRRT_b","status":"declined","reply":"naming follows the module"},
 {"thread":"PRRT_zzz","status":"fixed","reply":"not a thread of this PR"},
 {"thread":"PRRT_a","status":"weird","reply":"x"}]
J
: > "$FIX/calls.log"
bash "$w/pr-thread-replies.sh" o/r 7 "$w/out.md.threads.json" "$FIX/replies.json" 1 > "$w/stdout"
[ "$(grep -c addPullRequestReviewThreadReply "$FIX/calls.log")" = 2 ] && [ "$(grep -c resolveReviewThread "$FIX/calls.log")" = 1 ] && grep -q 'id=PRRT_a' "$FIX/calls.log" && ok "replies: 2 posted (unknown id and bad status skipped), only the fixed+pushed thread resolved" || bad "replies: $(cat "$FIX/calls.log")"
: > "$FIX/calls.log"
bash "$w/pr-thread-replies.sh" o/r 7 "$w/out.md.threads.json" "$FIX/replies.json" 0 > "$w/stdout"
[ "$(grep -c resolveReviewThread "$FIX/calls.log")" = 0 ] && ok "fixed without a push is not resolved" || bad "resolved without push"
grep -q 'agent-thread-replies.json' "$p" && grep -q 'pr-thread-replies.sh' "$p" && grep -q 'open-threads.md' "$repo_root/tekton/pipeline-pr-review-agent.yaml" && ok "pipelines wired: fix replies/resolves, review reads open threads" || bad "wiring 2"

# 7. the publish step reads the open threads itself (the workspace of the agent is not a trusted input)
grep -qF '"$W/open-threads.md"' "$repo_root/tekton/pipeline-pr-review-agent.yaml" && grep -qF 'pr-open-work.sh "$REPO_FULL_NAME" "$PR_NUMBER" "$W/open-threads.md"' "$repo_root/tekton/pipeline-pr-review-agent.yaml" && ok "publish step writes open-threads.md.threads.json before review-publish.sh" || bad "publish wiring"

# 8. relocated remarks keep their original location for the dedup; 101+ threads keep the first page but mark the read incomplete
echo '[]' > "$FIX/reviews.json"
cat > "$FIX/threads.json" <<'J'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":true},"nodes":[
 {"id":"T1","isResolved":false,"isOutdated":false,"path":"src/a.py","line":5,"originalLine":5,"comments":{"nodes":[{"author":{"login":"klaudiuszai"},"body":"**minor**: (applies to line 90, outside the changed lines) far away"}]}},
 {"id":"T2","isResolved":false,"isOutdated":false,"path":"src/a.py","line":5,"originalLine":5,"comments":{"nodes":[{"author":{"login":"klaudiuszai"},"body":"**minor**: (applies to `docs/o.md:7`, a file this diff does not change) other"}]}},
 {"id":"T3","isResolved":false,"isOutdated":false,"path":"src/a.py","line":2,"originalLine":2,"comments":{"nodes":[{"author":{"login":"x"},"body":"plain thread"}]}}
]}}}}}
J
rm -f "$w/out.md.error"; run
[ "$(jq -c '[.[]|[.id,.path,.line]]' "$w/out.md.threads.json")" = '[["T1","src/a.py",90],["T2","docs/o.md",7],["T3","src/a.py",2]]' ] && ok "relocated threads carry the original path and line, plain threads keep theirs" || bad "original location: $(cat "$w/out.md.threads.json")"
grep -q "more than 100 threads" "$w/out.md.error" && [ "$(jq length "$w/out.md.threads.json")" = 3 ] && ok "more than 100 threads: first page kept for the fixer, read marked incomplete" || bad "pagination marker"

# 9. `@ai fix <text>`: threads only (OPEN_WORK_THREADS_ONLY=1), the review body is not taken; wired in the pipeline with the scope rule
cat > "$FIX/threads.json" <<'J'
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
 {"id":"PRRT_a","isResolved":false,"isOutdated":false,"path":"a/b.go","line":12,"originalLine":12,"comments":{"nodes":[{"author":{"login":"dev"},"body":"nil check"}]}}]}}}}}
J
cat > "$FIX/reviews.json" <<'J'
[{"user":{"login":"klaudiuszai[bot]"},"state":"CHANGES_REQUESTED","body":"Blocker: lock leak","submitted_at":"2026-12-06T10:00:00Z"}]
J
run; grep -q 'Latest review that requests changes' "$w/out.md" && ok "bare fix: thread and review body" || bad "bare fix report"
OPEN_WORK_THREADS_ONLY=1 run; grep -q 'thread PRRT_a' "$w/out.md" && ! grep -q 'lock leak' "$w/out.md" && jq -e 'length == 1' "$w/out.md.threads.json" >/dev/null && ok "text fix: the thread, not the review body; threads.json for the replies" || bad "text fix report"
echo '[]' > "$FIX/threads.json"
OPEN_WORK_THREADS_ONLY=1 run; [ ! -s "$w/out.md" ] && ok "text fix with no threads: empty report (a review body alone is not work for it)" || bad "text fix empty"
grep -qF 'OPEN_WORK_THREADS_ONLY=1 bash /config/pr-open-work.sh' "$p" && grep -qF "The comment of \${COMMENT_AUTHOR} decides what you do and has priority over the threads" "$p" && grep -qF 'do not write a reply for them: they stay open' "$p" && ok "pipeline: text fix reads the threads; the person's text has priority and may narrow the scope" || bad "text fix wiring"

[ "$fail" = 0 ] && echo "all ok" || exit 1
