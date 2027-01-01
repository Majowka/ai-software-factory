pr_meta() {
  local file=/workspace/out/pr.txt title="" scope=""
  if [ -f "$file" ]; then
    title="$(sed -nE 's/^[[:space:]]*title:[[:space:]]*//p' "$file" | head -n 1 | tr -d '\r' | sed -E 's/[[:space:]]+$//')"
    scope="$(sed -nE 's/^[[:space:]]*scope:[[:space:]]*//p' "$file" | head -n 1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
  fi
  local re='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-z0-9._/-]+\))?!?: [^[:space:]][^[:cntrl:]]*$'
  # Count characters, not bytes: the step has no UTF-8 locale, so ${#title} would reject valid titles with Polish letters
  local title_chars
  title_chars="$(printf '%s' "$title" | python3 -c 'import sys; print(len(sys.stdin.buffer.read().decode("utf-8", "replace")))')"
  if [ "$title_chars" -le 100 ] && printf '%s' "$title" | grep -qE "$re"; then
    PR_TITLE="$title"
  else
    [ -n "$title" ] && echo "pr-meta: rejected title proposed by the agent: $title" >&2
    PR_TITLE="$1"
  fi
  # A full change resolves the issue (`Resolves #N`); only a change the agent calls partial, or whose acceptance criteria
  # are marked not met by the self-review of verify (criteria_gap, a rule of code, not of the prompt), says `Refs #N` and never closes it
  PR_CRITERIA_GAP=""
  case "$scope" in partial*) PR_KEYWORD="Refs" ;; *) PR_KEYWORD="Resolves" ;; esac
  if [ "$PR_KEYWORD" = "Resolves" ] && [ "${CRITERIA_GATE:-enforce}" = "enforce" ]; then
    PR_CRITERIA_GAP="$(criteria_gap)"
    [ -z "$PR_CRITERIA_GAP" ] || { PR_KEYWORD="Refs"; echo "pr-meta: acceptance criteria not met according to the self-review: $PR_CRITERIA_GAP -> Refs" >&2; }
  fi
  # A task that already has a partial pull request (`Refs #N` + factory:partial, open or merged) is a multi-part task: a later part says
  # `Resolves` only when the self-review lists the acceptance criteria and marks every one met. Without that list the agent's own word
  # "full" closed mm#10257 after part B (#10319, 2026-01-01 04:59Z), the issue was reopened by hand 27 min later.
  if [ "$PR_KEYWORD" = "Resolves" ] && [ "${PARTIAL_PRIOR_GATE:-enforce}" = "enforce" ] && [ -n "${ISSUE_NUMBER:-}" ] && [ -n "${REPO_FULL_NAME:-}" ]; then
    if [ "$(issue_partial_prs "$REPO_FULL_NAME" "$ISSUE_NUMBER")" -gt 0 ] && [ "$(criteria_met_count)" -eq 0 ]; then
      PR_KEYWORD="Refs"; echo "pr-meta: the issue has an earlier partial pull request and the self-review confirms no acceptance criteria -> Refs" >&2
    fi
  fi
  echo "pr-meta: title='$PR_TITLE' keyword=$PR_KEYWORD"
}

# issue_partial_prs REPO ISSUE: how many open or merged pull requests that reference the issue carry the factory:partial marker (timeline cross-references;
# a closed unmerged one is an abandoned attempt and does not count).
# 0 when the read fails (the gate then changes nothing: the old behaviour)
issue_partial_prs() {
  local out
  out="$(gh api "repos/$1/issues/$2/timeline?per_page=100" --paginate --jq '.[] | select(.event == "cross-referenced") | select(.source.issue.pull_request != null) | select(.source.issue.state == "open" or .source.issue.pull_request.merged_at != null) | select((.source.issue.body // "") | contains("<!-- factory:partial -->")) | .source.issue.number' 2>/dev/null)" || { echo 0; return 0; }
  printf '%s\n' "$out" | sed '/^$/d' | sort -u | wc -l | tr -d ' '
}
# criteria_met_count [SELF_REVIEW]: number of `- [x]` acceptance criteria in the self-review; 0 also when any criterion is unchecked (even one the plan
# marks "Not testable": this stricter gate wants every listed criterion confirmed; an unconfirmed one leaves the issue to a person)
criteria_met_count() {
  local sr="${1:-/workspace/out/self-review.md}"
  [ -s "$sr" ] || { echo 0; return 0; }
  [ -z "$(criteria_gap_raw "$sr")" ] || { echo 0; return 0; }
  awk 'tolower($0) ~ /^[[:space:]#*]*acceptance criteria[[:space:]*]*:?[[:space:]*]*$/{f=1;next}
       f && /^[[:space:]]*[-*][[:space:]]+\[[xX]\]/ {n++; next} f && /^[[:space:]]*$/ {next} f {f=0} END{print n+0}' "$sr"
}

