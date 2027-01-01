#!/usr/bin/env bash
# Regression test for pr_meta in agents/configmap-agent-config.yaml: the title limit must count characters, not bytes,
# even when the calling step has no UTF-8 locale (LC_ALL=C).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

# Reproduce the agent image, where the step locale is not UTF-8. PR_META_TEST_LC_ALL can run the same test elsewhere.
export LC_ALL="${PR_META_TEST_LC_ALL:-C}"
export LANG="$LC_ALL"

config="agents/agent-config"
[ -f "$config/pr-meta.sh" ] || { echo "missing $config/pr-meta.sh" >&2; exit 1; }
pr_meta_script="$(cat "$config/pr-meta.sh")"
[ -n "$pr_meta_script" ] || { echo "empty $config/pr-meta.sh" >&2; exit 1; }

# pr_meta hardcodes /workspace/out/pr.txt, so use the real path and restore whatever was there.
out_dir=/workspace/out
mkdir -p "$out_dir"
backup=""
cleanup() {
  if [ -n "$backup" ]; then
    cp "$backup" "$out_dir/pr.txt"
    rm -f "$backup"
  else
    rm -f "$out_dir/pr.txt"
  fi
}
if [ -f "$out_dir/pr.txt" ]; then backup="$(mktemp)"; cp "$out_dir/pr.txt" "$backup"; fi
trap cleanup EXIT

# shellcheck disable=SC1090
source <(printf '%s\n' "$pr_meta_script")

fail() { echo "FAIL: $*" >&2; exit 1; }

# 80 characters of a Conventional Commits title with multi-byte Polish letters: >100 bytes, <=100 characters.
polish_title="feat(bridge): $(printf 'żółć%.0s' {1..16})ąę"
polish_chars="$(python3 -c 'import sys; print(len(sys.argv[1]))' "$polish_title")"
polish_bytes="$(LC_ALL=C; printf '%s' "$polish_title" | wc -c)"
[ "$polish_chars" -le 100 ] || fail "test fixture has $polish_chars characters (expected <=100)"
[ "$polish_bytes" -gt 100 ] || fail "test fixture has $polish_bytes bytes (expected >100)"

printf 'title: %s\nscope: partial\n' "$polish_title" > "$out_dir/pr.txt"
PR_TITLE=""
PR_KEYWORD=""
pr_meta "feat: fallback title"
[ "$PR_TITLE" = "$polish_title" ] || fail "Polish title of $polish_chars chars / $polish_bytes bytes was rejected (got: '$PR_TITLE')"
[ "$PR_KEYWORD" = "Refs" ] || fail "scope handling changed: expected Refs, got '$PR_KEYWORD'"

# A title over 100 characters is still rejected and the fallback title is used.
long_title="feat(bridge): $(printf 'a%.0s' {1..87})"
long_chars="$(python3 -c 'import sys; print(len(sys.argv[1]))' "$long_title")"
[ "$long_chars" -gt 100 ] || fail "test fixture has $long_chars characters (expected >100)"
printf 'title: %s\n' "$long_title" > "$out_dir/pr.txt"
PR_TITLE=""
PR_KEYWORD=""
pr_meta "feat: fallback title" 2>/dev/null
[ "$PR_TITLE" = "feat: fallback title" ] || fail "title of $long_chars chars was accepted (got: '$PR_TITLE')"
[ "$PR_KEYWORD" = "Resolves" ] || fail "scope handling changed: expected Resolves, got '$PR_KEYWORD'"

# A normal ASCII title within the limit still passes through unchanged.
ascii_title="fix(bridge): keep valid titles"
printf 'title: %s\n' "$ascii_title" > "$out_dir/pr.txt"
PR_TITLE=""
PR_KEYWORD=""
pr_meta "feat: fallback title"
[ "$PR_TITLE" = "$ascii_title" ] || fail "valid ASCII title was rejected (got: '$PR_TITLE')"

