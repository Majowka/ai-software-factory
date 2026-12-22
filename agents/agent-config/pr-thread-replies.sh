#!/usr/bin/env bash
set -uo pipefail
repo="$1"; pr="$2"; threads="$3"; replies="$4"; pushed="${5:-0}"
[ -s "$threads" ] && [ -s "$replies" ] || exit 0
jq -e 'type == "array"' "$replies" >/dev/null 2>&1 || { echo "thread replies: not a JSON array, ignored"; exit 0; }
done_n=0; resolved_n=0
while IFS= read -r row; do
  [ "$done_n" -lt 40 ] || break
  id="$(jq -r '.thread // ""' <<<"$row")"; st="$(jq -r '.status // ""' <<<"$row")"
  body="$(jq -r '.reply // ""' <<<"$row" | head -c 1500 | sed 's/<!--/\&lt;!--/g')"   # no control marker in agent prose (scrub-markers.sh)
  jq -e --arg id "$id" 'any(.[]; .id == $id)' "$threads" >/dev/null 2>&1 || { echo "thread replies: unknown thread id, skipped"; continue; }
  case "$st" in fixed|already-fixed|outdated|declined|owner) ;; *) echo "thread replies: unknown status '${st}', skipped"; continue ;; esac
  [ -n "$body" ] || continue
  case "$st" in
    fixed) label="Fixed in this pull request" ;; already-fixed) label="Already fixed" ;; outdated) label="Outdated" ;;
    declined) label="Not changed" ;; owner) label="Needs a decision of the owner" ;;
  esac
  text="$(printf '<!-- factory:thread-reply -->\n**%s.** %s' "$label" "$body")"
  # -f (a string) for the id and the text: -F would read a body that starts with @ as a file
  gh api graphql -f id="$id" -f body="$text" -f query='mutation($id: ID!, $body: String!) {
    addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) { comment { id } } }' >/dev/null 2>&1 \
    || { echo "thread replies: the reply could not be posted"; continue; }
  done_n=$((done_n + 1))
  if { [ "$st" = fixed ] && [ "$pushed" = 1 ]; } || [ "$st" = already-fixed ] || [ "$st" = outdated ]; then
    gh api graphql -f id="$id" -f query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }' >/dev/null 2>&1 \
      && resolved_n=$((resolved_n + 1)) || echo "thread replies: the thread could not be resolved"
  fi
done < <(jq -c '.[]' "$replies" 2>/dev/null)
echo "Thread replies on #${pr}: ${done_n} posted, ${resolved_n} resolved"
