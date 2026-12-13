#!/usr/bin/env bash
# `@ai size s|m|l` in comments (planning flow v6, section 1; switch `commands` of ConfigMap reconcile-mode). The command is
# never a run: the EventListener leaves the reserved prefix (reserved-command.sh) out of the conversation filters, the filter
# of trigger `wake` lets the comment through, and this file scans the comments and answers.
#   scan    every CMD_SCAN_EVERY ticks, and at once after a `wake` delivery of such a comment (cmd_wake): one
#           `GET repos/{r}/issues/comments?since=<cmd-scan-at>&sort=updated` per repository of FACTORY_REPOS (ETag, at most
#           CMD_MAX_PAGES pages, comments of Bots dropped on the client). Issue and pull request conversations both come.
#   state   annotations of Lease reconcile-heartbeat (written by the reconciler only, a merge patch, only on a change):
#           ai-factory/cmd-scan-at (the `since` of the next scan) and ai-factory/cmd-handled (the last CMD_HANDLED_MAX
#           "<comment id>:<updated epoch>:<hash of the normalised text>"). A comment is handled once per (id, updated_at);
#           an edit runs again only when its normalised text differs from the one executed last (a reaction or a rendering
#           change raises updated_at too). A restart therefore repeats nothing.
#   size    a person with write (input_can_write, cached 10 minutes): Lease of the task, annotation ai-factory/size
#           {v, src: "human", comment_id, at} (`at` = updated_at of the text that was executed; an older command never
#           overwrites a newer one), label size:<v> written by the bot, reaction +1. No write: reaction -1 only, no comment.
#           A malformed command (`@ai size`, `@ai size xl`): reaction confused and one help comment (marker
#           <!-- ai-factory:cmd-reply <comment id> -->, at most one per task and author in 10 minutes).
#   go      the approval forms (`go`, `go <hex7>`, `go!`, `go ahead|on|now`; planning flow D2b) approve the plan of the task that
#           the plan gate stopped (plan-state.sh: annotation ai-factory/plan, state awaiting). A person with write; the plan
#           comment is read again by its id and must be the bot's own comment on this issue whose text before the end marker has
#           the sha of the plan (an edit or a deletion makes the plan stale); `go <hex7>` must be the sha of that plan. Then
#           reconcile creates the run issue-go-<issue id>-<sha7> (TriggerTemplate issue-comment, parameter approved-plan; 201 and
#           409 both mean it exists) and only AFTER that writes `consumed {by: <run name>}` (a crash in between: the next tick
#           gets the 409 and writes it). A go while a run of the task waits, works or is not reconciled yet is deferred (Lease
#           annotation ai-factory/cmd-pending {comment_id, at}, go_tick resolves it, after GO_PENDING_LIMIT seconds the person
#           gets "try again"); without a plan in state awaiting it gets "no plan to approve". Anything longer than the forms
#           (`@ai go ahead and refactor`) is an instruction (the EventListener starts its run); when the task waits for approval
#           it gets one reply that this is not an approval. Errors reading the Lease or GitHub: nothing is approved (fail-closed).
# observe: logs what it would do, writes nothing (no state either, the scan then looks back CMD_OBSERVE_SECONDS).
# Sourced by reconcile.sh after input.sh; needs kapi, gapi_get, gapi_post, gapi_req, header, backoff, budget_take, tl_write,
# input_can_write, mode, gh_token, ns, STATE, TASK_OF_FILE, HEARTBEAT_LEASE, BACKOFF_FILE.

source "${RDIR:-$(dirname "${BASH_SOURCE[0]}")}/reserved-command.sh"
CMD_SCAN_EVERY="${CMD_SCAN_EVERY:-5}"
CMD_MAX_PAGES="${CMD_MAX_PAGES:-3}"
CMD_HANDLED_MAX="${CMD_HANDLED_MAX:-200}"
CMD_FIRST_SCAN_SECONDS="${CMD_FIRST_SCAN_SECONDS:-3600}"
CMD_OBSERVE_SECONDS="${CMD_OBSERVE_SECONDS:-600}"
CMD_SINCE_LAG="${CMD_SINCE_LAG:-1800}"
CMD_HELP_WINDOW="${CMD_HELP_WINDOW:-600}"
GO_PENDING_LIMIT="${GO_PENDING_LIMIT:-600}"
cmd_ticks=0 cmd_since="" cmd_handled=""
# CMD_BOT_ALLOW: "login@owner/repo" pairs (space separated) of a Bot whose reserved commands count in that one repository: the canary
# (klaudiuszai[bot] in Majowka/factory-canary, whose issues the factory's own smoke run opens). Every other Bot stays ignored.
CMD_BOT_ALLOW="${CMD_BOT_ALLOW-klaudiuszai[bot]@Majowka/factory-canary}"

# cmd_bot_ok LOGIN REPO: 0 when LOGIN is a Bot allowed in REPO by CMD_BOT_ALLOW
cmd_bot_ok() { [[ " $CMD_BOT_ALLOW " == *" $1@$2 "* ]]; }

# cmd_can_write LOGIN REPO: input_can_write, and the allowed Bot of CMD_BOT_ALLOW in its repository
cmd_can_write() { if cmd_bot_ok "$1" "$2"; then return 0; fi; input_can_write "$1" "$2"; }

