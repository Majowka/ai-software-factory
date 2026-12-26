#!/usr/bin/env bash
# Smoke / canary run of the factory (CronJob factory-canary, nightly, and a manual Job after every gitops pin).
# Opens one small real task (size S) in the sandbox repository CANARY_REPO, lets the factory implement and review it, and asserts on
# the run (the same run-log entry the run-pruner writes, built here from the PipelineRun and its TaskRuns, so no wait for the R2 log):
#   time (comment `@ai implement` -> end of the independent review) <= MAX_TOTAL_S, the implement run succeeded, the size reached the run
#   (tsize=s, human), tools.by.lsp > 0 (not asked of agy, which has no Claude LSP plugins), no refused tool call (tools.denied = 0), no Monitor/sleep wait (tools.waits = 0), the independent
#   review run (pr-review-agent) ran and succeeded.
# Only `@ai implement` starts an agent run on the issue (`@ai size s` is a reserved command that starts none, agents/reconcile/commands.sh), and `start` is taken after the size comment.
# Result: a JSON line in the log, a commit status `factory/canary` on the head of STATUS_REPO's default branch (the gate of the next pin, set by
# gitops CI) and the issue/PR of the canary are closed (branches are kept). DRY_RUN=true (default): everything but the status.
# The App token is minted by gh-app-token.sh, narrowed to the repository; its key is never printed.
# Sourcing with CANARY_LIB=1 only defines the functions (agents/tests/canary-test.sh).
set -uo pipefail

CANARY_REPO="${CANARY_REPO:-Majowka/factory-canary}"
STATUS_REPO="${STATUS_REPO:-Majowka/gitops}"
NAMESPACE="${NAMESPACE:-ai-factory}"
MAX_TOTAL_S="${MAX_TOTAL_S:-900}"
WAIT_S="${WAIT_S:-1500}"          # whole run incl. queueing; over it the canary fails with `timeout`
POLL_S="${POLL_S:-20}"
DRY_RUN="${DRY_RUN:-true}"
CANARY_TASK="${CANARY_TASK:-go}"  # go | python: which task template to open
RUN_LOG_SH="${RUN_LOG_SH:-/config/run-log.sh}"

