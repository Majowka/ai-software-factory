#!/usr/bin/env bash
# One review per commit (pr-review-agent, prepare step): a manual `@ai review` for a head that already has a PUBLISHED factory review (bot review with
# `<!-- factory:review -->` on that commit) does not start a new review; `@ai review again`, another head, an unpublished review, the modes auto and
# observe, and an API that does not answer all review as before. Runs the block between the markers with a stub gh. Needs bash, jq, grep.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
failed=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }
i=0
for f in tekton/pipeline-pr-review-agent.yaml tekton/components/stateless-review/pipeline.yaml; do
  i=$((i + 1))
  awk '/one-review-per-commit:begin/ { on = 1; next } /one-review-per-commit:end/ { on = 0 } on { sub(/^ */, ""); print }' "$root/$f" > "$w/block$i.sh"
  check "$f: block present" '[ -s "$w/block$i.sh" ]'
done
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; OTHER=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
reviews() { # <commit> <user type> <body> <state>
  printf '[{"user":{"type":"%s"},"commit_id":"%s","state":"%s","body":"%s","html_url":"https://github.com/o/r/pull/1#pullrequestreview-9"}]' "$2" "$1" "${4:-COMMENTED}" "$3"; }
run() { # <mode> <comment> <reviews json | FAIL> [block]: prints "skip:<reason>" or "run", and "comment" when the pointer comment was posted
  ( REVIEW_MODE="$1"; COMMENT_BODY="$2"; REPO_FULL_NAME=o/r; PR_NUMBER=1; export HEAD
    : > "$w/posted"
    gh() { if [ "$1" = api ] && [ "$2" = --paginate ]; then
             [ "$REVIEWS" = FAIL ] && return 1
             shift 2; local jqexpr=""; while [ $# -gt 0 ]; do [ "$1" = --jq ] && jqexpr="$2"; shift; done
             printf '%s' "$REVIEWS" | jq -r ".[] | ${jqexpr#.[] | }"
           elif [ "$1" = api ] && [ "$2" = -X ]; then [ "${POST:-ok}" = fail ] && return 1; echo posted > "$w/posted"; fi; }
    skip() { [ -s "$w/posted" ] && echo commented; echo "skip:$2"; exit 0; }
    REVIEWS="$3"; source "${4:-$w/block1.sh}"; echo run )
}
M="<!-- factory:review -->"
check "manual, published review on this head: pointer comment posted, then skip" '[ "$(run comment "@ai review" "$(reviews $HEAD Bot "$M text")")" = "$(printf "commented\nskip:review-already-published")" ]'
check "manual, ai review again: reviews" '[ "$(run comment "@ai review again" "$(reviews $HEAD Bot "$M text")")" = run ]'
check "manual, AI Review Again please (any case, trailing word): reviews" '[ "$(run comment "@AI Review Again please" "$(reviews $HEAD Bot "$M text")")" = run ]'
check "manual, a later line says review again: still suppressed (the comment must START with it)" '[ "$(run comment "$(printf "@ai review\n\nPrevious: @ai review again")" "$(reviews $HEAD Bot "$M text")")" = "$(printf "commented\nskip:review-already-published")" ]'
check "manual, a pointer comment that fails: the review runs, the request is not lost" '[ "$(POST=fail run comment "@ai review" "$(reviews $HEAD Bot "$M text")")" = run ]'
check "manual, another head has the review: reviews" '[ "$(run comment "@ai review" "$(reviews $OTHER Bot "$M text")")" = run ]'
check "manual, a bot review without the factory marker (CodeRabbit): reviews" '[ "$(run comment "@ai review" "$(reviews $HEAD Bot "looks good")")" = run ]'
check "manual, a person review with the marker text: reviews" '[ "$(run comment "@ai review" "$(reviews $HEAD User "$M text")")" = run ]'
check "manual, only a pending review: reviews" '[ "$(run comment "@ai review" "$(reviews $HEAD Bot "$M text" PENDING)")" = run ]'
check "manual, no reviews at all: reviews" '[ "$(run comment "@ai review" "[]")" = run ]'
check "manual, API error: reviews (fail open)" '[ "$(run comment "@ai review" FAIL)" = run ]'
check "mode auto: not touched" '[ "$(run auto "" "$(reviews $HEAD Bot "$M text")")" = run ]'
check "mode observe: not touched" '[ "$(run observe "" "$(reviews $HEAD Bot "$M text")")" = run ]'
check "stateless copy: same" '[ "$(run comment "@ai review" "$(reviews $HEAD Bot "$M text")" "$w/block2.sh")" = "$(printf "commented\nskip:review-already-published")" ]'
[ "$failed" = 0 ] || { echo "FAILED"; exit 1; }
echo "all ok"