# cmd_wake REC: a `wake` delivery of a reserved comment (issue_comment created): scan now. The comment itself is read by
# the scan (author, whole text and edits come from GitHub, not from the 80 characters of the log).
cmd_wake() {
  local repo
  [ "$(mode commands)" != off ] || return 0
  repo="$(jq -r '.task // "" | sub("#.*$"; "")' <<<"$1")"
  [ "$(jq -r '.actor_type // ""' <<<"$1")" = User ] || { [ "$(jq -r '.actor_type // ""' <<<"$1")" = Bot ] && cmd_bot_ok "$(jq -r '.actor // ""' <<<"$1")" "$repo"; } || return 0
  if [ -n "$FACTORY_REPOS" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then return 0; fi
  : > "$STATE/cmd.scan-now"
}

# cmd_norm TEXT: the text without case and runs of white space: what "the same command" means for an edit (8 hex of its hash)
cmd_norm() { printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//' | tr '[:upper:]' '[:lower:]' | sha1sum | cut -c1-8; }

# cmd_state_read: cmd_since and cmd_handled from the heartbeat Lease; 1 when it could not be read (no scan then)
cmd_state_read() {
  local code
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${HEARTBEAT_LEASE}" "$STATE/cmd-hb.json")"
  case "$code" in
    200) cmd_since="$(jq -r '.metadata.annotations["ai-factory/cmd-scan-at"] // ""' "$STATE/cmd-hb.json")"
         cmd_handled="$(jq -r '.metadata.annotations["ai-factory/cmd-handled"] // ""' "$STATE/cmd-hb.json")" ;;
    404) cmd_since=""; cmd_handled="" ;;
    *) echo "commands: could not read the heartbeat Lease (HTTP ${code})" >&2; return 1 ;;
  esac
  [[ "$cmd_since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] || cmd_since="$(date -u -d "@$(( $(date +%s) - CMD_FIRST_SCAN_SECONDS ))" +%FT%TZ)"
}

# cmd_state_write: patches the two annotations (the Lease exists: the heartbeat creates it every tick)
cmd_state_write() {
  local code
  code="$(kapi PATCH "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases/${HEARTBEAT_LEASE}" "$STATE/cmd-hb.out" \
    -H 'Content-Type: application/merge-patch+json' \
    --data "$(jq -cn --arg s "$cmd_since" --arg h "$(printf '%s' "$cmd_handled" | tr ' ' '\n' | grep . | tail -n "$CMD_HANDLED_MAX" | tr '\n' ' ' | sed 's/ $//')" \
      '{metadata: {annotations: {"ai-factory/cmd-scan-at": $s, "ai-factory/cmd-handled": $h}}}')")"
  case "$code" in 200|201) return 0 ;; esac
  echo "commands: could not write the command state to the heartbeat Lease (HTTP ${code})" >&2; return 1
}

# cmd_react REPO COMMENT_ID CONTENT: a reaction on the comment (201 new, 200 there already)
cmd_react() {
  local code
  code="$(gapi_post "repos/$1/issues/comments/$2/reactions" "$(jq -cn --arg c "$3" '{content: $c}')" "$STATE/out.json")"
  case "$code" in 200|201) ;; *) echo "commands: reaction $3 on comment $2 failed (HTTP ${code})" >&2; return 1 ;; esac
}

# cmd_help_text KIND [ARG]: the reply: "size" (malformed size command) or a refusal of `go`
cmd_help_text() {
  case "$1" in
    go-none) printf '%s' 'Brak planu do zatwierdzenia. `@ai go` zatwierdza plan, który zatrzymała bramka planu (rozmiar L); żeby zaplanować coś nowego, napisz komentarz `@ai ...` z instrukcją.' ;;
    go-old) printf 'Ten plan jest nieaktualny: obowiązuje plan o sha7 `%s`. Napisz samo `@ai go`.' "${2:-?}" ;;
    go-changed) printf '%s' 'Plan zmienił się po tym komentarzu: nie zatwierdzam planu, którego nie było widać w chwili `@ai go`. Przeczytaj obecny plan i napisz `@ai go` jeszcze raz.' ;;
    go-gone) printf '%s' 'Komentarz z planem został usunięty albo zmieniony po opublikowaniu, więc nie ma zatwierdzonego planu. Napisz komentarz `@ai ...` z instrukcją, żeby zaplanować od nowa.' ;;
    go-busy) printf '%s' 'Nie udało się zatwierdzić planu: run tego zadania jeszcze trwa albo jego wynik nie jest zaksięgowany. Spróbuj ponownie za chwilę.' ;;
    go-pr) printf '%s' '`@ai go` dotyczy planu zadania (issue), nie pull requesta. Napisz je w komentarzu na issue.' ;;
    size-extra) printf '%s' 'Rozmiar ustawia tylko komentarz z samym `@ai size s`, `@ai size m` albo `@ai size l`, bez dalszego tekstu, a taki komentarz nie uruchamia agenta, więc rozmiaru z tego komentarza nie zapisałem. Wyślij rozmiar osobnym komentarzem, a instrukcję dla agenta w drugim komentarzu `@ai ...`.' ;;
    go-notapproval) printf '%s' 'To nie jest zatwierdzenie planu: komentarz z dalszym tekstem to instrukcja i zaplanuje zadanie od nowa. Żeby zatwierdzić obecny plan, napisz samo `@ai go`.' ;;
    *) printf '%s' 'Nie rozpoznałem komendy. Ustawienie rozmiaru to osobny komentarz z samym `@ai size s`, `@ai size m` albo `@ai size l` (bez dalszego tekstu). Komentarz zaczynający się od `@ai size` nie uruchamia agenta.' ;;
  esac
}

