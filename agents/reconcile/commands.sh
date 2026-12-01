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
#   go      the approval forms are reserved too but handled by a later step: here they get the same help comment.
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
cmd_ticks=0 cmd_since="" cmd_handled=""

# cmd_wake REC: a `wake` delivery of a reserved comment (issue_comment created): scan now. The comment itself is read by
# the scan (author, whole text and edits come from GitHub, not from the 80 characters of the log).
cmd_wake() {
  local repo
  [ "$(mode commands)" != off ] || return 0
  [ "$(jq -r '.actor_type // ""' <<<"$1")" = User ] || return 0
  repo="$(jq -r '.task // "" | sub("#.*$"; "")' <<<"$1")"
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

# cmd_help_text KIND: the help reply ("size": malformed size command, "go": approval forms, handled later)
cmd_help_text() {
  case "$1" in
    go) printf '%s' 'Zatwierdzanie planu komendą `go` nie jest jeszcze włączone. Instrukcję dla agenta napisz zwykłym komentarzem zaczynającym się od `@ai`.' ;;
    *) printf '%s' 'Nie rozpoznałem komendy. Ustawienie rozmiaru to osobny komentarz z samym `@ai size s`, `@ai size m` albo `@ai size l` (bez dalszego tekstu). Komentarz zaczynający się od `@ai size` nie uruchamia agenta.' ;;
  esac
}

# cmd_help REPO N TASK AUTHOR COMMENT_ID KIND: confused reaction and, unless limited, one help comment. 2 = try again later.
cmd_help() {
  local repo="$1" n="$2" task="$3" author="$4" id="$5" kind="$6" f code need=2
  f="$STATE/cmd-help-$(printf '%s %s' "$task" "$author" | sha1sum | cut -c1-16)"
  if [ -e "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt "$CMD_HELP_WINDOW" ]; then need=1; fi
  budget_take "$need" || { echo "commands: help for comment ${id} waits: ${BUDGET_WHY}" >&2; return 2; }
  cmd_react "$repo" "$id" confused
  [ "$need" = 2 ] || { echo "$(date -u +%FT%TZ) commands: ${repo}#${n} comment ${id}: help reply limited (one per task and author in ${CMD_HELP_WINDOW} s)"; return 0; }
  # A restarted pod forgets the file: the marker among the latest comments keeps it to one reply per comment
  code="$(gapi_get "repos/${repo}/issues/${n}/comments?per_page=100&since=$(date -u -d "@$(( $(date +%s) - 86400 ))" +%FT%TZ)" "" "$STATE/cmd-replies.json" "$STATE/cmd-replies.headers")"
  if [ "$code" = 200 ] && jq -e --arg m "<!-- ai-factory:cmd-reply ${id} -->" 'any(.[]; (.body // "") | contains($m))' "$STATE/cmd-replies.json" >/dev/null 2>&1; then return 0; fi
  code="$(gapi_post "repos/${repo}/issues/${n}/comments" "$(jq -cn --arg b "<!-- ai-factory:cmd-reply ${id} -->
@${author} $(cmd_help_text "$kind")" '{body: $b}')" "$STATE/out.json")"
  [ "$code" = 201 ] && : > "$f" || echo "commands: could not post the help reply on ${repo}#${n} (HTTP ${code})" >&2
  return 0
}

# cmd_size TASK REPO N V ID AT AUTHOR: the size of the task, from a person with write. 0 handled, 2 try again later.
cmd_size() {
  local task="$1" repo="$2" n="$3" v="$4" id="$5" at="$6" trepo tn o rc
  trepo="${task%#*}"; tn="${task##*#}"
  # The Lease write is not a GitHub write, the label and the reaction are: 1 + 1 + 2 removals
  budget_take 4 || { echo "commands: size of ${task} waits: ${BUDGET_WHY}" >&2; return 2; }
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
  if [ "$rc" = 0 ]; then
    gapi_post "repos/${trepo}/issues/${tn}/labels" "$(jq -cn --arg l "size:${v}" '{labels: [$l]}')" "$STATE/out.json" >/dev/null
    for o in s m l; do
      [ "$o" = "$v" ] || gapi_req DELETE "repos/${trepo}/issues/${tn}/labels/size%3A${o}" "" "$STATE/out.json" >/dev/null
    done
  fi
  cmd_react "$repo" "$id" +1
  return 0
}

# cmd_handle REC: one reserved comment. 0 = handled (or nothing to do), 2 = try again at the next scan.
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
  task="$(awk -v k="${repo}#${n}" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null)"; task="${task:-${repo}#${n}}"
  if [ "$cm" = observe ]; then
    echo "$(date -u +%FT%TZ) observe: commands: ${repo}#${n} comment ${id} by ${login} (${at}): would handle"
    # A visible sign that the command was seen and not executed: an `eyes` reaction, once per comment (the observe scan
    # starts from a fixed look-back every time, so the ids already marked are kept in a file of the pod)
    if ! grep -qx "$id" "$STATE/cmd-observe-seen" 2>/dev/null; then
      budget_take 1 && cmd_react "$repo" "$id" eyes && echo "$id" >> "$STATE/cmd-observe-seen"
    fi
    return 0
  fi
  input_can_write "$login" "${task%#*}"; code=$?
  [ "$code" = 2 ] && return 2
  if [ "$code" != 0 ]; then
    budget_take 1 || { echo "commands: -1 on comment ${id} waits: ${BUDGET_WHY}" >&2; return 2; }
    cmd_react "$repo" "$id" -1
    echo "$(date -u +%FT%TZ) commands: ${repo}#${n} comment ${id}: ${login} has no write"
  else
    v="$(jq -rn --arg b "$body" --arg re "$SIZE_CMD_RE" '$b | match($re) | .captures[0].string // empty' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    kind=size; [[ "$body" =~ ^@ai[[:space:]]+[Gg][Oo] ]] && kind=go
    case "$v" in
      s|m|l) cmd_size "$task" "$repo" "$n" "$v" "$id" "$at" "$login"; [ $? = 2 ] && return 2 ;;
      *) cmd_help "$repo" "$n" "$task" "$login" "$id" "$kind"; [ $? = 2 ] && return 2 ;;
    esac
  fi
  cmd_handled="$cmd_handled ${key}${hash}"; cmd_dirty=1
  return 0
}

