#!/usr/bin/env bash
# Project board "Fabryka" <-> state labels (#62, switch `sync`, ConfigMap reconcile-mode). The org project
# SYNC_PROJECT_ID (PVT_...) has a Status column per state and text fields Powód, Etap, Silnik, Porażka, PR and a
# number field Wznowienia. The label stays the truth the factory acts on; the card follows it, and a person's card move is input
# like a label (input.sh):
#   label -> card  mirror_write puts the card's Status and Powód into the same GraphQL request as the label swap of a
#                  transition (sync_mutations), and adds the issue to the project when it is not on it yet. Every
#                  SYNC_EVERY seconds (300) one full read of the project (at most SYNC_MAX_ITEMS, 2000; Done is archived
#                  by the project's own auto-archive) puts right a card whose Status differs from its label; Etap,
#                  Silnik, Porażka and PR (task Lease outcome: stage, engines, failure_class, pr_url) are written there
#                  only when they change, each on its own, an empty one cleared (and are left out first when the write
#                  budget is tight). Before a write the card's Status is read again: a card moved meanwhile is left alone.
#   card -> label  a `projects_v2_item` `edited` delivery of the Status field (wake.sh: actor from GitHub, never from the
#                  wake-up ConfigMap) becomes the label move of input.sh (sync_input): Backlog, Triage and W kolejce by a
#                  person with write on the item's repository; a bot-owned column is taken back by the next full read.
#                  Draft issues, items of repositories outside FACTORY_REPOS and moves by bots are ignored.
#   tidy           what the project's built-in workflows would do (no API turns them on): an open card with no state label
#                  and no Status, or a Status that claims work (W pracy, Recenzja, Merge), goes to Backlog; a closed or merged one (an issue: with no open pull request that closes it)
#                  to Done; a card in Done for SYNC_ARCHIVE_DAYS (2) is archived, SYNC_ARCHIVE_PER_TICK (20) a read.
# Setup (once, enforce): the project is named SYNC_PROJECT_TITLE ("Fabryka"), Status gets the eight columns, the
# fields are created when missing. Views (board, "Do mnie", by repository) and the project's base role are set by hand
# (no API). observe: logs what it would write. Sourced by reconcile.sh after mirror.sh and input.sh; needs gql,
# budget_take, mode, STATE, MIRROR_ECHO_FILE.

SYNC_PROJECT_ID="${SYNC_PROJECT_ID:-}"
SYNC_PROJECT_TITLE="${SYNC_PROJECT_TITLE:-Fabryka}"
SYNC_EVERY="${SYNC_EVERY:-300}"
SYNC_MAX_ITEMS="${SYNC_MAX_ITEMS:-2000}"
SYNC_ARCHIVE_DAYS="${SYNC_ARCHIVE_DAYS:-2}"
SYNC_ARCHIVE_PER_TICK="${SYNC_ARCHIVE_PER_TICK:-20}"
# A column people added to the board by hand: a card moved there orders a review (input.sh input_review)
SYNC_REVIEW_COLUMN="${SYNC_REVIEW_COLUMN:-Zrob review}"
SYNC_DIR="$STATE/sync"
mkdir -p "$SYNC_DIR"

# sync_status LABEL / sync_label STATUS: the column of a state label and back
sync_status() {
  case "$1" in
    ai:backlog) echo "Backlog" ;; ai:triage) echo "Triage" ;; ai:queued) echo "W kolejce" ;; ai:working) echo "W pracy" ;;
    ai:review) echo "Recenzja" ;; ai:merge) echo "Merge" ;; ai:done) echo "Done" ;; ai:needs-human) echo "Potrzebny człowiek" ;;
  esac
}
sync_label() {
  case "$1" in
    "Backlog") echo ai:backlog ;; "Triage") echo ai:triage ;; "W kolejce") echo ai:queued ;; "W pracy") echo ai:working ;;
    "Recenzja") echo ai:review ;; "Merge") echo ai:merge ;; "Done") echo ai:done ;; "Potrzebny człowiek") echo ai:needs-human ;;
  esac
}
SYNC_COLUMNS='["Backlog","Triage","W kolejce","W pracy","Recenzja","Merge","Done","Potrzebny człowiek"]'