# cmd_help REPO N TASK AUTHOR COMMENT_ID KIND [ARG]: confused reaction and, unless limited, one help comment. 2 = try again later.
cmd_help() {
  local repo="$1" n="$2" task="$3" author="$4" id="$5" kind="$6" arg="${7:-}" f code need=2
  f="$STATE/cmd-help-$(printf '%s %s' "$task" "$author" | sha1sum | cut -c1-16)"
  if [ -e "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt "$CMD_HELP_WINDOW" ]; then need=1; fi
  budget_take "$need" || { echo "commands: help for comment ${id} waits: ${BUDGET_WHY}" >&2; return 2; }
  cmd_react "$repo" "$id" confused
  [ "$need" = 2 ] || { echo "$(date -u +%FT%TZ) commands: ${repo}#${n} comment ${id}: help reply limited (one per task and author in ${CMD_HELP_WINDOW} s)"; return 0; }
  # A restarted pod forgets the file: the marker among the latest comments keeps it to one reply per comment
  code="$(gapi_get "repos/${repo}/issues/${n}/comments?per_page=100&since=$(date -u -d "@$(( $(date +%s) - 86400 ))" +%FT%TZ)" "" "$STATE/cmd-replies.json" "$STATE/cmd-replies.headers")"
  if [ "$code" = 200 ] && jq -e --arg m "<!-- ai-factory:cmd-reply ${id} -->" 'any(.[]; (.body // "") | contains($m))' "$STATE/cmd-replies.json" >/dev/null 2>&1; then return 0; fi
  code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(jq -cn --arg b "<!-- ai-factory:cmd-reply ${id} -->
@${author} $(cmd_help_text "$kind" "$arg")" '{body: $b}')" "$STATE/out.json")"
  [ "$code" = 201 ] && : > "$f" || echo "commands: could not post the help reply on ${repo}#${n} (HTTP ${code})" >&2
  return 0
}

# cmd_size TASK REPO N V ID AT AUTHOR: the size of the task, from a person with write. 0 handled, 2 try again later.
cmd_size() {
  local task="$1" repo="$2" n="$3" v="$4" id="$5" at="$6" trepo tn o rc
  trepo="${task%#*}"; tn="${task##*#}"
  # The Lease write is not a GitHub write, so it never waits for the GitHub budget (a run started right after the command
  # reads the size from the Lease). Only the label and the reaction (1 + 1 + 2 removals) do, below.
  tl_write "$task" '((.metadata.annotations["ai-factory/size"] // "") | (try fromjson catch {})) as $cur
    | if ($cur.at // "") > $at then empty
      else .metadata.annotations["ai-factory/size"] = ({v: $v, src: "human", comment_id: ($id | tonumber), at: $at} | tojson) end' \
    --arg v "$v" --arg id "$id" --arg at "$at"
  rc=$?
  case "$rc" in
    0) echo "$(date -u +%FT%TZ) commands: ${task} size ${v} (comment ${id}, ${at})" ;;
    2) echo "$(date -u +%FT%TZ) commands: ${task} size ${v} (comment ${id}) is older than the size it has: not applied" ;;
    *) echo "commands: could not write the size of ${task}" >&2; return 2 ;;
  esac
  # No budget for the label and the reaction: the size is already in the Lease; the comment is scanned again at the next
  # tick (cmd_scan asks for it) and the same Lease write is repeated harmlessly (same `at`)
  budget_take 4 || { echo "commands: label and reaction of the size of ${task} wait: ${BUDGET_WHY}" >&2; return 2; }
  if [ "$rc" = 0 ]; then
    gapi_post "repos/${trepo}/issues/${tn}/labels" "$(jq -cn --arg l "size:${v}" '{labels: [$l]}')" "$STATE/out.json" >/dev/null
    for o in s m l; do
      [ "$o" = "$v" ] || gapi_req DELETE "repos/${trepo}/issues/${tn}/labels/size%3A${o}" "" "$STATE/out.json" >/dev/null
    done
  fi
  cmd_react "$repo" "$id" +1
  return 0
}

# cmd_kind BODY: size (a reserved `@ai size ...`), go (an approval form), goinstr (`@ai go ...` that is an instruction) or none
cmd_kind() {
  jq -rn --arg b "$1" --arg r "$RESERVED_CMD_RE" --arg g "$GO_ANY_RE" \
    'if ($b | test($g)) then (if ($b | test($r)) then "go" else "goinstr" end) elif ($b | test($r)) then "size" else "none" end' 2>/dev/null || echo none
}

# go_plan_read TASK: the plan annotation of the task Lease into go_plan (a JSON object, or empty); 2 when it could not be read
go_plan_read() {
  local code; go_plan=""
  code="$(tl_get "$1")"
  case "$code" in
    200) go_plan="$(jq -c '(.metadata.annotations["ai-factory/plan"] // "") | (try fromjson catch null) | select(type == "object")' "$TL_DIR/lease.json" 2>/dev/null)" ;;
    404) ;;
    *) echo "commands: could not read the Lease of $1 (HTTP ${code}): nothing is approved" >&2; return 2 ;;
  esac
  return 0
}
# go_state: the state of go_plan ("" without a plan)
go_state() { jq -r '.state // ""' <<<"${go_plan:-null}" 2>/dev/null; }

# go_busy TASK: 0 when a run of the task waits, works, or ended and is not in the Lease yet (no ai-factory/reconciled), 1 when
# none does, 2 when the runs are not known (runs.jsonl of reconcile_tick)
go_busy() {
  [ -e "$STATE/runs.jsonl" ] || return 2
  jq -e --arg t "$1" --rawfile m "$TASK_OF_FILE" '
    ($m | split("\n") | map(select(length > 0) | split(" ") | {key: .[0], value: .[1]}) | from_entries) as $of
    | select(.key != null and ($of[.key] // .key) == $t and (.done == null or .reconciled == null))' "$STATE/runs.jsonl" >/dev/null 2>&1
  case $? in 0) return 0 ;; 4|1) return 1 ;; *) return 2 ;; esac
}

