#!/usr/bin/env bash
set -uo pipefail
repo="$1"; pr="$2"; out="$3"; max_bytes="${OPEN_WORK_MAX_BYTES:-60000}"
: > "$out"; rm -f "$out.error"
owner="${repo%%/*}"; name="${repo#*/}"
# -f (a string) for owner and name: -F would turn a numeric or `true`/`@file` name into another type or a file read
threads="$(gh api graphql -f owner="$owner" -f name="$name" -F number="$pr" -f query='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) { reviewThreads(first: 100) { pageInfo { hasNextPage } nodes {
    id isResolved isOutdated path line originalLine comments(first: 30) { nodes { author { login } body } } } } } } }' 2>/dev/null \
  | jq -ec '.data.repository.pullRequest.reviewThreads | if .pageInfo.hasNextPage then error("more than 100 review threads") else .nodes | map(select(.isResolved | not)) end')" || threads=""
if [ -z "$threads" ]; then threads="[]"; echo "the review threads could not be read (query failed or more than 100 threads)" > "$out.error"; fi
# Latest review of every reviewer that decides (a COMMENTED review does not change what the reviewer wants): only a
# CHANGES_REQUESTED one is open work; the newest of those counts
review="$(gh api --paginate "repos/${repo}/pulls/${pr}/reviews" 2>/dev/null | jq -s 'add // []
  | map(select(.state | IN("CHANGES_REQUESTED", "APPROVED", "DISMISSED")))
  | group_by(.user.login) | map(max_by(.submitted_at // ""))
  | map(select(.state == "CHANGES_REQUESTED" and ((.body // "") != "") and (($since == "") or ((.submitted_at // "") > $since)))) | sort_by(.submitted_at) | last // empty' --arg since "${OPEN_WORK_REVIEWS_SINCE:-}")" \
  || { review=""; echo "the reviews could not be read" >> "$out.error"; }
n="$(jq 'length' <<<"$threads" 2>/dev/null || echo 0)"
[ "$n" -gt 0 ] 2>/dev/null || n=0
# Thread ids for pr-thread-replies.sh (the agent answers by id; only these ids may be replied to or resolved)
jq -c 'map({id, path, line: (.line // .originalLine // 0), outdated: (.isOutdated // false)})' <<<"$threads" > "$out.threads.json" 2>/dev/null || echo '[]' > "$out.threads.json"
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
