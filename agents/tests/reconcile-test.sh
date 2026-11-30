#!/usr/bin/env bash
# Test of the runs of closed issues / pull requests: agents/reconcile/reconcile.sh (container reconcile of
# run-dispatcher) with stubbed Kubernetes and GitHub APIs, and the dispatch loop of tekton/deployment-run-dispatcher.yaml
# (no start, no resume of a closed task) with a stubbed curl. Needs jq and python3 (to read the YAML).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

run() { # name key created pending done failed [status] [requested-at]: one PipelineRun as the API gives it
  local repo="${2%#*}" nr="${2##*#}" param=issue
  case "$1" in pr-*) param=pr-number ;; esac
  jq -cn --arg n "$1" --arg repo "$repo" --arg nr "$nr" --arg p "$param" --arg c "$3" --arg pend "$4" --arg d "$5" --arg f "$6" \
    --arg st "${7:-}" --arg rq "${8:-}" '{metadata: ({name: $n, creationTimestamp: $c, resourceVersion: "rv-\($n)"}
        + (if $rq != "" then {annotations: {"ai-factory/requested-at": $rq}} else {} end)),
      spec: ({pipelineRef: {name: ($n | sub("-run-.*$"; ""))}, params: [{name: "repo-full-name", value: $repo}, {name: $p, value: $nr}]}
        + (if $pend == "true" then {status: "PipelineRunPending"} elif $st != "" then {status: $st} else {} end)),
      status: (if $d != "" then {completionTime: $d, conditions: [{type: "Succeeded", status: (if $f == "true" then "False" else "True" end)}]}
        else {} end)}'
}
now_iso() { date -u -d "@$(( $(date +%s) + $1 ))" +%FT%TZ; }

# ---------------------------------------------------------------------------------------------------- reconcile.sh
export STATE_DIR="$w/state" CLOSED_FILE="$w/closed-tasks.txt" OK_FILE="$w/reconcile-ok" RECONCILE_LIB=1 NAMESPACE=ai-factory
source "$repo_root/agents/reconcile/reconcile.sh"
set +e
T0="$(now_iso -7200)"; T1="$(now_iso -3600)"; T2="$(now_iso -600)"; T3="$(now_iso -300)"
{
  run issue-agent-run-a  o/r#1 "$T1" true  "" ""         # waiting, issue 1 closed at T2 -> deleted
  run issue-agent-run-b  o/r#2 "$T1" false "" ""         # active, issue 2 closed -> cancelled (finally tasks still run)
  run pr-comment-agent-run-c o/r#3 "$T1" false "" ""     # active, PR 3 open -> untouched
  run issue-comment-agent-run-d o/r#4 "$T3" true "" ""   # waiting, created after issue 4 was closed (`@ai` on a closed issue)
  run issue-agent-run-e  o/r#5 "$T1" false "$T3" true    # failed recently, issue 5 closed -> in the closed file
  run issue-agent-run-f  o/r#6 "$T1" false "" ""         # active, GitHub answers 502 -> left alone
  run issue-agent-run-g  o/r#7 "$T0" false "$T0" false   # succeeded long ago -> not asked at all
  run pr-comment-agent-run-h o/r#8 "$T1" false "" "" CancelledRunFinally # already cancelling -> no second PATCH
  run issue-agent-run-i-resume1 o/r#2 "$T3" true "" "" "" "$T1"  # resume created after the close of a run asked before -> deleted
  run issue-agent-run-j  o/r#4 "$T2" true "" ""          # waiting, requested in the same second as the close -> deleted
  run issue-agent-run-k  o/r#40 "$T1" true "" ""         # issue answers 404, repository 200 (issue deleted) -> deleted
  run issue-agent-run-l  q/x#41 "$T1" false "" ""        # issue 404 and repository 404 (access lost) -> left alone
  run issue-agent-run-m  o/r#42 "$T1" true "" ""         # issue 301, repository 200 (issue transferred) -> deleted
} | jq -s '{items: ., metadata: {}}' > "$w/runs.json"