# canary_verdict <implement run-log entry file> <review run-log entry file or empty> <total seconds>
# -> {"pass": bool, "failed": [names], "total_s": N, "lsp": N, "denied": N, "waits": N}
canary_verdict() {
  jq -cn --slurpfile impl "$1" --slurpfile rev "${2:-/dev/null}" --argjson total "$3" --argjson max "$MAX_TOTAL_S" '
    ($impl[0] // {}) as $i | ($rev[0] // null) as $r
    | ([($i.agents // [])[] | select(.task == "implement")] | first // {}) as $a
    | ($a.tools // {}) as $t
    # the runner that did the work is the last entry of `ran`; `engine` is only the routing choice (agy can fall back to Claude / OpenCode)
    | ((($a.ran // []) | last) // $a.engine // "" | startswith("agy")) as $agy
    | [ (if $i.result != "succeeded" then "implement-" + ($i.result // "missing") else empty end),
        (if $total > $max then "time" else empty end),
        (if ($i.size // "") != "s" or ($i.size_src // "") != "human" then "size" else empty end),
        (if ($agy | not) and ($t.lsp_ok // $t.by.lsp // 0) <= 0 then "lsp" else empty end),
        (if ($t.denied // 0) > 0 then "denied" else empty end),
        (if ($t.waits // 0) > 0 then "waits" else empty end),
        (if $r == null then "review-missing" elif $r.result != "succeeded" then "review-" + ($r.result // "missing") else empty end) ]
    | {pass: (length == 0), failed: ., total_s: $total, lsp: ($t.lsp_ok // $t.by.lsp // 0), denied: ($t.denied // 0), waits: ($t.waits // 0)}'
}

# phase_lines <pipelinerun json> <taskruns json> -> one JSON line per task of the run: how long the run waited for its start and how long each
# task ran (task, started, secs, pod). The nightly canary of 2026-12-26 took 1181 s (24.12: 777 s) and the pruner had already removed the
# TaskRuns when someone looked: the phases are written to the log while they still exist, so a slow night can be explained (which task was slow).
phase_lines() {
  jq -cn --slurpfile pr "$1" --slurpfile tr "$2" '
    def secs($a; $b): if ($a // "") == "" or ($b // "") == "" then null else (($b | fromdateiso8601) - ($a | fromdateiso8601)) end;
    ($pr[0] // {}) as $p
    | {phase: "run", name: ($p.metadata.name // ""), queued_s: secs($p.metadata.creationTimestamp; $p.status.startTime), ran_s: secs($p.status.startTime; $p.status.completionTime)},
      (($tr[0].items // []) | sort_by(.status.startTime // "") | .[]
        | {phase: "task", task: (.metadata.labels["tekton.dev/pipelineTask"] // .metadata.name), started: (.status.startTime // ""),
           secs: secs(.status.startTime; .status.completionTime), pod: (.status.podName // "")})'
}

# phase_report <pipelinerun name>: phase_lines to the log. The node of a task pod is NOT read: Role factory-canary has no `pods` permission (only
# pipelineruns and taskruns); adding it is a permission change that is left to Kamil. The pod name is in the line.
phase_report() {
  local line
  phase_lines "$work/pr-$1.json" "$work/tr-$1.json" 2>/dev/null | while read -r line; do log "phase $line"; done
}

# pick_run <pipelineruns json file> <pipeline> <repo> <param name> <param value> <created not before>: the newest finished run of the pipeline for the
# repo and the issue / pull request, created at or after the given time (empty when none)
pick_run() {
  jq -r --arg pl "$2" --arg r "$3" --arg pn "$4" --arg pv "$5" --arg s "$6" '[.items[] | select(.spec.pipelineRef.name == $pl
    and ([.spec.params[]? | select(.name == "repo-full-name") | .value] | first) == $r
    and ([.spec.params[]? | select(.name == $pn) | .value | tostring] | first) == $pv
    and .metadata.creationTimestamp >= $s and .status.completionTime != null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty' "$1"
}

# queued_run <pipelineruns json file> <pipeline> <repo> <param name> <param value> <created not before>: the newest UNFINISHED run of the pipeline for the
# repo and the issue that the run-dispatcher still holds back (spec.status PipelineRunPending, never started: "waiting for a free slot or for a model
# engine"), empty when none. 2026-12-23: every paid engine was used up, the canary run waited the whole WAIT_S in this state and the canary wrote
# failure on main, which blocked every pin although the factory was fine (gitops#829).
queued_run() {
  jq -r --arg pl "$2" --arg r "$3" --arg pn "$4" --arg pv "$5" --arg s "$6" '[.items[] | select(.spec.pipelineRef.name == $pl
    and ([.spec.params[]? | select(.name == "repo-full-name") | .value] | first) == $r
    and ([.spec.params[]? | select(.name == $pn) | .value | tostring] | first) == $pv
    and .metadata.creationTimestamp >= $s and .status.completionTime == null and .status.startTime == null
    and .spec.status == "PipelineRunPending")] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty' "$1"
}

# inconclusive_since <statuses token> <repo>: when the canary became inconclusive. Walks the newest commits of the default branch (at most 100) and
# reads the newest factory/canary status of each: a `pending` one carries "since <time>" in its description (keep that time), success/failure ends
# the walk (the series starts now), a commit without the status is skipped. A long series of `pending` must not hide that nothing was tested.
inconclusive_since() {
  local tok="$1" repo="$2" sha line state desc
  while read -r sha; do
    [ -n "$sha" ] || continue
    line="$(GH_TOKEN="$tok" gh api "repos/$repo/commits/$sha/statuses?per_page=100" --jq '[.[] | select(.context == "factory/canary")] | sort_by(.created_at) | last | (.state // "none") + "|" + (.description // "")' 2>/dev/null || echo "none|")"
    state="${line%%|*}"; desc="${line#*|}"
    case "$state" in
      pending) case "$desc" in *"since "[0-9]*) desc="${desc#*since }"; desc="${desc%% *}"; echo "${desc%:}"; return 0 ;; esac; break ;;
      success|failure|error) break ;;
    esac
  done < <(GH_TOKEN="$tok" gh api "repos/$repo/commits?per_page=100" --jq '.[].sha' 2>/dev/null)
  date -u +%FT%TZ
}

[ -z "${CANARY_LIB:-}" ] || return 0 2>/dev/null || exit 0

log() { echo "canary: $*" >&2; }
gh_api() { GH_TOKEN="$token" gh api "$@"; }

# entry <pipelinerun name> -> run-log entry file
entry() {
  kubectl -n "$NAMESPACE" get pipelinerun "$1" -o json > "$work/pr-$1.json" || return 1
  kubectl -n "$NAMESPACE" get taskruns -l "tekton.dev/pipelineRun=$1" -o json > "$work/tr-$1.json" || return 1
  run_log_entry "$work/pr-$1.json" "$work/tr-$1.json" > "$work/entry-$1.json"
}

main() {
  work="$(mktemp -d)"
  n=""; pr_num=""
  local title body t0 start pr_url impl rev total=0 deadline
  # Close canary issue/PR if opened (so a failed `@ai implement` comment does not leave an orphan), then drop the temp dir. Branches stay.
  cleanup_canary() {
    [ -z "${pr_num:-}" ] || gh_api -X PATCH "repos/$CANARY_REPO/pulls/$pr_num" -f state=closed >/dev/null 2>&1 || true
    [ -z "${n:-}" ] || gh_api -X PATCH "repos/$CANARY_REPO/issues/$n" -f state=closed >/dev/null 2>&1 || true
    rm -rf "$work"
  }
  trap cleanup_canary EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  # shellcheck disable=SC1090
  source "$RUN_LOG_SH" || { log "cannot read $RUN_LOG_SH"; exit 2; }
  token="$(GH_APP_TOKEN_REPOSITORIES="${CANARY_REPO#*/}" GH_APP_TOKEN_STRICT=1 bash "${GH_TOKEN_SH:-/config/gh-app-token.sh}")" || { log "no token"; exit 2; }
  case "$CANARY_TASK" in
    python) title="canary: add slugify()"; body="Add a function slugify(text) to canary/text.py that lowercases the text and replaces runs of non-alphanumerics with one dash, with a pytest test." ;;
    *) title="canary: add Reverse()"; body="Add a function Reverse(s string) string to text.go that reverses a string by runes, with a table test in text_test.go." ;;
  esac
  n="$(gh_api "repos/$CANARY_REPO/issues" -f title="$title [$(date -u +%FT%TZ)]" -f body="$body" --jq .number)" || { log "cannot open the issue"; exit 2; }
  gh_api "repos/$CANARY_REPO/issues/$n/comments" -f body='@ai size s' >/dev/null || true
  t0="$(date +%s)"; start="$(date -u +%FT%TZ)"
  gh_api "repos/$CANARY_REPO/issues/$n/comments" -f body='@ai implement' >/dev/null || { log "cannot comment"; exit 2; }
  deadline=$((t0 + WAIT_S)); impl=""; rev=""; queued=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "$POLL_S"
    kubectl -n "$NAMESPACE" get pipelineruns -o json > "$work/all.json" 2>/dev/null || continue
    queued=""
    if [ -z "$impl" ]; then
      queued="$(queued_run "$work/all.json" issue-comment-agent "$CANARY_REPO" issue "$n" "$start")"
      impl="$(pick_run "$work/all.json" issue-comment-agent "$CANARY_REPO" issue "$n" "$start")"
      [ -z "$impl" ] || { entry "$impl" || impl=""; }
      [ -z "$impl" ] || { pr_url="$(jq -r '.pr_url // empty' "$work/entry-$impl.json")"; pr_num="${pr_url##*/}"; log "implement run $impl done, PR ${pr_url:-none}"; }
      # the implement run failed or opened no PR: no review will come
      [ -z "$impl" ] || [ -n "${pr_num:-}" ] || break
    else
      rev="$(pick_run "$work/all.json" pr-review-agent "$CANARY_REPO" pr-number "$pr_num" "$start")"
      if [ -n "$rev" ] && entry "$rev"; then
        total=$(( $(date -d "$(jq -r '.finished' "$work/entry-$rev.json")" +%s) - t0 )); break
      fi
      rev=""
    fi
  done
  [ "$total" -gt 0 ] || total=$(( $(date +%s) - t0 ))
  # `queued` comes from the last poll that worked: confirm it with one more listing (a run may have started or failed after it); when the API stays
  # unreadable the state of the run is unknown: exit 2 without a status, never a guess either way
  if [ -z "$impl" ] && [ -n "$queued" ]; then
    local conf=0 ci
    for ci in 1 2 3; do
      if kubectl -n "$NAMESPACE" get pipelineruns -o json > "$work/all.json" 2>/dev/null; then conf=1; break; fi
      sleep 5
    done
    [ "$conf" = 1 ] || { log "cannot confirm the state of the queued run"; exit 2; }
    queued="$(queued_run "$work/all.json" issue-comment-agent "$CANARY_REPO" issue "$n" "$start")"
  fi
  [ -s "$work/entry-${impl:-none}.json" ] || echo '{"result":"missing"}' > "$work/entry-${impl:-none}.json"
  # inconclusive <json kind> <run name> <log text> <status text>: nothing was tested (no free slot or model engine), so this is neither a pass nor a
  # defect: the status stays `pending` with the reason (the pin gate refuses only failure/error). Exits.
  inconclusive() {
    log "$3 after ${total}s: inconclusive"
    echo "{\"pass\":null,\"inconclusive\":\"$1\",\"run\":\"$2\",\"total_s\":$total}"
    if [ "$DRY_RUN" != true ]; then
      local isha ist_token
      ist_token="$(GH_APP_TOKEN_REPOSITORIES="${STATUS_REPO#*/}" GH_APP_TOKEN_PERMISSIONS="statuses=write,contents=read" GH_APP_TOKEN_STRICT=1 bash "${GH_TOKEN_SH:-/config/gh-app-token.sh}")" || { log "no status token"; exit 2; }
      isha="$(GH_TOKEN="$ist_token" gh api "repos/$STATUS_REPO/commits/HEAD" --jq .sha)" || { log "cannot read HEAD of $STATUS_REPO"; exit 2; }
      # a conclusive failure of an earlier canary on this very commit stays the verdict: a run that tested nothing must not lift the pin block
      local prev; prev="$(GH_TOKEN="$ist_token" gh api "repos/$STATUS_REPO/commits/$isha/statuses?per_page=100" --jq '[.[] | select(.context == "factory/canary")] | sort_by(.created_at) | last | .state // "none"' 2>/dev/null || echo unknown)"
      case "$prev" in
        failure|error) log "factory/canary on $isha is already $prev (a real failure): the inconclusive result does not replace it"; exit 0 ;;
        unknown) log "cannot read the canary status of $isha: not writing pending over an unknown verdict"; exit 2 ;;
      esac
      GH_TOKEN="$ist_token" gh api "repos/$STATUS_REPO/statuses/$isha" -f state=pending -f context=factory/canary -f description="canary inconclusive since $(inconclusive_since "$ist_token" "$STATUS_REPO"): $4 (not a defect)" >/dev/null || { log "status not written"; exit 2; }
    fi
    exit 0
  }
  # the implement run never started: the dispatcher still held it (no free slot / every engine used up) when the time ran out
  if [ -z "$impl" ] && [ -n "$queued" ]; then
    inconclusive queued "$queued" "implement run $queued was still queued (no free slot or model engine)" "run queued ${total}s, no free slot or engine"
  fi
  # a run that did start but ended on the engine limit (fail class `limit`: rc 75, quota, rate limit, every engine closed, 2026-12-26 13:14Z when agy
  # was believed free) says nothing about the factory either; any other failure class, or a pass, stays a verdict
  local lim="" lr
  for lr in "$impl" "$rev"; do
    [ -n "$lr" ] && [ -s "$work/entry-$lr.json" ] || continue
    [ "$(jq -r '.fail.cls // ""' "$work/entry-$lr.json")" = limit ] && { lim="$lr"; break; }
  done
  if [ -n "$lim" ]; then
    inconclusive engines "$lim" "run $lim ended on the engine limit (rc 75 / quota: no engine free)" "run ended on the engine limit after ${total}s, no engine free"
  fi
  # the phases of both runs go to the log before the verdict, whatever the verdict is (the TaskRuns are pruned within hours)
  [ -z "$impl" ] || phase_report "$impl"
  [ -z "$rev" ] || phase_report "$rev"
  local v; v="$(canary_verdict "$work/entry-${impl:-none}.json" "$([ -n "$rev" ] && echo "$work/entry-$rev.json" || echo /dev/null)" "$total")"
  echo "$v"
  # commit status on the head of the default branch of STATUS_REPO: the gate of the next pin
  if [ "$DRY_RUN" != true ]; then
    local sha st desc
    st_token="$(GH_APP_TOKEN_REPOSITORIES="${STATUS_REPO#*/}" GH_APP_TOKEN_PERMISSIONS="statuses=write,contents=read" GH_APP_TOKEN_STRICT=1 bash "${GH_TOKEN_SH:-/config/gh-app-token.sh}")" || { log "no status token"; exit 2; }
    sha="$(GH_TOKEN="$st_token" gh api "repos/$STATUS_REPO/commits/HEAD" --jq .sha)" || { log "cannot read HEAD of $STATUS_REPO"; exit 2; }
    if jq -e .pass <<<"$v" >/dev/null; then st=success; desc="canary ok: ${total}s, lsp $(jq -r .lsp <<<"$v")"; else st=failure; desc="canary failed: $(jq -r '.failed | join(",")' <<<"$v")"; fi
    GH_TOKEN="$st_token" gh api "repos/$STATUS_REPO/statuses/$sha" -f state="$st" -f context=factory/canary -f description="${desc:0:140}" >/dev/null || { log "status not written"; exit 2; }
  fi
  jq -e .pass <<<"$v" >/dev/null
}
main "$@"