# sync_fields: the project's fields ($SYNC_DIR/fields.json: {title, status: {id, options: {name: id}}, powod, etap,
# silnik, porazka, pr, wznowienia}), read again every hour; 1 on an error
sync_fields() {
  local f="$SYNC_DIR/fields.json" q code
  [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt 3600 ] && return 0
  q="$(jq -cn --arg p "$SYNC_PROJECT_ID" '{query: "query($p: ID!) { node(id: $p) { ... on ProjectV2 { title fields(first: 50) { nodes { ... on ProjectV2FieldCommon { id name dataType } ... on ProjectV2SingleSelectField { options { id name } } } } } } }", variables: {p: $p}}')"
  code="$(gql "$q" "$SYNC_DIR/fields.raw")"
  [ "$code" = 200 ] || { echo "sync: could not read the fields of ${SYNC_PROJECT_ID} (HTTP ${code})" >&2; return 1; }
  jq -c '.data.node | {title, status: (.fields.nodes | map(select(.name == "Status")) | first | if . == null then null else {id, options: ((.options // []) | map({key: .name, value: .id}) | from_entries)} end),
    powod: (.fields.nodes | map(select(.name == "Powód")) | first | .id // null), etap: (.fields.nodes | map(select(.name == "Etap")) | first | .id // null),
    silnik: (.fields.nodes | map(select(.name == "Silnik")) | first | .id // null), porazka: (.fields.nodes | map(select(.name == "Porażka")) | first | .id // null),
    pr: (.fields.nodes | map(select(.name == "PR")) | first | .id // null), wznowienia: (.fields.nodes | map(select(.name == "Wznowienia")) | first | .id // null)}' \
    "$SYNC_DIR/fields.raw" > "$f.tmp" 2>/dev/null && [ "$(jq -r '.title // ""' "$f.tmp")" != "" ] || { echo "sync: project ${SYNC_PROJECT_ID} not readable" >&2; return 1; }
  mv "$f.tmp" "$f"
}

# sync_setup MODE: title, the eight Status columns and the six fields, when they are not there yet (one request each)
sync_setup() {
  local f="$SYNC_DIR/fields.json" m="$1" missing q code t
  missing="$(jq -r --argjson cols "$SYNC_COLUMNS" '($cols - ((.status.options // {}) | keys)) | join(", ")' "$f")"
  if [ "$(jq -r .title "$f")" != "$SYNC_PROJECT_TITLE" ]; then
    if [ "$m" = enforce ] && budget_take 1; then
      q="$(jq -cn --arg p "$SYNC_PROJECT_ID" --arg t "$SYNC_PROJECT_TITLE" '{query: "mutation($p: ID!, $t: String!) { updateProjectV2(input: {projectId: $p, title: $t}) { projectV2 { id } } }", variables: {p: $p, t: $t}}')"
      [ "$(gql "$q" "$SYNC_DIR/out.json")" = 200 ] && echo "$(date -u +%FT%TZ) sync: project named ${SYNC_PROJECT_TITLE}" && rm -f "$f"
    else echo "$(date -u +%FT%TZ) ${m}: sync: would name the project ${SYNC_PROJECT_TITLE}"; fi
  fi
  if [ -n "$missing" ] && [ "$(jq -r '.status.id // ""' "$f" 2>/dev/null)" != "" ]; then
    # The eight columns in their order (set once, on a new board: cards in a column that is replaced lose it and are
    # put back by the full read from their labels)
    if [ "$m" = enforce ] && budget_take 1; then
      q="$(jq -cn --arg id "$(jq -r .status.id "$f")" --argjson cols "$SYNC_COLUMNS" \
        '{query: "mutation($id: ID!, $o: [ProjectV2SingleSelectFieldOptionInput!]) { updateProjectV2Field(input: {fieldId: $id, singleSelectOptions: $o}) { projectV2Field { ... on ProjectV2SingleSelectField { id } } } }",
          variables: {id: $id, o: ($cols | map({name: ., color: (if . == "Done" then "GREEN" elif . == "Potrzebny człowiek" then "RED" elif . == "W pracy" then "YELLOW" else "GRAY" end), description: ""}))}}')"
      code="$(gql "$q" "$SYNC_DIR/out.json")"
      [ "$code" = 200 ] && echo "$(date -u +%FT%TZ) sync: Status columns set (${missing} were missing)" || echo "sync: could not set the Status columns (HTTP ${code})" >&2
      rm -f "$f"
    else echo "$(date -u +%FT%TZ) ${m}: sync: would add the Status columns ${missing}"; fi
  fi
  for t in "Powód:powod:TEXT" "Etap:etap:TEXT" "Silnik:silnik:TEXT" "Porażka:porazka:TEXT" "PR:pr:TEXT" "Wznowienia:wznowienia:NUMBER"; do
    [ -f "$f" ] || break
    [ "$(jq -r --arg k "$(cut -d: -f2 <<<"$t")" '.[$k] // ""' "$f")" = "" ] || continue
    if [ "$m" = enforce ] && budget_take 1; then
      q="$(jq -cn --arg p "$SYNC_PROJECT_ID" --arg n "${t%%:*}" --arg d "${t##*:}" '{query: "mutation($p: ID!, $n: String!, $d: ProjectV2CustomFieldType!) { createProjectV2Field(input: {projectId: $p, name: $n, dataType: $d}) { projectV2Field { ... on ProjectV2FieldCommon { id } } } }", variables: {p: $p, n: $n, d: $d}}')"
      code="$(gql "$q" "$SYNC_DIR/out.json")"
      [ "$code" = 200 ] && echo "$(date -u +%FT%TZ) sync: field ${t%%:*} created" || echo "sync: could not create field ${t%%:*} (HTTP ${code})" >&2
      rm -f "$f"
    else echo "$(date -u +%FT%TZ) ${m}: sync: would create the field ${t%%:*}"; fi
  done
  return 0
}

# sync_read OUT: every item of the project (pages of 100, at most SYNC_MAX_ITEMS) as one line each:
# {item, content, type, task, labels, status, status_at, etap, silnik, porazka, pr}; 1 on an error
sync_read() {
  local out="$1" after="" q code n=0
  : > "$out"
  while [ "$n" -lt "$SYNC_MAX_ITEMS" ]; do
    q="$(jq -cn --arg p "$SYNC_PROJECT_ID" --arg a "$after" '{query: "query($p: ID!, $a: String) { node(id: $p) { ... on ProjectV2 { items(first: 100, after: $a) { pageInfo { hasNextPage endCursor } nodes { id isArchived status: fieldValueByName(name: \"Status\") { ... on ProjectV2ItemFieldSingleSelectValue { name updatedAt } } etap: fieldValueByName(name: \"Etap\") { ... on ProjectV2ItemFieldTextValue { text } } silnik: fieldValueByName(name: \"Silnik\") { ... on ProjectV2ItemFieldTextValue { text } } porazka: fieldValueByName(name: \"Porażka\") { ... on ProjectV2ItemFieldTextValue { text } } pr: fieldValueByName(name: \"PR\") { ... on ProjectV2ItemFieldTextValue { text } } wznowienia: fieldValueByName(name: \"Wznowienia\") { ... on ProjectV2ItemFieldNumberValue { number } } content { __typename ... on Issue { id number state closedByPullRequestsReferences(first: 5) { nodes { state } } repository { nameWithOwner } labels(first: 20) { nodes { name } } } ... on PullRequest { id number state repository { nameWithOwner } labels(first: 20) { nodes { name } } } } } } } } }",
      variables: ({p: $p} + (if $a != "" then {a: $a} else {} end))}')"
    code="$(gql "$q" "$SYNC_DIR/page.json")"
    [ "$code" = 200 ] || { echo "sync: could not read the project items (HTTP ${code})" >&2; return 1; }
    jq -c '.data.node.items.nodes[] | select(.isArchived | not) | {item: .id, type: (.content.__typename // "DraftIssue"), content: (.content.id // null),
        task: (if .content.repository then "\(.content.repository.nameWithOwner)#\(.content.number)" else null end),
        labels: [.content.labels.nodes[]?.name | select(startswith("ai:"))], status: (.status.name // null), status_at: (.status.updatedAt // null),
        finished: ((.content.state // "") as $s | ($s == "CLOSED" or $s == "MERGED") and ([.content.closedByPullRequestsReferences.nodes[]? | select(.state == "OPEN")] | length == 0)),
        etap: (.etap.text // ""), silnik: (.silnik.text // ""), porazka: (.porazka.text // ""), pr: (.pr.text // ""), wznowienia: ((.wznowienia.number // 0) | floor)}' "$SYNC_DIR/page.json" >> "$out" || return 1
    n=$((n + 100))
    [ "$(jq -r '.data.node.items.pageInfo.hasNextPage' "$SYNC_DIR/page.json")" = true ] || return 0
    after="$(jq -r '.data.node.items.pageInfo.endCursor' "$SYNC_DIR/page.json")"
  done
  echo "sync: project has more than ${SYNC_MAX_ITEMS} items, the rest is not synced (archive Done or raise SYNC_MAX_ITEMS)" >&2
}

# sync_item_status ITEM: the card's Status now and when it was set ("<name>\t<updatedAt>"), for the re-read before a write
sync_item_status() {
  local q
  q="$(jq -cn --arg i "$1" '{query: "query($i: ID!) { node(id: $i) { ... on ProjectV2Item { fieldValueByName(name: \"Status\") { ... on ProjectV2ItemFieldSingleSelectValue { name updatedAt } } } } }", variables: {i: $i}}')"
  [ "$(gql "$q" "$SYNC_DIR/item.json")" = 200 ] || return 1
  jq -r '.data.node.fieldValueByName | "\(.name // "")\t\(.updatedAt // "")"' "$SYNC_DIR/item.json"
}

# sync_mutations ALIAS ITEM LABEL REASON [ETAP SILNIK PORAZKA PR]: the GraphQL mutations (one line each) that put the
# card ITEM in the column of LABEL with Powód REASON (and Etap / Silnik / Porażka / PR when given, an empty one cleared;
# aliases ALIAS+e, v, f, r, w; Wznowienia = the 9th argument, a number, 0 or empty clears); nothing when the fields are not known
sync_mutations() {
  local f="$SYNC_DIR/fields.json" st opt
  [ -s "$f" ] && [ -n "$2" ] || return 0
  st="$(jq -r '.status.id // ""' "$f")"; opt="$(jq -r --arg s "$(sync_status "$3")" '.status.options[$s] // ""' "$f")"
  [ -n "$st" ] && [ -n "$opt" ] || return 0
  # Whose turn it is, in the Powód of a needs-human card ("[człowiek] pytania", "[fabryka] błąd: quota"): the same rule as the
  # sections of the daily digest (mirror_whose), so the board can be filtered on it
  [ "$3" != ai:needs-human ] || [ -z "$4" ] || set -- "$1" "$2" "$3" "[$(mirror_whose "$4")] $4" "${@:5}"
  jq -rn --arg a "$1" --arg p "$SYNC_PROJECT_ID" --arg i "$2" --arg st "$st" --arg opt "$opt" --arg r "$4" --arg pw "$(jq -r '.powod // ""' "$f")" \
    --arg has_es "${5+x}" --argjson fs "$(jq -c '[.etap, .silnik, .porazka, .pr, .wznowienia] | map(. // "")' "$f")" \
    --argjson vs "$(jq -cn --arg e "${5-}" --arg sv "${6-}" --arg fc "${7-}" --arg pr "${8-}" --arg w "${9-}" '[$e, $sv, $fc, $pr, $w]')" '
    def ids: "projectId: \($p | tojson), itemId: \($i | tojson)";
    def text($k; $fid; $v): if $v == "" then "\($a)\($k): clearProjectV2ItemFieldValue(input: {\(ids), fieldId: \($fid | tojson)}) { clientMutationId }"
      else "\($a)\($k): updateProjectV2ItemFieldValue(input: {\(ids), fieldId: \($fid | tojson), value: {text: \($v | tojson)}}) { clientMutationId }" end;
    def num($fid; $v): if ($v | tonumber? // 0) < 1 then "\($a)w: clearProjectV2ItemFieldValue(input: {\(ids), fieldId: \($fid | tojson)}) { clientMutationId }"
      else "\($a)w: updateProjectV2ItemFieldValue(input: {\(ids), fieldId: \($fid | tojson), value: {number: \($v | tonumber)}}) { clientMutationId }" end;
    "\($a)s: updateProjectV2ItemFieldValue(input: {\(ids), fieldId: \($st | tojson), value: {singleSelectOptionId: \($opt | tojson)}}) { clientMutationId }",
    (if $pw != "" then "\($a)p: updateProjectV2ItemFieldValue(input: {\(ids), fieldId: \($pw | tojson), value: {text: \($r | tojson)}}) { clientMutationId }" else empty end),
    (if $has_es != "" then range(5) as $n | select($fs[$n] != "") | (if $n == 4 then num($fs[$n]; $vs[$n]) else text(["e", "v", "f", "r"][$n]; $fs[$n]; $vs[$n]) end) else empty end)'
}

# sync_item_of CONTENT_NODE_ID: the card of an issue / pull request from the last full read (empty: not on the board)
sync_item_of() { [ -n "$1" ] && jq -r --arg c "$1" 'select(.content == $c) | .item' "$SYNC_DIR/items.jsonl" 2>/dev/null | head -n 1; }

# sync_add CONTENT_NODE_ID: the mutation that puts an issue on the board (idempotent: an item already there is kept)
sync_add() {
  [ -n "$SYNC_PROJECT_ID" ] && [ -n "$1" ] || return 0
  jq -rn --arg p "$SYNC_PROJECT_ID" --arg c "$1" '"sa: addProjectV2ItemById(input: {projectId: \($p | tojson), contentId: \($c | tojson)}) { item { id } }"'
}

# sync_tidy MODE LINE: the tidy rules for one card. 0 when the card is dealt with here, 1 when its label decides.
sync_tidy() {
  local m="$1" line="$2" item task status at f="$SYNC_DIR/fields.json" want="" age muts cur
  IFS=$'' read -r item task status at <<<"$(jq -r '[.item, .task, (.status // ""), (.status_at // "")] | join("")' <<<"$line")"
  if [ "$(jq -r '.finished // false' <<<"$line")" = true ]; then want=Done
  elif [ "$(jq -r '.labels | length' <<<"$line")" != 0 ]; then return 1
  else
    # No state label: a new card, or one whose label was removed (idle sweep) and would otherwise say "in progress" for
    # ever. Columns of the factory's work only; a column people added to the board themselves is theirs, and W kolejce
    # holds a person's move until its run exists.
    case "$status" in ""|"W pracy"|"Recenzja"|"Merge") want=Backlog ;; *) return 1 ;; esac
    # a run of the task still waits or works (the label was just taken off): the card stays, the mirror labels it again
    [ -z "$status" ] || [ -z "$(input_task_runs "$task")" ] || return 0
  fi
  age=$(( $(date +%s) - $(jq -rn --arg a "$at" '$a | fromdateiso8601? // 0') ))
  if [ "$status" = "$want" ]; then
    [ "$want" = Done ] && [ -n "$at" ] && [ "$age" -ge $(( SYNC_ARCHIVE_DAYS * 86400 )) ] || return 0
    [ "$SYNC_ARCHIVED" -lt "$SYNC_ARCHIVE_PER_TICK" ] && [ "$(budget_count 3600)" -lt $(( GH_WRITE_BUDGET * 7 / 10 )) ] || return 0
    muts="a: archiveProjectV2Item(input: {projectId: $(jq -cn --arg v "$SYNC_PROJECT_ID" '$v'), itemId: $(jq -cn --arg v "$item" '$v')}) { clientMutationId }"
    want=archive
  else
    # A card a person has just moved is theirs for a while
    [ -z "$status" ] || [ "$age" -ge "${SYNC_HUMAN_HOLD:-900}" ] || return 0
    muts="$(sync_mutations c "$item" "$(sync_label "$want")" "" | grep '^cs: ')"
    [ -n "$muts" ] || return 0
  fi
  if [ "$m" = observe ]; then echo "$(date -u +%FT%TZ) observe: sync: card ${task}: ${status:--} -> ${want}"; return 0; fi
  cur="$(sync_item_status "$item")" || return 0
  [ "${cur#*$'	'}" = "$at" ] || return 0
  budget_take 1 || return 0
  if [ "$(gql "$(jq -cn --arg m "mutation { $muts }" '{query: $m}')" "$SYNC_DIR/out.json")" = 200 ]; then
    [ "$want" != archive ] || SYNC_ARCHIVED=$(( SYNC_ARCHIVED + 1 ))
    echo "$(date -u +%FT%TZ) sync: card ${task} -> ${want}"
  else echo "sync: card ${task} -> ${want} failed" >&2; fi
  return 0
}

# sync_candidates ITEMS LEASES: the cards that may need a write (a tidy rule, a column that is not the label's, a field that
# differs from the task's outcome), picked in one jq: a look at every card with a few processes each took over a minute.
sync_candidates() {
  jq -c --slurpfile l "$2" --argjson now "$(date +%s)" --argjson arch "$(( ${SYNC_ARCHIVE_DAYS:-2} * 86400 ))" '
    ($l | map(select(.key != "") | . as $L | {key: .key, value: (((.outcome | fromjson? // {}) | [.stage, .engines, .failure_class, .pr_url] | map(. // "" | tostring)) + [(if ($L.resumes // 0) > 0 then ($L.resumes | tostring) else "" end)])}) | from_entries) as $o
    | {"ai:backlog": "Backlog", "ai:triage": "Triage", "ai:queued": "W kolejce", "ai:working": "W pracy", "ai:review": "Recenzja",
       "ai:merge": "Merge", "ai:done": "Done", "ai:needs-human": "Potrzebny człowiek"} as $col
    | select(.task != null)
    | if (.finished // false) then select(.status != "Done" or ((.status_at // "") | fromdateiso8601? // $now) <= $now - $arch)
      elif (.labels | length) == 0 and ((.status // "") | IN("", "W pracy", "Recenzja", "Merge")) then .
      else select((.labels | length) == 1 and (.status != $col[.labels[0]]
        or ($o[.task] as $v | $v != null and ((($v[0:4] | any(. != "")) and $v[0:4] != [.etap, .silnik, .porazka, .pr]) or $v[4] != (if (.wznowienia // 0) > 0 then (.wznowienia | tostring) else "" end))))) end' "$1" 2>/dev/null \
    || cat "$1"
}

# sync_stage_tick: Etap says what a run is doing NOW ("▶ plan", "▶ kod", "▶ testy", "▶ review", ...) on the card of its
# task and of the run's own pull request, so the board moves within one tick and not only every SYNC_EVERY seconds. Read
# from the TaskRuns of the live runs (Kubernetes only, no GitHub read); written only when the value changes, and under 70 %
# of the write budget. When the run is over (or waits again) the "▶ " value gives way to the outcome's stage, or is cleared;
# the card itself (items.jsonl) is the only memory, so a restarted pod cleans up what the old one left. Needs the cards of
# the last full read (sync_tick) and a complete run listing (RUNS_OK).
sync_stage_tick() {
  local m f="$SYNC_DIR/fields.json" items="$SYNC_DIR/items.jsonl" name key pipe task stage fid muts="" count n=0 item cur want code
  local live="$SYNC_DIR/live.txt" set="$SYNC_DIR/stage.set"
  m="$(mode sync)"; [ "$m" = off ] && return 0
  [ -n "$SYNC_PROJECT_ID" ] && [ "${RUNS_OK:-0}" = 1 ] && [ -s "$f" ] && [ -s "$items" ] || return 0
  fid="$(jq -r '.etap // ""' "$f")"; [ -n "$fid" ] || return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$(date +%s)" ] && return 0
  # "<task or run key> <stage>" per live run, newest first ("?": between two steps, the card keeps what it says)
  : > "$live"
  while IFS=$'\x1f' read -r name key pipe; do
    stage="?"
    if [ "$(kapi GET "/apis/tekton.dev/v1/namespaces/${ns}/taskruns?labelSelector=tekton.dev%2FpipelineRun%3D${name}" "$SYNC_DIR/taskruns.json")" = 200 ]; then
      stage="$(jq -r --arg p "$pipe" '[.items[] | (.metadata.labels["tekton.dev/pipelineTask"] // "") as $t
          | select($t != "report-failure" and $t != "record-run") | .status.steps[]? | select(.running) | {t: $t, s: .name}] | first
        | if . == null then "?"
          elif $p == "pr-review-agent" then "▶ review"
          elif $p == "requirements-agent" then "▶ analiza"
          elif .t == "verify" then "▶ testy"
          elif .s == "plan" then "▶ plan"
          elif .s == "agent" then "▶ kod"
          elif .s == "publish" then "▶ PR"
          else "▶ start" end' "$SYNC_DIR/taskruns.json" 2>/dev/null)"
    fi
    task="$(awk -v k="$key" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null | tail -n 1)"
    printf '%s %s\n' "${task:-$key}" "${stage:-?}" >> "$live"
    [ -z "$task" ] || [ "$task" = "$key" ] || printf '%s %s\n' "$key" "${stage:-?}" >> "$live"
  done < <(jq -rs 'map(select(.done == null and (.pending | not) and (.cancelling | not))) | sort_by(.created) | reverse | .[]
    | [.name, .key, .pipe] | join("\u001f")' "$STATE/runs.jsonl" 2>/dev/null)
  : > "$set"
  while IFS=$'\x1f' read -r item task cur; do
    want="$(awk -v k="$task" '$1 == k { sub(/^[^ ]+ /, ""); print; exit }' "$live")"
    if [ "$want" = "?" ]; then
      case "$cur" in "▶ "*) continue ;; esac
      want="▶ start"
    elif [ -z "$want" ]; then
      case "$cur" in "▶ "*) ;; *) continue ;; esac
      key="$(awk -v k="$task" '$1 == k { print $2 }' "$TASK_OF_FILE" 2>/dev/null | tail -n 1)"
      want="$(jq -r --arg t "${key:-$task}" 'select(.key == $t) | (.outcome | fromjson? // {}) | .stage // ""' "$STATE/mleases.jsonl" 2>/dev/null | head -n 1)"
    fi
    [ "$want" != "$cur" ] || continue
    if [ "$m" = observe ]; then echo "$(date -u +%FT%TZ) observe: sync: card ${task}: Etap ${cur:--} -> ${want:--}"; continue; fi
    muts+="$(jq -rn --arg a "st$n" --arg p "$SYNC_PROJECT_ID" --arg i "$item" --arg f "$fid" --arg v "$want" '
      "projectId: \($p | tojson), itemId: \($i | tojson), fieldId: \($f | tojson)" as $ids
      | if $v == "" then "\($a): clearProjectV2ItemFieldValue(input: {\($ids)}) { clientMutationId }"
        else "\($a): updateProjectV2ItemFieldValue(input: {\($ids), value: {text: \($v | tojson)}}) { clientMutationId }" end') "
    jq -cn --arg i "$item" --arg v "$want" '{key: $i, value: $v}' >> "$set"
    n=$((n + 1))
    echo "$(date -u +%FT%TZ) sync: card ${task}: Etap ${cur:--} -> ${want:--}"
    [ "$n" -lt 20 ] || break
  done < <(jq -r 'select(.task != null) | [.item, .task, (.etap // "")] | join("\u001f")' "$items")
  [ -n "$muts" ] || return 0
  [ "$(budget_count 3600)" -lt $(( GH_WRITE_BUDGET * 7 / 10 )) ] && budget_take "$n" || return 0
  gh_token || return 1
  code="$(gql "$(jq -cn --arg m "mutation { $muts}" '{query: $m}')" "$SYNC_DIR/stage.json")"
  [ "$code" = 200 ] || { echo "sync: Etap of ${n} cards not written (HTTP ${code})" >&2; return 1; }
  # The cards as they are now, so that the next tick writes only what changes again
  jq -c --slurpfile s "$set" '($s | from_entries) as $v | if $v[.item] != null then .etap = $v[.item] else . end' "$items" > "$items.new" && mv "$items.new" "$items"
}

# sync_tick: setup and the full read every SYNC_EVERY seconds (switch sync observe or enforce)
sync_tick() {
  local m line item task label want status at cur muts count body code now es row e sv fc pr wz at_s human_at reason
  m="$(mode sync)"; [ "$m" = off ] && return 0
  [ -n "$SYNC_PROJECT_ID" ] || return 0
  now="$(date +%s)"
  [ -f "$SYNC_DIR/now" ] || [ $(( now - $(cat "$SYNC_DIR/last" 2>/dev/null || echo 0) )) -ge "$SYNC_EVERY" ] || return 0
  [ "$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)" -gt "$now" ] && return 1
  gh_token || return 1
  sync_fields || return 1
  sync_setup "$m"
  sync_fields || return 1
  sync_read "$SYNC_DIR/items.new" || return 1
  mv "$SYNC_DIR/items.new" "$SYNC_DIR/items.jsonl"
  echo "$now" > "$SYNC_DIR/last"; rm -f "$SYNC_DIR/now"
  SYNC_ARCHIVED=0
  while IFS= read -r line; do
    task="$(jq -r '.task // ""' <<<"$line")"; item="$(jq -r .item <<<"$line")"
    [ -n "$task" ] || continue
    pulse
    grep -qxF "$task" "$STATE/input.touched" 2>/dev/null && continue
    [ -z "$FACTORY_REPOS" ] || [[ " $FACTORY_REPOS " == *" ${task%#*} "* ]] || continue
    ! sync_tidy "$m" "$line" || continue
    # Exactly one state label: its column is the card's
    [ "$(jq -r '.labels | length' <<<"$line")" = 1 ] || continue
    label="$(jq -r '.labels[0]' <<<"$line")"; want="$(sync_status "$label")"; status="$(jq -r '.status // ""' <<<"$line")"
    [ -n "$want" ] || continue
    # Etap, Silnik, Porażka and PR (the last run's last agent task, its engines, its failure class and its pull request,
    # task Lease outcome): each only when it changed, and only while under 70 % of the hourly write budget
    es="$(jq -r --arg t "$task" 'select(.key == $t) | . as $L | (.outcome | fromjson? // {}) | ([.stage, .engines, .failure_class, .pr_url] | map(. // "" | tostring)) + [(if ($L.resumes // 0) > 0 then ($L.resumes | tostring) else "" end)] | join("\u001f")' "$STATE/mleases.jsonl" 2>/dev/null | head -n 1)"
    IFS=$'\x1f' read -r e sv fc pr wz <<<"$es"
    row="$es"; es=""
    # A row of the task's Lease: Wznowienia is compared always (a count back at 0 clears the card); the text fields only when
    # the outcome has one (a Lease with no outcome yet clears nothing)
    if [ -n "$row" ] && [ "$(budget_count 3600)" -lt $(( GH_WRITE_BUDGET * 7 / 10 )) ]; then
      if [ -n "${e}${sv}${fc}${pr}" ]; then
        # (a "▶ " Etap belongs to sync_stage_tick while its run works)
        [ "$e" = "$(jq -r .etap <<<"$line")" ] || [[ "$(jq -r .etap <<<"$line")" == "▶ "* ]] || es+="e"; [ "$sv" = "$(jq -r .silnik <<<"$line")" ] || es+="v"
        [ "$fc" = "$(jq -r '.porazka // ""' <<<"$line")" ] || es+="f"; [ "$pr" = "$(jq -r '.pr // ""' <<<"$line")" ] || es+="r"
      fi
      [ "${wz:-0}" = "$(jq -r 'if (.wznowienia // 0) > 0 then (.wznowienia | tostring) else "0" end' <<<"$line")" ] || es+="w"
    fi
    [ "$status" != "$want" ] || [ -n "$es" ] || continue
    # A card moved just now, or a person's move the label has not followed yet (input.sh started the run, the mirror waits
    # MIRROR_DEBOUNCE): the label is behind the card, not the other way round. Left alone, so the card does not flicker
    # back to the old column and on again (I4); the next full read puts right what is still off.
    if [ "$status" != "$want" ]; then
      at_s="$(jq -r '(.status_at // "") | fromdateiso8601? // 0' <<<"$line")"
      human_at="$(jq -r --arg t "$task" 'select(.key == $t) | .human // "" | split(" ")[1] // "0" | tonumber? // 0' "$STATE/mleases.jsonl" 2>/dev/null | head -n 1)"
      # (the person's move counts for SYNC_HUMAN_HOLD seconds only: a label that changed later, a merge, a close, wins)
      if [ $(( now - at_s )) -lt $(( ${MIRROR_DEBOUNCE:-30} + 60 )) ] \
         || { [ "${human_at:-0}" -gt 0 ] && [ "${human_at:-0}" -ge "$at_s" ] && [ $(( now - human_at )) -lt "${SYNC_HUMAN_HOLD:-900}" ]; }; then
        echo "$(date -u +%FT%TZ) sync: card ${task} moved by a person (${status:--}), the label follows; left alone"; continue
      fi
    fi
    if [ "$m" = observe ]; then echo "$(date -u +%FT%TZ) observe: sync: card ${task}: ${status:--} -> ${want}${es:+ (Etap ${e:--}, Silnik ${sv:--}, Porażka ${fc:--}, PR ${pr:--}, Wznowienia ${wz:-0})}"; continue; fi
    # Read again right before the write: a card moved meanwhile (a person) is left to the input step
    at="$(jq -r '.status_at // ""' <<<"$line")"
    cur="$(sync_item_status "$item")" || continue
    [ "${cur#*$'\t'}" = "$at" ] || { echo "$(date -u +%FT%TZ) sync: card ${task} moved meanwhile, left alone"; continue; }
    # Powód from the Lease's ai-factory/mirror ("<label> <reason>"); empty: leave the card's Powód alone (#311)
    reason="$(jq -r --arg t "$task" --arg l "$label" 'select(.key == $t) | .mirror // "" |
      if startswith($l + " ") then .[($l | length) + 1:] else empty end' "$STATE/mleases.jsonl" 2>/dev/null | head -n 1)"
    if [ -n "$es" ]; then muts="$(sync_mutations c "$item" "$label" "${reason:-}" "$e" "$sv" "$fc" "$pr" "$wz")"
    else muts="$(sync_mutations c "$item" "$label" "${reason:-}")"; fi
    # Only the fields that changed (es: e v f r w); Status unchanged: no column, no Powód
    muts="$(grep -v "^c[evfrw]: " <<<"$muts"; [ -z "$es" ] || grep "^c[${es}]: " <<<"$muts")"
    [ "$status" != "$want" ] || muts="$(grep -v '^cs: \|^cp: ' <<<"$muts")"
    [ -n "${reason:-}" ] || muts="$(grep -v '^cp: ' <<<"$muts")"
    [ -n "$muts" ] || continue
    count="$(grep -c . <<<"$muts")"
    budget_take "$count" || { echo "$(date -u +%FT%TZ) sync: card ${task} waits: ${BUDGET_WHY}"; break; }
    body="$(jq -cn --arg m "mutation { $(tr '\n' ' ' <<<"$muts")}" '{query: $m}')"
    code="$(gql "$body" "$SYNC_DIR/out.json")"
    if [ "$code" = 200 ]; then echo "$(date -u +%FT%TZ) sync: card ${task} -> ${want}"; ! grep -q '^cp: ' <<<"$muts" || ! declare -F mirror_powod_forget >/dev/null || mirror_powod_forget "$task"
    else echo "sync: card ${task} -> ${want} failed (HTTP ${code})" >&2; [ "$code" = 403 ] || [ "$code" = 429 ] && return 1; fi
  done < <(sync_candidates "$SYNC_DIR/items.jsonl" "$STATE/mleases.jsonl")
  return 0
}

# sync_input REC: a card move (wake log: event projects_v2_item, action edited, field Status, to <column>, item,
# content) as the label move of input.sh. 2 on a GitHub error (the delivery is tried again next tick).
sync_input() {
  local rec="$1" to label content q task type
  [ -n "$SYNC_PROJECT_ID" ] && [ "$(jq -r '.project // ""' <<<"$rec")" = "$SYNC_PROJECT_ID" ] || return 0
  [ "$(jq -r '.field // ""' <<<"$rec")" = Status ] || return 0
  to="$(jq -r '.to // ""' <<<"$rec")"; label="$(sync_label "$to")"
  [ -n "$label" ] || [ "$to" = "$SYNC_REVIEW_COLUMN" ] || return 0
  content="$(jq -r '.content // ""' <<<"$rec")"
  [ -n "$content" ] || { echo "$(date -u +%FT%TZ) input: card move without an issue (draft), ignored"; return 0; }
  q="$(jq -cn --arg c "$content" '{query: "query($c: ID!) { node(id: $c) { __typename ... on Issue { number repository { nameWithOwner } } ... on PullRequest { number repository { nameWithOwner } } } }", variables: {c: $c}}')"
  [ "$(gql "$q" "$SYNC_DIR/content.json")" = 200 ] || return 2
  type="$(jq -r '.data.node.__typename // ""' "$SYNC_DIR/content.json")"
  case "$type" in Issue|PullRequest) ;; *) echo "$(date -u +%FT%TZ) input: card move of a ${type:-draft}, ignored"; return 0 ;; esac
  task="$(jq -r '.data.node | "\(.repository.nameWithOwner)#\(.number)"' "$SYNC_DIR/content.json")"
  # A late delivery: only while the card is still in that column
  if [ $(( $(date +%s) - $(jq -r '.at // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // now | floor' <<<"$rec") )) -gt 600 ]; then
    q="$(sync_item_of "$content")"
    if [ -n "$q" ]; then
      # A card that cannot be read (removed): dropped, it must not block the deliveries behind it
      q="$(sync_item_status "$q")" || return 0
      [ "${q%%$'	'*}" = "$to" ] || return 0
    fi
  fi
  # The card goes back to its label's column with the next full read unless the move is taken
  touch "$SYNC_DIR/now"
  [ "$to" != "$SYNC_REVIEW_COLUMN" ] || { input_review "$rec" "$task"; return; }
  input_apply "$(jq -c --arg t "$task" --arg l "$label" '. + {task: $t, label: $l, via: "card"}' <<<"$rec")"
}