kapi() { # METHOD PATH OUT [args]
  echo "$1 $2 $*" >> "$w/k8s.log"
  case "$1" in
    GET) cp "$w/runs.json" "$3"; echo 200 ;;
    DELETE|PATCH) echo '{}' > "$3"; echo 200 ;;
  esac
}
declare -A gh_state=([1]="closed $T2" [2]="closed $T2" [3]=open [4]="closed $T2" [5]="closed $T2" [6]=error [8]="closed $T2"
  [40]=404 [41]=404 [42]=301)
declare -A repo_code=([o/r]=200 [q/x]=404)
gapi_get() { # PATH ETAG OUT HEADERS
  local path="$1" repo number s
  if [[ "$path" =~ ^repos/([^/]+/[^/]+)/issues/([0-9]+)$ ]]; then repo="${BASH_REMATCH[1]}"; number="${BASH_REMATCH[2]}"
  else repo="${path#repos/}"; echo "repo ${repo}" >> "$w/gh.log"; printf 'HTTP/2 %s\r\n\r\n' "${repo_code[$repo]}" > "$4"; echo '{}' > "$3"; echo "${repo_code[$repo]}"; return; fi
  echo "${repo}#${number} etag=${2}" >> "$w/gh.log"
  s="${gh_state[$number]:-open}"
  case "$s" in
    error) echo 502; return ;;
    404|301) echo '{}' > "$3"; echo "$s"; return ;;
    429) printf 'HTTP/2 429\r\nRetry-After: 120\r\n\r\n' > "$4"; echo '{}' > "$3"; echo 429; return ;;
  esac
  [ -n "$2" ] && [ "$2" = "\"e${number}-${s// /}\"" ] && { echo 304; return; }
  printf 'HTTP/2 200\r\nETag: "e%s-%s"\r\n\r\n' "$number" "${s// /}" > "$4"
  if [ "${s%% *}" = closed ]; then jq -cn --arg c "${s#closed }" '{state: "closed", closed_at: $c}' > "$3"
  else echo '{"state":"open","closed_at":null}' > "$3"; fi
  echo 200
}
gh_token() { token=x; }

reconcile_tick
grep -q "^DELETE .*/pipelineruns/issue-agent-run-a .*resourceVersion.*rv-issue-agent-run-a" "$w/k8s.log" \
  && ok "a waiting run of a closed issue is deleted, only if unchanged (resourceVersion)" || bad "waiting run not deleted with a precondition"
grep -q "^DELETE .*/pipelineruns/issue-agent-run-i-resume1 " "$w/k8s.log" && ok "a resume created after the close counts from its original request" \
  || bad "resume of a closed issue not deleted"
grep -q "^PATCH .*/pipelineruns/issue-agent-run-b .*CancelledRunFinally" "$w/k8s.log" && ok "an active run of a closed issue is cancelled, finally tasks still run" \
  || bad "active run not cancelled with CancelledRunFinally"
grep -q "pr-comment-agent-run-c" "$w/k8s.log" && bad "run of an open PR touched" || ok "a run of an open pull request is untouched"
grep -q "^DELETE .*/pipelineruns/issue-agent-run-j " "$w/k8s.log" && ok "a run requested in the same second as the close counts as before it" \
  || bad "same-second run not deleted"
grep -q "issue-comment-agent-run-d" "$w/k8s.log" && bad "run asked on a closed issue touched" || ok "a run asked for after the issue was closed is untouched"
grep -q "issue-agent-run-f" "$w/k8s.log" && bad "run touched on a GitHub error" || ok "a GitHub error changes nothing for that task"
grep -q "pr-comment-agent-run-h" "$w/k8s.log" && bad "a cancelling run patched again" || ok "a run already cancelling is not patched again"
grep -q "o/r#7 " "$w/gh.log" && bad "finished task asked" || ok "a task with only an old finished run is not asked"
grep -qx "o/r#5 $T2" "$CLOSED_FILE" && ok "a recently failed run's closed task is in the closed file" || bad "closed file misses o/r#5: $(cat "$CLOSED_FILE")"
grep -q "o/r#3\|o/r#6" "$CLOSED_FILE" && bad "open / unknown task in the closed file" || ok "open and unknown tasks are not in the closed file"
grep -q "^DELETE .*/pipelineruns/issue-agent-run-k " "$w/k8s.log" && ok "a deleted issue (404, repository answers) counts as closed" || bad "404 issue not stopped"
grep -q "issue-agent-run-l" "$w/k8s.log" || grep -q "^q/x#41 " "$CLOSED_FILE" && bad "404 without repository access stopped a run" \
  || ok "a 404 without access to the repository changes nothing"
