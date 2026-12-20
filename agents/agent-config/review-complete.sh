#!/usr/bin/env bash
# review_read_none <review.json> <pr.diff>: exit 0 when the review is only the skeleton of the code-review skill: a valid review.json that
# declares none of the changed files of the diff as read (`checked`) and holds no remark (a remark cites code the agent opened).
# Such a review ("code inspection in progress", PR asf#743: 0 of 16 files) is not a review; the pipeline runs it again instead of posting it.
# The files come from the `diff --git` headers (a deletion has no +++ line, a pure rename no ---/+++ lines).
# Exit 1: the review read something, or review.json is missing or invalid (that case has its own handling in review-publish.sh).
review_read_none() {
  local json="$1" diff="$2" files
  jq -e . "$json" >/dev/null 2>&1 || return 1
  files="$(sed -n 's#^diff --git a/.* b/##p' "$diff" 2>/dev/null | sort -u)"
  [ -n "$files" ] || return 1
  jq -e --arg files "$files" '
    ($files | split("\n")) as $f
    | ((.findings // []) | length) == 0
      and ([(.checked // [])[] | strings | select(. as $c | ($f | index($c)) or ($f | index($c | sub("^(\\./|b/)"; ""))))] | length) == 0' "$json" >/dev/null 2>&1
}
