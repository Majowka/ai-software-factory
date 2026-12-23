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

# pick_run <pipelineruns json file> <pipeline> <repo> <param name> <param value> <created not before>: the newest finished run of the pipeline for the
# repo and the issue / pull request, created at or after the given time (empty when none)
pick_run() {
  jq -r --arg pl "$2" --arg r "$3" --arg pn "$4" --arg pv "$5" --arg s "$6" '[.items[] | select(.spec.pipelineRef.name == $pl
    and ([.spec.params[]? | select(.name == "repo-full-name") | .value] | first) == $r
    and ([.spec.params[]? | select(.name == $pn) | .value | tostring] | first) == $pv
    and .metadata.creationTimestamp >= $s and .status.completionTime != null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty' "$1"
}

# canary_engines_blocked <leases json> <now epoch> -> epoch until which no paid engine (opencode, claude, claude-api, agy) can take a run
# (the nearest `until` of their llm-block Leases), 0 when one is usable or the Leases cannot be read. The canary issue is a mesh-less
# repository: while only OpenCode free is usable the dispatcher takes no run of it, so the canary cannot prove anything and must not fail
# (2026-12-23: every engine used up, the canary issue waited 26 min, the Job failed and ArgoCD showed ai-factory Degraded).
canary_engines_blocked() {
  jq -r --argjson now "$2" '[.items[]? | {e: (.metadata.labels["ai-factory/llm-block"] // ""), u: ((.metadata.annotations["ai-factory/until"] // "") | fromdateiso8601? // 0)} | select(.u > $now)]
    | (map({key: .e, value: .u}) | from_entries) as $b
    | ([$b.agy, (if $b["agy-gemini"] and $b["agy-claude"] then ([$b["agy-gemini"], $b["agy-claude"]] | min) else null end)] | map(select(. != null)) | max) as $agy
    | [$b.opencode, $b.claude, $b["claude-api"], $agy] as $u
    | if any($u[]; . == null) then 0 else ($u | min) end' "$1" 2>/dev/null || echo 0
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
  # every paid engine used up: nothing to prove, no issue, no failed Job, no status (the last real verdict stays)
  if kubectl -n "$NAMESPACE" get leases -l ai-factory/llm-block -o json > "$work/leases.json" 2>/dev/null; then
    local until_ts; until_ts="$(canary_engines_blocked "$work/leases.json" "$(date +%s)")"
    if [ "${until_ts:-0}" -gt 0 ] 2>/dev/null; then
      log "skipped: every paid engine is used up until $(date -u -d "@$until_ts" +%FT%TZ) at the earliest, the canary would only wait for a run that cannot start"
      echo '{"pass":null,"skipped":"engines used up"}'
      exit 0
    fi
  fi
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
  deadline=$((t0 + WAIT_S)); impl=""; rev=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    sleep "$POLL_S"
    kubectl -n "$NAMESPACE" get pipelineruns -o json > "$work/all.json" 2>/dev/null || continue
    if [ -z "$impl" ]; then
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
  [ -s "$work/entry-${impl:-none}.json" ] || echo '{"result":"missing"}' > "$work/entry-${impl:-none}.json"
  local v; v="$(canary_verdict "$work/entry-${impl:-none}.json" "$([ -n "$rev" ] && echo "$work/entry-$rev.json" || echo /dev/null)" "$total")"
  echo "$v"
  # commit status on the head of the default branch of STATUS_REPO: the gate of the next pin
  if [ "$DRY_RUN" != true ]; then
    local sha st desc
    st_token="$(GH_APP_TOKEN_REPOSITORIES="${STATUS_REPO#*/}" GH_APP_TOKEN_PERMISSIONS="statuses=write,contents=read" GH_APP_TOKEN_STRICT=1 bash "${GH_TOKEN_SH:-/config/gh-app-token.sh}")" || { log "no status token"; exit 2; }
    sha="$(GH_TOKEN="$st_token" gh api "repos/$STATUS_REPO/commits/HEAD" --jq .sha)" || { log "cannot read HEAD of $STATUS_REPO"; exit 2; }
    if jq -e .pass <<<"$v" >/dev/null; then st=success; desc="canary ok: ${total}s, lsp $(jq -r .lsp <<<"$v")"; else st=failure; desc="canary failed: $(jq -r '.failed | join(",")' <<<"$v")"; fi
    GH_TOKEN="$st_token" gh api "repos/$STATUS_REPO/statuses/$sha" -f state="$st" -f context=factory/canary -f description="${desc:0:140}" >/dev/null || log "status not written"
  fi
  jq -e .pass <<<"$v" >/dev/null
}
main "$@"