# pr_body marks a pull request that must not be auto-merged (partial change, or the verify step left remarks): the
# independent review still runs and reads the marker to keep auto-merge off
pr_body_script="$(cat "$config/pr-body.sh")"
[ -n "$pr_body_script" ] || fail "missing $config/pr-body.sh"
# shellcheck disable=SC1090
source <(printf '%s\n' "$pr_body_script")
marker='<!-- factory:no-auto-merge -->'
rm -f "$out_dir/no-auto-merge"
PR_KEYWORD=Resolves; body="$(pr_body 5 2>/dev/null)"
case "$body" in *"$marker"*) fail "marker on a normal pull request" ;; esac
PR_KEYWORD=Refs; body="$(pr_body 5 2>/dev/null)"
case "$body" in *"$marker"*) ;; *) fail "partial change (Refs): marker missing" ;; esac
PR_KEYWORD=Resolves; touch "$out_dir/no-auto-merge"; body="$(pr_body 5 2>/dev/null)"
rm -f "$out_dir/no-auto-merge"
case "$body" in *"$marker"*) ;; *) fail "no-auto-merge file: marker missing" ;; esac

case "$(PR_KEYWORD=Resolves; pr_body 5 2>/dev/null)" in "Resolves #5"*) ;; *) fail "full change: body must start with Resolves #N" ;; esac
case "$(PR_KEYWORD=Refs; pr_body 5 2>/dev/null)" in *"<!-- factory:partial -->"*) ;; *) fail "partial change: factory:partial marker missing" ;; esac
case "$(PR_KEYWORD=Resolves; pr_body 5 2>/dev/null)" in *"factory:partial"*) fail "full change must not carry factory:partial" ;; esac
PR_KEYWORD=Refs; PR_CRITERIA_GAP="2 3"; case "$(pr_body 5 2>/dev/null)" in *"criteria 2 3 are not met according to the self-review"*) ;; *) fail "gap note missing" ;; esac
PR_CRITERIA_GAP=""
# description gaps from the self-review are printed in the description, and are not a gap of the criteria
printf 'VERDICT: ok\n\nDescription gaps:\n- parent Refs #9944: the description must say Refs #9944\n' > "$out_dir/self-review.md"
PR_KEYWORD=Resolves; case "$(pr_body 5 2>/dev/null)" in *"Not covered in this description"*"parent Refs #9944"*) ;; *) fail "description gaps of the self-review missing in the body" ;; esac
[ -z "$(criteria_gap)" ] || fail "description gaps must not count as unmet criteria"
printf 'VERDICT: ok\n' > "$out_dir/self-review.md"
case "$(pr_body 5 2>/dev/null)" in *"Not covered in this description"*) fail "no gaps, no section" ;; esac

