#!/usr/bin/env bash
# State labels as a mirror (switch `mirror`, ConfigMap reconcile-mode): the bot keeps exactly one ai:* state label on
# every task's issue and on its pull request, derived from the runs, their outcomes (task Lease) and GitHub. People own
# ai:backlog, ai:triage and ai:queued (input.sh, Lease ai-factory/human): such a state wins until a run of the task is
# requested after it. Sourced by reconcile.sh; needs gapi_get, header, backoff, budget_take, kapi, tl_write,
# task_lease_name, mode, STATE, ns, TASK_OF_FILE.
#   ai:backlog      set by a person (wins over waiting / working runs and resumes: they are being stopped)
#   ai:triage       set by a person, or the description changed after ai:queued accepted it (Powód: opis zmieniony)
#   ai:queued       set by a person (until its run starts), or a run waits (PipelineRunPending: the dispatcher has no
#                   slot yet, or ai-factory/not-before) or a resume is scheduled (Powód: w kolejce / wznowienie /
#                   czeka na limit do <time>)
#   ai:working      a run is released and works (not pending, not waiting for an engine slot: Powód "czeka na slot silnika")
#   ai:review       the last run opened / pushed to a pull request that is open and waits for a review
#   ai:merge        that pull request has auto-merge on, or it is approved on its head and GitHub calls it clean, or the factory's
#                   review found no blocker and only the repository's opt-in keeps auto-merge off (Powód: czeka na merge człowieka)
#   ai:done         the issue was closed as completed (and no pull request of it is open), or its pull request merged; closed as not planned / duplicate:
#                   ai:done with Powód "anulowane"
#   ai:needs-human  questions to the author, a failure without a resume, a cancelled run, or the pull request closed
#                   without a merge while the issue is open (Powód: "PR zamknięty"), or a review of the head commit requests
#                   changes and no run works on it (Powód: "recenzja: wymagane zmiany"; quiet, no ping)
# Entering ai:needs-human posts a new comment with a transition marker and assigns NEEDS_HUMAN_ASSIGNEE; once a day a
# digest of the tasks in it goes to NEEDS_HUMAN_DIGEST_ISSUE (mirror_digest).
# Writes: only on a change, 30 s after the wanted label settled (debounce; ai:backlog and ai:done at once), at most MIRROR_PER_TICK transitions a tick
# (tasks never mirrored before: at most MIRROR_ADOPT_PER_TICK), each one GraphQL request with all its label mutations
# (issue and pull request), within the shared write budget (gh-budget.sh). Before it: the intent goes to the task Lease
# (ai-factory/mirror-intent, finished by the next tick if the request dies half way) and the issue's labels are read
# again (a change since the tick read skips the write). After it: ai-factory/mirror on the Lease, and the write in
# MIRROR_ECHO_FILE (target, label, time, w for a label write of mirror_write) so the input step can tell the bot's own label events from people's.
# observe: logs every transition it would write, writes nothing.

MIRROR_LABELS="ai:backlog ai:triage ai:queued ai:working ai:review ai:merge ai:done ai:needs-human"
# A pull request is a partial change when its body carries the marker of pr_body, or its first reference (in the part before the first heading when that part has one: the header the factory writes, not the summary that may quote another keyword; a body whose preamble has none is read whole) is `Refs #N` that no closing keyword (Closes/Fixes/Resolves, any case) names: a person
# or another tool that edited the description (mm 2026-12-22: 7 factory PRs rewritten to `Refs` without the marker) must not make the
# merge of a partial change look like a finished task (ai:done).
MIRROR_PARTIAL_DEF='def partial_body: . as $all | (((split("\n#")[0]) // "") | if test("(?i)\\b(?:refs|close[sd]?|fix(?:e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+#[0-9]") then . else $all end) as $b | ($all | contains("<!-- factory:partial -->")) or (([$b | scan("(?i)\\b(refs|close[sd]?|fix(?:e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+#([0-9]+)")] | .[0]) as $first | $first != null and ($first[0] | ascii_downcase) == "refs" and ($b | test("(?i)\\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+#" + $first[1] + "\\b") | not));'
MIRROR_DEBOUNCE="${MIRROR_DEBOUNCE:-30}"
# A run that only waits between two steps (ai:working -> ai:queued "w kolejce" / "czeka na slot silnika") is written after this many
# seconds of waiting (0 = at once): the pause is mostly shorter, and each flip working -> queued -> working cost 8+ budget writes.
MIRROR_QUEUE_DWELL="${MIRROR_QUEUE_DWELL:-120}"
MIRROR_PER_TICK="${MIRROR_PER_TICK:-30}"
MIRROR_ADOPT_PER_TICK="${MIRROR_ADOPT_PER_TICK:-20}"
MIRROR_IDLE_PER_TICK="${MIRROR_IDLE_PER_TICK:-15}"
# While a run waits or works ("hot" task): fewer idle tasks per tick, and after MIRROR_BUSY_BUDGET seconds only the hot ones are
# still taken (the rest next tick): a full pass took 40-65 s and held ai:queued / ai:working back by a whole tick
MIRROR_IDLE_PER_TICK_BUSY="${MIRROR_IDLE_PER_TICK_BUSY:-3}"
MIRROR_BUSY_BUDGET="${MIRROR_BUSY_BUDGET:-20}"
# While a run works: open-PR tasks (ai:review / ai:merge) taken per pass from their own cursor, exempt from the busy budget
MIRROR_OPEN_PER_TICK="${MIRROR_OPEN_PER_TICK:-2}"
MIRROR_ECHO_FILE="${MIRROR_ECHO_FILE:-/shared/mirror-echo.log}"
MCACHE="$STATE/mcache"
mkdir -p "$MCACHE" "$STATE/mirror"

# mirror_label_color NAME: the colour of a state label when it has to be created
mirror_label_color() {
  case "$1" in
    ai:backlog) echo ededed ;; ai:triage) echo c5def5 ;; ai:queued) echo bfd4f2 ;; ai:working) echo fbca04 ;;
    ai:review) echo 0e8a16 ;; ai:merge) echo 5319e7 ;; ai:done) echo 0b6e1f ;; ai:needs-human) echo d93f0b ;;
  esac
}