# go_pending_set TASK COMMENT_ID: the go waits for the run of the task (ai-factory/cmd-pending {comment_id, at}; the time of the
# first deferral of that comment stays). 0 written or there already, 1 on an error.
go_pending_set() {
  tl_write "$1" '((.metadata.annotations["ai-factory/cmd-pending"] // "") | (try fromjson catch null)) as $c
    | if $c != null and ($c.comment_id // 0) == ($id | tonumber) then empty
      else .metadata.annotations["ai-factory/cmd-pending"] = ({comment_id: ($id | tonumber), at: $t} | tojson) end' --arg id "$2"
  case $? in 0|2) return 0 ;; *) return 1 ;; esac
}
# go_finish_set TASK COMMENT_ID RUN SHA: the run RUN of the approval exists but consumed could not be written: go_tick finishes it
# (it writes consumed without waiting for any run; a plan that is not awaiting that sha any more ends it). 0 written, 1 error.
go_finish_set() {
  tl_write "$1" '.metadata.annotations["ai-factory/cmd-pending"] = ({comment_id: ($id | tonumber), at: $t, finish: {run: $run, sha: $sha}} | tojson)' \
    --arg id "$2" --arg run "$3" --arg sha "$4" >/dev/null 2>&1
}
# go_consume TASK SHA RUN: awaiting plan SHA -> consumed {by: RUN}. 0 written, 2 the plan is not awaiting that sha (consumed by RUN
# already, replaced, stale), 1 error. Idempotent.
go_consume() {
  tl_write "$1" '((.metadata.annotations["ai-factory/plan"] // "") | (try fromjson catch null)) as $p
    | if $p == null then empty
      elif $p.state == "consumed" and $p.by == $name then empty
      elif $p.state == "awaiting" and $p.sha == $sha then .metadata.annotations["ai-factory/plan"] = ($p + {state: "consumed", by: $name, at: $t} | tojson)
      else empty end' --arg name "$3" --arg sha "$2"
}
# go_pending_clear TASK COMMENT_ID
go_pending_clear() {
  tl_write "$1" '((.metadata.annotations["ai-factory/cmd-pending"] // "") | (try fromjson catch null)) as $c
    | if $c != null and ($c.comment_id // 0) == ($id | tonumber) then del(.metadata.annotations["ai-factory/cmd-pending"]) else empty end' --arg id "$2" >/dev/null 2>&1
  return 0
}
# go_plan_stale TASK SHA: the plan with that sha is gone or was edited: it needs new planning
go_plan_stale() {
  tl_write "$1" '((.metadata.annotations["ai-factory/plan"] // "") | (try fromjson catch null)) as $p
    | if $p != null and $p.state == "awaiting" and $p.sha == $sha then .metadata.annotations["ai-factory/plan"] = ($p + {state: "stale"} | tojson) else empty end' --arg sha "$2" >/dev/null 2>&1
  return 0
}

# go_apply TASK REPO N ID LOGIN WANT: the approval of the plan of TASK by the comment ID of LOGIN (who has write; N: the issue of
# the comment, = the task); WANT: the sha7 the person named, or empty; GOAT: created_at of the go comment (the plan comment must not be newer). 0 handled, 2 try again (nothing was approved).
go_apply() {
  local task="$1" repo="$2" n="$3" id="$4" login="$5" want="$6" goat="${7:-}" trepo tn sha cid returns name code base params pat
  trepo="${task%#*}"; tn="${task##*#}"
  go_plan_read "$task" || return 2
  if [ "$(go_state)" != awaiting ]; then
    cmd_help "$repo" "$n" "$task" "$login" "$id" go-none; return $?
  fi
  sha="$(jq -r '.sha // ""' <<<"$go_plan")"; cid="$(jq -r '.comment_id // ""' <<<"$go_plan")"; returns="$(jq -r '.returns // 0' <<<"$go_plan")"
  [[ "$sha" =~ ^[0-9a-f]{16}$ && "$cid" =~ ^[0-9]+$ && "$returns" =~ ^[0-9]+$ ]] || { echo "commands: the plan of ${task} is malformed: nothing is approved" >&2; return 2; }
  if [ -n "$want" ] && [ "$want" != "${sha:0:7}" ]; then
    cmd_help "$repo" "$n" "$task" "$login" "$id" go-old "${sha:0:7}"; return $?
  fi
  # The plan comment, read again by its id: the bot's own, on this issue, with the text the plan has the sha of
  code="$(gapi_get "repos/${trepo}/issues/comments/${cid}" "" "$STATE/go-plan.json" "$STATE/go-plan.headers")"
  case "$code" in
    200) ;;
    404|410) go_plan_stale "$task" "$sha"; cmd_help "$repo" "$n" "$task" "$login" "$id" go-gone; return $? ;;
    403|429) backoff "$STATE/go-plan.headers" "$STATE/go-plan.json" || true; return 2 ;;
    *) echo "commands: could not read the plan comment ${cid} of ${task} (HTTP ${code}): nothing is approved" >&2; return 2 ;;
  esac
  if ! jq -e --arg bot "${FACTORY_BOT_LOGIN:-klaudiuszai[bot]}" --arg u "$trepo" --arg n "$tn" \
      '.user.login == $bot and ((.issue_url // "") | endswith("/repos/\($u)/issues/\($n)"))' "$STATE/go-plan.json" >/dev/null 2>&1 \
    || [ "$(jq -r '.body // ""' "$STATE/go-plan.json" | plan_body_sha)" != "$sha" ]; then
    echo "$(date -u +%FT%TZ) commands: the plan comment ${cid} of ${task} is not the bot's plan with sha ${sha}: the plan is stale"
    go_plan_stale "$task" "$sha"; cmd_help "$repo" "$n" "$task" "$login" "$id" go-gone; return $?
  fi
  # The plan the person saw is older than their go: a plan comment newer than the go was never looked at (empty or unparsable time: not approved)
  pat="$(jq -r '.created_at // ""' "$STATE/go-plan.json")"
  if [ -z "$goat" ] || [ -z "$pat" ] || [ "$(date -d "$pat" +%s 2>/dev/null || echo 1)" -gt "$(date -d "$goat" +%s 2>/dev/null || echo 0)" ]; then
    echo "$(date -u +%FT%TZ) commands: the plan comment ${cid} of ${task} (${pat:-?}) is newer than the go ${id} (${goat:-?}): not approved"
    cmd_help "$repo" "$n" "$task" "$login" "$id" go-changed; return $?
  fi
  code="$(gapi_get "repos/${trepo}/issues/${tn}" "" "$STATE/go-issue.json" "$STATE/go-issue.headers")"
  [ "$code" = 200 ] || { echo "commands: could not read ${task} (HTTP ${code}): nothing is approved" >&2; return 2; }
  if [ "$(jq -r .state "$STATE/go-issue.json")" != open ]; then echo "$(date -u +%FT%TZ) commands: ${task} is closed: go ignored"; return 0; fi
  code="$(gapi_get "repos/${trepo}" "" "$STATE/go-repo.json" "$STATE/go-repo.headers")"
  [ "$code" = 200 ] || { echo "commands: could not read ${trepo} (HTTP ${code}): nothing is approved" >&2; return 2; }
  base="$(jq -r '.default_branch // "master"' "$STATE/go-repo.json")"
  budget_take 1 || { echo "commands: go of ${task} waits: ${BUDGET_WHY}" >&2; return 2; }
  name="issue-go-$(jq -r .id "$STATE/go-issue.json")-${sha:0:7}"; [ "$returns" -eq 0 ] || name="${name}-r${returns}"
  params="$(jq -c --arg r "$trepo" --arg b "$base" --arg a "$login" --arg c "$id" --arg p "${sha:0:7}" \
    '{"event-type": "issue_comment", "repo-url": "https://github.com/\($r).git", "repo-full-name": $r, issue: (.number | tostring), "issue-title": .title,
      "comment-id": $c, "comment-author": $a, "comment-body": "@ai go", "base-branch": $b, "approved-plan": $p}' "$STATE/go-issue.json")"
  # 1. the run (201 and 409 are both "it exists"); 2. only then the plan is consumed: a crash in between is repaired by the next
  # try, which gets the 409 and writes it
  input_template_run issue-comment "$name" "$params" "$(jq -cn --arg a "$login" '{"ai-factory/actor": $a, "ai-factory/started-by": "@ai go"}')" || return 2
  go_consume "$task" "$sha" "$name"
  case $? in
    0) echo "$(date -u +%FT%TZ) commands: ${task} plan ${sha:0:7} approved by ${login} (comment ${id}): consumed by ${name}" ;;
    2) echo "$(date -u +%FT%TZ) commands: ${task} plan is not awaiting ${sha:0:7} any more (consumed by ${name} before, or replaced)" ;;
    *) echo "commands: could not write consumed for ${name} on ${task}: go_tick finishes it" >&2
       # The run exists: a note on the task (cmd-pending finish) lets every tick finish the approval, whatever happens to the comment
       go_finish_set "$task" "$id" "$name" "$sha" || true
       return 2 ;;
  esac
  cmd_react "$repo" "$id" +1
  return 0
}

