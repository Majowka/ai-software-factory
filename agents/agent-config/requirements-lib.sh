# sha256 of the requirements text: a different value means the issue was edited
req_hash() { printf '%s\n%s' "$1" "$2" | sha256sum | cut -d' ' -f1; }

# State of requirements issue $1 as {comment_id, state}. It lives in a comment of the bot, state is {} when there is none.
req_state() {
  local comment encoded
  comment="$(gh api --paginate "repos/${REPO_FULL_NAME}/issues/$1/comments" \
    --jq '.[] | select(.user.type == "Bot" and (.body | contains("<!-- requirements-state:"))) | {id, body}' | jq -s 'last // empty')"
  if [ -z "$comment" ]; then echo '{"comment_id":null,"state":{}}'; return; fi
  encoded="$(jq -r .body <<<"$comment" | sed -n 's|.*<!-- requirements-state:\([A-Za-z0-9+/=]*\) -->.*|\1|p' | head -n1)"
  jq -n --argjson id "$(jq .id <<<"$comment")" --argjson state "$(printf '%s' "$encoded" | base64 -d | gunzip)" '{comment_id: $id, state: $state}'
}

# Who may start the factory from a requirements issue (#76). The `requirements` label can be applied by an issue form
# without any permission, so the person who applied it (issue timeline, last `labeled` event) must have write. When
# the bot applied it (triage of a size L issue), the person is the actor in the bot's spec-meta comment (#70).
FACTORY_BOT_LOGIN="${FACTORY_BOT_LOGIN:-klaudiuszai[bot]}"
# req_actor N: the login that asked for requirements issue N ("" when unknown)
req_actor() {
  local who
  who="$(gh api --paginate "repos/${REPO_FULL_NAME}/issues/$1/events" \
    --jq '.[] | select(.event == "labeled" and .label.name == "requirements") | .actor.login' 2>/dev/null | tail -n 1)"
  if [ "$who" = "$FACTORY_BOT_LOGIN" ]; then
    who="$(gh api --paginate "repos/${REPO_FULL_NAME}/issues/$1/comments" --jq '.[] | {login: .user.login, body}' 2>/dev/null \
      | jq -rs --arg bot "$FACTORY_BOT_LOGIN" '[.[] | select(.login == $bot) | .body
          | capture("<!-- ai-factory:spec-meta (?<m>[^\n]*) -->")? | .m | fromjson? | .actor // empty] | last // ""')"
  fi
  printf '%s' "$who"
}
# actor_can_write LOGIN: 0 when LOGIN has write, maintain or admin on REPO_FULL_NAME (a bot never counts)
actor_can_write() {
  [[ "$1" =~ ^[A-Za-z0-9-]{1,39}$ ]] || return 1
  case "$(gh api "repos/${REPO_FULL_NAME}/collaborators/$1/permission" --jq .permission 2>/dev/null)" in
    admin|maintain|write) return 0 ;;
  esac
  return 1
}
# req_actor_marker LOGIN FROM: the hidden line in every req-N issue the bot creates: who asked, in the spec-meta format
req_actor_marker() { printf '<!-- ai-factory:actor %s -->' "$(jq -cn --arg a "$1" --arg f "$2" '{actor: $a, from: $f}')"; }
# issue_actor ISSUE_JSON ({user: {login}, body}): the actor of a req-N issue; only an issue the bot wrote counts (a marker
# in anyone else's issue is ignored)
issue_actor() {
  jq -r --arg bot "$FACTORY_BOT_LOGIN" 'if .user.login == $bot then
      [(.body // "") | capture("<!-- ai-factory:actor (?<m>[^\n]*) -->"; "g") | .m | fromjson? | .actor // empty] | first // ""
    else "" end' <<<"$1"
}

# Tasks already created for requirements issue $1 (label req-<n>, marker in the body): [{id, number, title, state}], state is OPEN or CLOSED
req_children() {
  gh issue list --repo "$REPO_FULL_NAME" --label "req-$1" --state all --limit 200 --json number,title,state,body \
    | jq --arg n "$1" '[.[] | (.body | capture("<!-- requirements:" + $n + ":(?<id>[a-z0-9-]+) -->")?) as $m | select($m) | {id: $m.id, number, title, state}]'
}

# Open pull requests of the tasks of requirements issue $1 (children JSON in $2): a task issue can be closed before its pull
# request is merged, so a requirements issue is not finished while one is open. A pull request belongs to a task when its
# branch is issue-<task nr>-... or its body names #<task nr> (Closes, Refs). Prints the pull request numbers, one per line; returns 1 when GitHub cannot be asked (callers treat that as open).
req_open_prs() {
  local nums prlist
  nums="$(jq -c '[.[].number]' <<<"$2")"
  [ "$nums" != "[]" ] || return 0
  prlist="$(gh pr list --repo "$REPO_FULL_NAME" --state open --limit 200 --json number,headRefName,body)" || return 1
  jq -r --argjson nums "$nums" '.[] | . as $p | select($nums | any(. as $t
        | ($p.headRefName | startswith("issue-" + ($t | tostring) + "-"))
          or (($p.body // "") | test("(^|[^0-9A-Za-z/])#" + ($t | tostring) + "([^0-9]|$)"))))
      | .number' <<<"$prlist"
}