# A GitHub request takes most of a second (0.73 s measured 2026-12-08, 54 of them one after another made a round of 50 s):
# the conditional GETs the round will most likely make are sent MIRROR_PARALLEL at a time before it (mirror_prefetch) and
# taken by mget, once each; a second read (before a write) and anything not guessed go to GitHub as before.
MIRROR_PARALLEL="${MIRROR_PARALLEL:-6}"
pre_file() { printf '%s/pre/%s' "$STATE" "$(printf '%s %s' "$1" "$2" | sha256sum | cut -c1-32)"; }
# mget PATH ETAG OUTFILE HEADERFILE: gapi_get, answered from the prefetch when it has this request
mget() {
  local p code
  p="$(pre_file "$1" "$2")"
  if [ -s "$p.code" ]; then
    code="$(cat "$p.code")"
    # Only a real HTTP status is an answer (a failed connection gives 000 or 000000): else asked again
    case "$code" in [1-5][0-9][0-9])
      cp "$p.body" "$3" 2>/dev/null; cp "$p.head" "$4" 2>/dev/null; rm -f "$p".*; echo "$code"; return ;; esac
    rm -f "$p".*
  fi
  gapi_get "$1" "$2" "$3" "$4"
}
# mirror_prefetch TASKS: the requests of the tasks in TASKS, guessed from the cache of the last read of each
mirror_prefetch() {
  local list="$STATE/pre.list" path key etag base n=0 p sha name kind par="$MIRROR_PARALLEL"
  # A bounded positive decimal (08 / 00 would be octal in arithmetic)
  case "$par" in ''|*[!0-9]*|??????*) par=6 ;; *) par=$(( 10#$par )); [ "$par" -ge 1 ] && [ "$par" -le 32 ] || par=6 ;; esac
  rm -rf "$STATE/pre"; mkdir -p "$STATE/pre"
  : > "$list"
  # Only what the round will take: the first MIRROR_PER_TICK tasks, and not the finished ones without a pull request
  # While a run waits or works, only the tasks of runs are prefetched (the finished ones are read live after them): the few idle
  # ones of such a round must not hold the hot ones back
  jq -rn --argjson n "$MIRROR_PER_TICK" '[inputs] as $all
    | ($all | any(.[]; .active or .pending or (.slot_wait // false))) as $hot
    | $all[:$n][]
    | select(($hot | not) or .active or .pending or (.slot_wait // false))
    | select(((.mirror // "") | split(" ")[0]) != "ai:done" or .active or .pending or ((.prs // []) | length) > 0)
    | .task as $t | "issues \($t)", (.prs[]? | "pulls \(.)")' "$1" 2>/dev/null | while read -r kind key; do
    [ -z "${FACTORY_REPOS:-}" ] || [[ " $FACTORY_REPOS " == *" ${key%#*} "* ]] || continue
    base="$MCACHE/$(printf '%s' "${key%#*}_${kind}_${key##*#}" | tr '/' '_')"
    echo "repos/${key%#*}/${kind}/${key##*#} $(cat "$base.etag" 2>/dev/null)" >> "$list"
    if [ "$kind" = issues ] && [ "$(jq -r '.is_pr' "$base.json" 2>/dev/null)" = true ]; then
      kind=pulls; base="$MCACHE/$(printf '%s' "${key%#*}_pulls_${key##*#}" | tr '/' '_')"
      echo "repos/${key%#*}/pulls/${key##*#} $(cat "$base.etag" 2>/dev/null)" >> "$list"
    fi
    [ "$kind" = pulls ] && [ "$(jq -r '.state' "$base.json" 2>/dev/null)" = open ] || continue
    base="$MCACHE/$(printf '%s' "${key%#*}_reviews_${key##*#}" | tr '/' '_')"
    echo "repos/${key%#*}/pulls/${key##*#}/reviews?per_page=100 $(cat "$base.etag" 2>/dev/null)" >> "$list"
    # The first gate check of mirror_gate on the head commit
    sha="$(jq -r '.head_sha // ""' "$MCACHE/$(printf '%s' "${key%#*}_pulls_${key##*#}" | tr '/' '_').json" 2>/dev/null)"
    name="${MIRROR_GATE_CHECKS-Maintainer Gate}"; name="${name%%,*}"
    [ -n "$sha" ] && [ -n "$name" ] || continue
    base="$MCACHE/$(printf '%s' "${key%#*}_gate_${sha}_${name}" | tr '/ ' '__')"
    echo "repos/${key%#*}/commits/${sha}/check-runs?check_name=$(jq -rn --arg n "$name" '$n | @uri') $(cat "$base.etag" 2>/dev/null)" >> "$list"
  done
  # The same request twice would be written by two jobs at once: once each, in order
  awk '!seen[$0]++' "$list" > "$list.u" && mv "$list.u" "$list"
  # In a subshell: its wait is for these requests only, not for the other background loops of reconcile
  ( while read -r path etag; do
      p="$(pre_file "$path" "$etag")"
      { gapi_get "$path" "$etag" "$p.body" "$p.head" > "$p.tmp" && mv "$p.tmp" "$p.code"; } &
      n=$((n + 1))
      # After a batch: GitHub asked to wait (403 / 429) -> no further batch
      if [ $(( n % par )) -eq 0 ]; then wait; grep -qlE '^(403|429)$' "$STATE"/pre/*.code 2>/dev/null && break; fi
    done < "$list"; wait )
  # A rate limit answer of a request nobody takes (the round skips the task) must still be heard: back off now
  # (every answer is looked at: a 403 without a rate limit sign is no backoff, and of several the longest wait is kept)
  local until=0 cur
  for p in "$STATE"/pre/*.code; do
    [ -s "$p" ] || continue
    case "$(cat "$p")" in 403|429)
      if backoff "${p%.code}.head" "${p%.code}.body" 2>/dev/null; then
        cur="$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)"; [ "$cur" -le "$until" ] || until="$cur"
      fi ;; esac
  done
  [ "$until" -eq 0 ] || echo "$until" > "$BACKOFF_FILE"
}

# mirror_fetch KIND REPO NUMBER: conditional GET of an issue (KIND issues) or pull request (pulls), reduced into
# $MCACHE/<repo>_<kind>_<nr>.json; prints the file, nothing on an error
mirror_fetch() {
  local kind="$1" repo="$2" number="$3" base code etag
  base="$MCACHE/$(printf '%s' "${repo}_${kind}_${number}" | tr '/' '_')"
  etag="$(cat "$base.etag" 2>/dev/null)"
  code="$(mget "repos/${repo}/${kind}/${number}" "$etag" "$STATE/m.json" "$STATE/m.headers")"
  case "$code" in
    200)
      jq -c --arg sha "$(mirror_issue_sha "$STATE/m.json" 2>/dev/null)" "$MIRROR_PARTIAL_DEF"'{node_id, state, state_reason: (.state_reason // null),
        merged: (.merged // (.pull_request.merged_at != null)), auto_merge: (.auto_merge != null), labels: [.labels[]?.name],
        is_pr: (.pull_request != null or .head != null), head_repo: (.head.repo.full_name // null), head_sha: (.head.sha // null),
        head_ref: (.head.ref // null), base_ref: (.base.ref // null), mergeable_state: (.mergeable_state // null),
        title: (if .head then .title else null end), partial: ((.body // "") | partial_body),
        verify_red: ((.body // "") | contains("<!-- factory:verify-red:start -->")),
        verify_red_self_review: ((.body // "") | contains("<!-- factory:verify-red:cause self-review -->")),
        assignees: [.assignees[]?.login], sha: (if .pull_request == null and .head == null then $sha else null end)}' "$STATE/m.json" > "$base.json" 2>/dev/null || return
      header "$STATE/m.headers" etag > "$base.etag"; echo "$base.json" ;;
    304) [ -s "$base.json" ] && echo "$base.json" ;;
    403|429) backoff "$STATE/m.headers" "$STATE/m.json" || true ;;
    404)
      # No access to the repository (the App is not installed there) or the item is gone: say so once every 6 hours, not every tick
      if [ -z "$(find "$base.404" -mmin -360 2>/dev/null)" ]; then
        echo "mirror: could not read ${repo} ${kind} ${number} (HTTP 404), not repeated for 6 hours" >&2; : > "$base.404"
      fi ;;
    *) echo "mirror: could not read ${repo} ${kind} ${number} (HTTP ${code})" >&2 ;;
  esac
}

# mirror_want FACTS: the wanted state label and its reason, as "<label>\t<reason>" (empty: no opinion, nothing written).
# FACTS: {issue: {state, state_reason, is_pr, merged?, sha}, pr: {state, merged, auto_merge}|null, active, pending, slot_wait,
#         quota_until, now, outcome: {status, pr_url, questions, skipped, failure_class, resume_after, rejected, limit_until}|null,
#         human: {label, at, actor}|null (a person's state not followed by a run yet, input.sh), accepted: <sha>|""}
# A person's state wins over the bot's view of the past (outcome, pull request) until a run of the task starts after it:
# ai:backlog even over waiting runs (they are being stopped) and a scheduled resume; ai:triage / ai:queued until their
# run starts. A description changed after ai:queued accepted it sends the task back to ai:triage (Powód: opis zmieniony).
mirror_want() {
  jq -r '
    def out($l; $r): "\($l)\t\($r)";
    . as $f | ($f.outcome // {}) as $o | ($f.human // {}) as $h
    # A closed issue whose pull request is still open is not done: the pull request is in work, its label follows its own runs
    # An issue with the opt-out `no-auto-dispatch` that only a review of its pull request runs on is not "worked on" by the factory (the person
    # started that review, mm#9096, #9040): no ai:working from it; a run of the issue itself (a person'"'"'s ai:queued / @ai) still is
    | (($f.active // false) and ((($f.review_only // false) and (($f.issue.labels // []) | index("no-auto-dispatch") != null)) | not)) as $act
    | if $f.issue.state == "closed" and (($f.issue.is_pr | not) and $f.pr != null and $f.pr.state == "open" | not) then
        (if $f.issue.is_pr then (if $f.issue.merged then out("ai:done"; "") else out("ai:done"; "anulowane") end)
         elif ($f.issue.state_reason // "completed") == "completed" then out("ai:done"; "")
         else out("ai:done"; "anulowane") end)
      # every released run of the task waits inside its pod for a free engine slot (queue ticket, mirror_slot_waits): not working yet
      elif $act and ($f.slot_wait // false) and ($h.label // "") != "ai:backlog" then out("ai:queued"; "czeka na slot silnika")
      elif $act and ($h.label // "") != "ai:backlog" then out("ai:working"; "")
      elif ($h.label // "") == "ai:backlog" then out("ai:backlog"; "")
      elif $f.pending and ($f.quota_until // 0) > $f.now then out("ai:queued"; "czeka na limit do \($f.quota_until | todate)")
      elif $f.pending then out("ai:queued"; "w kolejce")
      # A scheduled resume / engine limit of the LAST outcome only queues while a resume can still come: a run keyed by a pull request (pr-review-agent,
      # pr-comment-agent) is not resumed once that pull request is merged or closed (resume.sh drops it); a run of the issue still is.
      # No run ever exists then: mm#10274 / #10241 / #10235 stood at ai:queued "czeka na limit do 3.01"
      # for days after the quota failure of a review of their merged Refs PR
      elif ((($f.pr == null or $f.pr.state == "open") or (($o.pipeline // "") | test("^pr-") | not)) and ($o.resume_after // "") != "" and ($o.resume_after | fromdateiso8601? // 0) > ($f.now - 600)) then out("ai:queued"; "wznowienie")
      # An engine limit (too_long): resumed as a waiting run that starts after the limit (resume.sh), not a job for a person
      elif (($f.pr == null or $f.pr.state == "open") or (($o.pipeline // "") | test("^pr-") | not)) and ($o.limit_until // 0) > 0 and $o.limit_until > ($f.now - 600) then out("ai:queued"; "czeka na limit do \([$o.limit_until, $f.now] | max | todate)")
      elif ($f.accepted // "") != "" and ($f.issue.sha // "") != "" and $f.issue.sha != $f.accepted and ($f.issue.is_pr | not)
        then out("ai:triage"; "opis zmieniony")
      elif ($h.label // "") == "ai:triage" or ($h.label // "") == "ai:queued" then out($h.label; "")
      # A merged PR that says `Refs` (partial change, factory:partial) leaves the issue open: not done, a person decides what is left
      elif $f.pr != null and $f.pr.merged and ($f.pr.partial // false) then out("ai:needs-human"; "częściowo: reszta zadania otwarta")
      elif $f.pr != null and $f.pr.merged then out("ai:done"; "")
      elif $f.pr != null and $f.pr.state == "closed" then out("ai:needs-human"; "PR zamknięty")
      # A plan that waits for @ai go, or one that needs new planning (the approval failed twice): a person has to act, but
      # nobody is pinged (quiet: the outcome says so, mirror_needs_human has its own text); also after a failed `go` run
      elif ($o.quiet // false) and ($o.needs_human // "") != "" then out("ai:needs-human"; $o.needs_human)
      elif $o.questions then out("ai:needs-human"; "pytania")
      # authorize-author refused the author (no write on the repository, N8): parked, no comment, no assignee, no card
      # (only the run a new issue started: a refused @ai comment of a stranger on another issue parks nothing)
      # Also the park of a webhook run of an issue with no-auto-dispatch (authorize-author): the same reason keeps it off the board (mirror_write, N8)
      elif $o.rejected and ($o.pipeline // "") == "issue-agent" and ($f.issue.is_pr | not) and $f.pr == null then out("ai:backlog"; "autor bez uprawnień")
      elif $o.rejected then (if $f.pr != null and $f.pr.state == "open" then out("ai:review"; "") else empty end)
      elif ($o.status // "") == "failed" then out("ai:needs-human"; "błąd\(if ($o.failure_class // "") != "" then ": \($o.failure_class)" else "" end)")
      elif ($o.status // "") == "cancelled" then out("ai:needs-human"; "run anulowany")
      # Auto-merge is on, but the review of the head still asks for changes (and no run works on it): GitHub does not merge a pull request with a requested-changes
      # review or an open review thread, so ai:merge would promise a merge nobody does (infrastructure 27.12: 8 pull requests stood for days under ai:merge). A person has to answer the remarks.
      elif $f.pr != null and $f.pr.state == "open" and $f.pr.auto_merge and ($f.review // "") == "changes" then out("ai:needs-human"; "recenzja: wymagane zmiany, auto-merge czeka")
      elif $f.pr != null and $f.pr.state == "open" and $f.pr.auto_merge and ($f.review // "") == "stale-changes" then out("ai:needs-human"; "recenzja: zmiany na starszym commicie, auto-merge czeka")
      # Auto-merge is on and the CI is green, but nobody approved the head: GitHub does not merge it (infrastructure 29.12: 11 pull requests under ai:merge, 3 of them over
      # 24 h, "behind" and without an approval; the factory review of a pull request of a person only comments when it has remarks, or the gate says class B). A person has to approve.
      # Only with a green CI (a CI that is still running or red has its own labels) and only where the head is "behind" or "blocked" (not "clean": that one merges itself)
      elif $f.pr != null and $f.pr.state == "open" and $f.pr.auto_merge and ($f.review // "") == "" and ($f.ci_green // "") == "green" and (($f.pr.mergeable_state // "") | IN("behind", "blocked"))
        then out("ai:needs-human"; "auto-merge czeka: brak approve na head\(if ($f.pr.mergeable_state // "") == "behind" then ", gałąź za main" else "" end)")
      elif $f.pr != null and $f.pr.auto_merge then out("ai:merge"; "")
      # The factory verification of the pull request is red (the CAUTION block that verify-build puts on top of the description, pr-body.sh;
      # every later verify run renews or removes it): the label stays until a green verification or a decision of a person, whatever
      # outcome a later review or skipped run left (mm: needs-human was lost in 10 of 14 red runs). A person turning auto-merge on decides (above).
      elif $f.pr != null and $f.pr.state == "open" and ($f.pr.verify_red // false) then out("ai:needs-human"; (if ($f.pr.verify_red_self_review // false) then "self-review: otwarty bloker (build zielony)" else "weryfikacja fabryki czerwona" end))
      # The ci-sweep gave up on this head (the re-run was refused, nothing could be re-run, or the CI did not end in 2 h) and asked a person: keep ai:needs-human
      elif ($f.sweep_terminal // "") == "failed" and $f.pr != null and $f.pr.state == "open" then out("ai:needs-human"; "CI: ponowne uruchomienie nie powiodło się")
      elif ($f.sweep_terminal // "") == "expired" and $f.pr != null and $f.pr.state == "open" then out("ai:needs-human"; "CI nie zakończyło się w 2 h")
      # A person turned auto-merge on: decided. Otherwise a run that left the task to a person (CI, bloker recenzji,
      # konflikt, budżet) or a gate check waiting for one (Maintainer Gate) on the open pull request
      # The independent review found no blocker and the factory keeps auto-merge off for the repository (review-publish, gate optin):
      # nothing is wrong, a person only has to merge. State ai:merge (Powód "czeka na merge człowieka"), not ai:needs-human, so the
      # needs-human list holds only what is stuck
      elif ($o.needs_human // "") == "auto-merge nie jest włączony dla repo" and $f.pr != null and $f.pr.state == "open"
        and ($f.review // "") != "changes" and ($f.review // "") != "stale-changes" and ($f.review // "") != "unknown" and ($f.gate // "") == "" and ($f.conflict // "") != "human"
        then out("ai:merge"; "czeka na merge człowieka")
      elif ($o.needs_human // "") != "" then out("ai:needs-human"; $o.needs_human)
      elif ($f.gate // "") != "" and $f.pr != null and $f.pr.state == "open" then out("ai:needs-human"; $f.gate)
      elif ($f.conflict // "") == "human" and $f.pr != null and $f.pr.state == "open" then out("ai:needs-human"; "konflikt")
      # The comments could not be read: no opinion (the label stays), the sweep may have asked a person
      elif ($f.sweep_terminal // "") == "unknown" and $f.pr != null and $f.pr.state == "open" then empty
      # A fix that changed nothing re-ran the failed CI jobs (infrastructure, flaky): not ai:review, the CI result is not known yet. Held 30 min
      # (a re-run is a few minutes to ~20); then ai:review as for any open PR. A second red CI on the same head is the next `@ai fix`: needs-human.
      elif ($o.ci_rerun // false) and (($o.done // "") | fromdateiso8601? // 0) > ($f.now - 1800) and $f.pr != null and $f.pr.state == "open" then out("ai:working"; "CI uruchomione ponownie")
      # After the hold: CI still red on the head (the re-run failed too, or a newer push is red): a person, never ai:review
      elif ($o.ci_rerun // false) and ($f.ci_red // "") == "red" and $f.pr != null and $f.pr.state == "open" then out("ai:needs-human"; "CI: czerwone po ponownym uruchomieniu")
      # The checks could not be read: no opinion (the label stays), never ai:review on a state that is not known
      elif ($o.ci_rerun // false) and ($f.ci_red // "") == "unknown" and $f.pr != null and $f.pr.state == "open" then empty
      elif $f.pr != null and $f.pr.state == "open" and ($f.review // "") == "changes" then out("ai:needs-human"; "recenzja: wymagane zmiany")
      elif $f.pr != null and $f.pr.state == "open" and ($f.review // "") == "approved" and $f.pr.mergeable_state == "clean" then out("ai:merge"; "")
      # The reviews could not be read: no opinion (the label stays)
      elif $f.pr != null and $f.pr.state == "open" and ($f.review // "") == "unknown" then empty
      elif $f.pr != null and $f.pr.state == "open" then out("ai:review"; "")
      # A triage run that left neither a pull request nor questions: the spec waits for a person to accept it (P4); the
      # requirements run of an issue too big for one run: Triage, Powód "epik"
      elif ($o.status // "") == "succeeded" and ($o.pipeline // "") == "triage-agent" then out("ai:triage"; "")
      elif ($o.status // "") == "succeeded" and ($o.pipeline // "") == "requirements-agent" then out("ai:triage"; "epik")
      # An issue run that succeeded without a pull request or questions (plan gate, nothing to change: the agent left a comment):
      # nothing runs, so not ai:working forever: a person looks at the comment
      elif ($o.status // "") == "succeeded" and ($o.pipeline // "") == "issue-agent" and $f.pr == null and ($o.pr_url // "") == "" and ($f.issue.is_pr | not) then out("ai:needs-human"; "brak zmian")
      else empty end' <<<"$1"
}

# mirror_gate PR_KEY REPO HEAD_SHA [WAITING_ON]: the name of a check of MIRROR_GATE_CHECKS ("Maintainer Gate"; several separated by
# commas) that waits for a person on the head commit of the pull request (check run waiting, or completed as action
# required / failed; one still running counts as nothing yet, unless the task already waits on it: WAITING_ON); empty when none does or on an error. Conditional requests (304 is free), cached per commit.
mirror_gate() {
  local repo="$2" sha="$3" name base code etag
  [ -n "$sha" ] && [ -n "${MIRROR_GATE_CHECKS-Maintainer Gate}" ] || return 0
  while IFS= read -r name; do
    name="$(sed 's/^ *//; s/ *$//' <<<"$name")"; [ -n "$name" ] || continue
    base="$MCACHE/$(printf '%s' "${repo}_gate_${sha}_${name}" | tr '/ ' '__')"
    etag="$(cat "$base.etag" 2>/dev/null)"
    code="$(mget "repos/${repo}/commits/${sha}/check-runs?check_name=$(jq -rn --arg n "$name" '$n | @uri')" "$etag" "$STATE/g.json" "$STATE/g.headers")"
    case "$code" in
      200) jq -c '[.check_runs[]? | {status, conclusion}]' "$STATE/g.json" > "$base.json" 2>/dev/null; header "$STATE/g.headers" etag > "$base.etag" ;;
      304) ;;
      403|429) backoff "$STATE/g.headers" "$STATE/g.json" || true; return 0 ;;
      *) continue ;;
    esac
    if jq -e 'any(.[]; .status == "waiting" or (.status == "completed" and (.conclusion | IN("action_required", "failure"))))' "$base.json" >/dev/null 2>&1; then
      echo "$name"; return 0
    fi
    # Still running (a new push): a task already waiting on this gate keeps waiting, no new comment per push
    if [ "${4:-}" = "$name" ] && jq -e 'any(.[]; .status | IN("queued", "in_progress", "pending", "requested"))' "$base.json" >/dev/null 2>&1; then
      echo "$name"; return 0
    fi
  done < <(tr ',' '\n' <<<"${MIRROR_GATE_CHECKS-Maintainer Gate}")
}

# mirror_review REPO NUMBER HEAD_SHA: the review verdict on the head commit of the pull request, from the latest approving /
# change-requesting review of each reviewer: "changes", "stale-changes" (a change request on an older commit still stands), "approved" or empty (no verdict on this head: it waits for a
# review), "unknown" when GitHub could not be read. A verdict on an older commit does not count. Conditional request.
mirror_review() {
  local repo="$1" n="$2" sha="$3" base code etag
  [ -n "$sha" ] || return 0
  base="$MCACHE/$(printf '%s' "${repo}_reviews_${n}" | tr '/' '_')"
  etag="$(cat "$base.etag" 2>/dev/null)"
  code="$(mget "repos/${repo}/pulls/${n}/reviews?per_page=100" "$etag" "$STATE/r.json" "$STATE/r.headers")"
  case "$code" in
    200) jq -c '[.[] | select(.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED")) | {user: .user.login, state, sha: .commit_id}]' "$STATE/r.json" > "$base.json" 2>/dev/null || { echo unknown; return 0; }
      header "$STATE/r.headers" etag > "$base.etag" ;;
    304) ;;
    403|429) backoff "$STATE/r.headers" "$STATE/r.json" || true; echo unknown; return 0 ;;
    404) return 0 ;;
    *) echo unknown; return 0 ;;
  esac
  # "stale-changes": no change request on this head, but the latest verdict of a reviewer on an older commit is still CHANGES_REQUESTED (a later review was dropped,
  # e.g. by the daily review cap): GitHub keeps blocking the merge until it is dismissed or renewed, also when another reviewer approves the head. Everywhere but the auto-merge rule it counts as no verdict ("").
  jq -r --arg sha "$sha" '[group_by(.user)[] | last] as $l
    | [$l[] | select(.sha == $sha) | .state] as $h
    | if ($h | index("CHANGES_REQUESTED")) then "changes"
      elif ($l | map(.state) | index("CHANGES_REQUESTED")) then "stale-changes"
      elif ($h | index("APPROVED")) then "approved" else "" end' "$base.json" 2>/dev/null || echo unknown
}

# mirror_sweep_terminal REPO NUMBER HEAD_SHA: the ci-sweep gave up on this head and asked a person: a bot comment `<!-- factory:ci-rerun-failed SHA -->` or
# `<!-- factory:ci-rerun-expired SHA -->` (ci-sweep.sh rerun_pending_run, asf#794). Prints "failed", "expired", empty (none) or "unknown" (GitHub could not
# be read: no opinion). Without it the mirror put the label back to ai:working / ai:review and undid the sweep's ai:needs-human. Conditional request.
mirror_sweep_terminal() {
  local repo="$1" n="$2" sha="$3" code page=1 all="[]" cnt
  [ -n "$sha" ] || return 0
  # The comments come oldest first (no sort parameter): all pages are read (a marker can be comment 101 or later). A page that cannot
  # be read is "unknown", never "no marker".
  while [ "$page" -le 10 ]; do
    code="$(gapi_get "repos/${repo}/issues/${n}/comments?per_page=100&page=${page}" "" "$STATE/tm.json" "$STATE/tm.headers")"
    case "$code" in
      200) ;;
      403|429) backoff "$STATE/tm.headers" "$STATE/tm.json" || true; echo unknown; return 0 ;;
      404) echo unknown; return 0 ;;
      *) echo unknown; return 0 ;;
    esac
    all="$(jq -c --slurpfile n "$STATE/tm.json" '. + [$n[0][]? | select(.user.type == "Bot") | .body // "" | match("<!-- factory:(ci-rerun-failed|ci-rerun-expired) ([0-9a-f]{7,40}) -->") | {kind: .captures[0].string, sha: .captures[1].string}]' <<<"$all" 2>/dev/null)" || { echo unknown; return 0; }
    cnt="$(jq 'length' "$STATE/tm.json" 2>/dev/null || echo 0)"
    [ "$cnt" -ge 100 ] || { page=0; break; }
    page=$((page + 1))
  done
  [ "$page" -eq 0 ] || { echo unknown; return 0; }
  jq -r --arg sha "$sha" '[.[] | select(.sha == $sha) | .kind] | if index("ci-rerun-failed") then "failed" elif index("ci-rerun-expired") then "expired" else "" end' <<<"$all" 2>/dev/null || echo unknown
}

# mirror_ci_red REPO HEAD_SHA: "red" when a check run of the head commit (the latest of each name, all pages) ended as failure / timed out
# or a commit status is failure / error, "unknown" when GitHub could not be read (a missing check list is not green), else empty
# (green or still running). Only for a task whose fix re-ran the CI jobs, after the hold of ai:working. The answer is kept for 5 minutes
# per commit. A second red CI cannot start a second automatic ci-fix run (one run name per commit), so the mirror looks at the checks itself.
mirror_ci_red() {
  local repo="$1" sha="$2" base code page=1 all="[]" red=""
  [ -n "$sha" ] || return 0
  base="$MCACHE/$(printf '%s' "${repo}_cired_${sha}" | tr '/ ' '__')"
  if [ -n "$(find "$base.res" -mmin -5 2>/dev/null)" ]; then cat "$base.res"; return 0; fi
  while [ "$page" -le 10 ]; do
    code="$(gapi_get "repos/${repo}/commits/${sha}/check-runs?per_page=100&page=${page}" "" "$STATE/c.json" "$STATE/c.headers")"
    case "$code" in
      200) ;;
      403|429) backoff "$STATE/c.headers" "$STATE/c.json" || true; echo unknown; return 0 ;;
      *) echo unknown; return 0 ;;
    esac
    all="$(jq -c --slurpfile n "$STATE/c.json" '. + [$n[0].check_runs[]? | {name, status, conclusion, at: (.started_at // "")}]' <<<"$all" 2>/dev/null)" || { echo unknown; return 0; }
    [ "$(jq '.check_runs | length' "$STATE/c.json" 2>/dev/null || echo 0)" -ge 100 ] || break
    page=$((page + 1))
  done
  jq -e '[group_by(.name)[] | max_by(.at)] | any(.[]; .status == "completed" and (.conclusion | IN("failure", "timed_out", "startup_failure")))' <<<"$all" >/dev/null 2>&1 && red=red
  if [ -z "$red" ]; then
    code="$(gapi_get "repos/${repo}/commits/${sha}/status" "" "$STATE/c.json" "$STATE/c.headers")"
    case "$code" in
      200) jq -e 'any(.statuses[]?; .state | IN("failure", "error"))' "$STATE/c.json" >/dev/null 2>&1 && red=red ;;
      403|429) backoff "$STATE/c.headers" "$STATE/c.json" || true; echo unknown; return 0 ;;
      *) echo unknown; return 0 ;;
    esac
  fi
  printf '%s' "$red" > "$base.res"
  printf '%s' "$red"
  return 0
}

