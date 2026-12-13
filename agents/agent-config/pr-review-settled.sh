#!/usr/bin/env bash
set -uo pipefail
repo="$1"; pr="$2"; head="$3"; who="$4"
state="$(gh api --paginate "repos/${repo}/pulls/${pr}/reviews" 2>/dev/null | jq -rs --arg who "$who" --arg head "$head" 'add // []
  | map(select(.user.login == $who and (.state | IN("CHANGES_REQUESTED", "APPROVED", "DISMISSED"))))
  | sort_by(.submitted_at // "") | last // empty
  | if .state == "APPROVED" and .commit_id == $head then "settled" else "open" end')" || exit 1
[ "$state" = "settled" ]