grep -q "^DELETE .*/pipelineruns/issue-agent-run-m " "$w/k8s.log" && ok "a transferred issue (301) counts as closed" || bad "301 issue not stopped"
[ -s "$OK_FILE" ] && ok "a complete round writes the heartbeat" || bad "no heartbeat"

# Second tick: conditional requests (ETag), and a GitHub error keeps the last known state
: > "$w/k8s.log"; : > "$w/gh.log"
gh_state[5]=error
reconcile_tick
grep -q '^o/r#1 etag="e1-closed' "$w/gh.log" && ok "the second request is conditional (ETag)" || bad "no ETag sent: $(cat "$w/gh.log")"
grep -qx "o/r#5 $T2" "$CLOSED_FILE" && ok "a GitHub error keeps the task's last state in the closed file" || bad "closed file lost o/r#5"
# Reopened issue: out of the closed file
gh_state[2]=open
reconcile_tick
grep -q "^o/r#2 " "$CLOSED_FILE" && bad "reopened issue still closed" || ok "a reopened issue leaves the closed file"
# GitHub refuses (429): the tick ends, the files and the heartbeat stay, no GitHub call until Retry-After
gh_state[1]=429; echo 1 > "$OK_FILE"; cp "$CLOSED_FILE" "$w/before.txt"
reconcile_tick 2>/dev/null
cmp -s "$w/before.txt" "$CLOSED_FILE" && [ "$(cat "$OK_FILE")" = 1 ] && ok "429: the tick ends, nothing written, no heartbeat" || bad "429 changed state"
: > "$w/gh.log"; reconcile_tick 2>/dev/null
[ ! -s "$w/gh.log" ] && ok "429: no GitHub call before Retry-After" || bad "GitHub asked during the backoff"
rm -f "$STATE_DIR/backoff"; gh_state[1]="closed $T2"
# Kubernetes error: no GitHub call, closed file kept
: > "$w/gh.log"; cp "$CLOSED_FILE" "$w/before.txt"
kapi() { echo 503; }
reconcile_tick 2>/dev/null
[ ! -s "$w/gh.log" ] && cmp -s "$w/before.txt" "$CLOSED_FILE" && ok "no run list: nothing asked, nothing changed" || bad "Kubernetes error changed state"
set -e

# ----------------------------------------------------------------------------------------- dispatch loop (YAML)
python3 - "$repo_root/tekton/deployment-run-dispatcher.yaml" > "$w/dispatch.sh" <<'EOF'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
c = [c for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "dispatch"][0]
print(c["args"][0])
EOF
mkdir -p "$w/d/tmp"
{
  run issue-agent-run-p o/r#1 "$T1" true "" ""            # waiting, issue closed later -> not started
  run issue-comment-agent-run-q o/r#4 "$T3" true "" ""    # waiting, asked after the close -> started
  run issue-agent-run-r o/r#9 "$T1" true "" ""            # waiting, open -> started
  run issue-agent-run-s o/r#5 "$T1" false "$T3" true      # failed, resume due, issue closed -> not resumed
  run issue-agent-run-t o/r#10 "$T0" false "$T0" true      # failed, resume due, open -> resumed
  run issue-agent-run-u-resume1 o/r#1 "$T3" true "" "" "" "$T1"  # waiting resume of a run asked before the close -> not started
} | jq -s '{items: ., metadata: {}}' > "$w/d/runs.json"
due="$(now_iso -60)"
jq -n --arg d "$due" '{items: [
  {metadata: {labels: {"tekton.dev/pipelineRun": "issue-agent-run-s"}}, status: {results: [{name: "resume", value: ({class: "evicted", attempt: 1, max: 2, after: $d} | tojson)}]}},
  {metadata: {labels: {"tekton.dev/pipelineRun": "issue-agent-run-t"}}, status: {results: [{name: "resume", value: ({class: "evicted", attempt: 1, max: 2, after: $d} | tojson)}]}}]}' \
  > "$w/d/taskruns.json"