# mirror_ci_green REPO HEAD_SHA: "green" when the head commit has at least one check run, the latest of each name has completed as success /
# neutral / skipped, and no commit status is failure / error / pending; empty when anything is running, red, missing or could not be read
# (no opinion). Kept for 5 minutes per commit. Only asked for a pull request that has auto-merge on and no approval of its head.
mirror_ci_green() {
  local repo="$1" sha="$2" base code page=1 all="[]" green=""
  [ -n "$sha" ] || return 0
  base="$MCACHE/$(printf '%s' "${repo}_cigreen_${sha}" | tr '/ ' '__')"
  if [ -n "$(find "$base.res" -mmin -5 2>/dev/null)" ]; then cat "$base.res"; return 0; fi
  while [ "$page" -le 10 ]; do
    code="$(gapi_get "repos/${repo}/commits/${sha}/check-runs?per_page=100&page=${page}" "" "$STATE/c.json" "$STATE/c.headers")"
    case "$code" in
      200) ;;
      403|429) backoff "$STATE/c.headers" "$STATE/c.json" || true; return 0 ;;
      *) return 0 ;;
    esac
    all="$(jq -c --slurpfile n "$STATE/c.json" '. + [$n[0].check_runs[]? | {name, status, conclusion, at: (.started_at // "")}]' <<<"$all" 2>/dev/null)" || return 0
    [ "$(jq '.check_runs | length' "$STATE/c.json" 2>/dev/null || echo 0)" -ge 100 ] || break
    page=$((page + 1))
  done
  if jq -e 'length > 0 and ([group_by(.name)[] | max_by(.at)] | all(.[]; .status == "completed" and (.conclusion | IN("success", "neutral", "skipped"))))' <<<"$all" >/dev/null 2>&1; then
    code="$(gapi_get "repos/${repo}/commits/${sha}/status" "" "$STATE/c.json" "$STATE/c.headers")"
    case "$code" in
      200) jq -e 'any(.statuses[]?; .state | IN("failure", "error", "pending")) | not' "$STATE/c.json" >/dev/null 2>&1 && green=green ;;
      403|429) backoff "$STATE/c.headers" "$STATE/c.json" || true; return 0 ;;
      *) return 0 ;;
    esac
  fi
  printf '%s' "$green" > "$base.res"
  printf '%s' "$green"
  return 0
}

