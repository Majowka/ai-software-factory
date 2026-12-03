#!/usr/bin/env bash
# The issues the independent review gets as context (tekton/pipeline-pr-review-agent.yaml, "Linked issues"): GitHub's closing
# references, plus `Refs #N` (a partial change), Closes/Fixes/Resolves #N and the branch issue-<N>-<slug>. Needs bash, jq, awk.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
# The statement `issues="$( { ... head -n 3)"` of the step, as it stands in the pipeline
stmt="$(awk '/^ *issues="\$\( \{ jq -r/ { on = 1 } on { print } on && /head -n 3\)"$/ { exit }' "$repo_root/tekton/pipeline-pr-review-agent.yaml")"
[ -n "$stmt" ] || { echo "FAIL: statement not found in the pipeline"; exit 1; }
issues_of() { # <PR json> <branch>
  PR="$1" BRANCH="$2" bash -c "$stmt"'; printf "%s" "$issues" | tr "\n" " "' 2>&1
}
[ "$(issues_of '{"closingIssuesReferences":[{"number":5}],"body":"Closes #5"}' issue-5-x)" = "5" ] && ok "closing reference, body and branch name one issue" || bad "dedup"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"Refs #6747\n\n> [!NOTE]\n> partial"}' issue-6747-fix-go)" = "6747" ] && ok "partial change: Refs #N is linked" || bad "refs"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"nothing here"}' issue-12-slug)" = "12" ] && ok "branch issue-N-slug alone" || bad "branch"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"Fixes #8 and see #9"}' feature/x)" = "8" ] && ok "Fixes #N, a bare #9 is not a link" || bad "fixes"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"nothing"}' feature/x)" = "" ] && ok "no link: empty (the prompt says no linked issue)" || bad "none"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"Refs #1 Refs #2 Refs #3 Refs #4"}' x)" = "1 2 3" ] && ok "at most 3 issues" || bad "cap"
[ "$(issues_of '{"closingIssuesReferences":[],"body":"prefs #77 xrefs #78"}' x)" = "" ] && ok "a word that only ends in refs is not a keyword" || bad "word boundary"
[ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