# criteria_gap / acceptance gate: the unchecked lines of the self-review's `Acceptance criteria:` list decide (verify, point 5)
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [x] 1. one: test x\n- [ ] 2. two: not done\n- [x] 3. three: ok\n- [ ] 4. four: missing\n\nNotes:\n- [ ] 9. a note, not a criterion\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "2 4" ] || fail "criteria_gap: expected '2 4', got '$(criteria_gap)'"
printf 'title: fix(x): y\n' > "$out_dir/pr.txt"; PR_KEYWORD=""
pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Refs" ] && [ "$PR_CRITERIA_GAP" = "2 4" ] || fail "gate: unmet criteria must give Refs (got $PR_KEYWORD / $PR_CRITERIA_GAP)"
CRITERIA_GATE=observe pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Resolves" ] || fail "gate observe must not change the keyword"
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [x] 1. a\n- [x] 2. b\n' > "$out_dir/self-review.md"
pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Resolves" ] && [ -z "$PR_CRITERIA_GAP" ] || fail "gate: all criteria met must give Resolves (got $PR_KEYWORD / $PR_CRITERIA_GAP)"
# no self-review, or one without the list: nothing to judge by, no gate (the agent's own summary numbers its tests, not the criteria)
printf 'VERDICT: ok\n\nNo remarks.\n' > "$out_dir/self-review.md"
[ -z "$(criteria_gap)" ] || fail "criteria_gap: a self-review without the list gives no gap"
printf 'VERDICT: ok\n\n**Acceptance criteria:**\n* [x] 1. a\n* [ ] 2. b\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "2" ] || fail "criteria_gap: bold heading and * bullets must work (got '$(criteria_gap)')"
printf 'VERDICT: ok\n\n### Acceptance criteria:\n- [ ] 1. a\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "1" ] || fail "criteria_gap: ### heading must work (got '$(criteria_gap)')"
printf 'VERDICT: ok\n\n**Acceptance Criteria**:\n- [ ] 3. c\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "3" ] || fail "criteria_gap: mixed-case heading with the colon outside the bold must work (got '$(criteria_gap)')"
# a point marked "not checkable in this run" under `Requested points:` keeps the keyword at Refs (a gap), the criteria list is unchanged
printf 'VERDICT: ok\n\nRequested points:\n- [x] a: f.py:3\n- [ ] radio check: not checkable in this run: hardware\n' > "$out_dir/self-review.md"
[ -n "$(criteria_gap)" ] || fail "criteria_gap: an unchecked requested point must be a gap"
printf 'VERDICT: ok\n\nRequested points:\n- [x] a: f.py:3\n' > "$out_dir/self-review.md"
[ -z "$(criteria_gap)" ] || fail "criteria_gap: met requested points give no gap"
plan_fixture="$(mktemp)"; export PLAN_FILE="$plan_fixture"
# a requested point that starts with a digit is not a criterion number: a plan's "Not testable" criterion 3 cannot hide it
printf '### Acceptance criteria\n3. x \xe2\x80\x94 Not testable: y\n' > "$plan_fixture"
printf 'VERDICT: ok\n\nRequested points:\n- [ ] 3 retries: missing\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "?" ] || fail "criteria_gap: an unchecked requested point starting with a digit must stay a gap (got '$(criteria_gap)')"
# a criterion that the plan marks "Not testable" is no gap (it cannot be checked by the factory); the others still are
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [x] 1. a\n- [ ] 2. b\n- [ ] 4. d\n' > "$out_dir/self-review.md"
printf '### Implementation plan\n- [ ] x\n\n### Acceptance criteria\n1. a \xe2\x80\x94 Test: t\n2. b \xe2\x80\x94 Test: t\n4. d \xe2\x80\x94 Not testable: measured after merge\n' > "$plan_fixture"
[ "$(criteria_gap)" = "2" ] || fail "criteria_gap: Not testable criterion 4 must be skipped (got '$(criteria_gap)')"
printf '### Acceptance criteria\n4. d \xe2\x80\x94 Not testable: x\n' > "$plan_fixture"
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [ ] 4. d\n' > "$out_dir/self-review.md"
[ -z "$(criteria_gap)" ] || fail "criteria_gap: only Not testable criteria unmet gives no gap (got '$(criteria_gap)')"
# the phrase quoted in a testable criterion (final annotation is Test:) does not skip it
printf '2. Docs explain "\xe2\x80\x94 Not testable: why" \xe2\x80\x94 Test: t\n' > "$plan_fixture"
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [ ] 2. docs\n' > "$out_dir/self-review.md"
[ "$(criteria_gap)" = "2" ] || fail "criteria_gap: a quoted Not testable must not skip a Test: criterion (got '$(criteria_gap)')"
# an em dash inside the reason of a Not testable criterion, and the plain - / -- separators
printf '4. d \xe2\x80\x94 Not testable: measured \xe2\x80\x94 after merge\n5. e -- Not testable: hw\n6. f - Not testable: hw\n' > "$plan_fixture"
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [ ] 4. d\n- [ ] 5. e\n- [ ] 6. f\n' > "$out_dir/self-review.md"
[ -z "$(criteria_gap)" ] || fail "criteria_gap: Not testable with an em dash in the reason or -/-- separator must be skipped (got '$(criteria_gap)')"
rm -f "$plan_fixture"; unset PLAN_FILE
rm -f "$out_dir/self-review.md"
[ -z "$(criteria_gap)" ] || fail "criteria_gap: no self-review gives no gap"
# multi-part task: an earlier partial pull request (timeline) + no confirmed criteria -> Refs; confirmed criteria -> Resolves; read failure -> unchanged
printf 'title: fix(x): y\n' > "$out_dir/pr.txt"
export ISSUE_NUMBER=7 REPO_FULL_NAME=o/r
gh() { echo 319; }
printf 'VERDICT: ok\n\nNo remarks.\n' > "$out_dir/self-review.md"
[ "$(criteria_met_count)" = "0" ] || fail "criteria_met_count: no list must be 0"
pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Refs" ] || fail "earlier partial PR and no confirmed criteria must give Refs (got $PR_KEYWORD)"
PARTIAL_PRIOR_GATE=observe pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Resolves" ] || fail "partial-prior gate observe must not change the keyword"
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [x] 1. a\n- [x] 2. b\n' > "$out_dir/self-review.md"
[ "$(criteria_met_count)" = "2" ] || fail "criteria_met_count: expected 2, got $(criteria_met_count)"
pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Resolves" ] || fail "earlier partial PR but all criteria met must give Resolves (got $PR_KEYWORD)"
gh() { :; }
printf 'VERDICT: ok\n\nNo remarks.\n' > "$out_dir/self-review.md"
pr_meta "feat: fb" 2>/dev/null >/dev/null
[ "$PR_KEYWORD" = "Resolves" ] || fail "no earlier partial PR: keyword must stay Resolves (got $PR_KEYWORD)"
# an unchecked criterion counts even when the plan marks it "Not testable" (the stricter gate wants every listed criterion confirmed)
printf 'VERDICT: ok\n\nAcceptance criteria:\n- [x] 1. code\n- [ ] 2. hardware\n' > "$out_dir/self-review.md"
plan_fixture="$(mktemp)"; export PLAN_FILE="$plan_fixture"
printf '### Acceptance criteria\n1. code \xe2\x80\x94 Test: t\n2. hardware \xe2\x80\x94 Not testable: real hardware\n' > "$plan_fixture"
[ -z "$(criteria_gap)" ] || fail "fixture: the ordinary gate must skip the Not testable criterion (got '$(criteria_gap)')"
[ "$(criteria_met_count)" = "0" ] || fail "criteria_met_count: an unchecked Not testable criterion must give 0"
rm -f "$plan_fixture" "$out_dir/self-review.md"; unset PLAN_FILE
gh() { return 1; }
[ "$(issue_partial_prs o/r 7)" = "0" ] || fail "issue_partial_prs: a failing API read must print exactly one 0"
unset -f gh; unset ISSUE_NUMBER REPO_FULL_NAME