# cmd_go TASK REPO N ID LOGIN WANT: `@ai go` of a person with write. A pull request: "go is about the plan of the task". A
# run of the task that waits, works or is not reconciled: deferred. 0 handled, 2 try again at the next scan.
cmd_go() {
  local task="$1" repo="$2" n="$3" id="$4" login="$5" want="$6" goat="${7:-}"
  if [ "$task" != "${repo}#${n}" ]; then cmd_help "$repo" "$n" "$task" "$login" "$id" go-pr; return $?; fi
  go_busy "$task"
  case $? in
    0) go_pending_set "$task" "$id" || { echo "commands: could not defer the go of ${task}" >&2; return 2; }
       echo "$(date -u +%FT%TZ) commands: ${task} go (comment ${id}) deferred: a run of the task is not finished and reconciled yet"
       return 0 ;;
    2) return 2 ;;
  esac
  go_apply "$task" "$repo" "$n" "$id" "$login" "$want" "$goat"
}

# cmd_goinstr TASK REPO N LOGIN ID: an instruction that starts with `go` (it starts its own run): for a task that waits for approval
# the one reply "this is not an approval". 0 handled, 2 try again.
cmd_goinstr() {
  go_plan_read "$1" || return 2
  [ "$(go_state)" = awaiting ] || return 0
  cmd_help "$2" "$3" "$1" "$4" "$5" go-notapproval
}

