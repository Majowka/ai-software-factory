#!/usr/bin/env bash
# review_read_none <review.json> <pr.diff>: exit 0 when the review is only the skeleton of the code-review skill: a valid review.json
# that declares none of the changed files of the diff as read (`checked`) and holds no remark (a remark cites code the agent opened).
# Such a review ("code inspection in progress", PR asf#743: 0 of 16 files) is not a review; the pipeline runs it again instead of posting it.
# The changed files are the `diff --git a/<p> b/<p>` headers (a deletion has no +++ line, a pure rename no ---/+++ lines); a checked path
# matches a header that ends with ` b/<path>`. A header with a quoted path (git quotes non-ASCII, quote and tab characters) cannot be
# compared this way: then nothing is claimed (exit 1), a real review is never dropped on a guess.
# Exit 1: the review read something, it cannot be judged, or review.json is missing or invalid (review-publish.sh handles that case).
review_read_none() {
  local json="$1" diff="$2" md="${3:-}" headers
  jq -e . "$json" >/dev/null 2>&1 || return 1
  # The placeholder text of the skeleton ("Code inspection in progress", asf#766) in review.md or in the summary/verdict of review.json
  # is an unfinished review, whatever else the file says; a remark still counts as read work.
  if { [ -n "$md" ] && grep -qiE 'inspection (is )?in progress' "$md" 2>/dev/null; } \
     || jq -e '[.summary?, .verdict?, .tests?] | map(strings) | any(test("inspection (is )?in progress"; "i"))' "$json" >/dev/null 2>&1; then
    jq -e '((.findings // []) | length) == 0' "$json" >/dev/null 2>&1 && return 0
  fi
  headers="$(grep '^diff --git ' "$diff" 2>/dev/null)" || return 1
  case "$headers" in *'"'*) return 1 ;; esac
  jq -e --arg headers "$headers" '
    ($headers | split("\n")) as $h
    | def isfile($c): $c != "" and ([$h[] | select(endswith(" b/" + $c))] | length) > 0;
      ((.findings // []) | length) == 0
      and ([(.checked // [])[] | strings | select(isfile(.) or isfile(sub("^(\\./|b/)"; "")))] | length) == 0' "$json" >/dev/null 2>&1
}
