#!/usr/bin/env bash
# Conflicts of the factory's pull requests with their base (#63), from mirror_tick (switch mirror). A factory pull
# request (branch issue-<nr>-..., this repository) that GitHub reports as conflicting (mergeable_state dirty), with no
# gate check waiting for a person (Maintainer Gate):
#   1. GitHub merges the base into the branch itself (PUT pulls/<nr>/update-branch with the head it saw: a merge
#      commit, never a rebase or a force push) — no LLM. That works whenever git can merge without a person.
#   2. Refused (a real conflict): one pr-comment-agent run of the task (TriggerTemplate pr-comment) that merges the base
#      and resolves the conflict, keeping the intent of the branch (its plan.md and pull request), CONFLICT_RUNS_MAX (1)
#      per task.
#   3. The next conflict: the task waits for a person (label ai:needs-human, Powód konflikt).
# Each head commit is handled once (Lease annotation ai-factory/conflict = "<head sha> <runs> <merged|run|human>").
# observe: logs what it would do. Prints "human" when the task waits for a person on this head, else nothing.
# Sourced by reconcile.sh; needs gapi_req, budget_take, tl_write, input_template_run, FACTORY_BOT_LOGIN, STATE.

CONFLICT_RUNS_MAX="${CONFLICT_RUNS_MAX:-1}"

# conflict_handle TASK PR_KEY PR_JSON LEASE_CONFLICT MODE
conflict_handle() {
  local task="$1" pr="${2:-$1}" pj="$3" cur="$4" m="$5" repo n sha ref base runs state code name
  repo="${pr%#*}"; n="${pr##*#}"
  sha="$(jq -r '.head_sha // ""' <<<"$pj")"; ref="$(jq -r '.head_ref // ""' <<<"$pj")"; base="$(jq -r '.base_ref // ""' <<<"$pj")"
  [ -n "$sha" ] || return 0
  # Only the factory's own pull requests of this repository
  [[ "$ref" =~ ^issue-[0-9]+(-|$) ]] && [ "$(jq -r '.head_repo // ""' <<<"$pj")" = "$repo" ] || return 0
  read -r _ runs state <<<"$cur"; runs="${runs:-0}"; [[ "$runs" =~ ^[0-9]+$ ]] || runs=0
  # This head was handled already
  if [ "${cur%% *}" = "$sha" ]; then [ "$state" = human ] && echo human; return 0; fi
  if [ "$m" != enforce ]; then
    echo "$(date -u +%FT%TZ) observe: conflict: ${pr} (${task}) conflicts with ${base}: would let GitHub merge it, else $([ "$runs" -lt "$CONFLICT_RUNS_MAX" ] && echo "start a conflict run" || echo "hand it to a person")" >&2
    return 0
  fi
  budget_take 1 || { echo "$(date -u +%FT%TZ) conflict: ${pr} waits: ${BUDGET_WHY}" >&2; return 0; }
  code="$(gapi_req PUT "repos/${repo}/pulls/${n}/update-branch" "$(jq -cn --arg s "$sha" '{expected_head_sha: $s}')" "$STATE/ub.json")"
  case "$code" in
    202)
      echo "$(date -u +%FT%TZ) conflict: ${pr} merged with ${base} by GitHub (no LLM)" >&2
      tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $runs merged" >/dev/null 2>&1 || true
      return 0 ;;
    422) ;;
    *) echo "conflict: update-branch of ${pr} answered HTTP ${code}: next tick" >&2; return 0 ;;
  esac
  if [ "$runs" -ge "$CONFLICT_RUNS_MAX" ]; then
    echo "$(date -u +%FT%TZ) conflict: ${pr} conflicts again with ${base}: the task waits for a person" >&2
    tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $runs human" >/dev/null 2>&1 || true
    echo human; return 0
  fi
  name="pr-comment-agent-conflict-$(printf '%s' "${repo}-${n}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | cut -c1-24)-${sha:0:8}"
  if input_template_run pr-comment "$name" "$(jq -cn --arg r "$repo" --arg n "$n" --arg t "$(jq -r '.title // ""' <<<"$pj")" --arg b "$ref" \
      --arg base "$base" --arg bot "${FACTORY_BOT_LOGIN:-klaudiuszai[bot]}" --arg id "conflict-${sha:0:12}" '
      {"event-id": $id, "event-type": "conflict", "repo-url": "https://github.com/\($r).git", "repo-full-name": $r, "pr-number": $n,
       "pr-title": $t, branch: $b, "comment-author": $bot, "base-branch": $base,
       "comment-body": "@ai fix: this pull request conflicts with \($base). Merge \($base) into the branch with git merge (never rebase, never force-push), resolve every conflict keeping the intent of this branch (its plan.md and the pull request description) together with the changes on \($base), run the tests, and leave the merge resolved for the commit. Change nothing else."}')" \
      "$(jq -cn --arg s "$sha" '{"ai-factory/started-by": "conflict", "ai-factory/conflict-head": $s}')" >&2; then
    tl_write "$task" '.metadata.annotations["ai-factory/conflict"] = $c' --arg c "$sha $((runs + 1)) run" >/dev/null 2>&1 || true
  fi
  return 0
}