# go_tick: the deferred go commands (annotation ai-factory/cmd-pending of the task Leases), after outcomes_tick. The comment is read
# again by its id (author, text), the person's write permission checked again, then go_apply. After GO_PENDING_LIMIT seconds
# of waiting (or of errors) the person gets "try again" and the deferral ends.
go_tick() {
  local fin_run fin_sha code line task cid at age trepo tn n repo login body want rc
  [ "$(mode commands)" = enforce ] || return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  code="$(kapi GET "/apis/coordination.k8s.io/v1/namespaces/${ns}/leases?labelSelector=ai-factory%2Ftask-lease%3Dtrue" "$STATE/go-leases.json")"
  [ "$code" = 200 ] || return 0
  jq -c '.items[] | (.metadata.annotations["ai-factory/task"] // "") as $t
    | ((.metadata.annotations["ai-factory/cmd-pending"] // "") | (try fromjson catch null)) as $p
    | select($t != "" and $p != null and ($p.comment_id | type) == "number") | {task: $t, id: $p.comment_id, at: ($p.at // ""), fin_run: ($p.finish.run // ""), fin_sha: ($p.finish.sha // "")}' "$STATE/go-leases.json" > "$STATE/go-pending.jsonl" 2>/dev/null || return 0
  [ -s "$STATE/go-pending.jsonl" ] || return 0
  gh_token || return 1
  while IFS= read -r line; do
    task="$(jq -r .task <<<"$line")"; cid="$(jq -r .id <<<"$line")"; at="$(jq -r .at <<<"$line")"
    trepo="${task%#*}"; tn="${task##*#}"
    [[ "$cid" =~ ^[0-9]+$ && "$trepo" =~ ^[^/]+/[^/]+$ && "$tn" =~ ^[0-9]+$ ]] || continue
    if [ -n "$FACTORY_REPOS" ] && [[ " $FACTORY_REPOS " != *" ${trepo} "* ]]; then continue; fi
    age=$(( $(date +%s) - $(date -d "${at}" +%s 2>/dev/null || echo 0) ))
    fin_run="$(jq -r .fin_run <<<"$line")"; fin_sha="$(jq -r .fin_sha <<<"$line")"
    if [ -n "$fin_run" ]; then
      # The run of this approval exists, only consumed is missing
      [[ "$fin_sha" =~ ^[0-9a-f]{16}$ ]] || { go_pending_clear "$task" "$cid"; continue; }
      go_consume "$task" "$fin_sha" "$fin_run"; rc=$?
      if [ "$rc" = 1 ]; then echo "commands: could not write consumed for ${fin_run} on ${task}: next tick" >&2; continue; fi
      [ "$rc" != 0 ] || { echo "$(date -u +%FT%TZ) commands: ${task} consumed by ${fin_run} (finished by go_tick)"; budget_take 1 && cmd_react "$trepo" "$cid" +1; }
      go_pending_clear "$task" "$cid"; continue
    fi
    code="$(gapi_get "repos/${trepo}/issues/comments/${cid}" "" "$STATE/go-cmd.json" "$STATE/go-cmd.headers")"
    case "$code" in
      200) ;;
      404|410) go_pending_clear "$task" "$cid"; continue ;;
      403|429) backoff "$STATE/go-cmd.headers" "$STATE/go-cmd.json" || true; return 1 ;;
      *) echo "commands: could not read the deferred go comment ${cid} (HTTP ${code})" >&2; continue ;;
    esac
    login="$(jq -r '.user.login // ""' "$STATE/go-cmd.json")"; body="$(jq -r '.body // ""' "$STATE/go-cmd.json")"; n="$tn"
    repo="$trepo"
    want="$(jq -rn --arg b "$body" --arg re "$GO_CMD_RE" '$b | match($re) | .captures[0].string // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    if ! jq -en --arg b "$body" --arg re "$GO_CMD_RE" '$b | test($re)' >/dev/null 2>&1; then
      echo "$(date -u +%FT%TZ) commands: the deferred go comment ${cid} of ${task} is no approval any more (edited): dropped"; go_pending_clear "$task" "$cid"; continue
    fi
    go_busy "$task"; rc=$?
    if [ "$rc" != 1 ]; then
      # Still busy (or the runs unknown): wait, up to the limit
      if [ "$age" -ge "$GO_PENDING_LIMIT" ]; then
        echo "$(date -u +%FT%TZ) commands: the go of ${task} (comment ${cid}) waited ${age}s: try again"
        cmd_help "$repo" "$n" "$task" "$login" "$cid" go-busy; [ $? = 2 ] || go_pending_clear "$task" "$cid"
      fi
      continue
    fi
    cmd_can_write "$login" "$trepo"; code=$?
    [ "$code" = 2 ] && continue
    if [ "$code" != 0 ]; then
      budget_take 1 && cmd_react "$repo" "$cid" -1
      go_pending_clear "$task" "$cid"; continue
    fi
    go_apply "$task" "$repo" "$n" "$cid" "$login" "$want" "$(jq -r '.created_at // ""' "$STATE/go-cmd.json")"; rc=$?
    if [ "$rc" = 0 ]; then go_pending_clear "$task" "$cid"
    elif [ "$age" -ge "$GO_PENDING_LIMIT" ]; then
      cmd_help "$repo" "$n" "$task" "$login" "$cid" go-busy; [ $? = 2 ] || go_pending_clear "$task" "$cid"
    fi
  done < "$STATE/go-pending.jsonl"
  return 0
}

