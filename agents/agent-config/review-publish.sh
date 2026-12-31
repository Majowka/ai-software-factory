#!/usr/bin/env bash
set -euo pipefail
w="${REVIEW_WORKDIR:-/workspace}"
cfg="${REVIEW_CONFIG:-/config/review.env}"
REVIEW_AUTO_PUBLISH=0; REVIEW_APPROVE_REPOS=""; REVIEW_ADVICE_REPOS=""; REVIEW_AUTOMERGE_REPOS=""; AUTO_MERGE_REPOS=""; REVIEW_REQUIRED_CHECKS=""; REVIEW_DEFAULT_ALLOW_REPOS=""; REVIEW_LIMITS=""; AUTO_REVIEW_BLOCKING="blocker"; AUTO_REVIEW_FIX_ROUNDS=1
APPROVE_GATE="${APPROVE_GATE:-/opt/factory/approve_gate.py}"
# shellcheck disable=SC1090
[ -f "$cfg" ] && . "$cfg"
# approve_gate.py reads it from the environment (a plain shell variable of review.env does not reach it)
export REVIEW_REQUIRED_CHECKS REVIEW_DEFAULT_ALLOW_REPOS REVIEW_LIMITS
# .factory/factory.yaml (review section, factory-overlay.sh): only stricter in mode enforce, logged in observe
FACTORY_REVIEW_HOLD=""
if [ -f "${AGENT_CONFIG_DIR:-/config}/factory-overlay.sh" ]; then
  . "${AGENT_CONFIG_DIR:-/config}/factory-overlay.sh"; factory_review_settings || true