printf 'o/r#1 %s\no/r#4 %s\no/r#5 %s\n' "$T2" "$T2" "$T2" > "$w/d/closed.txt"
cat > "$w/d/stub.sh" <<'EOF'
# curl stub: answers the dispatcher's API calls from files, logs "METHOD URL"
curl() {
  local out="" method=GET url="" a body=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -o) out="$2"; shift ;; -X) method="$2"; shift ;; --data) body="${2#@}"; shift ;; -w|-H|--cacert|--connect-timeout|--max-time) shift ;;
      http*) url="$1" ;;
    esac; shift
  done
  echo "$method $url" >> "$D/calls.log"
  case "$method $url" in
    "GET "*taskruns*) cp "$D/taskruns.json" "$out" ;;
    "GET "*pipelineruns/*) a="${url##*/}"; jq --arg n "$a" '.items[] | select(.metadata.name == $n)' "$D/runs.json" > "$out" ;;
    "GET "*pipelineruns*) cp "$D/runs.json" "$out" ;;
    "POST "*) cp "$body" "$D/posted.json"; echo '{}' > "$out"; printf 201; return ;;
    *) echo '{}' > "$out" ;;
  esac
  printf 200
}
n=0
sleep() { n=$((n + 1)); [ "$n" -le 1 ] || exit 0; }
EOF
mkdir -p "$w/sa"; : > "$w/sa/token"
dispatch() { # OK_FILE content
  echo "$1" > "$w/d/ok"; : > "$w/d/calls.log"; rm -f "$w/d/tmp/"*
  ( export D="$w/d" MAX_ACTIVE=6 POLL_SECONDS=0 RESUME_EVERY=1 NAMESPACE=ai-factory CLOSED_FILE="$w/d/closed.txt" OK_FILE="$w/d/ok"
    cd "$w/d" && bash -c "source '$w/d/stub.sh'; $(sed "s#/tmp/#$w/d/tmp/#g; s#/var/run/secrets/kubernetes.io/serviceaccount#$w/sa#" "$w/dispatch.sh")" > "$w/d/out.log" 2>&1 ) || true
}
dispatch "$(( $(date +%s) - 600 ))"
grep -q "PATCH\|POST" "$w/d/calls.log" && bad "runs started while reconcile is silent" \
  || { grep -q "reconcile has not completed a round" "$w/d/out.log" && ok "dispatcher: nothing starts or resumes while reconcile is silent (fail-closed)"; } \
  || bad "no fail-closed message: $(cat "$w/d/out.log")"
dispatch "$(date +%s)"
grep -q "PATCH .*/pipelineruns/issue-agent-run-p$" "$w/d/calls.log" && bad "waiting run of a closed issue started" || ok "dispatcher: no start for a run of a closed issue"
grep -q "PATCH .*/pipelineruns/issue-comment-agent-run-q$" "$w/d/calls.log" && ok "dispatcher: a run asked after the close starts" || bad "run q not started"
grep -q "PATCH .*/pipelineruns/issue-agent-run-r$" "$w/d/calls.log" && ok "dispatcher: a run of an open issue starts" || bad "run r not started"
grep -q "not resuming issue-agent-run-s: its issue / pull request is closed" "$w/d/out.log" && ! grep -q "GET .*/pipelineruns/issue-agent-run-s$" "$w/d/calls.log" \
  && ok "dispatcher: a failed run of a closed issue is not resumed" || bad "run s resumed: $(cat "$w/d/out.log")"
grep -q "resumed issue-agent-run-t as issue-agent-run-t-resume1" "$w/d/out.log" && ok "dispatcher: a failed run of an open issue is resumed" || bad "run t not resumed: $(cat "$w/d/out.log")"
[ "$(jq -r '.metadata.annotations["ai-factory/requested-at"]' "$w/d/posted.json" 2>/dev/null)" = "$T0" ] \
  && ok "dispatcher: a resume keeps the time of the original request" || bad "resume without requested-at: $(cat "$w/d/posted.json" 2>/dev/null)"
grep -q "PATCH .*/pipelineruns/issue-agent-run-u-resume1$" "$w/d/calls.log" && bad "resume of a closed issue started" \
  || ok "dispatcher: no start for a resume of a run asked before the close"

exit "$fail"
