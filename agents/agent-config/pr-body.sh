# plan_tick <plan-done file>: stdin = plan.md, stdout = the plan with the steps of the '### Implementation plan' checklist that the
# agent reported ticked. The file (.agent-plan-done of the agent, plan-done.txt in out) has one line per step, counted from 1 in the
# order of the checklist: `3` or `3 done` (ticks `- [ ]` to `- [x]`), `4 not done: <reason>` (stays open, the reason is added).
# Only top-level items count. Without the file, for a step it does not name, or for a status it does not know (e.g. a cut off `2 not`), the plan stays as it is: only what the agent said it did is ticked.
plan_tick() {
  local f="${1:-}"
  if [ ! -s "$f" ]; then cat; return 0; fi
  awk -v f="$f" '
    BEGIN { while ((getline l < f) > 0) {
      if (match(l, /^[[:space:]]*[0-9]+/)) { n = substr(l, RSTART, RLENGTH) + 0; r = substr(l, RLENGTH + 1); sub(/^[[:space:]]+/, "", r)
        if (r ~ /^not[[:space:]]+done/) { sub(/^not[[:space:]]+done[[:space:]]*:?[[:space:]]*/, "", r); gsub(/[\r`<>]/, "", r); st[n] = "no"; why[n] = substr(r, 1, 200) } else if (r == "" || r ~ /^done[[:space:]]*$/) st[n] = "yes" } } }
    /^###[[:space:]]+Implementation plan/ { sec = 1; print; next }
    /^###/ { sec = 0 }
    sec && /^[-*][[:space:]]+\[[ xX]\][[:space:]]/ {
      i++
      if (st[i] == "yes") sub(/\[[ xX]\]/, "[x]")
      else if (st[i] == "no" && why[i] != "") { sub(/\[[ xX]\]/, "[ ]"); $0 = $0 " _(not done: " why[i] ")_" }
    }
    { print }'
}
# pr_workflow_note: nothing, or one paragraph when the workflow guard refused an edit during the run (out/workflow-denied, agent-run.sh):
# the factory never changes .github/workflows/, so a person has to make that part (if the task needed it). The names are cut and stripped of backticks and markup.
pr_workflow_note() {
  local f="${PR_BODY_OUT:-/workspace/out}/workflow-denied" names
  [ -s "$f" ] || return 0
  names="$(grep -v '^$' "$f" | head -n 5 | tr -d '`<>\r' | cut -c1-120 | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g')"
  printf 'The workflow guard refused an edit under `.github/workflows/` during this run (%s). The factory does not change CI workflows: if the task needs that change, it is not done and a person has to make it.' "$names"
}
# pr_body_verify: the sections of a description written from the verify outputs in /workspace/out (verification note, CI gates,
# self-review); pr_body and pr_body_refresh (a later run replaces the sections of the first run) print the same text.
pr_body_verify() {
  local out=/workspace/out part
  # agent text (verify note with the regression command, self-review): no HTML comment, so it cannot forge the markers read from the body (factory:partial, ...)
  cap() { if command -v iconv >/dev/null 2>&1; then head -c "$1" | iconv -f utf-8 -t utf-8 -c; else head -c "$1"; fi | tr -d '\r' | sed 's/<!--/\&lt;!--/g'; }
  printf '### Verification (pipeline)\n\n'
  if [ -s "$out/verify-note.md" ]; then
    cap 15000 < "$out/verify-note.md"; printf '\n'
  else
    printf 'Build verification did not run (no verify command for this repository).\n'
  fi
  # The verify note carries the CI gates table (verify-build); older notes without it get it here
  if [ -s "$out/ci-gates.md" ] && ! grep -q '<summary>CI gates' "$out/verify-note.md" 2>/dev/null; then
    printf '\n### CI gates (verify)\n\n'
    cap 6000 < "$out/ci-gates.md"; printf '\n'
  fi
  if [ -s "$out/self-review.md" ] && ! grep -q '<summary>Self-review</summary>' "$out/verify-note.md" 2>/dev/null; then
    part="$(head -n 3 "$out/self-review.md" | grep -ioE 'VERDICT:[[:space:]]*(ok|fix)' | head -n 1 || true)"
    printf '\n### Self-review\n\n**%s**\n\n<details><summary>Self-review</summary>\n\n' "${part:-no verdict}"
    cap 15000 < "$out/self-review.md"
    printf '\n</details>\n'
  elif [ ! -s "$out/self-review.md" ] && [ -s "$out/verify-note.md" ] && ! grep -q 'self-review' "$out/verify-note.md"; then
    printf '\n### Self-review\n\nNo self-review ran for this change.\n'
  fi
}
# pr_body_caution: the red-build / blocker warning at the top of the description (marked, so a refresh removes or renews it).
# Printed only while out/verify-failed exists (build red, no valid regression test, self-review blocker left, refused edit).
pr_body_caution() {
  local out="${PR_BODY_OUT:-/workspace/out}"
  [ -f "$out/verify-failed" ] || return 0
  local why=""
  # The cause, one line per reason (verify-reason, written by task-verify-build); older runs without it get the generic list
  if [ -s "$out/verify-reason" ]; then
    why="$(grep -E '[[:alnum:]]' "$out/verify-reason" | head -n 4 | sed 's/^/> - /')"
  fi
  # Machine-readable cause for the reconcile mirror (Powód of ai:needs-human): only a left self-review blocker, the build was not red
  local cause=""
  if [ -s "$out/verify-reason" ] && grep -q 'self-review blocker' "$out/verify-reason" && ! grep -q 'Build red' "$out/verify-reason"; then
    cause='<!-- factory:verify-red:cause self-review -->\n'
  fi
  printf '<!-- factory:verify-red:start -->\n'"$cause"'> [!CAUTION]\n> **Not ready to merge: the factory verification failed.**\n'
  if [ -n "$why" ]; then
    printf '>\n%s\n>\n> Details: [Verification (pipeline)](#verification-pipeline) below.' "$why"
  else
    printf '> Cause: build red, no valid regression test, a self-review blocker left or a refused edit; see [Verification (pipeline)](#verification-pipeline) below.'
  fi
  printf ' The task is marked `ai:needs-human`: a person decides, not an automatic approve.\n<!-- factory:verify-red:end -->\n\n'
}
pr_body() {
  local issue="$1" out=/workspace/out part
  # Cut at a byte limit; iconv drops a multi-byte character cut in half (when the image has it)
  # agent text (verify note with the regression command, self-review): no HTML comment, so it cannot forge the markers read from the body (factory:partial, ...)
  cap() { if command -v iconv >/dev/null 2>&1; then head -c "$1" | iconv -f utf-8 -t utf-8 -c; else head -c "$1"; fi | tr -d '\r' | sed 's/<!--/\&lt;!--/g'; }
  printf '%s #%s\n\n' "${PR_KEYWORD:-Resolves}" "$issue"
  pr_body_caution
  # the workflow guard refused an edit: the part of the task under .github/workflows/ is left to a person (a non-Resolves keyword is pr-meta's job)
  local wf; wf="$(pr_workflow_note)"; [ -z "$wf" ] || printf '> [!NOTE]\n> %s\n\n' "$wf"
  if [ "${PR_KEYWORD:-Resolves}" = "Refs" ]; then
    if [ -n "${PR_CRITERIA_GAP:-}" ]; then
      printf '> [!NOTE]\n> Partial change: acceptance criteria %s are not met according to the self-review, so the issue stays open and is not marked done.\n\n' "$PR_CRITERIA_GAP"
    else
      printf '> [!NOTE]\n> The agent marked this change as partial: it covers only part of the issue, so the issue stays open.\n\n'
    fi
    printf '<!-- factory:partial -->\n'
  fi
  # No auto-merge for this pull request (partial change, or the self-review/verify step left remarks): the independent
  # review still runs, and reads this marker (pr-review-agent, mode auto) to keep auto-merge off after a clean verdict
  if [ "${PR_KEYWORD:-Resolves}" = "Refs" ] || [ -f "$out/no-auto-merge" ]; then
    printf '<!-- factory:no-auto-merge -->\n\n'
  fi
  if [ -s "$out/summary.agent.md" ]; then
    cap 20000 < "$out/summary.agent.md"; printf '\n\n'
  else
    printf '_The agent left no summary; see the diff and the issue._\n\n'
  fi
  # points that only this description lacks, found by the self-review (a parent `Refs`, a list of what is not done): not a remark, added here
  if [ -s "$out/self-review.md" ] && grep -qiE '^[[:space:]#*]*description gaps[[:space:]*]*:?[[:space:]*]*$' "$out/self-review.md"; then
    local gaps; gaps="$(awk 'tolower($0) ~ /^[[:space:]#*]*description gaps[[:space:]*]*:?[[:space:]*]*$/ {f=1; next} f && /^[[:space:]]*[-*][[:space:]]/ {print; next} f && /^[[:space:]]*$/ {next} f {f=0}' "$out/self-review.md" | head -n 8 | cap 2000)"
    [ -z "$gaps" ] || printf '### Not covered in this description (self-review)\n\n%s\n\n' "$gaps"
  fi
  pr_body_verify
  if [ -s "$out/plan.md" ]; then
    printf '\n<details><summary>Plan</summary>\n\n'; plan_tick "$out/plan-done.txt" < "$out/plan.md" | cap 6000; printf '\n</details>\n'
  fi
  if [ -s "$out/engines.txt" ]; then
    printf '\n---\n_Opened by the AI factory. Agents: %s._\n' "$(sort -u "$out/engines.txt" | paste -sd ',' | sed 's/,/, /g')"
  else
    printf '\n---\n_Opened by the AI factory._\n'
  fi
  # Tokens and time of the work behind this description (usage-footer.sh); the issue comment repeats it
  if [ -f /config/usage-footer.sh ]; then ( source /config/usage-footer.sh && usage_footer publish ) || true; fi
}
# pr_body_splice <new description file> [<verification file> [<plan file> [<usage footer file>]]] < body > new body: the agent's part of a
# description written by pr_body (from the first line `### What changed and why` or `_The agent left no summary` up to
# `### Verification (pipeline)`) replaced by the file, with a note. The optional files are the sections of the run that refreshes it:
# its verification (replaces everything up to the plan or the footer), its plan (replaces the plan details; without one the old plan
# is marked as the plan of the first run) and its usage footer (replaces the one after the `_Opened by the AI factory` line).
# An empty first argument keeps the agent's part as it is (a fix run that wrote no new description still refreshes the rest).
# Exit 1 (nothing printed) when the body has not that shape (a person's description is never rewritten).
pr_body_splice() {
  awk -v f="$1" -v v="${2:-}" -v p="${3:-}" -v u="${4:-}" '
    function slurp(file,   l, t) { t = ""; if (file != "") while ((getline l < file) > 0) t = t l "\n"; return t }
    BEGIN { desc = slurp(f); ver = slurp(v); plan = slurp(p); use = slurp(u) }
    state == 0 && ($0 ~ /^### What changed and why/ || $0 ~ /^_The agent left no summary/) {
      if (f == "") { out = out $0 "\n"; keep = 1; state = 1; next }
      out = out desc "\n<sub>Description updated after a later fix of this pull request.</sub>\n\n"; state = 1; next }
    state == 1 && $0 ~ /^### Verification \(pipeline\)/ { state = 2; if (v != "") { out = out ver; state = 3; next } }
    state == 1 { if (keep) out = out $0 "\n"; next }
    # state 3: the verification, CI gates and self-review of the first run, replaced up to the plan or the footer
    # state 5: the old plan, skipped up to its closing tag; state 6: the old usage footer, skipped
    state == 5 { if ($0 ~ /^<\/details>/) state = 4; next }
    # state 6: the old usage block (separator, sub line, marker) is skipped up to its marker; everything after it is kept as it is
    state == 6 && $0 ~ /^<!-- ai-factory:usage / { state = 4; next }
    state == 6 && ($0 ~ /^---[[:space:]]*$/ || $0 ~ /^[[:space:]]*$/ || $0 ~ /^<sub>AI factory: spent/) { next }
    state == 6 { state = 4; out = out $0 "\n"; next }
    state >= 2 && $0 ~ /^<details><summary>Plan( of this run| \(of the first run, not updated\))?<\/summary>/ {
      planned = 1
      if (state == 3) { out = out "\n"; state = 4 }
      if (p != "") { out = out "<details><summary>Plan of this run</summary>\n\n" plan "\n</details>\n"; state = 5 }
      else if ($0 ~ /<summary>Plan<\/summary>/) out = out "<details><summary>Plan (of the first run, not updated)</summary>\n"
      else out = out $0 "\n"
      next }
    state >= 2 && $0 ~ /^_Opened by the AI factory/ {
      if (state == 3) out = out "\n---\n"
      if (!planned && p != "") { out = out "<details><summary>Plan of this run</summary>\n\n" plan "\n</details>\n\n---\n"; planned = 1 }
      out = out $0 "\n"; state = 4
      if (u != "") { out = out use; state = 6 }
      next }
    state == 3 { next }
    { out = out $0 "\n" }
    END { if (state != 2 && state != 4 && state != 6) exit 1; printf "%s", out }'
}
# pr_body_refresh <owner/repo> <pr> <new description file (may be missing: the description stays)>: the fix of a later run (pr-comment-agent, a verify fix round) changed what the
# pull request does: the description says so (mm round 5: PR 6984 promised changes that were not in the diff). Only a body opened by the
# factory (pr_body: the footer "Opened by the AI factory"); the rest of it (Closes) stays. The verification, the plan and the usage footer
# are those of this run when it has them (verify-note.md, plan.md, the agent tasks). Needs GH_TOKEN.
pr_body_refresh() {
  local repo="$1" pr="$2" f="$3" body new vf="" pf="" uf=""
  body="$(gh api "repos/${repo}/pulls/${pr}" --jq '.body // ""')" || return 1
  grep -q '_Opened by the AI factory' <<<"$body" || { echo "pr_body_refresh: not a description of the factory, left as it is"; return 0; }
  rm -f "$f.capped" "$f.verify"
  if [ -s "$f" ]; then
    new="$(head -c 20000 "$f" | iconv -f utf-8 -t utf-8 -c 2>/dev/null || head -c 20000 "$f")"
    printf '%s\n' "$new" > "$f.capped"
  fi
  rm -f "$f.verify" "$f.plan" "$f.usage" "$f.oldbody"
  if [ -s /workspace/out/verify-note.md ] && pr_body_verify > "$f.verify" 2>/dev/null && [ -s "$f.verify" ]; then vf="$f.verify"; fi
  if [ -s /workspace/out/plan.md ]; then plan_tick /workspace/out/plan-done.txt < /workspace/out/plan.md | head -c 6000 | iconv -f utf-8 -t utf-8 -c > "$f.plan" 2>/dev/null && [ -s "$f.plan" ] && pf="$f.plan"; fi
  # The footer sums every run that worked on the pull request (the old footer's marker lists the runs before this one)
  if [ -f /config/usage-footer-total.sh ]; then printf '%s\n' "$body" > "$f.oldbody"; ( source /config/usage-footer-total.sh && usage_footer_total "$f.oldbody" ) > "$f.usage" 2>/dev/null || true; [ -s "$f.usage" ] && uf="$f.usage"; fi
  # The warning at the top is renewed by this run's outcome: gone when the fix made verification pass, there when it still fails.
  # The old block and the one blank line after it are cut out; the rest of the description is not touched.
  # The factory opened or kept this pull request a draft because of a red verification: the warning block is its mark (a draft that a
  # person set, or one kept for another reason, has no such block in the description). A green run takes it out of the draft BEFORE the
  # block is cut out; when that fails the block stays, so the next green run tries again.
  local keep_red=0
  if grep -q '^<!-- factory:verify-red:start -->$' <<<"$body"; then
    pr_undraft_after_green "$repo" "$pr" || keep_red=1
  fi
  if [ "$keep_red" = 0 ]; then
  body="$(printf '%s\n' "$body" | awk '/^<!-- factory:verify-red:start -->$/ { skip = 1; next }
    skip == 1 { if ($0 ~ /^<!-- factory:verify-red:end -->$/) skip = 2; next }
    skip == 2 { skip = 0; if ($0 == "") next }
    { print }')"
  fi
  if [ -f "${PR_BODY_OUT:-/workspace/out}/verify-failed" ]; then
    body="$(printf '%s\n' "$body" | CAUTION="$(pr_body_caution)" awk 'NR == 1 { print; print ""; print ENVIRON["CAUTION"]; next } { print }')"
  fi
  body="$(printf '%s\n' "$body" | pr_body_splice "$( [ -s "$f.capped" ] && echo "$f.capped" )" "$vf" "$pf" "$uf")" || { echo "pr_body_refresh: the description has not the factory's sections, left as it is"; return 0; }
  gh api -X PATCH "repos/${repo}/pulls/${pr}" -f body="$body" >/dev/null && echo "pull request description refreshed"
}
# pr_undraft_after_green REPO PR: a fix run that made verification pass takes the pull request out of the draft that the red verification
# put it in (a draft gets only the quick CI jobs and no automatic review: mm#10133). Only when verification ran in this run and left no
# blocker (no verify-failed; a self-review blocker, a red build and a refused edit all write it).
# Succeeds when the warning block may go: the build is red again (the block is renewed anyway), the PR is no draft or the draft is lifted.
# Fails when the draft cannot be settled in this run (no verification note, lookup or `gh pr ready` failed): the caller keeps the block,
# so a later green run tries again.
pr_undraft_after_green() {
  local repo="$1" pr="$2" out="${PR_BODY_OUT:-/workspace/out}" draft
  [ -f "$out/verify-failed" ] && return 0
  [ -s "$out/verify-note.md" ] || return 1
  draft="$(gh api "repos/${repo}/pulls/${pr}" --jq '.draft' 2>/dev/null)" || return 1
  [ "$draft" = true ] || return 0
  if gh pr ready "$pr" --repo "$repo" >/dev/null 2>&1; then
    echo "verification passed: the pull request is out of the draft"
  else
    echo "the pull request could not be taken out of the draft (retried by the next green run)"
    return 1
  fi
}