fi
MODE="${REVIEW_MODE:-comment}"; IMPL="${IMPLEMENT_ENGINE:-}"
# Head commit and engine come from the parameters of the run (REVIEW_HEAD_SHA, REVIEW_ENGINE_LABEL, from the prepare task),
# not from files the agent could have written. The files are the fallback of the tests only.
HEAD="${REVIEW_HEAD_SHA:-$(cat "$w/head-sha" 2>/dev/null || true)}"
[[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] || { echo "No valid head commit (REVIEW_HEAD_SHA)"; exit 1; }
ENGINE="${REVIEW_ENGINE_LABEL:-$(cat "$w/review-engine" 2>/dev/null || true)}"; ENGINE="${ENGINE:-unknown}"
MARKER='<!-- factory:review -->'
FIX_MARKER='<!-- factory:auto-review-fix -->'
# GitHub unreachable (same messages as gh-retry.sh): the run is then classed network and resumed (run-resume.sh reads out/net-error).
# The marker goes to the workspace of the run (REVIEW_NET_MARKER); a write that fails is no reason to hide the real error.
NET_FAULT=0
is_net_fault() { grep -Eiq 'error connecting to|connection reset|could not resolve host|no such host|i/o timeout|TLS handshake timeout|unexpected EOF|connection refused|temporary failure in name resolution|dial tcp' "$1" 2>/dev/null; }
mark_net_error() { { mkdir -p "$(dirname "${REVIEW_NET_MARKER:-/workspace/out/net-error}")" && echo "network: $1" > "${REVIEW_NET_MARKER:-/workspace/out/net-error}"; } 2>/dev/null || true; }

# Lines of the head version a comment can sit on: added and context lines of the hunks of pr.diff ("path<TAB>line")
awk '
  /^diff --git / { path = ""; inhunk = 0; next }
  !inhunk && /^\+\+\+ / { p = substr($0, 5); if (p == "/dev/null") path = ""; else { sub(/^b\//, "", p); path = p }; next }
  !inhunk && /^@@ / {
    if (match($0, /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/)) {
      split(substr($0, 4, RLENGTH - 6), parts, " ")
      o = substr(parts[1], 2); n = substr(parts[2], 2)
      oldleft = (index(o, ",") ? substr(o, index(o, ",") + 1) : 1) + 0
      newline = (index(n, ",") ? substr(n, 1, index(n, ",") - 1) : n) + 0
      newleft = (index(n, ",") ? substr(n, index(n, ",") + 1) : 1) + 0
      inhunk = (oldleft > 0 || newleft > 0)
    }
    next
  }
  inhunk {
    c = substr($0, 1, 1)
    if (c == "\\") next
    if (c == "-") oldleft--
    else { if (path != "") print path "\t" newline; newline++; newleft--; if (c != "+") oldleft-- }
    if (oldleft <= 0 && newleft <= 0) inhunk = 0
  }' "$w/pr.diff" | jq -R 'split("\t") | {(.[0] + ":" + .[1]): true}' | jq -s 'add // {}' > "$w/diff-lines.json"

# What the review agent wrote is posted under the factory identity: no HTML comment in it, so it cannot forge a control marker (ci-sweep, mirror and
# the gate read bot comments with contains(); scrub-markers.sh). The markers of this script are added after this point.
[ -f "$w/out/review.md" ] && sed -i 's/<!--/\&lt;!--/g' "$w/out/review.md"
if [ -f "$w/out/review.json" ] && jq 'walk(if type == "string" then gsub("<!--"; "&lt;!--") else . end)' "$w/out/review.json" > "$w/out/review.json.scrubbed" 2>/dev/null; then
  mv "$w/out/review.json.scrubbed" "$w/out/review.json"
fi
# Structured findings of the agent. Missing or invalid: the report is posted as it is, as a comment.
# Every finding must be complete: one broken entry (e.g. a blocker without text) would otherwise vanish from the review.
if jq -e '(.findings | type == "array") and (.verdict | type == "string")
    and all(.findings[]; type == "object"
      and ((.body // .message) | type == "string" and length > 0)
      and ((.path // .file) | type == "string")
      and ((.severity // "") | ascii_downcase | IN("blocker", "major", "minor"))
      and ((.line // 0) | type == "number" or (type == "string" and test("^[0-9]+$"))))' "$w/out/review.json" >/dev/null 2>&1; then
  jq --slurpfile lines "$w/diff-lines.json" '
    {verdict: (.verdict | ascii_downcase | gsub("[ -]"; "_")),
     findings: [.findings[]
       | {severity: (.severity | ascii_downcase),
          path: ((.path // .file // "") | tostring | sub("^(\\./|b/)"; "")),
          line: ((.line // 0) | tonumber? // 0),
          quote: ((.quote // "") | tostring),
          body: (.body // .message)}]}' "$w/out/review.json" > "$w/findings.raw.json"
  # Remarks must quote the line they point to in the reviewed checkout; the rest is marked and cannot block
  bash "${AGENT_CONFIG_DIR:-/config}/review-cite.sh" "$w/findings.raw.json" "$w/repo" > "$w/findings.cited.json" \
    && jq -e '.findings | type == "array"' "$w/findings.cited.json" >/dev/null 2>&1 \
    || { echo "Citation check failed; every remark counts as unverified"; jq '.findings |= map(.verified = false
      | if .severity == "blocker" then .severity = "major" else . end)' "$w/findings.raw.json" > "$w/findings.cited.json"; }
  jq --slurpfile lines "$w/diff-lines.json" '.findings |= map(.inline = ($lines[0][(.path + ":" + (.line | tostring))] == true))' \
    "$w/findings.cited.json" > "$w/findings.json"
  echo "Citations: $(jq '[.findings[] | select(.verified)] | length' "$w/findings.json") verified, $(jq '[.findings[] | select(.verified | not)] | length' "$w/findings.json") not"
  # A major or minor remark that an open review thread already covers (same file and within 3 lines, or the remark's text starts with
  # "Open thread", as the review prompt asks for a repeated one) is not posted again:
  # it becomes one line "Open thread path:line" in the report (a severity that counts as blocking stays, it must block). The threads come from the prepare
  # task (open-threads.md.threads.json, pr-open-work.sh); without the file nothing changes.
  if [ -s "$w/open-threads.md.threads.json" ] && jq -e 'type == "array"' "$w/open-threads.md.threads.json" >/dev/null 2>&1; then
    # A severity the gate counts as blocking (AUTO_REVIEW_BLOCKING, plus blocker) is never moved out of findings.json:
    # the gate and the verdict still see it.
    jq --slurpfile t "$w/open-threads.md.threads.json" --arg blocking " blocker ${AUTO_REVIEW_BLOCKING:-} " '
      def covered: . as $f | ((.body // "") | test("^[[:space:]*_]*open thread"; "i"))
        or any($t[0][]; .path == $f.path and (((.line // 0) - $f.line) | fabs) <= 3);
      def counts: .severity as $s | ($blocking | contains(" \($s) "));
      {keep: [.findings[] | select((covered | not) or counts)],
       dup:  [.findings[] | select(covered and (counts | not))]}' "$w/findings.json" > "$w/findings.dedup.json" 2>/dev/null || true
    if [ -s "$w/findings.dedup.json" ] && [ "$(jq '.dup | length' "$w/findings.dedup.json")" -gt 0 ]; then
      jq --slurpfile d "$w/findings.dedup.json" '.findings = $d[0].keep' "$w/findings.json" > "$w/findings.json.new" && mv "$w/findings.json.new" "$w/findings.json"
      { printf '\n\n### Open threads that still apply\n\n'
        jq -r '.dup[] | "- Open thread \(.path):\(.line): still valid, \(.severity)"' "$w/findings.dedup.json"; } >> "$w/out/review.md"
      DUPN="$(jq '.dup | length' "$w/findings.dedup.json")"
      echo "Open threads: ${DUPN} remark(s) already covered by an open thread, cited instead of posted"
    fi
  fi
  # A remark on a line outside the changed lines would only show in the review text, with no thread to resolve. Every remark becomes an
  # inline thread: on the nearest changed line of the same file, else on the first changed line of the pull request, and the body says
  # where it really applies.
  if jq -e 'length > 0' "$w/diff-lines.json" >/dev/null 2>&1; then
    jq --slurpfile lines "$w/diff-lines.json" '
      ($lines[0] | keys | map({p: (sub(":[0-9]+$"; "")), l: (capture(":(?<n>[0-9]+)$").n | tonumber)}) | sort_by([.p, .l])) as $dl
      | .findings |= map(
          if .inline then .
          else . as $f
            | ([$dl[] | select(.p == $f.path)] | sort_by((.l - $f.line) | fabs) | .[0]) as $near
            | (if $near then $near else $dl[0] end) as $t
            | $t as $tt
            | (if $near then "(applies to line \($f.line), outside the changed lines) " else "(applies to `\($f.path):\($f.line)`, a file this diff does not change) " end) as $pre
            | .body = $pre + (.body | gsub("```suggestion"; "```")) | .path = $tt.p | .line = $tt.l | .inline = true
          end)' "$w/findings.json" > "$w/findings.reloc.json" 2>/dev/null && mv "$w/findings.reloc.json" "$w/findings.json" || echo "Relocation of remarks outside the diff failed; they stay in the review text"
  fi
  STRUCTURED=1
else
  echo "Missing or invalid /workspace/out/review.json: posting the report as it is, without inline comments"
  echo '{"verdict":"comment","findings":[]}' > "$w/findings.json"
  STRUCTURED=0
fi
BLOCKERS="$(jq '[.findings[] | select(.severity == "blocker")] | length' "$w/findings.json")"
MAJORS="$(jq '[.findings[] | select(.severity == "major")] | length' "$w/findings.json")"
VERDICT="$(jq -r .verdict "$w/findings.json")"
# major remarks whose quoted line was found in the diff (an unverified one is demoted and never blocks)
VMAJORS="$(jq '[.findings[] | select(.severity == "major" and .verified == true)] | length' "$w/findings.json")"
# The verdict follows the findings, not the model's wording: any remark left means no approval (minor-only stays a comment with its
# inline threads), so the same findings always give the same event
if [ "$VERDICT" = "approve" ] && [ "$(jq '.findings | length' "$w/findings.json")" -gt 0 ]; then
  echo "Verdict approve but findings present: posting as comment"; VERDICT=comment
fi
# An open (unresolved, not outdated) review thread is a remark nobody has answered yet: the reviewer repeated or dropped it depending on the
# run (infrastructure#2370: the same diff got remarks, then an approval without them), so the script, not the model, holds the approval
if [ "$VERDICT" = "approve" ] && [ -s "$w/open-threads.md.error" ] && grep -q "review threads could not be read" "$w/open-threads.md.error"; then
  echo "Verdict approve but the review threads could not be read: posting as comment"; VERDICT=comment
fi
if [ "$VERDICT" = "approve" ] && [ -s "$w/open-threads.md.threads.json" ] \
   && [ "$(jq '[.[] | select(.outdated | not)] | length' "$w/open-threads.md.threads.json" 2>/dev/null || echo 0)" -gt 0 ]; then
  echo "Verdict approve but $(jq '[.[] | select(.outdated | not)] | length' "$w/open-threads.md.threads.json") review thread(s) are still open: posting as comment"; VERDICT=comment
fi
# Coverage of the diff (the review step gave the agent the diff in parts that end with random receipts; DIFF_RECEIPTS is a parameter of the run, not a
# file of the agent). Parts without their receipt in read_parts were not read: the review is posted, but it is marked incomplete, gives no approval,
# does not say "Looks good" and keeps auto-merge off. Runs that predate the parts have no receipts: nothing to check.
COV_MISSING=""
if [ -n "${DIFF_RECEIPTS:-}" ] && [ -f "$w/out/review.md" ]; then
  . "${AGENT_CONFIG_DIR:-/config}/review-complete.sh"
  COV_MISSING="$(review_diff_missing "$w/out/review.json" "$DIFF_RECEIPTS")"
  if [ -n "$COV_MISSING" ]; then
    echo "Coverage: the review did not read part(s) ${COV_MISSING} of the diff: no approval, posted as incomplete"
    [ "$VERDICT" != approve ] || VERDICT=comment
    python3 -I "${AGENT_CONFIG_DIR:-/config}/review-diff-parts.py" "$w/pr.diff" "$w/cov-parts" >/dev/null 2>&1 || true
    sed -i 's/\*\*Looks good\*\*/**Incomplete**/Ig' "$w/out/review.md" 2>/dev/null || true
    review_diff_note "$COV_MISSING" "$w/cov-parts/parts.json" "$w/cov-parts/SKIPPED.txt" >> "$w/out/review.md" 2>/dev/null || true
  fi
fi
COV_TOTAL="$(wc -w <<<"${DIFF_RECEIPTS:-}" | tr -d ' ')"; COV_READ=$(( COV_TOTAL - $(wc -w <<<"$COV_MISSING" | tr -d ' ') ))
INLINE="$(jq '[.findings[] | select(.inline)] | length' "$w/findings.json")"
echo "Findings: $(jq '.findings | length' "$w/findings.json") (blocker ${BLOCKERS}, major ${MAJORS}), ${INLINE} on diff lines, verdict ${VERDICT}"
# A verdict "changes needed" with no remark at all (none listed, none cited from an open thread) has nothing to show inline: say so
# in the review and keep auto-merge off, instead of a verdict without anything to fix
NOREMARK=0
if [ "$STRUCTURED" = 1 ] && [ "$VERDICT" = "request_changes" ] && [ "$(jq '.findings | length' "$w/findings.json")" -eq 0 ] && [ "${DUPN:-0}" -eq 0 ]; then
  NOREMARK=1; echo "Verdict request_changes but no remark to show: the review says so, auto-merge stays off"
fi
# For the run log (record-run, field rv): the verdict, the number of blockers and majors and the parts of the diff read (read/total), no text of the review
# REVIEW_RESULT_OUT: the publish step's Tekton result (the step's workspace is read-only and its work directory is its own pod's)
[ -z "${REVIEW_RESULT_OUT:-}" ] || printf '%s %s %s%s' "$VERDICT" "$BLOCKERS" "$MAJORS" "$([ "$COV_TOTAL" -gt 0 ] && echo " ${COV_READ}/${COV_TOTAL}")" > "$REVIEW_RESULT_OUT" 2>/dev/null || true

# approve-gate of the image: class of the pull request (A allowlist, B protected paths, C the rest) and the deterministic
# checks of an approval. Only for REVIEW_ADVICE_REPOS. Fail-closed: when it cannot decide, the class is B (no auto-merge,
# no approval) and the reason is said in the review.
CLASS=""; APPROVE_OK=true; GATE_NOTE=""; PATCH_ID=""; PIN_EXCEPTION=0; PIN_WAS_PIN=0
if printf ' %s ' $REVIEW_ADVICE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
  BASE_SHA="$(gh api "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}" --jq .base.sha 2>/dev/null || true)"
  if [[ "$BASE_SHA" =~ ^[0-9a-f]{40}$ ]] && python3 "$APPROVE_GATE" classify --repo "$REPO_FULL_NAME" --pr "$PR_NUMBER" \
      --base-sha "$BASE_SHA" --head-sha "$HEAD" --clone "$w/repo" --diff "$w/pr.diff" --review-json "$w/out/review.json" \
      --out "$w/gate.json" && jq -e '.class' "$w/gate.json" >/dev/null 2>&1; then
    CLASS="$(jq -r .class "$w/gate.json")"; APPROVE_OK="$(jq -r .approve_ok "$w/gate.json")"
    jq -e '.error == null' "$w/gate.json" >/dev/null 2>&1 || GATE_NOTE=gatefail
  else
    echo "The approve-gate could not decide: treating the pull request as class B"
    echo '{"class":"B","approve_ok":false,"files":[],"b_files":[],"lines":0,"n_files":0,"checked":0}' > "$w/gate.json"
    CLASS=B; APPROVE_OK=false; GATE_NOTE=gatefail
  fi
  echo "approve-gate: class ${CLASS}, approve_ok ${APPROVE_OK}"
  PATCH_ID="$(python3 "$APPROVE_GATE" patchid --clone "$w/repo" --base-sha "$BASE_SHA" --head-sha "$HEAD" 2>/dev/null || true)"
elif printf ' %s %s ' $REVIEW_APPROVE_REPOS $REVIEW_AUTOMERGE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
  # Fail-closed: a repository that may be approved or auto-merged but is not in REVIEW_ADVICE_REPOS has no class gate
  echo "${REPO_FULL_NAME} is in REVIEW_APPROVE_REPOS/REVIEW_AUTOMERGE_REPOS but not in REVIEW_ADVICE_REPOS: treating the pull request as class B"
  CLASS=B; APPROVE_OK=false; GATE_NOTE=gatefail
fi

# Automatic review (REVIEW_MODE=observe, trigger pr-auto-review). Without REVIEW_AUTO_PUBLISH the review ran and nothing is
# written to GitHub (no review, comment, advice, approval, auto-merge, fix round). One line for the log of the run: verdict,
# remarks, class, what the review would be.
if [ "$MODE" = observe ]; then
  WOULD=COMMENT; { [ "$BLOCKERS" -gt 0 ] || [ "$MAJORS" -gt 0 ] || [ "$VERDICT" = "request_changes" ]; } && WOULD=REQUEST_CHANGES
  echo "observe: ${REPO_FULL_NAME}#${PR_NUMBER} head=${HEAD:0:12} engine=${ENGINE} verdict=${VERDICT} blockers=${BLOCKERS} majors=${MAJORS} findings=$(jq '.findings | length' "$w/findings.json") class=${CLASS:--} approve_ok=${APPROVE_OK} would=${WOULD} structured=${STRUCTURED}"
  if [ -n "${REVIEW_OBSERVE_OUT:-}" ]; then
    jq -cn --arg head "${HEAD:0:12}" --arg engine "$ENGINE" --arg verdict "$VERDICT" --argjson blockers "$BLOCKERS" --argjson majors "$MAJORS" \
      --argjson findings "$(jq '.findings | length' "$w/findings.json")" --arg class "${CLASS:--}" --arg would "$WOULD" \
      '{head: $head, engine: $engine, verdict: $verdict, blockers: $blockers, majors: $majors, findings: $findings, class: $class, would: $would}' \
      > "$REVIEW_OBSERVE_OUT" || true
  fi
  # REVIEW_AUTO_PUBLISH=1 (review.env): the automatic review is posted like `@ai review` (COMMENT, REQUEST_CHANGES for a
  # blocker, APPROVE only where REVIEW_APPROVE_REPOS allows, never any change of auto-merge or a fix round); else nothing
  if [ "$REVIEW_AUTO_PUBLISH" != 1 ]; then
    echo "observe: nothing posted"
    exit 0
  fi
  echo "observe: publishing (REVIEW_AUTO_PUBLISH=1)"
  # The automatic review is the one a person's pull request gets, so a gitops pin of a person would only ever be approved
  # here and never merged. A pin the approve-gate itself classified as a pin goes on as an independent review (auto): the
  # gate below then decides the merge (approve_ok, no blocker, the person-author exception only for a pin). Anything else
  # stays observe: never any change of auto-merge or a fix round.
  if [ "$(jq -r '.pin // false' "$w/gate.json" 2>/dev/null || echo false)" = true ]; then
    MODE=auto
    echo "observe: the gate classified this pull request as a pin: published as an independent review (auto-merge decided by the gate)"
  fi
fi

# Independent review before auto-merge: what happens to the merge (GATE), decided before posting so the review says it.
# merge: no blocking remark. fix: blocking remarks, a fix round left. hold: blocking remarks, rounds used up, or no
# valid findings file (an unreadable review cannot clear the merge).
GATE=""; BLOCKING=0; ROUND=0
# Reasons the factory configuration keeps auto-merge off (and an approval out) for this pull request (factory_hold);
# empty = none. Fail-closed: when the check cannot run, it is a reason.
FACTORY_HOLD=""
fh_rc=0; FACTORY_HOLD="$(. "${AGENT_CONFIG_DIR:-/config}/factory-protected.sh" && factory_hold "$REPO_FULL_NAME" "$PR_NUMBER")" || fh_rc=$?
[ "$fh_rc" = 1 ] && FACTORY_HOLD=""
[ "$fh_rc" = 0 ] || [ "$fh_rc" = 1 ] || FACTORY_HOLD="${FACTORY_HOLD:-factory configuration: the check could not run}"
if [ -n "$FACTORY_REVIEW_HOLD" ]; then FACTORY_HOLD="${FACTORY_HOLD:+${FACTORY_HOLD}$'\n'}${FACTORY_REVIEW_HOLD}"; fi
if [ -n "$FACTORY_HOLD" ] && [ "$APPROVE_OK" = true ]; then APPROVE_OK=false; echo "No approval: ${FACTORY_HOLD//$'\n'/; }"; fi
if [ "$MODE" = auto ]; then
  BLOCKING="$(jq --arg sev " ${AUTO_REVIEW_BLOCKING} " '[.findings[] | select(.severity as $s | $sev | contains(" \($s) "))] | length' "$w/findings.json")"
  if [ "$STRUCTURED" != 1 ]; then GATE=hold
  elif [ "$BLOCKING" -eq 0 ]; then GATE=merge
  else
    # Rounds started so far: reviews and comments of the bot with the fix marker (a superseded review keeps it)
    ROUND="$( { gh api --paginate "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews?per_page=100" --jq '.[] | select(.user.type == "Bot") | .body'
      gh api --paginate "repos/${REPO_FULL_NAME}/issues/${PR_NUMBER}/comments?per_page=100" --jq '.[] | select(.user.type == "Bot") | .body'
      } | grep -cF "$FIX_MARKER" || true)"
    ROUND=$(( ${ROUND:-0} + 1 ))
    if [ "$ROUND" -le "$AUTO_REVIEW_FIX_ROUNDS" ]; then GATE=fix; else GATE=hold; fi
  fi
  # Class B (protected paths): a person decides, whatever the review says. A fix round for blockers still runs.
  if [ "$GATE" = merge ] && [ "$CLASS" = B ]; then GATE=hold; [ "$GATE_NOTE" = gatefail ] || GATE_NOTE=protected; fi
  # Factory configuration (.factory/, read from the default branch): a person merges it, in every repository; in
  # mode enforce also the repository's own rules (auto_merge false, protected_paths). Fail-closed (factory_hold).
  if [ "$GATE" = merge ] && [ -n "$FACTORY_HOLD" ]; then
    GATE=hold
    if grep -q '^factory configuration: ' <<<"$FACTORY_HOLD"; then GATE_NOTE=factory; else GATE_NOTE=repo; fi
    echo "Auto-merge stays off: ${FACTORY_HOLD//$'\n'/; }"
  fi
  # Auto-merge is an explicit opt-in per repository (AUTO_MERGE_REPOS): a clean review alone never turns it on
  if [ "$GATE" = merge ] && ! printf ' %s ' $AUTO_MERGE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
    GATE=hold; GATE_NOTE=optin
    echo "Auto-merge stays off: ${REPO_FULL_NAME} is not in AUTO_MERGE_REPOS"
  fi
  # The reviewer is the engine that wrote the code (the other one had its usage limit used up, prepare of pr-review-agent):
  # that is no independent review, so a clean verdict does not turn auto-merge on; a person merges
  if [ "$GATE" = merge ] && [ -n "$IMPL" ] && [ "${ENGINE%% *}" = "$IMPL" ]; then
    GATE=hold; GATE_NOTE=sameengine
    echo "Auto-merge stays off: the review ran on the engine that wrote the code (${IMPL})"
  fi
  # A partial change, or one the publish step kept off auto-merge (marker in the pull request body): the review is
  # posted, but a clean verdict never turns auto-merge on; a person decides
  # Fail-closed: a body that cannot be read holds too
  if [ "$GATE" = merge ]; then
    pr_body_text=""; pb_rc=0
    pr_body_text="$(gh api "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}" --jq '.body // ""' 2>/dev/null)" || pb_rc=$?
    if [ "$pb_rc" != 0 ]; then
      GATE=hold; GATE_NOTE=partial
      echo "Auto-merge stays off: the pull request body could not be read (marker check)"
    elif grep -qF '<!-- factory:no-auto-merge -->' <<<"$pr_body_text"; then
      GATE=hold; GATE_NOTE=partial
      echo "Auto-merge stays off: the pull request is marked partial or kept off auto-merge by the publish step"
    fi
  fi
  # Advice mode for a pull request of a person (author is not a Bot; fail-closed when unreadable): the review is posted, but
  # the factory neither turns auto-merge on nor starts a fix round on it (an `@ai` push or a person's PR must not merge itself)
  # Exception: a gitops pin the approve-gate itself classified as a pin (only 40-hex ref/newTag swaps of the factory, the new
  # commit ahead of the old one and on its default branch). Sessions open those under a person's login; they carry no
  # code, so they may merge once approved. Anything else of a person stays advice only.
  # Only for the merge itself (a fix round stays off for a pin) and only when the gate also allows an approval.
  PIN_ONLY="$(jq -r '.pin // false' "$w/gate.json" 2>/dev/null || echo false)"; PIN_WAS_PIN=0; [ "$PIN_ONLY" != true ] || PIN_WAS_PIN=1
  [ "$GATE" = merge ] && [ "$APPROVE_OK" = true ] || PIN_ONLY=false
  PIN_EXCEPTION=0
  if [ "$GATE" != hold ] && [ "$(gh api "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}" --jq .user.type 2>/dev/null || true)" != Bot ]; then
    if [ "$PIN_ONLY" = true ]; then
      PIN_EXCEPTION=1  # lifted for now; withdrawn below when the review does not end as an approval
    else
      GATE=hold; GATE_NOTE=human; [ "$PIN_WAS_PIN" != 1 ] || GATE_NOTE=pinhold
      echo "Auto-merge and fix round stay off: the pull request is not the factory's own (author is not a bot); advice only"
    fi
  fi
  # The verdict is "changes needed" with a verified major remark: auto-merge stays off. After the checks above, so a person's
  # pull request keeps its advice-only note and a gate failure keeps its own.
  if [ "$GATE" = merge ] && [ "$VERDICT" = "request_changes" ] && [ "$VMAJORS" -gt 0 ]; then GATE=hold; GATE_NOTE=majors; fi
  if [ "$GATE" = merge ] && [ "$NOREMARK" = 1 ]; then GATE=hold; GATE_NOTE=noremark; fi
  if [ "$GATE" = merge ] && [ -n "$COV_MISSING" ]; then GATE=hold; GATE_NOTE=incomplete; fi
  echo "Independent review: ${BLOCKING} blocking remark(s) (${AUTO_REVIEW_BLOCKING}), gate ${GATE}"
  # Auto-merge stays off and no fix round is left: the task waits for a person (label ai:needs-human, Powód)
  if [ "$GATE" = hold ]; then
    case "$GATE_NOTE" in
      protected) reason="ścieżki chronione" ;;
      factory) reason="konfiguracja fabryki" ;;
      optin) reason="auto-merge nie jest włączony dla repo" ;;
      sameengine) reason="recenzja na tym samym silniku co kod" ;;
      human|pinhold) reason="PR człowieka (tylko recenzja)" ;;
      majors) reason="uwagi do poprawy (verdict: zmiany potrzebne)" ;;
      noremark) reason="werdykt „zmiany potrzebne” bez żadnej uwagi" ;;
      incomplete) reason="review nie przeczytało całego diffu" ;;
      partial) reason="zmiana częściowa lub uwagi po self-review" ;;
      repo) reason="reguły repo (.factory/factory.yaml)" ;;
      gatefail) reason="bramka nie zdecydowała" ;;
      *) reason="bloker recenzji" ;;
    esac
    { echo "$reason" > "${REVIEW_GATE_OUT:-/workspace/out}/needs-human"; } 2>/dev/null || true
  fi
fi
gate_text() {
  case "$GATE" in
    merge) printf '**Auto-merge:** turned on for commit %s: this independent review found no blocking remark. GitHub merges once branch protection is satisfied.\n\n' "${HEAD:0:7}" ;;
    fix) printf '%s\n**Auto-merge:** off, %s blocking remark(s). The factory starts one automatic fix round on this pull request (round %s of %s); after it a person reviews and merges.\n\n' "$FIX_MARKER" "$BLOCKING" "$ROUND" "$AUTO_REVIEW_FIX_ROUNDS" ;;
    hold) if [ "$GATE_NOTE" = gatefail ]; then printf '**Auto-merge:** off: the approve-gate could not decide the class of this pull request, so a person decides.\n\n'
          elif [ "$GATE_NOTE" = protected ]; then printf '**Auto-merge:** off: the pull request changes protected paths (class B), so a person decides. See the separate AI opinion comment.\n\n'
          elif [ "$GATE_NOTE" = majors ]; then printf '**Auto-merge:** off: the verdict is that changes are needed (%s verified major remark(s)). A person decides.\n\n' "$VMAJORS"
          elif [ "$GATE_NOTE" = noremark ]; then printf '**Auto-merge:** off: the verdict is that changes are needed but the reviewer listed no remark to fix. A person decides; comment `@ai review` to run it again.\n\n'
          elif [ "$GATE_NOTE" = incomplete ]; then printf '**Auto-merge:** off: this review did not read the whole diff (see Not reviewed), so it cannot clear the merge. A person decides; comment `@ai review again` to run it again.\n\n'
          elif [ "$GATE_NOTE" = optin ]; then printf '**Auto-merge:** off: auto-merge is not enabled for this repository (the operator opts repositories in), so the review found no blocker but a person merges.\n\n'
          elif [ "$GATE_NOTE" = sameengine ]; then printf '**Auto-merge:** off: this review ran on the same engine that wrote the code (the other one had its usage limit used up), so it is not independent. A person decides.\n\n'
          elif [ "$GATE_NOTE" = partial ]; then printf '**Auto-merge:** off: this pull request is a partial change (or its build verification or self-review left remarks), so a person decides. This review found no blocking remark.\n\n'
          elif [ "$GATE_NOTE" = pinhold ]; then printf '**Auto-merge:** off: this is a gitops pin opened by a person and this review did not approve it, so the factory withdrew any auto-merge it had requested. A person decides.\n\n'
          elif [ "$GATE_NOTE" = human ]; then printf '**Auto-merge:** not touched: this pull request was not opened by the factory, so this review is advice for a person. The factory turns on no auto-merge and starts no fix round on it.\n\n'
          elif [ "$GATE_NOTE" = factory ]; then printf '**Auto-merge:** off: the pull request changes the factory configuration (`.factory/`), which only a person merges.\n\n'
          elif [ "$GATE_NOTE" = repo ]; then printf '**Auto-merge:** off: the repository'"'"'s factory configuration (`.factory/factory.yaml`) keeps it off for this pull request (%s). A person decides.\n\n' "$(printf '%s' "$FACTORY_HOLD" | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
          elif [ "$STRUCTURED" != 1 ]; then printf '**Auto-merge:** off: the review left no valid list of remarks, so it cannot clear the merge. A person decides.\n\n'
          else printf '**Auto-merge:** off, %s blocking remark(s), and the automatic fix rounds (%s) are used up. A person decides.\n\n' "$BLOCKING" "$AUTO_REVIEW_FIX_ROUNDS"; fi ;;
  esac
}

# Event: blockers request changes; approve only where the repository allows it, with no blocker or major remark and no failed check
EVENT=COMMENT; NO_APPROVE_WHY=""; CHECKS_WHY=""
# The verdict is binary: request_changes (any remark that should be fixed) or approve. A blocker always requests changes.
if [ "$BLOCKERS" -gt 0 ] || { [ "$MODE" != auto ] && { { [ "$VERDICT" = "request_changes" ] && [ "$NOREMARK" != 1 ]; } || [ "$MAJORS" -gt 0 ]; }; } \
   || { [ "$MODE" = auto ] && [ "$VERDICT" = "request_changes" ] && [ "$VMAJORS" -gt 0 ]; }; then
  EVENT=REQUEST_CHANGES
elif [ "$VERDICT" = "approve" ] && [ "$MAJORS" -eq 0 ] && [ "$APPROVE_OK" = true ] \
  && printf ' %s ' $REVIEW_APPROVE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
  # ci-failures.md is only a snapshot from before the review (a check that was still running or re-run then shows up in it
  # although it is green now), so it does not decide: ask again now. Approve only when every check of the commit has
  # completed without failing and the queries worked; anything else (running, failed, API error) stays a comment.
  [ ! -s "$w/ci-failures.md" ] || echo "ci-failures.md of the start is not empty ($(wc -c < "$w/ci-failures.md") bytes): asking GitHub again for the checks of ${HEAD}"
  BASE_REF="$(gh api "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}" --jq .base.ref 2>/dev/null || true)"
  # approve_gate.py checks: checks told apart by (app, name), required contexts as successful GitHub Actions runs that the
  # branch rules require too, at least one successful check, combined status not failing. Not readable = no approval.
  # The review is faster than CI: a check that is still running (or a required one not started yet) is waited for, up to
  # REVIEW_CHECKS_WAIT seconds (0 = do not wait), asking again every REVIEW_CHECKS_POLL seconds. A finished red check ends it at once.
  checks_waited=0
  case "${REVIEW_CHECKS_WAIT:-480}" in ''|*[!0-9]*) checks_wait_max=480 ;; *) checks_wait_max=$((10#${REVIEW_CHECKS_WAIT:-480})) ;; esac
  case "${REVIEW_CHECKS_POLL:-20}" in ""|*[!0-9]*) checks_poll=20 ;; *) checks_poll=$((10#${REVIEW_CHECKS_POLL:-20})); [ "$checks_poll" -gt 0 ] || checks_poll=20 ;; esac
  checks_t0=$SECONDS
  while :; do
    checks_rc=0; checks_why="$(python3 "$APPROVE_GATE" checks --repo "$REPO_FULL_NAME" --head-sha "$HEAD" --base-ref "$BASE_REF")" || checks_rc=$?
    [ "$checks_rc" -ne 0 ] || break
    # exactly the two reasons of approve_gate.py that mean "not yet" (a check named like one of them ends in "is not green")
    case "$checks_why" in "check "*" is still running"|"the combined commit status is still running"|"required check(s) without a successful GitHub Actions run"*) ;; *) break ;; esac
    checks_left=$((checks_wait_max - (SECONDS - checks_t0)))
    [ "$checks_left" -gt 0 ] || break
    [ "$checks_poll" -le "$checks_left" ] && sleep "$checks_poll" || sleep "$checks_left"
    checks_waited=$((SECONDS - checks_t0))
  done
  # An approval decided after a wait: another review may have opened threads (or requested changes) on this head meanwhile, so ask again; outdated threads do not count, as in the gate before
  if [ "$checks_rc" -eq 0 ] && [ "$checks_waited" -gt 0 ] && ! python3 "$APPROVE_GATE" threads --repo "$REPO_FULL_NAME" --pr "$PR_NUMBER"; then
    checks_rc=1; checks_why="there are unresolved review threads (or a request for changes) opened while waiting for the checks"
  fi
  if [ "$checks_rc" -eq 0 ]; then
    EVENT=APPROVE
  else
    echo "No approval: checks of ${HEAD}: ${checks_why:-not all green (or could not be read)}: posting a comment"
    CHECKS_WHY="${checks_why:-not all green (or could not be read)}"
  fi
elif [ "$VERDICT" = "approve" ] && [ "$BLOCKERS" -eq 0 ] \
  && printf ' %s ' $REVIEW_APPROVE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
  echo "No approval: ${MAJORS} major remark(s) or the approve-gate said no (approve_ok ${APPROVE_OK})"
  if [ "$MAJORS" -gt 0 ]; then NO_APPROVE_WHY="${MAJORS} major remark(s)"
  else NO_APPROVE_WHY="$(jq -r '(.reasons // []) | join("; ")' "$w/gate.json" 2>/dev/null | head -c 400)" || true; [ -n "$NO_APPROVE_WHY" ] || NO_APPROVE_WHY="${FACTORY_HOLD:-the repository is not set up for approvals (class B)}"; fi
fi
if [ "$EVENT" = COMMENT ] && [ -z "$NO_APPROVE_WHY" ] && [ -n "$CHECKS_WHY" ]; then NO_APPROVE_WHY="checks: ${CHECKS_WHY}"; fi
# An approval only for the commit that was reviewed: ask for the head again right before posting
if [ "$EVENT" = APPROVE ] && [ "$(gh pr view "$PR_NUMBER" --repo "$REPO_FULL_NAME" --json headRefOid -q .headRefOid 2>/dev/null || true)" != "$HEAD" ]; then
  echo "The head of the pull request is not ${HEAD} any more: no approval, posting a comment"
  EVENT=COMMENT
fi
# A person's pin keeps its auto-merge only with the approval that is really posted: called with the intended event here and
# again with the posted one (GitHub may refuse an approval and the review falls back to a comment)
pin_recheck() {
  if [ "$PIN_EXCEPTION" = 1 ] && [ "$GATE" = merge ] && [ "$EVENT" != APPROVE ]; then
    GATE=hold; GATE_NOTE=pinhold; PIN_EXCEPTION=0
    echo "Auto-merge stays off: the pin of a person is not approved by this review (event ${EVENT}, ${NO_APPROVE_WHY:-no approval}); advice only"
  fi
}
# the marker for a held pin is written once a review went through (a failed attempt must not leave it behind)
pin_marker() {
  [ "$GATE_NOTE" != pinhold ] || { echo "PR człowieka (tylko recenzja)" > "${REVIEW_GATE_OUT:-/workspace/out}/needs-human"; } 2>/dev/null || true
}
if [ -n "$COV_MISSING" ] && [ "$EVENT" != REQUEST_CHANGES ]; then NO_APPROVE_WHY="the review did not read the whole diff (part(s) ${COV_MISSING}, see Not reviewed)"; fi
pin_recheck

# CI is red on the reviewed commit: say so under the verdict, whatever the model wrote (the verdict is about the code)
CI_NOTE=""
if [ -s "$w/ci-failures.summary" ] && grep -qE ', [1-9][0-9]* failed' "$w/ci-failures.summary"; then
  CI_NOTE="$(printf '> [!WARNING]\n> **CI is red on this commit** (%s). A verdict of this review does not mean the build is fine: fix the failing checks before merging.' "$(head -n 1 "$w/ci-failures.summary")")"
fi

# Linked issue(s) generated by the factory without human confirmation: flag them in the review body
SPEC_NOTE=""
if [ -s "$w/unconfirmed-factory-issues.txt" ]; then
  spec_list="$(tr -d '\r' < "$w/unconfirmed-factory-issues.txt" | awk 'NF' | paste -sd ', ' - | sed 's/,/, /g')"
  if [ -n "$spec_list" ]; then
    SPEC_NOTE="$(printf '> [!WARNING]\n> **Specification written by an agent, not a person:** Linked issue(s) %s were generated by the factory and not confirmed by a person with write access (`@ai go`). "Match with the issue" checks the diff against those agent-generated criteria, not against a human specification.' "$spec_list")"
  fi
fi

# Body: the report without its Remarks section (they come from findings.json), then the remarks not on a diff line
build_body() { # $1 event, $2 1 = inline comments are posted
  local event="$1" inline="$2" effect why
  case "$event" in
    REQUEST_CHANGES) effect="This review **requests changes**: it found remarks that should be fixed before merging (${BLOCKERS} blocker(s), ${MAJORS} major)." ;;
    APPROVE) effect="This review **approves** the pull request (enabled for this repository)." ;;
    *) if [ "${INTENDED_EVENT:-}" = REQUEST_CHANGES ]; then
         if [ "${OWN_PR_REFUSAL:-0}" = 1 ]; then why="GitHub does not let the factory's App request changes on a pull request of the factory itself"
         else why="GitHub did not accept a review requesting changes here (for example on a pull request of the factory itself)"; fi
         effect="**The verdict is that changes are needed** (${BLOCKERS} blocker(s), ${MAJORS} major remark(s)), but ${why}, so it is posted as a comment. The remarks stand and must be fixed before merging.$([ "$MODE" != auto ] || echo " Auto-merge is held by the factory.")"
       elif [ "$VERDICT" = "request_changes" ]; then effect="**The verdict is that changes are needed**, but no remark is verified as a blocker or major, so this is a comment; the remarks stand."
         [ "$NOREMARK" != 1 ] || effect="**The verdict is that changes are needed, but the reviewer listed no remark to fix**, so there is nothing to show inline. Treat it as a comment and run \`@ai review\` again if it matters."
       else effect="This review neither approves nor blocks the pull request."
         [ -z "$NO_APPROVE_WHY" ] || effect="${effect} **Why no approval:** $(printf '%s' "$NO_APPROVE_WHY" | tr '\n' ' ' | sed 's/[<>`]//g')."; fi ;;
  esac
  if [ "$MODE" = auto ]; then
    printf '%s\n## Independent review before auto-merge\n\n' "$MARKER"
    printf '_Commit %s, reviewed by %s on a fresh clone, with only the linked issue as context; the code was written by %s.%s Read-only: the factory changed nothing on this branch._ %s\n\n' \
      "$HEAD" "$ENGINE" "${IMPL:-unknown}" \
      "$([ -n "$IMPL" ] && [ "${ENGINE%% *}" = "$IMPL" ] && echo " Same engine as the implementation (the other one was not available), so this review is less independent.")" "$effect"
    gate_text
  elif [ "$MODE" = observe ]; then
    printf '%s\n## Automated review\n\n' "$MARKER"
    printf '_Automatic review of this pull request, commit %s, by %s. Read-only: the factory changed nothing on this branch._ %s\n\n' "$HEAD" "$ENGINE" "$effect"
  else
    printf '%s\n## Automated review\n\n' "$MARKER"
    printf '_Requested by @%s. Commit %s, reviewed by %s. Read-only: the factory changed nothing on this branch._ %s\n\n' \
      "$COMMENT_AUTHOR" "$HEAD" "$ENGINE" "$effect"
  fi
  [ -z "$CI_NOTE" ] || printf '%s\n\n' "$CI_NOTE"
  [ -z "$SPEC_NOTE" ] || printf '%s\n\n' "$SPEC_NOTE"
  if [ "$STRUCTURED" = 1 ]; then
    awk '/^#+[[:space:]]+Remarks[[:space:]]*$/ { skip = 1; next } skip && /^#+[[:space:]]/ { skip = 0 } !skip' "$w/out/review.md" | head -c 50000
    printf '\n### Remarks\n'
    jq -r --argjson inline "$inline" '
      .findings as $f
      | ($f | map(select(.inline and $inline == 1)) | length) as $n
      | ($f | map(select((.inline and $inline == 1) | not))) as $rest
      | (if $n > 0 then "\($n) remark(s) are inline comments on the diff.\n" else "" end)
        + (if ($rest | length) > 0 then
             ($rest | to_entries | map("\(.key + 1). **\(.value.severity)** `\(.value.path):\(.value.line)`: \(.value.body)"
               + (if (.value.quote // "") != "" and .value.verified then "\n   > `\(.value.quote | gsub("`"; "\u02cb"))`" else "" end)) | join("\n")) + "\n"
           elif $n == 0 then "_No remarks._\n" else "" end)' "$w/findings.json" | head -c 15000
  else
    head -c 60000 "$w/out/review.md"
  fi
}
comments_json() {
  jq '[.findings[] | select(.inline) | {path, line, side: "RIGHT", body: "**\(.severity)**: \(.body)"}]' "$w/findings.json"
}
post_review() { # $1 event, $2 inline 1/0
  # the body says what happens to the merge: for a person's pin that is only on with an approval, so decide it for the event tried
  local keep_gate="$GATE" keep_note="$GATE_NOTE" keep_pin="$PIN_EXCEPTION" keep_event="$EVENT"
  EVENT="$1"; pin_recheck
  build_body "$1" "$2" > "$w/review-body.md"
  # Tokens and time of the review (usage-footer.sh, reads $w/out/agent-tasks.jsonl)
  if [ -f "${AGENT_CONFIG_DIR:-/config}/usage-footer.sh" ]; then
    ( source "${AGENT_CONFIG_DIR:-/config}/usage-footer.sh" && usage_footer review ) >> "$w/review-body.md" || true
  fi
  # An approval carries the patch-id of what it approved, so a later run can carry it over to an identical change (N1)
  if [ "$1" = APPROVE ] && [ -n "${PATCH_ID:-}" ]; then printf '\n<!-- factory:approved-patch-id:%s -->\n' "$PATCH_ID" >> "$w/review-body.md"; fi
  if [ "$2" = 1 ]; then comments_json; else echo '[]'; fi > "$w/review-comments.json"
  # The request goes through a file (not stdin): gh-retry repeats a call only when its input can be read again
  jq -n --arg sha "$HEAD" --arg event "$1" --rawfile body "$w/review-body.md" --slurpfile c "$w/review-comments.json" \
    '{commit_id: $sha, event: $event, body: $body} + (if ($c[0] | length) > 0 then {comments: $c[0]} else {} end)' \
    > "$w/review-req.json"
  local rc=0
  gh api -X POST "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews" --input "$w/review-req.json" > "$w/review-posted.json" 2> "$w/review-err.txt" || rc=$?
  cat "$w/review-err.txt" >&2
  if [ "$rc" -ne 0 ] && is_net_fault "$w/review-err.txt"; then NET_FAULT=1; fi
  # an attempt that was not posted decides nothing: the hold of a pin is committed for the event that went through
  [ "$rc" -eq 0 ] || { GATE="$keep_gate"; GATE_NOTE="$keep_note"; PIN_EXCEPTION="$keep_pin"; EVENT="$keep_event"; }
  return "$rc"
}

# Acts on GATE after the review is posted ($1: id for the name of the fix run). Never fails the step: what it could not
# do is said in a PR comment, and auto-merge stays off.
apply_gate() {
  local fix_id="$1" now payload
  [ -n "$GATE" ] || return 0
  now="$(gh pr view "$PR_NUMBER" --repo "$REPO_FULL_NAME" --json state,isDraft,headRefOid,baseRefName,title 2>/dev/null || echo '{}')"
  if [ "$GATE" = merge ]; then
    if [ "$(jq -r .state <<<"$now")" != OPEN ] || [ "$(jq -r .isDraft <<<"$now")" = true ]; then
      echo "Pull request is no longer open or is a draft: auto-merge not enabled"
    elif [ "$(jq -r .headRefOid <<<"$now")" != "$HEAD" ]; then
      echo "New commits since the reviewed ${HEAD}: auto-merge not enabled"
      gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" --body "Auto-merge stays off: the branch got new commits after the independent review of \`${HEAD:0:7}\`. Merge by hand or comment \`@ai review\`." >/dev/null || true
    elif gh pr merge "$PR_NUMBER" --repo "$REPO_FULL_NAME" --auto --merge --match-head-commit "$HEAD"; then
      echo "auto-merge enabled for ${HEAD}"
    else
      echo "auto-merge could not be enabled"
      gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" --body "The independent review found no blocker, but auto-merge could not be enabled; merge by hand." >/dev/null || true
    fi
    return 0
  fi
  # fix / hold: never leave auto-merge on (someone may have turned it on meanwhile)
  # a person's pull request: their auto-merge setting is theirs, except for a pin (the factory may have enabled it there)
  [ "$GATE_NOTE" != human ] || return 0
  if gh pr merge "$PR_NUMBER" --repo "$REPO_FULL_NAME" --disable-auto >/dev/null 2>&1; then echo "auto-merge disabled"
  elif [ "$GATE_NOTE" = pinhold ] && [ "$(gh pr view "$PR_NUMBER" --repo "$REPO_FULL_NAME" --json autoMergeRequest -q '.autoMergeRequest != null' 2>/dev/null || echo true)" != false ]; then
    # only when a request is (or may be) still there: with none, the failed disable is the normal case
    echo "auto-merge of the held pin could not be withdrawn"
    gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" --body "The factory could not withdraw an auto-merge of this pin that it may have requested earlier. Check the pull request by hand." >/dev/null || true
  fi
  [ "$GATE" = fix ] || return 0
  # shellcheck disable=SC1091
  if ! . "${AGENT_CONFIG_DIR:-/config}/factory-event.sh"; then
    gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" --body "The automatic fix round for the independent review could not be started. Comment \`@ai\` with what to fix, or fix it by hand." >/dev/null || true
    return 0
  fi
  # One-pod review: this pod has no way to the event listener, a later task sends it (factory_send_review_fix)
  if [ -n "${FACTORY_EVENT_OUTBOX:-}" ]; then
    jq -cn --arg id "$fix_id" --arg url "$URL" --arg title "$(jq -r '.title // "" | .[0:120]' <<<"$now")" \
      --arg base "$(jq -r '.baseRefName // "master"' <<<"$now")" --arg round "$ROUND" --arg max "$AUTO_REVIEW_FIX_ROUNDS" \
      '{id: $id, url: $url, title: $title, base: $base, round: $round, max: $max}' > "$FACTORY_EVENT_OUTBOX"
    echo "fix round ${ROUND} of ${AUTO_REVIEW_FIX_ROUNDS} left for send-event"
    return 0
  fi
  payload="$(jq -cn --arg repo "$REPO_FULL_NAME" --arg n "$PR_NUMBER" --arg id "$fix_id" --arg url "$URL" \
    --arg title "$(jq -r '.title // ""' <<<"$now")" --arg base "$(jq -r '.baseRefName // "master"' <<<"$now")" \
    --arg body "$(review_fix_body "$URL" "$ROUND" "$AUTO_REVIEW_FIX_ROUNDS")" \
    '{repository: {full_name: $repo, clone_url: "https://github.com/\($repo).git", default_branch: $base},
      pull_request: {number: ($n | tonumber), title: $title}, review: {id: $id, html_url: $url},
      comment_body: $body}')"
  if factory_event factory_review_fix "$payload"; then
    echo "fix round ${ROUND} of ${AUTO_REVIEW_FIX_ROUNDS} requested"
  else
    gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" --body "The automatic fix round for the independent review could not be started. Comment \`@ai\` with what to fix, or fix it by hand." >/dev/null || true
  fi
}

# Class B: the AI opinion as its own comment (marker factory:advice), updated in place. The facts come from the gate,
# the text of the model is sanitized and cut to 2 kB there. Never fails the step; fix agents skip this comment.
post_advice() {
  [ "$CLASS" = B ] && [ "$GATE_NOTE" != gatefail ] || return 0
  python3 "$APPROVE_GATE" advice --gate "$w/gate.json" --review-json "$w/out/review.json" --findings "$w/findings.json" \
    --repo "$REPO_FULL_NAME" --clone "$w/repo" --out "$w/advice.md" || { echo "Could not build the advice comment"; return 0; }
  # the advice quotes model text: no forged marker in it (its own marker is written by the builder as the first line and is kept)
  { head -n 1 "$w/advice.md"; tail -n +2 "$w/advice.md" | sed 's/<!--/\&lt;!--/g'; } > "$w/advice.scrubbed" && mv "$w/advice.scrubbed" "$w/advice.md"
  local old
  old="$(gh api --paginate "repos/${REPO_FULL_NAME}/issues/${PR_NUMBER}/comments?per_page=100" \
    --jq '.[] | select(.user.type == "Bot" and (.body | contains("<!-- factory:advice -->"))) | .id' 2>/dev/null | tail -n 1 || true)"
  if [ -n "$old" ]; then
    jq -n --rawfile body "$w/advice.md" '{body: $body}' | gh api -X PATCH "repos/${REPO_FULL_NAME}/issues/comments/${old}" --input - >/dev/null \
      && echo "Updated the advice comment ${old}" || echo "Could not update the advice comment"
  else
    jq -n --rawfile body "$w/advice.md" '{body: $body}' | gh api -X POST "repos/${REPO_FULL_NAME}/issues/${PR_NUMBER}/comments" --input - >/dev/null \
      && echo "Posted the advice comment" || echo "Could not post the advice comment"
  fi
}

# GitHub refuses to approve or request changes on a pull request of the App itself (factory PRs), and a line it does
# not accept fails the whole review: fall back to a comment, then to a review without inline comments.
INTENDED_EVENT="$EVENT"
POSTED=""
for attempt in "${EVENT} 1" "COMMENT 1" "${EVENT} 0" "COMMENT 0"; do
  case " ${POSTED_TRIED:-} " in *" ${attempt/ /:} "*) continue ;; esac
  POSTED_TRIED="${POSTED_TRIED:-} ${attempt/ /:}"
  if post_review ${attempt}; then POSTED="$attempt"; break; fi
  if [ "${attempt% *}" = REQUEST_CHANGES ] && grep -qi "own pull request" "$w/review-err.txt" 2>/dev/null; then OWN_PR_REFUSAL=1; fi
  # GitHub unreachable: the other forms would fail the same way (or post a poorer review once it is back). Fail the step with the
  # marker, so that the run is classed network and resumed; the complete review is published by the resumed run (asf#752).
  if [ "${NET_FAULT:-0}" = 1 ]; then mark_net_error "gh api reviews"; echo "GitHub unreachable: the review is not published; the run is resumed"; exit 1; fi
  echo "Review refused (event ${attempt% *}, inline comments ${attempt#* }); trying the next fallback"
done
if [ -z "$POSTED" ] && [ "$(gh api "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}" --jq .state 2>/dev/null || true)" = closed ]; then
  echo "Pull request is closed; the review is not published"; exit 0
fi
if [ -z "$POSTED" ]; then
  # Last resort: the report as a plain PR comment. Older reviews stay as they are.
  echo "GitHub refused every form of the review; posting the report as a PR comment"
  EVENT=COMMENT; pin_recheck
  build_body COMMENT 0 > "$w/review-body.md"
  jq -n --rawfile body "$w/review-body.md" '{body: $body}' > "$w/comment-req.json"
  if ! gh api -X POST "repos/${REPO_FULL_NAME}/issues/${PR_NUMBER}/comments" --input "$w/comment-req.json" > "$w/comment-posted.json" 2> "$w/comment-err.txt"; then
    cat "$w/comment-err.txt" >&2
    if is_net_fault "$w/comment-err.txt"; then mark_net_error "gh api comments"; fi
    exit 1
  fi
  URL="$(jq -r .html_url "$w/comment-posted.json")"; echo "Posted the report as a comment: ${URL}"
  post_advice
  pin_marker
  apply_gate "c$(jq -r .id "$w/comment-posted.json")"
  exit 0
fi
EVENT="${POSTED% *}"
pin_recheck
pin_marker
URL="$(jq -r .html_url "$w/review-posted.json")"
NEW_ID="$(jq -r .id "$w/review-posted.json")"
echo "Posted ${EVENT} review: ${URL}"
post_advice
apply_gate "$NEW_ID"

# Earlier reviews of the factory on this pull request, listed after posting so that an overlapping run is seen too
gh api --paginate "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews?per_page=100" \
  --jq ".[] | select(.user.type == \"Bot\" and (.body | contains(\"${MARKER}\"))) | {id, state, body}" \
  | jq -s --argjson new "$NEW_ID" '[.[] | select(.id < $new)]' > "$w/old-reviews.json" \
  || { echo "Could not list earlier reviews; nothing superseded"; echo '[]' > "$w/old-reviews.json"; }

# Supersede the older reviews: dismiss a verdict, fold the body, hide its inline comments as outdated
jq -c '.[]' "$w/old-reviews.json" | while IFS= read -r old; do
  id="$(jq -r .id <<<"$old")"; state="$(jq -r .state <<<"$old")"
  if [ "$state" = CHANGES_REQUESTED ] || [ "$state" = APPROVED ]; then
    # Keep the marker of a review whose verdict could not be dismissed (e.g. branch protection restricts dismissals),
    # so the next run finds it and tries again.
    gh api -X PUT "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews/${id}/dismissals" \
      -f message="Superseded by a newer automated review: ${URL}" -f event=DISMISS >/dev/null \
      || { echo "Could not dismiss review ${id}; left as it is"; continue; }
  fi
  # Hide its inline comments first; the body keeps the marker until that worked, so a later run retries the rest
  done_ok=1
  nodes="$(gh api --paginate "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews/${id}/comments?per_page=100" --jq '.[].node_id')" \
    || { nodes=""; done_ok=0; echo "Could not list the comments of review ${id}"; }
  for node in $nodes; do
    gh api graphql -f query='mutation($id: ID!) { minimizeComment(input: {subjectId: $id, classifier: OUTDATED}) { clientMutationId } }' \
      -f id="$node" >/dev/null || { done_ok=0; echo "Could not hide comment ${node}"; }
  done
  if [ "$done_ok" != 1 ]; then echo "Review ${id} only partly superseded; the next run retries"; continue; fi
  jq -r --arg url "$URL" --arg m "$MARKER" \
    '"<!-- factory:review-superseded -->\n_Superseded by [a newer automated review](\($url))._\n\n<details><summary>Previous review</summary>\n\n" + (.body | gsub($m; "")) + "\n</details>\n"' \
    <<<"$old" > "$w/old-body.md"
  jq -n --rawfile body "$w/old-body.md" '{body: $body}' \
    | gh api -X PUT "repos/${REPO_FULL_NAME}/pulls/${PR_NUMBER}/reviews/${id}" --input - >/dev/null \
    || { echo "Could not update review ${id}"; continue; }
  echo "Superseded review ${id} (${state})"
done