# criteria_gap [SELF_REVIEW]: the numbers of the acceptance criteria that the self-review of verify marks NOT met, as "2 4":
# its `Acceptance criteria:` list has one line per criterion, `- [x] N. ...` when met and `- [ ] N. ...` when not
# (task-verify-build, point 5). Empty when all are met, or when there is no self-review / no such list (nothing to judge by:
# matching numbers in the agent's own summary gave 17 false "partial" of 27 on mm, 2026-12-18..20, because agents number
# their tests, not the criteria)
#
# A criterion that the plan itself marks "Not testable" (a measurement after merge, real hardware) is no gap: the factory
# cannot check it, so counting it made every such plan partial (mm#8811, #8873: Refs + no auto-merge + ai:needs-human, 2026-12-21).
# The plan is read from PLAN_FILE (default /workspace/out/plan.md); without it nothing is skipped.
criteria_gap() {
  local sr="${1:-/workspace/out/self-review.md}" plan="${PLAN_FILE:-/workspace/out/plan.md}" skip=""
  [ -s "$sr" ] || return 0
  if [ -s "$plan" ]; then
    # the LAST annotation of a numbered line decides (" — Test: ..." or " — Not testable: ..."; separator em dash, -- or -): a quoted
    # phrase or an em dash inside a reason does not change it
    skip="$(LC_ALL=C awk '/^[[:space:]]*[0-9]+[.)][[:space:]]/ { line=$0; last=""; rest=line
        while (match(rest, /(\xe2\x80\x94|--?)[[:space:]]*([Tt]est|[Nn]ot testable)([:.,]|[[:space:]]|$)/)) { last=substr(rest, RSTART, RLENGTH); rest=substr(rest, RSTART + RLENGTH) }
        if (last ~ /[Nn]ot testable/) { n=line; sub(/^[[:space:]]*/, "", n); sub(/[^0-9].*$/, "", n); printf "%s ", n } }' "$plan")"
  fi
  criteria_gap_raw "$sr" | awk -v skip=" $skip" '{ n = split($0, a, " "); out = ""; for (i = 1; i <= n; i++) if (index(skip, " " a[i] " ") == 0) out = out (out == "" ? "" : " ") a[i]; print out }'
}
criteria_gap_raw() {
  local sr="$1"
  # an unchecked line under `Requested points:` is free text, never a criterion number ("3 retries"): reported as ?
  # heading forms (any case): "Acceptance criteria:", "### Acceptance Criteria:", "**Acceptance criteria**:", "**Acceptance criteria:**"; bullets "- [ ]" or "* [ ]"
  awk 'tolower($0) ~ /^[[:space:]#*]*(acceptance criteria|requested points)[[:space:]*]*:?[[:space:]*]*$/{f=1; rp=(tolower($0) ~ /requested points/); next}
       f && /^[[:space:]]*[-*][[:space:]]+\[[ xX]\]/ { if ($0 ~ /^[[:space:]]*[-*][[:space:]]+\[ \]/) { t=$0; sub(/^[[:space:]]*[-*][[:space:]]+\[ \][[:space:]]*/, "", t); if (!rp && match(t, /^[0-9]+/)) printf "%s%s", (n++ ? " " : ""), substr(t, RSTART, RLENGTH); else printf "%s?", (n++ ? " " : "") } next }
       f && /^[[:space:]]*$/ {next}
       f {f=0}' "$sr"
}
