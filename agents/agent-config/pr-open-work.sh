#!/usr/bin/env bash
set -uo pipefail
repo="$1"; pr="$2"; out="$3"; max_bytes="${OPEN_WORK_MAX_BYTES:-60000}"
: > "$out"; rm -f "$out.error"
owner="${repo%%/*}"; name="${repo#*/}"
# -f (a string) for owner and name: -F would turn a numeric or `true`/`@file` name into another type or a file read
resp="$(gh api graphql -f owner="$owner" -f name="$name" -F number="$pr" -f query='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) { reviewThreads(first: 100) { pageInfo { hasNextPage } nodes {
    id isResolved isOutdated path line originalLine comments(first: 30) { nodes { author { login } body } } } } } } }' 2>/dev/null)" || resp=""
threads="$(jq -ec '.data.repository.pullRequest.reviewThreads.nodes | map(select(.isResolved | not))' <<<"$resp" 2>/dev/null)" || threads=""
if [ -z "$threads" ]; then threads="[]"; echo "the review threads could not be read (query failed)" > "$out.error"
# More than 100 threads: the first page stays as work for the fixer, but the read is incomplete, so an approval is held
elif [ "$(jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage' <<<"$resp" 2>/dev/null)" = true ]; then
  echo "the review threads could not be read (more than 100 threads, first page only)" > "$out.error"; fi
# Latest review of every reviewer that decides (a COMMENTED review does not change what the reviewer wants): only a
# CHANGES_REQUESTED one is open work; the newest of those counts
review="$(gh api --paginate "repos/${repo}/pulls/${pr}/reviews" 2>/dev/null | jq -s 'add // []
  | map(select(.state | IN("CHANGES_REQUESTED", "APPROVED", "DISMISSED")))
  | group_by(.user.login) | map(max_by(.submitted_at // ""))
  | map(select(.state == "CHANGES_REQUESTED" and ((.body // "") != "") and (($since == "") or ((.submitted_at // "") > $since)))) | sort_by(.submitted_at) | last // empty' --arg since "${OPEN_WORK_REVIEWS_SINCE:-}")" \
  || { review=""; echo "the reviews could not be read" >> "$out.error"; }
# OPEN_WORK_THREADS_ONLY=1 (`@ai fix <text>`): only the threads; the review body is not taken, the person's text decides the rest
[ "${OPEN_WORK_THREADS_ONLY:-}" != 1 ] || review=""
n="$(jq 'length' <<<"$threads" 2>/dev/null || echo 0)"
[ "$n" -gt 0 ] 2>/dev/null || n=0
# Thread ids for pr-thread-replies.sh (the agent answers by id; only these ids may be replied to or resolved)
jq -c 'map((.comments.nodes[0].body // "") as $b | {id, outdated: (.isOutdated // false),
    path: (if ($b | test("^\\*\\*[a-z]+\\*\\*: \\(applies to `[^`]+:[0-9]+`")) then ($b | capture("applies to `(?<p>[^`]+):[0-9]+`").p) else .path end),
    line: (if ($b | test("^\\*\\*[a-z]+\\*\\*: \\(applies to `[^`]+:[0-9]+`")) then ($b | capture("applies to `[^`]+:(?<n>[0-9]+)`").n | tonumber)
           elif ($b | test("^\\*\\*[a-z]+\\*\\*: \\(applies to line [0-9]+,")) then ($b | capture("applies to line (?<n>[0-9]+),").n | tonumber)
           else (.line // .originalLine // 0) end)})' <<<"$threads" > "$out.threads.json" 2>/dev/null || echo '[]' > "$out.threads.json"
[ "$n" -gt 0 ] || [ -n "$review" ] || exit 0
{
  if [ -n "$review" ]; then
    printf '### Latest review that requests changes: %s, %s\n\n' "$(jq -r .user.login <<<"$review")" "$(jq -r '.submitted_at // ""' <<<"$review")"
    jq -r '.body' <<<"$review" | head -c 8000
    printf '\n\n'
  fi
  if [ "$n" -gt 0 ]; then
    printf '### Unresolved review threads (%s)\n\n' "$n"
    jq -r '.[] | "#### [thread \(.id)] \(.path):\(.line // .originalLine // 0)\(if .isOutdated then " (outdated: the code moved, check whether it still applies)" else "" end)\n"
      + ([.comments.nodes[] | "- \(.author.login // "ghost"): \((.body // "") | .[0:3000])"] | join("\n")) + "\n"' <<<"$threads"
  fi
} | head -c "$max_bytes" > "$out"
echo "Open review work of #${pr}: ${n} unresolved thread(s), latest requesting review: $([ -n "$review" ] && echo yes || echo no)"
