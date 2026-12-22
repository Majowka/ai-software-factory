#!/usr/bin/env bash
# Conflicts of the factory's pull requests with their base (#63), from mirror_tick (switch mirror). A factory pull
# request (branch issue-<nr>-..., this repository) that GitHub reports as conflicting (mergeable_state dirty), with no
# gate check waiting for a person (Maintainer Gate):
#   1. GitHub merges the base into the branch itself (PUT pulls/<nr>/update-branch with the head it saw: a merge
#      commit, never a rebase or a force push) — no LLM. That works whenever git can merge without a person.
#   2. Refused (a real conflict): one pr-comment-agent run of the task (TriggerTemplate pr-comment) that merges the base
#      and resolves the conflict, keeping the intent of the branch (its plan.md and pull request), CONFLICT_RUNS_MAX (1)
#      per task.
#   3. The next conflict: the task waits for a person (label ai:needs-human, Powód konflikt), unless the base branch has a commit
#      the last run did not see: then another run, up to CONFLICT_RUNS_HARD (3) in all (the base moves fast, mm#9226).
# The merge needs Contents:write, which the narrowed reconcile token does not have (every call answered 403, 2026-11-30).
# CONFLICT_JIT_TOKEN=1: step 1 uses a just-in-time token minted for that one call (contents + pull requests write on that
# repository only, fail-closed: never the full token), revoked right after it (DELETE /installation/token). CONFLICT_JIT_PRS
# ("owner/repo#nr ...", empty = every pull request) limits the first use to a few pull requests. A pull request not listed
# waits (nothing is done). Without the switch the call is made with the reconcile token as before.
# Any answer other than 202 / 422 is logged with GitHub's message. A 403 that is not the rate limit (a ruleset or a missing
# permission) goes the way of a real conflict (step 2) at once; a 404 or 5xx is counted per head and the second one on the
# same head goes that way too, so the task never waits for ever on a call that cannot succeed.
# Each head commit is handled once (Lease annotation ai-factory/conflict = "<head sha> <runs> <merged|run|human>").
# observe: logs what it would do. Prints "human" when the task waits for a person on this head, else nothing.
# Sourced by reconcile.sh; needs gapi_req, budget_take, tl_write, input_template_run, FACTORY_BOT_LOGIN, STATE.

CONFLICT_RUNS_MAX="${CONFLICT_RUNS_MAX:-1}"
# A conflict run that worked is followed by a new head (its merge). When the base then moves on and that head conflicts again,
# the first run did not fail: the task may have up to CONFLICT_RUNS_HARD conflict runs in all, a new one only when the base
# branch has a commit the last run did not see (the same conflict on the same base still goes to a person; an annotation with
# no base, from before this or from an unreadable tip, counts as "a base the run did not see"). Annotation:
# "<head sha> <runs> <merged|run|human|ubfail1> <base sha of the last run>". CONFLICT_RUNS_HARD=1 (or <= CONFLICT_RUNS_MAX)
# is the old behaviour: one run per task. (mm#9226: second conflict 18 min after the first run ended went to a person.)
CONFLICT_RUNS_HARD="${CONFLICT_RUNS_HARD:-3}"