# cmd_handle REC: one reserved comment. 0 = handled (or nothing to do), 2 = try again at the next scan (the scan stops),
# 3 = only this comment tries again at the next scan (the scan goes on).
cmd_handle() {
  local rec="$1" id upd at body login url x repo n key hash old last task code v kind cm
  cm="$(mode commands)"
  id="$(jq -r .id <<<"$rec")"; upd="$(jq -r .updated_at <<<"$rec")"; login="$(jq -r .login <<<"$rec")"
  body="$(jq -r .body <<<"$rec")"; url="$(jq -r .issue_url <<<"$rec")"
  x="${url#*/repos/}"; repo="${x%/issues/*}"; n="${x##*/}"
  [[ "$id" =~ ^[0-9]+$ && "$repo" =~ ^[^/]+/[^/]+$ && "$n" =~ ^[0-9]+$ ]] || return 0
  if [ -n "$FACTORY_REPOS" ] && [[ " $FACTORY_REPOS " != *" ${repo} "* ]]; then return 0; fi
  at="$upd"; key="${id}:$(date -d "$upd" +%s):"; hash="$(cmd_norm "$body")"
  [[ " $cmd_handled " == *" ${key}"* ]] && return 0
  # The same text edited (or only touched): the new updated_at is noted, nothing runs again
  # (only the last entry of this comment counts: A -> B -> A is a new command A, not "the same text as before")
  last=""
  for old in $cmd_handled; do [ "${old%%:*}" = "$id" ] && last="$old"; done
  if [ -n "$last" ] && [ "${last##*:}" = "$hash" ]; then
    cmd_handled="$cmd_handled ${key}${hash}"; cmd_dirty=1; return 0
  fi
  # The task of a pull request is its issue (load-factory-config reads the Lease of that issue). TASK_OF_FILE lists only the pull
  # requests with a live run, so a pull request outside it is resolved the way reconcile.sh does (branch issue-<nr>, Closes #<nr>);
  # an issue (the pull request lookup answers 404) and an unreadable pull request stay their own task
  task="$(awk -v k="${repo}#${n}" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null)"
  if [ -z "$task" ] && [ "$cm" != observe ] && declare -F pr_task >/dev/null; then
    task="$(pr_task "${repo}#${n}" 2>"$STATE/pr-task.err")"
    if [ -z "$task" ]; then
      # Nothing came back: an issue (HTTP 404) stays its own task; GitHub's request to wait or any other error is tried again at
      # the next scan, so a transient error never sends the size to the Lease of the pull request
      if [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ]; then return 2; fi
      if grep -q 'unreadable pull request\|could not read' "$STATE/pr-task.err" 2>/dev/null && ! grep -q 'HTTP 404' "$STATE/pr-task.err"; then
        echo "commands: the task of ${repo}#${n} could not be resolved, comment ${id} waits: $(head -n1 "$STATE/pr-task.err")" >&2; return 3
      fi
    fi
  fi
  task="${task:-${repo}#${n}}"
  kind="$(cmd_kind "$body")"
  if [ "$cm" = observe ]; then
    # An instruction that starts with `go` is no command: observe has nothing to show for it
    [ "$kind" != goinstr ] || return 0
    echo "$(date -u +%FT%TZ) observe: commands: ${repo}#${n} comment ${id} by ${login} (${at}): would handle"
    # A visible sign that the command was seen and not executed: an `eyes` reaction, once per comment (the observe scan
    # starts from a fixed look-back every time, so the ids already marked are kept in a file of the pod)
    if ! grep -qx "$id" "$STATE/cmd-observe-seen" 2>/dev/null; then
      budget_take 1 && cmd_react "$repo" "$id" eyes && echo "$id" >> "$STATE/cmd-observe-seen"
    fi
    return 0
  fi
  [ "$kind" != none ] || return 0
  cmd_can_write "$login" "${task%#*}"; code=$?
  [ "$code" = 2 ] && return 2
  if [ "$code" != 0 ]; then
    # An instruction that starts with `go` of a person without write: its run is refused by authorize-author, nothing to add
    if [ "$kind" != goinstr ]; then
      budget_take 1 || { echo "commands: -1 on comment ${id} waits: ${BUDGET_WHY}" >&2; return 2; }
      cmd_react "$repo" "$id" -1
      echo "$(date -u +%FT%TZ) commands: ${repo}#${n} comment ${id}: ${login} has no write"
    fi
  else
    case "$kind" in
      go)
        v="$(jq -rn --arg b "$body" --arg re "$GO_CMD_RE" '$b | match($re) | .captures[0].string // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
        cmd_go "$task" "$repo" "$n" "$id" "$login" "$v" "$(jq -r '.created_at // ""' <<<"$rec")"; [ $? = 2 ] && return 2 ;;
      goinstr) cmd_goinstr "$task" "$repo" "$n" "$login" "$id"; [ $? = 2 ] && return 2 ;;
      *)
        v="$(jq -rn --arg b "$body" --arg re "$SIZE_CMD_RE" '$b | match($re) | .captures[0].string // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
        case "$v" in
          s|m|l) cmd_size "$task" "$repo" "$n" "$v" "$id" "$at" "$login"; [ $? = 2 ] && return 2 ;;
          *)
            # A valid size line followed by more text: say what to do instead of the generic reply
            hk=size
            jq -en --arg b "$body" --arg re "$SIZE_LINE_RE" '$b | test($re)' >/dev/null 2>&1 && hk=size-extra
            cmd_help "$repo" "$n" "$task" "$login" "$id" "$hk"; [ $? = 2 ] && return 2 ;;
        esac ;;
    esac
  fi
  cmd_handled="$cmd_handled ${key}${hash}"; cmd_dirty=1
  return 0
}