# mirror_quota_until: epoch until which new runs wait for an engine (the default engine's usage limit used up and no
# usable fallback, as the dispatcher decides), 0 when they do not
mirror_quota_until() {
  local env="${ROUTING_ENV:-/config/routing.env}" def fb capi
  def="$(sed -n 's/^AGENT_ENGINE_DEFAULT=//p' "$env" 2>/dev/null | tail -n1)"; def="${def:-opencode}"
  fb="$(sed -n 's/^LLM_QUOTA_FALLBACK=//p' "$env" 2>/dev/null | tail -n1)"; fb="${fb:-none}"
  capi="$(sed -n 's/^CLAUDE_API_FALLBACK=//p' "$env" 2>/dev/null | tail -n1)"
  [ "$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Fllm-block" "$STATE/blocks.json")" = 200 ] || { echo 0; return; }
  jq -r --arg d "$def" --arg fb "$fb" --arg capi "$capi" --argjson now "$(date +%s)" '
    [.items[] | {key: .metadata.labels["ai-factory/llm-block"], value: (.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0)}
      | select(.value > $now)] | from_entries as $b
    | if ($b[$d] // 0) == 0 then 0
      elif $fb != "none" and $fb != $d and ($b[$fb] // 0) == 0 then 0
      elif $fb == "claude" and $capi == "on" and ($b["claude-api"] // 0) == 0 then 0
      else ([$b[$d], ($b[$fb] // $b[$d])] | min) end' "$STATE/blocks.json" 2>/dev/null || echo 0
}

# mirror_repo_labels REPO: "name id" of the state labels of the repository (GraphQL, cached for an hour); creates the
# missing ones (REST, within the budget). 1 on an error.
mirror_repo_labels() {
  local repo="$1" file l code q
  file="$MCACHE/labels-$(printf '%s' "$repo" | tr '/' '_')"
  if [ -s "$file" ] && [ $(( $(date +%s) - $(stat -c %Y "$file") )) -lt 3600 ] && [ "$(wc -l < "$file")" -ge 8 ]; then cat "$file"; return 0; fi
  q="$(jq -cn --arg o "${repo%/*}" --arg n "${repo#*/}" '{query: "query($o: String!, $n: String!) { repository(owner: $o, name: $n) { labels(first: 100, query: \"ai:\") { nodes { id name } } } }", variables: {o: $o, n: $n}}')"
  code="$(gql "$q" "$STATE/labels.json")"
  [ "$code" = 200 ] || { echo "mirror: could not read the labels of ${repo} (HTTP ${code})" >&2; return 1; }
  jq -r '.data.repository.labels.nodes[] | "\(.name) \(.id)"' "$STATE/labels.json" > "$file.tmp" 2>/dev/null || return 1
  for l in $MIRROR_LABELS; do
    grep -q "^${l} " "$file.tmp" && continue
    budget_take 1 || { echo "mirror: label ${l} not created in ${repo}: ${BUDGET_WHY}" >&2; return 1; }
    code="$(gapi_post "repos/${repo}/labels" "$(jq -cn --arg n "$l" --arg c "$(mirror_label_color "$l")" '{name: $n, color: $c, description: "AI factory: task state"}')" "$STATE/label.json")"
    case "$code" in
      201) jq -r '"\(.name) \(.node_id)"' "$STATE/label.json" >> "$file.tmp"; echo "$(date -u +%FT%TZ) mirror: created label ${l} in ${repo}" ;;
      *) echo "mirror: could not create label ${l} in ${repo} (HTTP ${code})" >&2; return 1 ;;
    esac
  done
  mv "$file.tmp" "$file"; cat "$file"
}

# curl_bearer TOKEN [curl args]: curl with the Authorization header read from a 0600 temp file (-H @file), so the token never
# shows in the process list (argv); the file is removed right after the call. printf is a builtin: no argv either.
if ! declare -F curl_bearer >/dev/null; then
curl_bearer() {
  local _t="$1" _hf _rc; shift
  _hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s\n' "$_t" > "$_hf" || { rm -f "$_hf"; return 1; }
  curl -q -H @"$_hf" "$@"; _rc=$?
  rm -f "$_hf"; return "$_rc"
}
fi
# gql BODY OUT: GraphQL request; prints the HTTP code (a 200 with errors is reported as 422)
gql() {
  local code
  code="$(curl_bearer "$token" -sS --connect-timeout 10 --max-time 30 -H 'Content-Type: application/json' \
    -D "$STATE/gql.headers" -o "$2" -w '%{http_code}' --data "$1" "${GITHUB_API:-https://api.github.com}/graphql" 2>/dev/null || echo 000)"
  budget_note "$STATE/gql.headers"
  case "$code" in 403|429) backoff "$STATE/gql.headers" "$2" || true ;; esac
  if [ "$code" = 200 ] && jq -e '(.errors // []) | length > 0' "$2" >/dev/null 2>&1; then
    echo "graphql: $(jq -c '.errors' "$2" | cut -c1-300)" >&2; echo 422; return
  fi
  echo "$code"
}
# gapi_post PATH BODY OUT: REST POST; prints the HTTP code
gapi_post() {
  local code
  code="$(curl_bearer "$token" -sS --connect-timeout 10 --max-time 30 -H 'Accept: application/vnd.github+json' \
    -D "$STATE/post.headers" -o "$3" -w '%{http_code}' --data "$2" "${GITHUB_API:-https://api.github.com}/$1" 2>/dev/null || echo 000)"
  budget_note "$STATE/post.headers"
  case "$code" in 403|429) backoff "$STATE/post.headers" "$3" || true ;; esac
  echo "$code"
}

# gapi_req METHOD PATH BODY OUT: REST request with a body (empty: none); prints the HTTP code
gapi_req() {
  local code
  code="$(curl_bearer "$token" -sS --connect-timeout 10 --max-time 30 -X "$1" -H 'Accept: application/vnd.github+json' \
    -D "$STATE/req.headers" -o "$4" -w '%{http_code}' ${3:+--data "$3"} "${GITHUB_API:-https://api.github.com}/$2" 2>/dev/null || echo 000)"
  budget_note "$STATE/req.headers"
  case "$code" in 403|429) backoff "$STATE/req.headers" "$4" || true ;; esac
  echo "$code"
}

# mirror_issue_sha FILE: hash of an issue's title and description (GitHub answer): the description accepted by
# ai:queued (Lease ai-factory/accepted-sha, input.sh) against the one now
mirror_issue_sha() { jq -r '"\(.title // "")\n\(.body // "")"' "$1" | sha256sum | cut -c1-16; }

# mirror_slot_waits OUT: names of the PipelineRuns whose pod waits in the queue for a free engine slot (llm-slot.sh: a live
# ticket Lease llm-q-<engine>-<pod>-<pid>, label ai-factory/llm-queue, renewed while it waits), one per line. The pod comes
# from the ticket holder (<pod>-<pid>), the run from the TaskRun of that pod. Empty on any API error (the run then shows as working).
mirror_slot_waits() {
  : > "$1"
  [ "$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Fllm-queue" "$STATE/mq.json")" = 200 ] || return 0
  [ "$(jq '.items | length' "$STATE/mq.json" 2>/dev/null || echo 0)" -gt 0 ] || return 0
  # All pages (a TaskRun beyond the first 500 would make a waiting run look as working)
  local cont="" page=0 code
  jq -n '{items: []}' > "$STATE/mtr.json"
  while [ "$page" -lt 10 ]; do
    code="$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/taskruns?labelSelector=tekton.dev%2FpipelineRun&limit=500${cont:+&continue=$cont}" "$STATE/mtr.page.json")"
    [ "$code" = 200 ] || return 0
    jq -s '{items: (.[0].items + .[1].items)}' "$STATE/mtr.json" "$STATE/mtr.page.json" > "$STATE/mtr.new" 2>/dev/null && mv "$STATE/mtr.new" "$STATE/mtr.json" || return 0
    cont="$(jq -r '.metadata.continue // empty' "$STATE/mtr.page.json")"; [ -n "$cont" ] || break
    page=$((page + 1))
  done
  jq -r --slurpfile q "$STATE/mq.json" '
    ([$q[0].items[] | select((.spec.holderIdentity // "") != "")
      | select((((.spec.renewTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0) + (.spec.leaseDurationSeconds // 90) + 30) > now)
      | .spec.holderIdentity | sub("-[0-9]+$"; "")]) as $pods
    | [.items[] | select(.status.podName as $p | $p != null and ($pods | index($p)) != null) | .metadata.labels["tekton.dev/pipelineRun"]] | unique[]' \
    "$STATE/mtr.json" >> "$1" 2>/dev/null || : > "$1"
}

# mirror_tasks LEASES RUNS [SLOTWAITS]: one line per task: {task, prs: [<repo>#<nr>], active, pending, slot_wait, outcome, mirror, intent}
mirror_tasks() {
  jq -c -n --slurpfile l "$1" --slurpfile r "$2" --rawfile m "$TASK_OF_FILE" --rawfile sw "${3:-/dev/null}" '
    ($m | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $of
    | ($sw | split("\n") | map(select(length > 0))) as $sws
    | ($r | map(select(.key != null) | . + {task: ($of[.key] // .key)})) as $runs
    | ([$l[] | select(.key != "")] | map({key: .key, value: .}) | from_entries) as $leases
    | (([$runs[].task] + ($leases | keys)) | unique)[] as $t
    | ($leases[$t] // {}) as $lease | (($lease.outcome // "") | fromjson? // null) as $o
    | {task: $t, active: any($runs[]; .task == $t and (.pending | not) and .done == null),
       # Every active run of the task is a review of a pull request (a person'"'"'s `@ai review` of the PR that closes the issue)
       review_only: (any($runs[]; .task == $t and (.pending | not) and .done == null) and all($runs[] | select(.task == $t and (.pending | not) and .done == null); .pipe == "pr-review-agent")),
       pending: any($runs[]; .task == $t and .pending and .done == null),
       slot_wait: ([$runs[] | select(.task == $t and (.pending | not) and .done == null)] as $act
         | ($act | length) > 0 and all($act[]; .name as $n | ($sws | index($n)) != null)),
       not_before: ([$runs[] | select(.task == $t and .pending and .done == null) | .not_before // 0] | max // 0),
       # Numeric order (#9 before #10): unique alone is lexical and puts #10 before #9 (#310)
       prs: ([$of | to_entries[] | select(.value == $t and .key != $t) | .key]
         + ([$o.pr_url // "" | capture("github\\.com/(?<r>[^/]+/[^/]+)/pull/(?<n>[0-9]+)") | "\(.r)#\(.n)"])
         | unique | sort_by(split("#")[1] | tonumber)
         | map(select(startswith(($t | split("#"))[0] + "#")))),
       outcome: $o, mirror: ($lease.mirror // ""), intent: ($lease.intent // ""), accepted: ($lease.accepted // ""),
       conflict: ($lease.conflict // ""), renewed: ($lease.renewed // "")}
    # The state a person set (input.sh: "<label> <epoch> <actor>") until a run of the task is requested after it
    | (($lease.human // "") | split(" ")) as $hv | (($hv[1] // "0") | tonumber? // 0) as $hat
    | . + {human: (if ($hv[0] // "") == "" then null else {label: $hv[0], at: $hat, actor: ($hv[2] // "")} end),
           human_done: (($hv[0] // "") != "" and any($runs[]; .task == $t and ((.requested // .created) | fromdateiso8601? // 0) >= $hat))}' 2>/dev/null \
  | jq -c -s --rawfile m "$TASK_OF_FILE" '
    # One writer per issue / pull request: a key that belongs to another task (a pull request that closes an issue,
    # mapped now or listed among that task'"'"'s pull requests) is mirrored by that task only, never by a Lease of its own
    ($m | split("\n") | map(select(length > 0) | split(" ") | select(.[0] != .[1]) | {key: .[0], value: .[1]}) | from_entries) as $of
    | ([.[] | .task as $t | .prs[] | select(. != $t)] | unique) as $owned
    | .[] | select(($of[.task] // "") == "" and (.task as $t | $owned | index($t) | not))' 2>/dev/null
}

# mirror_stale_prs TASK PRS MODE: PRS (JSON array of reduced pull requests with key, node_id, state, labels) are older pull
# requests of the task that are closed or merged: their state labels other than ai:done are removed (a merged pull request
# keeps ai:working / ai:review otherwise). One GraphQL request, within the budget; observe only logs.
mirror_stale_prs() {
  local task="$1" prs="$2" m="$3" repo="${1%#*}" ids mutations count code
  mutations="$(jq -r '[.[] | select(.state != "open" or .idle == true) | select(any(.labels[]?; startswith("ai:") and . != "ai:done"))] | to_entries[] | .key as $i | .value as $p
    | "\($i)\t\($p.key)\t\($p.node_id)\t\([$p.labels[] | select(startswith("ai:") and . != "ai:done")] | join(","))"' <<<"$prs" 2>/dev/null)"
  [ -n "$mutations" ] || return 0
  if [ "$m" != enforce ]; then echo "$(date -u +%FT%TZ) observe: ${task} stale pull request labels: $(cut -f2,4 <<<"$mutations" | tr '\t\n' ': ' )"; return 0; fi
  ids="$(mirror_repo_labels "$repo")" || return 0
  mutations="$(while IFS=$'\t' read -r i key node labels; do
    rm=""; for l in ${labels//,/ }; do id="$(awk -v l="$l" '$1 == l { print $2 }' <<<"$ids")"; [ -n "$id" ] && rm="${rm:+$rm,}\"$id\""; done
    [ -n "$rm" ] && echo "s$i: removeLabelsFromLabelable(input: {labelableId: \"$node\", labelIds: [$rm]}) { clientMutationId }"
  done <<<"$mutations")"
  [ -n "$mutations" ] || return 0
  count="$(grep -c . <<<"$mutations")"
  budget_take "$count" || { echo "$(date -u +%FT%TZ) mirror: ${task} stale pull request labels wait: ${BUDGET_WHY}"; return 0; }
  code="$(gql "$(jq -cn --arg m "mutation { $(tr '\n' ' ' <<<"$mutations")}" '{query: $m}')" "$STATE/stale.json")"
  [ "$code" = 200 ] || { echo "mirror: ${task} stale pull request labels failed (HTTP ${code})" >&2; return 0; }
  echo "$(date -u +%FT%TZ) mirror: ${task} state labels removed from $count older closed pull request(s)"
  jq -r --arg t "$(date +%s)" '.[] | select(.state != "open" or .idle == true) | . as $p | $p.labels[] | select(startswith("ai:") and . != "ai:done") | "\($p.key) \(.) \($t)"' <<<"$prs" >> "$MIRROR_ECHO_FILE" 2>/dev/null
}

# mirror_sweep_closed MODE: closed and merged pull requests of FACTORY_REPOS that still carry a state label other than ai:done
# (found by GitHub search, so it needs no Lease and no TASK_OF_FILE entry: the pull requests of tasks whose Lease is long gone
# are reached too). Once per MIRROR_SWEEP_EVERY seconds per repository; up to MIRROR_SWEEP_PAGES pages of MIRROR_SWEEP_PER_RUN results, at most MIRROR_SWEEP_PER_RUN
# cleaned per run (the rest next time); the interval starts after a successful search (a failure is retried next tick). Removal is
# mirror_stale_prs (one GraphQL request, within the budget; observe only logs).
MIRROR_SWEEP_EVERY="${MIRROR_SWEEP_EVERY:-900}"
MIRROR_SWEEP_PER_RUN="${MIRROR_SWEEP_PER_RUN:-30}"
MIRROR_SWEEP_PAGES="${MIRROR_SWEEP_PAGES:-3}"
mirror_sweep_closed() {
  local m="$1" repo f q code prs skip
  [ -n "${FACTORY_REPOS:-}" ] || return 0
  skip='[]'  # the mirror writes state labels to open pull requests only, so a closed one never needs to be left alone
  for repo in $FACTORY_REPOS; do
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
    f="$MCACHE/$(printf '%s' "$repo" | tr '/' '_').sweep"
    [ -z "$(find "$f" -mmin -$(( MIRROR_SWEEP_EVERY / 60 )) 2>/dev/null)" ] || continue
    q="$(printf 'repo:%s is:pr is:closed label:"ai:working","ai:queued","ai:review","ai:merge","ai:needs-human","ai:triage","ai:backlog"' "$repo" | jq -sRr '@uri')"
    # Up to MIRROR_SWEEP_PAGES pages: pull requests that are skipped (a live task) come back every run and must not starve the rest
    prs="[]"; page=1
    while [ "$page" -le "$MIRROR_SWEEP_PAGES" ]; do
      code="$(gapi_get "search/issues?q=${q}&per_page=${MIRROR_SWEEP_PER_RUN}&page=${page}" "" "$STATE/sweep.json" "$STATE/sweep.headers")"
      case "$code" in
        200) ;;
        403|429) backoff "$STATE/sweep.headers" "$STATE/sweep.json" || true; return 1 ;;
        *) echo "mirror: sweep of ${repo} failed (HTTP ${code})" >&2; continue 2 ;;
      esac
      prs="$(jq -c --arg r "$repo" --argjson skip "$skip" --argjson acc "$prs" '$acc + [.items[]? | select(.pull_request != null and .state == "closed")
        | {key: "\($r)#\(.number)", node_id, state, labels: [.labels[]?.name]} | select(.key as $k | $skip | index($k) | not)]' "$STATE/sweep.json" 2>/dev/null)"
      [ "$(jq '.items | length' "$STATE/sweep.json" 2>/dev/null || echo 0)" -ge "$MIRROR_SWEEP_PER_RUN" ] || break
      page=$((page + 1))
    done
    : > "$f"
    prs="$(jq -c --argjson n "$MIRROR_SWEEP_PER_RUN" '.[:$n]' <<<"$prs")"
    echo "$(date -u +%FT%TZ) mirror: sweep of ${repo}: $(jq 'length' <<<"${prs:-[]}" 2>/dev/null || echo 0) closed pull request(s) with state labels"
    [ -n "$prs" ] && [ "$prs" != "[]" ] || continue
    mirror_stale_prs "${repo}#sweep" "$prs" "$m"
  done
}

# mirror_sweep_idle MODE: OPEN issues and pull requests of FACTORY_REPOS that carry ai:working or ai:queued although the factory
# has no run for them (a Lease collected long ago, a run that never started): the label says "a run is on it" and no run is.
# Found by GitHub search with updated:<MIRROR_IDLE_HOURS ago (a label write or a comment moves "updated", so a live item is
# never that old), once per MIRROR_SWEEP_EVERY. Items of a task with an active or waiting run (or listed by one) are skipped.
# ai:review is not swept: an open pull request waits for a person in it legitimately. Removal is mirror_stale_prs.
MIRROR_IDLE_HOURS="${MIRROR_IDLE_HOURS:-6}"
mirror_sweep_idle() {
  local m="$1" repo f q code prs skip cutoff page ok
  [ -n "${FACTORY_REPOS:-}" ] || return 0
  # An incomplete run listing would make a waiting run look absent
  [ "${RUNS_OK:-1}" = 1 ] || return 0
  skip="$(jq -sc '[.[] | select((.active // false) or (.pending // false)) | .task, (.prs[]?)]' "$STATE/mtasks.jsonl" 2>/dev/null || echo '[]')"
  skip="$(jq -sc --argjson s "$skip" '$s + [.[] | select(.done == null) | .key]' "$STATE/runs.jsonl" 2>/dev/null || echo "$skip")"
  cutoff="$(date -u -d "-${MIRROR_IDLE_HOURS} hours" +%FT%TZ)"
  for repo in $FACTORY_REPOS; do
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
    f="$MCACHE/$(printf '%s' "$repo" | tr '/' '_').idle"
    [ -z "$(find "$f" -mmin -$(( MIRROR_SWEEP_EVERY / 60 )) 2>/dev/null)" ] || continue
    q="$(printf 'repo:%s is:open label:"ai:working","ai:queued" updated:<%s' "$repo" "$cutoff" | jq -sRr '@uri')"
    # Up to MIRROR_SWEEP_PAGES pages: live items (skipped) come back every run and must not starve the idle ones
    prs="[]"; page=1; ok=1
    while [ "$page" -le "$MIRROR_SWEEP_PAGES" ]; do
      code="$(gapi_get "search/issues?q=${q}&per_page=${MIRROR_SWEEP_PER_RUN}&page=${page}" "" "$STATE/idle.json" "$STATE/idle.headers")"
      case "$code" in
        200) ;;
        403|429) backoff "$STATE/idle.headers" "$STATE/idle.json" || true; return 1 ;;
        *) echo "mirror: idle sweep of ${repo} failed (HTTP ${code})" >&2; ok=0; break ;;
      esac
      prs="$(jq -c --arg r "$repo" --argjson skip "$skip" --argjson acc "$prs" '$acc + [.items[]? | {key: "\($r)#\(.number)", node_id, state: .state, idle: true,
        labels: [.labels[]?.name | select(. == "ai:working" or . == "ai:queued")]} | select((.labels | length) > 0) | select(.key as $k | $skip | index($k) | not)]' "$STATE/idle.json" 2>/dev/null)"
      [ "$(jq '.items | length' "$STATE/idle.json" 2>/dev/null || echo 0)" -ge "$MIRROR_SWEEP_PER_RUN" ] || break
      page=$((page + 1))
    done
    [ "$ok" = 1 ] || continue
    : > "$f"
    prs="$(jq -c --argjson n "$MIRROR_SWEEP_PER_RUN" '.[:$n]' <<<"$prs")"
    echo "$(date -u +%FT%TZ) mirror: idle sweep of ${repo}: $(jq 'length' <<<"${prs:-[]}" 2>/dev/null || echo 0) open item(s) with a state label and no run"
    [ -n "$prs" ] && [ "$prs" != "[]" ] || continue
    mirror_stale_prs "${repo}#idle" "$prs" "$m"
  done
}

# mirror_tick: one round (switch mirror observe or enforce)
mirror_tick() {
  local stale cand m now quota line task repo number facts want label reason f issue_json pr_json pr labels cur n=0 adopted=0 gate conflict \
    targets mutations ids ok t0 t1 hot_any=0 over=0 seen=0
  t0="$(date +%s)"
  # Before the Leases are read: a move recorded from here on is not in them (input_apply)
  : > "$STATE/input.touched"
  m="$(mode mirror)"; [ "$m" = off ] && return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  gh_token || return 1
  task_leases_load_mirror "$STATE/mleases.jsonl" || return 1
  now="$(date +%s)"; quota="$(mirror_quota_until)"
  mirror_slot_waits "$STATE/mslot.txt"
  mirror_tasks "$STATE/mleases.jsonl" "$STATE/runs.jsonl" "$STATE/mslot.txt" > "$STATE/mtasks.all"
  mirror_order "$STATE/mtasks.all" "$now" > "$STATE/mtasks.jsonl"
  jq -se 'any(.[]; .active or .pending or (.slot_wait // false))' "$STATE/mtasks.jsonl" >/dev/null 2>&1 && hot_any=1
  mirror_prefetch "$STATE/mtasks.jsonl"
  # GitHub asked to wait during the prefetch: no round, no fallback requests
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  t1="$(date +%s)"
  while IFS= read -r line; do
    [ "$n" -lt "$MIRROR_PER_TICK" ] || break
    # A run waits or works: past the budget only the hot tasks are taken, the others (first in the next tick) wait
    if [ "$hot_any" = 1 ] && [ $(( $(date +%s) - t0 )) -ge "$MIRROR_BUSY_BUDGET" ] \
       && ! jq -e '.active or .pending or (.slot_wait // false) or (.sweep // false) or ((.mirror // "") | test("^ai:(working|queued)( |$)"))' <<<"$line" >/dev/null 2>&1; then over=1; continue; fi
    task="$(jq -r .task <<<"$line")"; repo="${task%#*}"; number="${task##*#}"
    seen=$((seen + 1))
    pulse
    grep -qxF "$task" "$STATE/input.touched" 2>/dev/null && continue
    # A task of a repository outside FACTORY_REPOS (FACTORY_ALL_REPOS runs): the reconcile token cannot read it, so it is
    # not mirrored (its Lease goes after a day, task-lease.sh); said once every 6 hours
    if [ -n "${FACTORY_REPOS:-}" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then
      f="$MCACHE/$(printf '%s' "$repo" | tr '/' '_').outside"
      [ -n "$(find "$f" -mmin -360 2>/dev/null)" ] || { echo "$(date -u +%FT%TZ) mirror: ${repo} is outside FACTORY_REPOS, its tasks are not mirrored (said once in 6 hours)"; : > "$f"; }
      continue
    fi
    # A person's state followed by a run: the run's state counts from now on
    if [ "$(jq -r .human_done <<<"$line")" = true ] && [ "$m" = enforce ]; then
      tl_write "$task" 'del(.metadata.annotations["ai-factory/human"])' >/dev/null 2>&1 || true
    fi
    # A finished task already mirrored as done is not asked again (its Lease goes after a day), unless it has a pull request:
    # that one may still be open (conditional GETs, 304 is free)
    [ "$(jq -r '.mirror | split(" ")[0]' <<<"$line")" = ai:done ] && [ "$(jq -r '(.active or .pending) or (.prs | length > 0)' <<<"$line")" = false ] && continue
    if [ -z "$(jq -r .mirror <<<"$line")" ]; then
      [ "$adopted" -lt "$MIRROR_ADOPT_PER_TICK" ] || continue
      adopted=$((adopted + 1))
    fi
    issue_json="$(mirror_fetch issues "$repo" "$number")"
    [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
    [ -n "$issue_json" ] || continue
    pr_json="null"; pr=""
    if [ "$(jq -r .is_pr "$issue_json")" = true ]; then
      # The task is a pull request of its own
      f="$(mirror_fetch pulls "$repo" "$number")"; [ -n "$f" ] || continue
      pr_json="$(cat "$f")"
    else
      # Current PR: last open in numeric .prs order, else last merged, else the last one. Rank open > merged > closed so
      # a closed #9 cannot overwrite open/merged #10 (lexical unique put #10 before #9 — #310). Older closed/merged ones
      # only lose their stale state labels (mirror_stale_prs).
      stale="[]"
      for pr in $(jq -r '.prs[]' <<<"$line"); do
        f="$(mirror_fetch pulls "${pr%#*}" "${pr##*#}")"; [ -n "$f" ] || continue
        cand="$(jq -c --arg k "$pr" '. + {key: $k}' "$f")"
        if [ "$pr_json" != null ] \
           && [ "$(jq -r 'if .state == "open" then 2 elif .merged == true then 1 else 0 end' <<<"$cand")" -lt \
                "$(jq -r 'if .state == "open" then 2 elif .merged == true then 1 else 0 end' <<<"$pr_json")" ]; then
          stale="$(jq -c --argjson c "$cand" '. + [$c]' <<<"$stale")"
        else
          [ "$pr_json" != null ] && stale="$(jq -c --argjson c "$pr_json" '. + [$c]' <<<"$stale")"
          pr_json="$cand"
        fi
      done
      mirror_stale_prs "$task" "$stale" "$m"
    fi
    gate=""
    [ "$pr_json" != null ] && [ "$(jq -r '.state' <<<"$pr_json")" = open ] && gate="$(mirror_gate "$(jq -r '.key // empty' <<<"$pr_json")" "$repo" "$(jq -r '.head_sha // empty' <<<"$pr_json")" \
      "$(jq -r '.mirror | if startswith("ai:needs-human ") then ltrimstr("ai:needs-human ") else "" end' <<<"$line")")"
    ci_red=""
    if [ "$pr_json" != null ] && [ "$(jq -r '.state' <<<"$pr_json")" = open ] && [ "$(jq -r '.outcome.ci_rerun // false' <<<"$line")" = true ] \
       && [ "$(date -d "$(jq -r '.outcome.done // empty' <<<"$line")" +%s 2>/dev/null || echo "$now")" -le $((now - 1800)) ]; then
      ci_red="$(mirror_ci_red "$repo" "$(jq -r '.head_sha // empty' <<<"$pr_json")")"
    fi
    sweep_terminal=""
    if [ "$pr_json" != null ] && [ "$(jq -r '.state' <<<"$pr_json")" = open ]; then
      pk="$(jq -r '.key // empty' <<<"$pr_json")"; pk="${pk:-$task}"
      sweep_terminal="$(mirror_sweep_terminal "${pk%#*}" "${pk##*#}" "$(jq -r '.head_sha // empty' <<<"$pr_json")")"
    fi
    # A conflict of the factory's open pull request with its base (conflict.sh); none while a gate waits for a person
    conflict=""
    if [ "$pr_json" != null ] && [ -z "$gate" ] && [ "$(jq -r '"\(.state) \(.mergeable_state)"' <<<"$pr_json")" = "open dirty" ]; then
      conflict="$(conflict_handle "$task" "$(jq -r '.key // empty' <<<"$pr_json")" "$pr_json" "$(jq -r .conflict <<<"$line")" "$m")"
    fi
    review=""; ci_green=""
    if [ "$pr_json" != null ] && [ "$(jq -r '.state' <<<"$pr_json")" = open ]; then
      # The pull request's own key (its repository may differ from the issue's); a PR task has none and is the task itself
      pr="$(jq -r '.key // empty' <<<"$pr_json")"; pr="${pr:-$task}"
      review="$(mirror_review "${pr%#*}" "${pr##*#}" "$(jq -r '.head_sha // empty' <<<"$pr_json")")"
      # CI green only matters for the "auto-merge waits for an approval" label: asked for that case alone (two GitHub reads, kept 5 minutes)
      if [ -z "$review" ] && [ "$(jq -r '.auto_merge // false' <<<"$pr_json")" = true ] && [ "$(jq -r '.mergeable_state // ""' <<<"$pr_json")" = behind -o "$(jq -r '.mergeable_state // ""' <<<"$pr_json")" = blocked ]; then
        ci_green="$(mirror_ci_green "${pr%#*}" "$(jq -r '.head_sha // empty' <<<"$pr_json")")"
      fi
    fi
    facts="$(jq -cn --slurpfile i "$issue_json" --argjson p "$pr_json" --argjson t "$line" --argjson q "${quota:-0}" --argjson now "$now" --arg gate "$gate" --arg conflict "$conflict" --arg ci_red "$ci_red" --arg review "$review" --arg ci_green "$ci_green" --arg sweep_terminal "$sweep_terminal" \
      '{issue: ($i[0] + (if $i[0].is_pr then {merged: ($p.merged // false)} else {} end)),
        pr: $p, active: $t.active, review_only: ($t.review_only // false), pending: $t.pending, slot_wait: ($t.slot_wait // false), quota_until: ([$q, ($t.not_before // 0)] | max), now: $now, outcome: $t.outcome,
        human: (if $t.human_done then null else $t.human end), accepted: ($t.accepted // ""), gate: $gate, conflict: $conflict, ci_red: $ci_red, ci_green: $ci_green, review: $review, sweep_terminal: $sweep_terminal}')"
    want="$(mirror_want "$facts")"
    [ -n "$want" ] || continue
    label="${want%%$'\t'*}"; reason="${want#*$'\t'}"
    # Labels now on the targets: the issue, and the pull request whose label mirrors it
    targets="$(jq -cn --slurpfile i "$issue_json" --argjson p "$pr_json" --arg t "$task" \
      '[{key: $t, id: $i[0].node_id, labels: $i[0].labels}] + (if $p != null and ($i[0].is_pr | not) and $p.state == "open" then [{key: $p.key, id: $p.node_id, labels: $p.labels}] else [] end)')"
    cur="$(jq -r --arg l "$label" '[.[] | select((.labels | map(select(startswith("ai:"))) | sort) != [$l])] | length' <<<"$targets")"
    # Debounce: act only once the wanted label held for MIRROR_DEBOUNCE seconds
    f="$STATE/mirror/$(printf '%s' "$task" | tr '/#' '__')"
    if [ "$(awk '{ print $1 }' "$f" 2>/dev/null)" != "$label" ]; then echo "$label $now" > "$f"; fi
    # Dwell: leaving ai:working for a waiting ai:queued is written only once the wait lasted MIRROR_QUEUE_DWELL (queued -> working stays at once)
    qf="$f.q"
    case "$label${reason:+ $reason}" in "ai:queued w kolejce"|"ai:queued czeka na slot silnika") ;; *) rm -f "$qf" ;; esac
    [ "$cur" -gt 0 ] || { [ "$(jq -r .mirror <<<"$line")" = "$label${reason:+ $reason}" ] || mirror_record "$task" "$label" "$reason" "$m"; continue; }
    if [ "$MIRROR_QUEUE_DWELL" -gt 0 ] && [ -f "$qf" -o -n "$(jq -r '.mirror | select(startswith("ai:working"))' <<<"$line")" ]; then
      case "$label${reason:+ $reason}" in "ai:queued w kolejce"|"ai:queued czeka na slot silnika")
        if [ "$(cut -f1 "$qf" 2>/dev/null)" != "$label${reason:+ $reason}" ]; then printf '%s\t%s\n' "$label${reason:+ $reason}" "$now" > "$qf"; continue; fi
        [ $(( now - $(cut -f2 "$qf") )) -ge "$MIRROR_QUEUE_DWELL" ] || continue ;; esac
    fi
    # A person's state (backlog / triage / queued) is not written while a webhook delivery waits for GitHub to list it: it may
    # be a newer move of the same card, which input.sh has not taken yet (a second move seconds after the first)
    # (the bot's own ai:queued for a waiting run / resume / limit carries a reason: a person's never does, so it needs no wait)
    case "$label" in ai:backlog|ai:triage|ai:queued)
      if { [ "$label" != ai:queued ] || [ -z "$reason" ]; } && mirror_wakes_pending; then echo "$(date -u +%FT%TZ) mirror: ${task} -> ${label} waits: a webhook delivery is not listed by GitHub yet"; continue; fi ;; esac
    # Stop and close need no debounce (N7): ai:backlog is the person's own, ai:done follows a close. Neither do a run that
    # waits or works: the debounce held its label back by one more round
    # Leaving a run state (ai:working / ai:queued -> review, needs-human, merge ...): the outcome is final, no debounce either
    # (only when no finished run of the task still waits for its outcome: a run that ended after outcomes_tick shows as inactive
    # with a stale outcome, and its premature ai:review must not be published at once)
    case "$(jq -r '.mirror | split(" ")[0]' <<<"$line")" in ai:working|ai:queued) debounced=0 ;; *) debounced=1 ;; esac
    if [ "$debounced" = 0 ] && jq -e --slurpfile u <(jq -c . "$STATE/unreconciled.jsonl" 2>/dev/null) '. as $t | any($u[]; .key as $k | $k != null and ($k == $t.task or (($t.prs // []) | index($k)) != null))' <<<"$line" >/dev/null 2>&1; then debounced=1; fi
    case "$label${reason:+ $reason}" in ai:backlog*|ai:done*|ai:working|"ai:queued w kolejce"|"ai:queued czeka na slot silnika") ;; *) [ "$debounced" = 0 ] || [ $(( now - $(awk '{ print $2 }' "$f") )) -ge "$MIRROR_DEBOUNCE" ] || continue ;; esac
    n=$((n + 1))
    if [ "$m" = observe ]; then
      echo "$(date -u +%FT%TZ) observe: ${task} $(jq -r '[.[] | "\(.key): \(.labels | map(select(startswith("ai:"))) | join(",") | if . == "" then "-" else . end)"] | join(", ")' <<<"$targets") -> ${label}${reason:+ (${reason})}"
      continue
    fi
    # Which run failed (a bare "błąd" says nothing): its name, pipeline, stage and engine, for the needs-human comment
    detail=""
    # only for a failure reason: another reason beside a stale failed outcome must not name that run
    case "$reason" in "błąd"*) detail="$(mirror_failed_run_detail "$line")" ;; esac
    mirror_write "$task" "$label" "$reason" "$targets" "$issue_json" "$detail" || { [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1; }
  done < "$STATE/mtasks.jsonl"
  # Old cache entries (tasks gone for two days)
  find "$MCACHE" -type f -mmin +2880 -delete 2>/dev/null
  # A slow pass says where the time went
  [ $(( $(date +%s) - t0 )) -lt 15 ] || echo "$(date -u +%FT%TZ) mirror: slow pass $(( $(date +%s) - t0 ))s: load $(( t1 - t0 ))s, ${seen} task(s) in $(( $(date +%s) - t1 ))s, hot=${hot_any}, over budget=${over}, written=${n}"
  # (the sweeps and the digest are not urgent: not after a pass that ran over its budget)
  # (unless the last one is older than 30 minutes: continuously hot runs must not starve them)
  if [ "$over" = 1 ] && [ -n "$(find "$MCACHE/sweeps.last" -mmin -30 2>/dev/null)" ]; then return 0; fi
  : > "$MCACHE/sweeps.last"
  mirror_sweep_closed "$m" || true
  mirror_sweep_idle "$m" || true
  [ "$m" = enforce ] && mirror_digest "$STATE/mtasks.all"
  return 0
}

# mirror_order TASKS NOW: the tasks of one pass. Every task with a run (waiting, working, or finished in the last 30 min)
# first, then MIRROR_IDLE_PER_TICK of the others, in turn: a pass over all of them takes minutes and held back ai:queued /
# ai:working of new runs.
mirror_order() {
  local at oat n hot=0 tick on="$MIRROR_OPEN_PER_TICK"
  at="$(cat "$STATE/mirror.cursor" 2>/dev/null || echo 0)"
  oat="$(cat "$STATE/mirror.cursor.open" 2>/dev/null || echo 0)"
  # While a run waits or works only a few of the idle tasks go with it (and the cursor moves by as many)
  n="$MIRROR_IDLE_PER_TICK"
  jq -se 'any(.[]; .active or .pending or (.slot_wait // false))' "$1" >/dev/null 2>&1 && n="$MIRROR_IDLE_PER_TICK_BUSY" && hot=1
  # While a run waits or works, tasks finished more than 5 minutes ago (their review / gate / CI may still change) only in every
  # third pass: each costs several GitHub reads
  tick="$(cat "$STATE/mirror.tickno" 2>/dev/null || echo 0)"; echo $(( tick + 1 )) > "$STATE/mirror.tickno"
  jq -c -s --argjson hot "$hot" --argjson tick "$tick" --argjson now "$2" --argjson at "$at" --argjson oat "$oat" --argjson on "$on" --argjson n "$n" --argjson keep "${MIRROR_DONE_SECONDS:-172800}" '
    def hotf: .active or .pending or (.slot_wait // false);
    def busy: .active or .pending or ((.outcome.done // "" | fromdateiso8601? // 0) > $now - 1800);
    # A state label of a run (working / queued) on a task that has no run: wrong now, taken in every pass (mm#8412 kept ai:working for hours)
    def stale: ((.mirror // "") | test("^ai:(working|queued)( |$)")) and (hotf | not);
    # A task with a pull request that is in review or merge: its verification, review or CI can change the label any time (a red
    # verification must keep ai:needs-human, asf#713); taken as often as the recently finished ones, never left to the idle cursor
    # (ai:review / ai:merge mean an open pull request, also for a pull request that is its own task and has no .prs)
    def openpr: ((.mirror // "") | test("^ai:(review|merge)( |$)")) and (hotf | not);
    # Done: out of the rounds at once without a pull request, with one after MIRROR_DONE_SECONDS (2 days). The Lease stays.
    def old: ((.mirror // "") | test("^ai:done( |$)")) and (((.prs // []) | length) == 0
      or ((.renewed // "") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // $now) < $now - $keep);
    def settled: (hotf | not) and (stale | not);
    # While a run works, the open-PR tasks that finished nothing lately were taken only in every third pass, one place further each
    # time, and after the busy budget not at all: with 90 tasks a pull request waited for days (infrastructure 27.12: 8 pull
    # requests with changes requested stayed under ai:merge). Now MIRROR_OPEN_PER_TICK of them go every pass from a cursor of their
    # own, marked "sweep" (the busy budget does not skip them), so a pass over all of them takes a known number of passes.
    (map(select(hotf)) + map(select(stale))
      + (map(select((busy or (openpr and $hot == 0)) and settled
      and ($hot == 0 or $tick % 3 == 0 or ((.outcome.done // "" | fromdateiso8601? // 0) > $now - 300)))) | length as $k
      | if $k < 2 then . else .[($tick % $k):] + .[:($tick % $k)] end)
      + (if $hot == 1 then (map(select(openpr and (busy | not))) | . as $o | length as $l
          | (if $l <= $on then $o else ($o + $o)[($oat % $l):($oat % $l) + $on] end) | map(. + {sweep: true})) else [] end)
      + (map(select((busy or old or openpr or stale) | not)) | . as $i | length as $l
      | if $l <= $n then $i else ($i + $i)[($at % $l):($at % $l) + $n] end)) | .[]' "$1"
  echo $(( at + n )) > "$STATE/mirror.cursor"
  [ "$hot" = 1 ] && echo $(( oat + on )) > "$STATE/mirror.cursor.open"
  return 0
}

# mirror_digest TASKS: (mtasks.all: one writer per issue / pull request. A Lease of a pull request owned by an issue's task is
# never mirrored, so its annotation stays at the last state, e.g. needs-human of a merged pull request: only the owners count) once a day from NEEDS_HUMAN_DIGEST_HOUR (UTC, 6), a NEW issue "Daily Digest <date>" in the repository of
# NEEDS_HUMAN_DIGEST_ISSUE ("<repo>#<nr>", the seed: the first previous digest), assigned to and mentioning NEEDS_HUMAN_ASSIGNEE, listing
# the tasks in ai:needs-human with their reason. Tasks that were already in the previous digest are marked "(od poprzedniego)", the ones
# that left it are only counted; then the previous digest gets a comment pointing to the new one and is closed, so nobody (human or AI)
# reads a long comment thread. The day and the number of the last digest are kept on Lease reconcile-heartbeat
# (ai-factory/digest-date, ai-factory/digest-issue), so a restart does not open it twice. No seed issue: no digest. Nothing in
# ai:needs-human: no new issue and the previous one stays as it is.
# mirror_whose REASON: "fabryka" for a reason that is the factory's own problem (a failed run: "błąd...", a review with changes
# that no run works on), else "człowiek". One rule for the digest sections and the Powód of the board card.
MIRROR_FACTORY_REASON='^(błąd|recenzja: wymagane zmiany)'
mirror_whose() { if [[ "$1" =~ $MIRROR_FACTORY_REASON ]]; then echo fabryka; else echo człowiek; fi; }

digest_review_open() {
  [ -n "${FACTORY_REPOS:-}" ] || return 0
  local q r code mark='**The last self-review still asks for changes.**'
  q="\"The last self-review still asks for changes\" in:body is:pr created:>=$(date -u -d '24 hours ago' +%FT%TZ)"
  for r in $FACTORY_REPOS; do q="$q repo:$r"; done
  code="$(gapi_get "search/issues?per_page=100&q=$(jq -rn --arg q "$q" '$q | @uri')" "" "$STATE/digest-ropen.json" "$STATE/digest-ropen.headers")"
  [ "$code" = 200 ] || { echo "mirror: the self-review section of the digest failed (HTTP ${code})" >&2; return 0; }
  # the search ignores punctuation: a description that only quotes the words is not counted
  jq -r --arg m "$mark" '[.items[]? | select((.body // "") | contains($m)) | "- \(.repository_url | split("/") | .[-2:] | join("/"))#\(.number)"]
    | select(length > 0) | "### Uwagi self-review (ostatnie 24 h)\n\nPR-y opublikowane z otwartymi uwagami: \(length).\n\n" + join("\n")' "$STATE/digest-ropen.json" 2>/dev/null
}

mirror_digest() {
  local seed="${NEEDS_HUMAN_DIGEST_ISSUE:-}" today list code body prev repo pn new prevkeys left carried
  [ -n "$seed" ] || return 0
  today="$(date -u +%F)"
  [ "$(date -u +%-H)" -ge "${NEEDS_HUMAN_DIGEST_HOUR:-6}" ] || return 0
  [ "$(cat "$STATE/digest.date" 2>/dev/null)" != "$today" ] || return 0
  # The day of the last digest lives on the heartbeat Lease (a restarted container has an empty /tmp): read it now, and
  # post nothing when it cannot be read
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${HEARTBEAT_LEASE:-reconcile-heartbeat}" "$STATE/digest-hb.json")"
  [ "$code" = 200 ] || [ "$code" = 404 ] || return 0
  if [ "$code" = 200 ] && [ "$(jq -r '.metadata.annotations["ai-factory/digest-date"] // ""' "$STATE/digest-hb.json" 2>/dev/null)" = "$today" ]; then
    echo "$today" > "$STATE/digest.date"; return 0
  fi
  repo="${seed%#*}"; prev="$seed"
  if [ "$code" = 200 ]; then
    pn="$(jq -r '.metadata.annotations["ai-factory/digest-issue"] // ""' "$STATE/digest-hb.json" 2>/dev/null)"
    # the repository is kept with the number (a changed seed repository must not point at a foreign issue)
    case "$pn" in */*#*) prev="$pn" ;; esac   # a bare number has no known repository: the seed stands
  fi
  list="$(jq -r 'select((.mirror | split(" ")[0]) == "ai:needs-human") | "- \(.task // .key)\(.mirror | split(" ")[1:] | join(" ") | if . != "" then ": \(.)" else "" end)"' "$1" 2>/dev/null | sort)"
  new="$prev"
  # The scores section (scorers-design-v2): medians per pipeline, the worst runs, the share of runs without a judge score; read from the bucket
  # factory-scores by scores_summary.py (ConfigMap run-learner, mounted at /learner; empty without the key or without scores). A digest
  # is also opened when only this section has content; a failed script leaves the section out (the digest never waits for it).
  scores=""
  if [ -n "${SCORES_URL:-}" ] && [ -f "${SCORES_SUMMARY_SCRIPT:-/learner/scores_summary.py}" ]; then
    scores="$(timeout 60 python3 "${SCORES_SUMMARY_SCRIPT:-/learner/scores_summary.py}" 2>"$STATE/scores-summary.err")" \
      || { echo "mirror: the scores section of the digest failed (rc $?): $(head -c 200 "$STATE/scores-summary.err" | tr '\n' ' ')" >&2; scores=""; }
  fi
  # The no-change section: runs of the last 24 h that ended without a change, by class (no_change_summary.py, run log); same rules as the scores
  nochg=""
  if [ -n "${RUN_LOG_URL:-}" ] && [ -f "${NO_CHANGE_SUMMARY_SCRIPT:-/learner/no_change_summary.py}" ]; then
    nochg="$(timeout 60 python3 "${NO_CHANGE_SUMMARY_SCRIPT:-/learner/no_change_summary.py}" 2>"$STATE/no-change-summary.err")" \
      || { echo "mirror: the no-change section of the digest failed (rc $?): $(head -c 200 "$STATE/no-change-summary.err" | tr '\n' ' ')" >&2; nochg=""; }
  fi
  if [ -n "$nochg" ]; then scores="${scores:+$scores
}$nochg"; fi
  # Pull requests of the last 24 h whose description still says the last self-review asks for changes (the note of verify-build),
  # found with the search of GitHub and the reconcile token; left out without FACTORY_REPOS, without any, or when the search fails
  local ropen
  ropen="$(digest_review_open)"
  if [ -n "$ropen" ]; then scores="${scores:+$scores
}$ropen"; fi
  if [ -n "$list" ] || [ -n "$scores" ]; then
    budget_take 3 || return 0
    # What the previous digest listed (its description): the tasks still open are marked, the ones gone are counted
    prevkeys=""
    code="$(gapi_get "repos/${prev%#*}/issues/${prev##*#}" "" "$STATE/digest-prev.json" "$STATE/digest-prev.headers")"
    case "$code" in
      200) prevkeys="$(jq -r '.body // ""' "$STATE/digest-prev.json" | sed -n 's/^- \([^ :]*#[0-9]*\)\(:.*\)\{0,1\}$/\1/p' | sort -u)" ;;
      404|410) ;;                  # the previous digest is gone: nothing to compare with
      403|429) backoff "$STATE/digest-prev.headers" "$STATE/digest-prev.json" || true; return 0 ;;
      *) return 0 ;;               # an unreadable previous digest is not an empty one: nothing is posted, the day stays open for the next pass
    esac
    carried=0
    if [ -n "$prevkeys" ]; then
      list="$(while IFS= read -r l; do
        k="${l#- }"; k="${k%%:*}"
        if grep -qxF "$k" <<<"$prevkeys"; then printf '%s (od poprzedniego)\n' "$l"; else printf '%s\n' "$l"; fi
      done <<<"$list")"
      carried="$(grep -c '(od poprzedniego)$' <<<"$list" || true)"
      left="$(comm -23 <(printf '%s\n' "$prevkeys") <(sed -n 's/^- \([^ :]*#[0-9]*\).*/\1/p' <<<"$list" | sort -u) | grep -c . || true)"
    else
      left=0
    fi
    # Who has to act: a failed run (błąd) and a review with changes that no run works on are the factory's own problems (it can
    # retry or `@ai fix` them; a person only looks when they repeat). Everything else (questions, closed PR, CI, conflict, plan
    # to approve, ...) needs a person. A person is pinged only when the second list is not empty.
    fpat="^- [^ :]+#[0-9]+: ${MIRROR_FACTORY_REASON#^}"
    fl="$(grep -E "$fpat" <<<"$list" || true)"
    hl="$(grep -vE "$fpat" <<<"$list" || true)"
    body="$(jq -cn --arg f "$fl" --arg h "$hl" --arg w "${NEEDS_HUMAN_ASSIGNEE:-}" --arg d "$today" --arg p "$prev" --arg sc "$scores" --argjson c "${carried:-0}" --argjson x "${left:-0}" \
      '{title: "Daily Digest \($d)", labels: ["manual"], body: ("<!-- ai-factory:digest \($d) -->\n"
      + (if $h != "" and $w != "" then "@\($w) " else "" end) + "Stan `ai:needs-human` (\($d)).\n\n"
      + "### Wymaga człowieka\n\n" + (if $h != "" then $h else "_nic_" end) + "\n\n"
      + "### Błędy fabryki (do naprawy, nie wymagają decyzji człowieka)\n\n" + (if $f != "" then $f else "_nic_" end) + "\n\n"
      + (if $sc != "" then $sc + "\n" else "" end)
      + "Z poprzedniego digestu (\($p)): \($c) nadal czeka, \($x) już nie jest w `ai:needs-human`.")}
      + (if $w != "" then {assignees: [$w]} else {} end)')"
    code="$(gapi_post "repos/${repo}/issues" "$body" "$STATE/out.json")"
    [ "$code" = 201 ] || { echo "mirror: could not open the digest issue in ${repo} (HTTP ${code})" >&2; return 0; }
    pn="$(jq -r '.number // empty' "$STATE/out.json" 2>/dev/null)"
    echo "$(date -u +%FT%TZ) mirror: digest of $(grep -c . <<<"$list") tasks in ai:needs-human in ${repo}#${pn:-?}"
    if [ -n "$pn" ]; then
      new="${repo}#${pn}"
      # The previous digest points to the new one and is closed (best effort: a failure here leaves it open, the next day closes the newer one)
      # (not while GitHub asked to wait: the old digest then stays open and is closed with the next one)
      if [ "$prev" != "$new" ] && [ "$(cat "${BACKOFF_FILE:-/dev/null}" 2>/dev/null || echo 0)" -le "$(date +%s)" ] 2>/dev/null; then
        gapi_post "repos/${prev%#*}/issues/${prev##*#}/comments" "$(jq -cn --arg n "$new" '{body: "<!-- ai-factory:digest-closed -->\nNowy digest: \($n). Ten jest zamknięty."}')" "$STATE/out.json" >/dev/null
        [ "$(cat "${BACKOFF_FILE:-/dev/null}" 2>/dev/null || echo 0)" -le "$(date +%s)" ] 2>/dev/null && \
        gapi_req PATCH "repos/${prev%#*}/issues/${prev##*#}" '{"state":"closed","state_reason":"completed"}' "$STATE/out.json" >/dev/null
      fi
    fi
  fi
  echo "$today" > "$STATE/digest.date"
  code="$(kapi PATCH "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${HEARTBEAT_LEASE:-reconcile-heartbeat}" "$STATE/digest.json" \
    -H 'Content-Type: application/merge-patch+json' --data "$(jq -cn --arg d "$today" --arg n "$new" '{metadata: {annotations: {"ai-factory/digest-date": $d, "ai-factory/digest-issue": $n}}}')")"
  [ "$code" = 200 ] || echo "mirror: could not save the digest pointer ${new} on the heartbeat Lease (HTTP ${code}); the next digest will close the previous one instead" >&2
}

# task_leases_load_mirror OUT: the task Leases with their outcome, mirror and intent annotations
task_leases_load_mirror() {
  local code
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/ml.json")"
  [ "$code" = 200 ] || { echo "mirror: could not list the task Leases (HTTP ${code})" >&2; return 1; }
  jq -c '.items[] | {key: (.metadata.annotations["ai-factory/task"] // ""), outcome: (.metadata.annotations["ai-factory/outcome"] // ""),
    mirror: (.metadata.annotations["ai-factory/mirror"] // ""), intent: (.metadata.annotations["ai-factory/mirror-intent"] // ""),
    human: (.metadata.annotations["ai-factory/human"] // ""), accepted: (.metadata.annotations["ai-factory/accepted-sha"] // ""),
    conflict: (.metadata.annotations["ai-factory/conflict"] // ""), resumes: ((.metadata.annotations["ai-factory/resumes"] // "0") | tonumber? // 0), renewed: (.spec.renewTime // "")}' "$STATE/ml.json" > "$1"
}

# mirror_record TASK LABEL REASON MODE: the label the task has now, on its Lease (no GitHub write)
mirror_record() {
  [ "$4" = enforce ] || return 0
  tl_write "$1" '.metadata.annotations["ai-factory/mirror"] = $m | del(.metadata.annotations["ai-factory/mirror-intent"])' \
    --arg m "$2${3:+ $3}" >/dev/null 2>&1 || true
}

# mirror_wakes_pending: 0 while wake.sh keeps a delivery it could not look up yet (the file is rewritten every poll; one
# older than WAKE_MAX_AGE is a dead poller's and counts for nothing)
mirror_wakes_pending() {
  local f="${WAKE_PENDING_FILE:-$STATE/wake.pending}"
  [ -s "$f" ] && [ -n "$(find "$f" -mmin -"$(( ${WAKE_MAX_AGE:-600} / 60 ))" 2>/dev/null)" ]
}

# mirror_card_moved CARD TASK LABEL: 0 when the card now sits in a person's column (Backlog, Triage, W kolejce) other than
# LABEL's, set within SYNC_HUMAN_HOLD seconds and later than the bot's last label write of the task: a person's move the
# input step has not taken yet. The card is read again (1 on an error or otherwise).
mirror_card_moved() {
  local cur name at_s last botl
  cur="$(sync_item_status "$1")" || return 1
  name="${cur%%$'\t'*}"
  case "$name" in Backlog|Triage|"W kolejce") ;; *) return 1 ;; esac
  [ "$name" != "$(sync_status "$3")" ] || return 1
  at_s="$(jq -rn --arg t "${cur#*$'\t'}" '$t | fromdateiso8601? // 0')"
  [ $(( $(date +%s) - at_s )) -lt "${SYNC_HUMAN_HOLD:-900}" ] || return 1
  last="$(awk -v k="$2" '$1 == k && $3 > t { t = $3 } END { print t + 0 }' "$MIRROR_ECHO_FILE" 2>/dev/null)"
  # The card sits in the column of the state the bot itself wrote last: sync.sh moved it there after the label write (its card
  # write is later than the echo), so it is not a person's move (mesh-manager#7248: ai:queued was never replaced by ai:working)
  botl="$(awk -v k="$2" '$1 == k && $2 ~ /^ai:/ && $4 == "w" && $3 >= t { t = $3; l = $2 } END { print l }' "$MIRROR_ECHO_FILE" 2>/dev/null)"
  [ -z "$botl" ] || [ "$name" != "$(sync_status "$botl")" ] || return 1
  [ "$at_s" -gt $(( ${last:-0} + 2 )) ]
}

# mirror_failed_run_detail TASK_LINE: which run failed (a bare "błąd" says nothing): its name, pipeline, stage and engine, for the
# needs-human comment. Empty unless the outcome is a failed run with a name.
mirror_failed_run_detail() {
  jq -r '(.outcome // {}) as $o | select(($o.status // "") == "failed" and ($o.run // "") != "")
    | "Ostatni nieudany run: `\($o.run)`" + ([($o.pipeline // ""), (if ($o.stage // "") != "" then "etap \($o.stage)" else "" end),
      (if ($o.engines // "") != "" then "silnik \($o.engines)" else "" end), (if ($o.failure_class // "") == "" then "klasa błędu nieznana" else "" end)]
      | map(select(. != "")) | if length > 0 then " (" + join(", ") + ")" else "" end)' <<<"$1" 2>/dev/null || true
}

# The Powód the card holds, as this pod last wrote it (file per task under $STATE/mirror; lost with the pod, then the card is
# simply written again). mirror_powod_same TASK REASON: 0 when the card already holds REASON (no second write of the same text);
# mirror_powod_set TASK REASON after a card write that carried Powód; mirror_powod_forget TASK whenever another writer (sync.sh)
# sets it, so the file never claims more than this pod knows.
mirror_powod_file() { printf '%s/mirror/%s.powod' "$STATE" "$(printf '%s' "$1" | tr '/#' '__')"; }
mirror_powod_same() { local f; f="$(mirror_powod_file "$1")"; [ -f "$f" ] && [ "$(cat "$f" 2>/dev/null)" = "$2" ]; }
mirror_powod_set() { printf '%s' "$2" > "$(mirror_powod_file "$1")" 2>/dev/null || true; }
mirror_powod_forget() { rm -f "$(mirror_powod_file "$1")"; }

# mirror_write TASK LABEL REASON TARGETS ISSUE_JSON [DETAIL]: one transition = one GraphQL request (remove the other state labels
# and add LABEL on every target). 0 when written or nothing was to do.
mirror_write() {
  local task="$1" label="$2" reason="$3" targets="$4" issue_json="$5" detail="${6:-}" repo="${1%#*}" ids want_id mutations count body code fresh card before
  ids="$(mirror_repo_labels "$repo")" || return 1
  want_id="$(awk -v l="$label" '$1 == l { print $2 }' <<<"$ids")"
  [ -n "$want_id" ] || { echo "mirror: no label ${label} in ${repo}" >&2; return 1; }
  # Re-read before the write: a label changed since this tick read it is left alone (next tick). mirror_fetch rewrites the
  # same cache file, so the labels this tick read are kept aside first.
  before="$(jq -c '.labels | sort' "$issue_json")"
  fresh="$(mirror_fetch issues "$repo" "${task##*#}")" || return 1
  if [ -z "$fresh" ] || [ "$(jq -c '.labels | sort' "$fresh")" != "$before" ]; then
    echo "$(date -u +%FT%TZ) mirror: labels of ${task} changed meanwhile, next tick"; return 0
  fi
  mutations="$(jq -r --arg want "$label" --arg wid "$want_id" --rawfile ids <(printf '%s\n' "$ids") '
    ($ids | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $id
    | to_entries[] | .key as $i | .value as $t
    | ($t.labels | map(select(startswith("ai:") and . != $want and $id[.] != null) | $id[.])) as $rm
    | (if ($rm | length) > 0 then "r\($i): removeLabelsFromLabelable(input: {labelableId: \"\($t.id)\", labelIds: \($rm | tojson)}) { clientMutationId }" else empty end),
      (if ($t.labels | index($want)) == null then "a\($i): addLabelsToLabelable(input: {labelableId: \"\($t.id)\", labelIds: [\"\($wid)\"]}) { clientMutationId }" else empty end)' <<<"$targets")"
  [ -n "$mutations" ] || return 0
  # The card on the project board in the same request (sync.sh): its column and Powód, or the issue put on the board
  if [ "$(mode sync)" = enforce ] && [ -n "${SYNC_PROJECT_ID:-}" ] && declare -F sync_mutations >/dev/null; then
    card="$(sync_item_of "$(jq -r '.[0].id' <<<"$targets")")"
    # The card moved by a person after the state this write is from (input.sh has not taken the move yet): not overwritten
    if [ -n "$card" ] && mirror_card_moved "$card" "$task" "$label"; then
      echo "$(date -u +%FT%TZ) mirror: card of ${task} moved by a person meanwhile, ${label} not written"; return 0
    fi
    if [ -n "$card" ]; then mutations="$(printf '%s\n%s' "$mutations" "$(sync_mutations s0 "$card" "$label" "$reason")")"
    # An issue of an author the factory refused (N8) is not put on the board
    elif [ "$reason" = "autor bez uprawnień" ]; then :
    else mutations="$(printf '%s\n%s' "$mutations" "$(sync_add "$(jq -r '.[0].id' <<<"$targets")")")"; touch "$SYNC_DIR/now"; fi
    mutations="$(grep . <<<"$mutations")"
    # The card's Powód already holds this reason (this pod wrote it, and nobody else since): no second write of the same text
    if [ -n "$card" ] && mirror_powod_same "$task" "$reason"; then mutations="$(grep -v '^s0p: ' <<<"$mutations")"; fi
  fi
  count="$(grep -c . <<<"$mutations")"
  budget_take "$count" hi || { echo "$(date -u +%FT%TZ) mirror: ${task} -> ${label} waits: ${BUDGET_WHY}"; return 1; }
  # Intent first: the next tick finishes a transition this one did not
  tl_write "$task" '.metadata.annotations["ai-factory/mirror-intent"] = $i' --arg i "$label${reason:+ $reason}" >/dev/null 2>&1 || true
  body="$(jq -cn --arg m "mutation { $(tr '\n' ' ' <<<"$mutations")}" '{query: $m}')"
  code="$(gql "$body" "$STATE/mut.json")"
  if [ "$code" != 200 ]; then echo "mirror: ${task} -> ${label} failed (HTTP ${code})" >&2; return 1; fi
  echo "$(date -u +%FT%TZ) mirror: ${task} -> ${label}${reason:+ (${reason})} ($count mutations, one request)"
  jq -r --arg l "$label" --arg t "$(date +%s)" '.[] | "\(.key) \($l) \($t) w"' <<<"$targets" >> "$MIRROR_ECHO_FILE" 2>/dev/null
  # (the Powód the card now holds, for the next transition)
  if [ -n "${card:-}" ] && grep -q '^s0p: ' <<<"$mutations"; then mirror_powod_set "$task" "$reason"; fi
  if [ "$label" = ai:needs-human ]; then mirror_needs_human "$task" "$reason" "$issue_json" "$detail"; fi
  mirror_record "$task" "$label" "$reason" enforce
  # Drop the cached issue: its labels changed (next read is a full one)
  rm -f "$MCACHE/$(printf '%s' "${repo}_issues_${task##*#}" | tr '/' '_').etag"
  return 0
}

# mirror_needs_human TASK REASON ISSUE_JSON [DETAIL]: entering ai:needs-human notifies: a new comment (an edit notifies nobody)
# with a transition marker, and NEEDS_HUMAN_ASSIGNEE assigned to the issue (unless assigned already). Within the budget;
# a failure is logged, the label stays.
mirror_needs_human() {
  local task="$1" reason="$2" repo="${1%#*}" n="${1##*#}" who="${NEEDS_HUMAN_ASSIGNEE:-}" detail="${4:-}" code body text=""
  # A plan that waits for a person and a plan that needs new planning (plan-state.sh): own text, no @who and no assignment
  # (the daily digest is where they are pinged)
  case "$reason" in
    "plan do zatwierdzenia") who=""; text='Plan czeka na zatwierdzenie. Żeby go wykonać, napisz w osobnym komentarzu samo `@ai go`; żeby go zmienić, komentarz `@ai ...` z instrukcją (nowy plan). `@ai size s|m|l` ustawia rozmiar zadania.' ;;
    "plan wymaga nowego planowania") who=""; text='Zatwierdzony plan nie doprowadził do zmiany (run `go` padł przed wypchnięciem commita, limit powrotów wyczerpany). Plan wymaga nowego planowania: napisz komentarz `@ai ...` z instrukcją.' ;;
    "recenzja: wymagane zmiany") who=""; text='Recenzja ostatniego commita wymaga zmian i żaden run nad tym nie pracuje. Napisz `@ai fix` na PR albo popraw ręcznie.' ;;
  esac
  budget_take 2 || { echo "mirror: ${task} needs-human comment waits: ${BUDGET_WHY}" >&2; return 0; }
  # At most one needs-human comment a day per issue / pull request (whatever task, tick or restart wrote it): the
  # label and the board card carry later changes
  code="$(gapi_get "repos/${repo}/issues/${n}/comments?per_page=100&since=$(date -u -d "@$(( $(date +%s) - ${NEEDS_HUMAN_COMMENT_EVERY:-86400} ))" +%FT%TZ)" "" "$STATE/nhc.json" "$STATE/nhc.headers")"
  if [ "$code" != 200 ]; then echo "mirror: could not read the comments of ${task} (HTTP ${code}): no needs-human comment this time" >&2; return 0; fi
  if jq -e 'any(.[]?; (.body // "") | startswith("<!-- ai-factory:needs-human "))' "$STATE/nhc.json" >/dev/null 2>&1; then
    echo "$(date -u +%FT%TZ) mirror: ${task} has a needs-human comment from the last day, none added"; return 0
  fi
  body="$(jq -cn --arg r "$reason" --arg w "$who" --arg t "$(date +%s)" --arg x "$text" --arg d "$detail" '{body: ("<!-- ai-factory:needs-human \($t) -->\n"
    + (if $x != "" then $x else
      (if $w != "" then "@\($w) " else "" end) + "Zadanie potrzebuje człowieka"
      + (if $r != "" then ": **\($r)**" else "" end)
      + (if $d != "" then ".\n\n\($d)" else "" end)
      + ".\n\nCo dalej: `ai:queued` (nowy run), `ai:triage` (nowa specyfikacja), `ai:backlog` (odłożyć) albo zamknięcie zadania."
      + " Gdy pull request jest otwarty i blokada usunięta (np. konflikt), wystarczy `@ai fix` na PR." end))}')"
  code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$body" "$STATE/out.json")"
  [ "$code" = 201 ] || echo "mirror: could not comment needs-human on ${task} (HTTP ${code})" >&2
  [ -n "$who" ] || return 0
  jq -e --arg w "$who" '(.assignees // []) | index($w) != null' "$3" >/dev/null 2>&1 && return 0
  code="$(gapi_post "repos/${repo}/issues/${n}/assignees" "$(jq -cn --arg w "$who" '{assignees: [$w]}')" "$STATE/out.json")"
  [ "$code" = 201 ] || echo "mirror: could not assign ${who} to ${task} (HTTP ${code})" >&2
  return 0
}