# conflict_base_sha REPO BASE: tip of the base branch (empty when unknown)
conflict_base_sha() {
  local code
  code="$(gapi_get "repos/${1}/git/ref/heads/${2}" "" "$STATE/cb.json" "$STATE/cb.headers" 2>/dev/null)" || return 0
  case "$code" in
    200) jq -r '.object.sha // empty' "$STATE/cb.json" 2>/dev/null ;;
    403|429) backoff "$STATE/cb.headers" "$STATE/cb.json" || true ;;
  esac
  return 0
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
# conflict_jit_call REPO NUMBER BODY OUT: PUT update-branch with a token minted for this call only, revoked after it; prints
# the HTTP code (000: no token / no answer). A 403 is not a rate limit unless GitHub says so (Retry-After, remaining 0).
conflict_jit_call() {
  local repo="$1" n="$2" body="$3" out="$4" tok code hdr="$STATE/ub.headers" api="${GITHUB_API:-https://api.github.com}"
  tok="$(GH_APP_TOKEN_STRICT=1 GH_APP_TOKEN_REPOSITORIES="${repo#*/}" GH_APP_TOKEN_PERMISSIONS="contents=write,pull_requests=write,metadata=read" \
    bash "${GH_TOKEN_SCRIPT:-/config/gh-app-token.sh}" 2>/dev/null)" || { echo "conflict: could not mint the update-branch token for ${repo}" >&2; echo 000; return; }
  [ -n "$tok" ] || { echo 000; return; }
  code="$(curl_bearer "$tok" -sS --connect-timeout 10 --max-time 30 -X PUT -H 'Accept: application/vnd.github+json' \
    -D "$hdr" -o "$out" -w '%{http_code}' --data "$body" "${api}/repos/${repo}/pulls/${n}/update-branch" 2>/dev/null || echo 000)"
  budget_note "$hdr"
  curl_bearer "$tok" -sS --connect-timeout 10 --max-time 20 -X DELETE -H 'Accept: application/vnd.github+json' \
    -o /dev/null "${api}/installation/token" >/dev/null 2>&1 || true
  case "$code" in 403|429) backoff "$hdr" "$out" || true ;; esac
  echo "$code"
}

# conflict_update_branch REPO NUMBER SHA: the update-branch call (JIT token or the reconcile token); prints the HTTP code,
# "skip" when the JIT switch is on and this pull request is not on CONFLICT_JIT_PRS
conflict_update_branch() {
  local repo="$1" n="$2" sha="$3" body
  body="$(jq -cn --arg s "$sha" '{expected_head_sha: $s}')"
  if [ "${CONFLICT_JIT_TOKEN:-0}" != 1 ]; then gapi_req PUT "repos/${repo}/pulls/${n}/update-branch" "$body" "$STATE/ub.json"; return; fi
  if [ -n "${CONFLICT_JIT_PRS:-}" ] && [[ " $CONFLICT_JIT_PRS " != *" ${repo}#${n} "* ]]; then echo skip; return; fi
  conflict_jit_call "$repo" "$n" "$body" "$STATE/ub.json"
}