echo "PASS: pr_meta counts characters, not bytes; pr_body marks no-auto-merge; Resolves vs Refs and criteria gate"

# pr_body_splice: a later fix replaces only the agent part of the factory's description (from "### What changed and why" to
# "### Verification (pipeline)"), again and again with the same result; a body of another shape is left alone (exit 1)
printf '### What changed and why\n- new\n\n### Testing\n- t\n\n### Known limitations\nNone.\n' > "$out_dir/new-desc.md"
old_body="$(printf 'Closes #5\n\n<!-- factory:no-auto-merge -->\n\n### What changed and why\n- old promise\n\n### Testing\nx\n\n### Known limitations\nNone.\n\n### Verification (pipeline)\n\nok\n\n---\n_Opened by the AI factory._')"
b1="$(printf '%s\n' "$old_body" | pr_body_splice "$out_dir/new-desc.md")" || fail "splice refused a factory description"
b2="$(printf '%s\n' "$b1" | pr_body_splice "$out_dir/new-desc.md")" || fail "splice refused its own output"
[ "$b1" = "$b2" ] || fail "splice is not idempotent"
case "$b1" in *"old promise"*) fail "old agent part kept" ;; esac
case "$b1" in "Closes #5"*"no-auto-merge"*"- new"*"Description updated"*"### Verification (pipeline)"*"_Opened by the AI factory._") ;; *) fail "splice: wrong order or parts lost: $b1" ;; esac
if printf 'a person wrote this\n' | pr_body_splice "$out_dir/new-desc.md" >/dev/null; then fail "splice rewrote a person's description"; fi
rm -f "$out_dir/new-desc.md"
echo "PASS: pr_body_splice replaces only the agent part, idempotent, leaves other bodies alone"