# cmd_scan_repo REPO: reads the comments since cmd_since into $STATE/cmd.items.jsonl; sets cmd_seen (comments of any
# author), cmd_cand (where the next scan may start), cmd_fail. 1 on GitHub's request to wait.
cmd_scan_repo() {
  local repo="$1" url page=1 etagf etag code last
  url="repos/${repo}/issues/comments?since=${cmd_since}&sort=updated&direction=asc&per_page=100"
  etagf="$STATE/cmd-etag-$(printf '%s %s' "$repo" "$cmd_since" | sha1sum | cut -c1-16)"
  while :; do
    etag=""; [ "$page" = 1 ] && etag="$(cat "$etagf" 2>/dev/null)"
    code="$(gapi_get "${url}&page=${page}" "$etag" "$STATE/cmd.page.json" "$STATE/cmd.page.headers")"
    case "$code" in
      304) return 0 ;;
      200) ;;
      403|429) backoff "$STATE/cmd.page.headers"; cmd_fail=1; return 1 ;;
      *) echo "commands: could not read the comments of ${repo} (HTTP ${code})" >&2; cmd_fail=1; return 0 ;;
    esac
    [ "$page" != 1 ] || header "$STATE/cmd.page.headers" etag > "$etagf"
    cmd_seen=$(( cmd_seen + $(jq 'length' "$STATE/cmd.page.json") ))
    jq -c --arg re "$RESERVED_CMD_RE" '.[] | select((.user.type // "") != "Bot" and (.body // "") != "" and ((.body | test($re)) // false))
      | {id, updated_at, created_at, login: .user.login, body, issue_url}' "$STATE/cmd.page.json" >> "$STATE/cmd.items.jsonl"
    if grep -qi '^link:.*rel="next"' "$STATE/cmd.page.headers"; then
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
  local cm repo rec start new old_since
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
    cmd_handle "$rec"; [ $? = 2 ] && { cmd_fail=1; break; }
  done < "$STATE/cmd.sorted.jsonl"
  [ "$cm" = enforce ] || return 0
  # The next scan starts at this one's start (or where a cut-short one stopped) once comments came and nothing failed, but
  # the Lease is written only when something was handled or `since` is CMD_SINCE_LAG seconds behind: Bots keep editing their
  # status comments, and a write per scan for that is not worth it (the handled set makes a longer look-back harmless,
  # and while nothing changes the next GET can be answered 304, ETag)
  new="${cmd_cand:-$start}"
  if [ "$cmd_fail" = 0 ] && [ "$cmd_seen" -gt 0 ] && { [ "$cmd_dirty" = 1 ] || [ $(( $(date -d "$new" +%s) - $(date -d "$cmd_since" +%s) )) -gt "$CMD_SINCE_LAG" ]; }; then
    cmd_since="$new"
  fi
  [ "$cmd_since" != "$old_since" ] || [ "$cmd_dirty" = 1 ] || return 0
  cmd_state_write
}