# conflict_handle TASK PR_KEY PR_JSON LEASE_CONFLICT MODE
conflict_handle() {
  local task="$1" pr="${2:-$1}" pj="$3" cur="$4" m="$5" repo n sha ref base runs state code name
  repo="${pr%#*}"; n="${pr##*#}"
  sha="$(jq -r '.head_sha // ""' <<<"$pj")"; ref="$(jq -r '.head_ref // ""' <<<"$pj")"; base="$(jq -r '.base_ref // ""' <<<"$pj")"
  [ -n "$sha" ] || return 0
  # Only the factory's own pull requests of this repository
  [[ "$ref" =~ ^issue-[0-9]+(-|$) ]] && [ "$(jq -r '.head_repo // ""' <<<"$pj")" = "$repo" ] || return 0
  read -r _ runs state lastbase <<<"$cur"; runs="${runs:-0}"; [[ "$runs" =~ ^[0-9]+$ ]] || runs=0; lastbase="${lastbase:-}"
  # This head was handled already
  # (a head whose update-branch call failed once is tried again, see ubfail1 below)
  if [ "${cur%% *}" = "$sha" ] && [ "$state" != ubfail1 ]; then [ "$state" = human ] && echo human; return 0; fi
  if [ "$m" != enforce ]; then
    echo "$(date -u +%FT%TZ) observe: conflict: ${pr} (${task}) conflicts with ${base}: would let GitHub merge it, else $([ "$runs" -lt "$CONFLICT_RUNS_MAX" ] && echo "start a conflict run" || echo "hand it to a person")" >&2
    return 0
  fi
  budget_take 1 conflict || { echo "$(date -u +%FT%TZ) conflict: ${pr} waits: ${BUDGET_WHY}" >&2; return 0; }
  code="$(conflict_update_branch "$repo" "$n" "$sha")"
  case "$code" in
    202)
      echo "$(date -u +%FT%TZ) conflict: ${pr} merged with ${base} by GitHub (no LLM)" >&2
      tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $runs merged $lastbase" >/dev/null 2>&1 || true
      return 0 ;;
    422) ;;
    403) # Not the rate limit (that sets the backoff and the next tick retries): the App may not write this repository or
         # branch with the reconcile token. That is no reason to hand the task to a person: the conflict run (below) merges
         # with the run's own write token, and only a failed run goes to a person (the next conflict on the head)
      if [ "$(cat "${BACKOFF_FILE:-/dev/null}" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] 2>/dev/null; then return 0; fi
      echo "$(date -u +%FT%TZ) conflict: update-branch of ${pr} forbidden (HTTP 403, no rate limit): handled like a real conflict (conflict run)" >&2 ;;
    skip) echo "$(date -u +%FT%TZ) conflict: ${pr} is not on CONFLICT_JIT_PRS: left as it is" >&2; return 0 ;;
    000) echo "conflict: update-branch of ${pr}: no answer, next tick" >&2; return 0 ;;
    *)
      echo "conflict: update-branch of ${pr} answered HTTP ${code}: $(jq -r '.message // empty' "$STATE/ub.json" 2>/dev/null | head -c 200)" >&2
      if [ "${cur%% *}" != "$sha" ] || [ "$state" != ubfail1 ]; then
        tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $runs ubfail1 $lastbase" >/dev/null 2>&1 || true
        return 0
      fi
      echo "$(date -u +%FT%TZ) conflict: update-branch of ${pr} failed twice on this head: handled like a real conflict" >&2 ;;
  esac
  # The next conflict on a new head, with a base commit the last run did not see: another run, up to CONFLICT_RUNS_HARD in all
  local again=0 nowbase=""
  if [ "$runs" -ge "$CONFLICT_RUNS_MAX" ] && [ "$runs" -lt "$CONFLICT_RUNS_HARD" ] && [ "${cur%% *}" != "$sha" ]; then
    nowbase="$(conflict_base_sha "$repo" "$base")"
    # The tip could not be read (an API error): not "the base did not move", no verdict for this head, next tick
    [ -n "$nowbase" ] || { echo "conflict: the tip of ${base} could not be read for ${pr}, next tick" >&2; return 0; }
    [ "$nowbase" != "$lastbase" ] && again=1
  fi
  if [ "$runs" -ge "$CONFLICT_RUNS_MAX" ] && [ "$again" = 0 ]; then
    echo "$(date -u +%FT%TZ) conflict: ${pr} conflicts again with ${base}: the task waits for a person" >&2
    tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $runs human $lastbase" >/dev/null 2>&1 || true
    echo human; return 0
  fi
  name="pr-comment-agent-conflict-$(printf '%s' "${repo}-${n}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | cut -c1-24)-${sha:0:8}"
  if input_template_run pr-comment "$name" "$(jq -cn --arg r "$repo" --arg n "$n" --arg t "$(jq -r '.title // ""' <<<"$pj")" --arg b "$ref" \
      --arg base "$base" --arg bot "${FACTORY_BOT_LOGIN:-klaudiuszai[bot]}" --arg id "conflict-${sha:0:12}" '
      {"event-id": $id, "event-type": "conflict", "repo-url": "https://github.com/\($r).git", "repo-full-name": $r, "pr-number": $n,
       "pr-title": $t, branch: $b, "comment-author": $bot, "base-branch": $base,
       "comment-body": "@ai fix: this pull request conflicts with \($base). Merge \($base) into the branch with git merge (never rebase, never force-push), resolve every conflict keeping the intent of this branch (its plan.md and the pull request description) together with the changes on \($base), run the tests, and leave the merge resolved for the commit. Change nothing else."}')" \
      "$(jq -cn --arg s "$sha" '{"ai-factory/started-by": "conflict", "ai-factory/conflict-head": $s}')" >&2; then
    tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $((runs + 1)) run ${nowbase:-$(conflict_base_sha "$repo" "$base")}" >/dev/null 2>&1 || true
  fi
  return 0
}
