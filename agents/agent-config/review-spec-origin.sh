# issue_is_factory_authored: reads issue JSON ({author, body}) from stdin; returns 0 when the issue has a
# requirements-agent marker or was authored by the factory bot.
issue_is_factory_authored() {
  jq -e '
    ((.body // "") | test("<!-- requirements:[0-9]+:[a-z0-9-]+ -->"))
    or (.author.is_bot == true)
    or ((.author.login // "") | test("\\[bot\\]$") or . == "klaudiuszai")
  ' >/dev/null 2>&1
}
# issue_human_confirmed: reads issue JSON ({comments: [...]}) from stdin; returns 0 when a non-bot user with write
# access (OWNER, MEMBER, COLLABORATOR) confirmed execution/criteria.
issue_human_confirmed() {
  jq -e '
    any((.comments // [])[];
      (.author.is_bot != true)
      and (((.author.login // "") | test("\\[bot\\]$") or . == "klaudiuszai") | not)
      and ((.authorAssociation // "") | IN("OWNER", "MEMBER", "COLLABORATOR"))
      and ((.body // "") | test("^\\s*@ai\\s+(go(\\s+[0-9a-f]{7}|\\s*!|\\s+(ahead|on|now)\\s*[.!]?)?|approve|accept)(\\s|$)"; "i")))
  ' >/dev/null 2>&1
}
# review_linked_issues <pr json> <branch>: prints up to 3 linked issue numbers in the same repository.
review_linked_issues() {
  local pr_json="$1" branch="$2"
  { jq -r '.closingIssuesReferences[]?.number' <<<"$pr_json"
    jq -r '.body // ""' <<<"$pr_json" | grep -oiE '(^|[^A-Za-z0-9])(refs|ref|closes|close|fixes|fix|resolves|resolve)[[:space:]]+#[0-9]{1,7}\b' | grep -oE '[0-9]+$' || true
    printf '%s' "$branch" | sed -nE 's/^issue-([0-9]{1,7})(-.*)?$/\1/p'; } | tr -d '\r' | awk 'NF && !seen[$1]++' | head -n 3
}
# review_unconfirmed_factory_issues <repo> <issue_numbers...>: prints "#N" per factory-authored unconfirmed issue.
review_unconfirmed_factory_issues() {
  local repo="$1"; shift
  local n j
  for n in "$@"; do
    [ -n "$n" ] || continue
    j="$(gh issue view "$n" --repo "$repo" --json number,author,body,comments 2>/dev/null || true)"
    [ -n "$j" ] || continue
    if printf '%s' "$j" | issue_is_factory_authored && ! printf '%s' "$j" | issue_human_confirmed; then
      printf '#%s\n' "$n"
    fi
  done
}
