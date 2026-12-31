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

# review_diff_missing <review.json> <receipts> [parts.json]: the parts of the diff that the review did not read, "001 003" (empty = all read).
# <receipts> is the list `NNN:xxxxxx ...` that review-diff-parts.py printed in prepare (a Tekton result held by the pipeline, a soft check: an agent that digs in /proc could
# read it; normally it sees only the receipt at the end of each part file). `read_parts` of review.json holds the receipt lines the agent copied; a part counts only with its exact receipt.
# Empty receipts (a run that predates parts) = nothing to check. review.json missing or invalid = every part is missing.
review_diff_missing() {
  local json="$1" receipts="$2" got r n missing=""
  [ -n "$receipts" ] || return 0
  got="$(jq -r '[.read_parts? | arrays | .[] | strings | scan("[0-9]{3}:[0-9a-f]{6}")] | join(" ")' "$json" 2>/dev/null)" || got=""
  for r in $receipts; do
    n="${r%%:*}"
    case " $got " in *" $r "*) ;; *) missing="${missing:+$missing }$n" ;; esac
  done
  printf '%s' "$missing"
}
# review_diff_note <missing> <parts.json> <SKIPPED.txt>: the "Not reviewed" section that the pipeline adds to a review that did not read everything
review_diff_note() {
  local missing="$1" parts="$2" skipped="${3:-}" n files
  printf '\n\n### Not reviewed\n\nThis review did **not** read the whole diff, so it is incomplete and gives no approval. Parts of the diff it did not read:\n\n'
  for n in $missing; do
    files="$(jq -r --arg n "$n" '[.[] | select(.part == $n) | .files[]] | join(", ")' "$parts" 2>/dev/null || true)"
    printf -- '- part %s: %s\n' "$n" "${files:-unknown files}"
  done
  if [ -n "$skipped" ] && [ -s "$skipped" ]; then
    printf '\nSkipped on purpose (generated or lock files, no read needed): %s\n' "$(cut -f1 "$skipped" | head -n 20 | paste -sd ', ' -)"
  fi
}