# cmd_scan_repo REPO: reads the comments since cmd_since into $STATE/cmd.items.jsonl; sets cmd_seen (comments of any
# author), cmd_cand (where the next scan may start), cmd_fail. 1 on GitHub's request to wait.
cmd_scan_repo() {
  local repo="$1" url page=1 etagf etag code last has_next
  url="repos/${repo}/issues/comments?since=${cmd_since}&sort=updated&direction=asc&per_page=100"
  etagf="$STATE/cmd-etag-$(printf '%s %s' "$repo" "$cmd_since" | sha1sum | cut -c1-16)"
  while :; do
    etag=""; [ "$page" = 1 ] && etag="$(cat "$etagf" 2>/dev/null)"
    code="$(gapi_get "${url}&page=${page}" "$etag" "$STATE/cmd.page.json" "$STATE/cmd.page.headers")"
    case "$code" in
      304) return 0 ;;
      200) ;;
      403|429) backoff "$STATE/cmd.page.headers" "$STATE/cmd.page.json" || true; cmd_fail=1; return 1 ;;
      *) echo "commands: could not read the comments of ${repo} (HTTP ${code})" >&2; cmd_fail=1; return 0 ;;
    esac
    has_next=0
    grep -qi '^link:.*rel="next"' "$STATE/cmd.page.headers" && has_next=1
    if [ "$page" = 1 ]; then
      if [ "$has_next" = 0 ]; then header "$STATE/cmd.page.headers" etag > "$etagf"
      else rm -f "$etagf"; fi
    fi
    cmd_seen=$(( cmd_seen + $(jq 'length' "$STATE/cmd.page.json") ))
    jq -c --arg re "$RESERVED_CMD_RE" --arg gre "$GO_ANY_RE" --arg allow "$CMD_BOT_ALLOW" --arg repo "$repo" '.[] | select(((.user.type // "") != "Bot" or ((.user.login // "") as $l | ((($allow | split(" ")) | index($l + "@" + $repo)) != null))) and (.body // "") != "" and (((.body | test($re)) or (.body | test($gre))) // false))
      | {id, updated_at, created_at, login: .user.login, body, issue_url}' "$STATE/cmd.page.json" >> "$STATE/cmd.items.jsonl"
    if [ "$has_next" = 1 ]; then
      if [ "$page" -ge "$CMD_MAX_PAGES" ]; then
        # Cut short: the next scan starts where this one stopped (sorted by update, as `since` filters by it, so nothing before it is missed)
        last="$(jq -r '.[-1].updated_at // ""' "$STATE/cmd.page.json")"
        echo "commands: ${repo} has more than ${CMD_MAX_PAGES} pages of comments since ${cmd_since}, the rest at the next scan" >&2
        [ -z "$last" ] || [[ -n "$cmd_cand" && "$cmd_cand" < "$last" ]] || cmd_cand="$last"
        return 0
      fi
      page=$((page + 1))
    else return 0; fi
  done
}

# cmd_scan: one scan, when it is due (every CMD_SCAN_EVERY ticks, or at once after a wake delivery of a reserved comment)
cmd_scan() {
  local cm repo rec start new old_since rc
  cm="$(mode commands)"; [ "$cm" != off ] || return 0
  cmd_ticks=$((cmd_ticks + 1))
  if [ -e "$STATE/cmd.scan-now" ]; then rm -f "$STATE/cmd.scan-now"
  elif [ "$cmd_ticks" -lt "$CMD_SCAN_EVERY" ] && [ "$cmd_ticks" -gt 1 ]; then return 0; fi
  cmd_ticks=1
  [ -n "$FACTORY_REPOS" ] || return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 1
  gh_token || return 1
  if [ "$cm" = observe ]; then cmd_since="$(date -u -d "@$(( $(date +%s) - CMD_OBSERVE_SECONDS ))" +%FT%TZ)"; cmd_handled=""
  else cmd_state_read || return 1; fi
  old_since="$cmd_since"
  start="$(date -u -d "@$(( $(date +%s) - 10 ))" +%FT%TZ)"
  : > "$STATE/cmd.items.jsonl"; cmd_seen=0 cmd_cand="" cmd_fail=0 cmd_dirty=0
  for repo in $FACTORY_REPOS; do cmd_scan_repo "$repo" || break; done
  # Oldest edit first: the newest command is the last one written
  jq -cs 'sort_by(.updated_at, .id) | .[]' "$STATE/cmd.items.jsonl" > "$STATE/cmd.sorted.jsonl" 2>/dev/null
  while IFS= read -r rec; do
    cmd_handle "$rec"; rc=$?
    # 2: GitHub or the budget asks to wait: stop. 3: only this comment waits (its pull request cannot be resolved now): the
    # later ones go on, and `since` stays where it is (cmd_fail), so this one is read again at the next scan
    [ "$rc" = 2 ] && { cmd_fail=1; break; }
    [ "$rc" = 3 ] && cmd_fail=1
  done < "$STATE/cmd.sorted.jsonl"
  [ "$cm" = enforce ] || return 0
  # A command that waited (budget, permission check, GitHub's request to wait) or a scan cut short at CMD_MAX_PAGES:
  # the next tick scans again, not CMD_SCAN_EVERY ticks later
  [ "$cmd_fail" = 0 ] && [ -z "$cmd_cand" ] || : > "$STATE/cmd.scan-now"
  # The next scan starts at this one's start (or where a cut-short one stopped) once comments came and nothing failed, but
  # the Lease is written only when something was handled, cut short, or `since` is CMD_SINCE_LAG seconds behind: Bots keep
  # editing their status comments, and a write per scan for that is not worth it (the handled set makes a longer look-back
  # harmless, and while nothing changes the next GET can be answered 304, ETag)
  new="${cmd_cand:-$start}"
  if [ "$cmd_fail" = 0 ] && [ "$cmd_seen" -gt 0 ] && { [ -n "$cmd_cand" ] || [ "$cmd_dirty" = 1 ] || [ $(( $(date -d "$new" +%s) - $(date -d "$cmd_since" +%s) )) -gt "$CMD_SINCE_LAG" ]; }; then
    cmd_since="$new"
  fi
  [ "$cmd_since" != "$old_since" ] || [ "$cmd_dirty" = 1 ] || return 0
  cmd_state_write
}
