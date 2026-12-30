#!/usr/bin/env bash
# Pre-production gate of the factory (CronJob factory-pin-gate, every 5 min). Two jobs, both run the matrix step x engine
# (agents/canary/step-engine-probe.sh, one small Job per cell, real engine, a few cents):
#
# 1. PIN GATE. Every open pull request of STATUS_REPO (gitops) that changes the factory pin (a ?ref= or the newTag / digest of the agent image in
#    apps/ai-factory/manifests/kustomization.yaml) gets the matrix BEFORE merge, run with the candidate: the pull request is rendered
#    (`kubectl kustomize`, the same path ArgoCD takes), its agent-config ConfigMaps are copied under pin-gate-<id>-*, and each probe Job uses the candidate
#    image (the reviewer image for the review step) and those ConfigMaps. The result is the commit status `factory/pin-matrix` on the head commit of the
#    pull request: success when no cell failed (cells of engines without credentials / used up / not routed are SKIPPED with the reason, never failed),
#    failure naming the cells otherwise. gitops CI (scripts/check-pin-matrix.sh in the required check `kustomize`) waits for it and refuses a pin
#    without a green status (label `matrix-skip` for the pin that fixes a red one).
# 2. ENGINE RETURN. When the Lease llm-block-<engine> of an engine expires (its usage limit is over), the same matrix for that engine runs with the LIVE
#    agent-config and image, so a path that was not used while the engine was blocked (asf#726: review x OpenCode Go, 7 days) fails in a Job and
#    raises the alert factory-pin-gate-failed instead of in the first real run. Leases are written only by run-dispatcher (lease guard), so the gate
#    does not extend a block; it alarms (the log line {"suite":"pin-gate","trigger":"engine-return","ok":false,...}).
#
# No Tekton run, no Lease, no slot, no repository is touched: the probe Jobs have no ServiceAccount token (llm-slot.sh sees no Leases), they run in
# a scratch git repository inside the pod. Cost: ~20 cells x a few cents per pin; claude (Max) cells run one at a time and only when the engine is not blocked.
# DRY_RUN=true (default in the manifest until the first pin passes): matrix runs, the status is not written, the log line is.
# Sourcing with PIN_GATE_LIB=1 only defines the functions (agents/tests/pin-gate-test.sh).
set -uo pipefail

NS="${NAMESPACE:-ai-factory}"
STATUS_REPO="${STATUS_REPO:-Majowka/gitops}"
GATE_CONTEXT="${GATE_CONTEXT:-factory/pin-matrix}"
PIN_FILE="${PIN_FILE:-apps/ai-factory/manifests/kustomization.yaml}"
STEPS="${STEPS:-plan implement review fix ci-fix}"
ENGINES="${ENGINES:-opencode opencode-free claude claude-api agy}"
MAX_PARALLEL="${MAX_PARALLEL:-2}"
CELL_WAIT_S="${CELL_WAIT_S:-600}"
DRY_RUN="${DRY_RUN:-true}"
DRY_RUN_PR="${DRY_RUN_PR:-}"           # only this PR number (first live test on one pull request)
SCRIPT_CM="${SCRIPT_CM:-factory-pin-gate}"
STATE_CM="${STATE_CM:-pin-gate-state}"
GH_TOKEN_SH="${GH_TOKEN_SH:-/config/gh-app-token.sh}"
RENDER_PY="${RENDER_PY:-/script/pin-render.py}"
log() { echo "pin-gate: $*" >&2; }

# cell_list <engines> <steps>: "step engine" lines (the order: cheap engines first, claude cells at the end so they run one at a time)
cell_list() {
  local e s
  for e in $1; do for s in $2; do echo "$e $s"; done; done | awk '{ k = ($1 == "claude" ? 1 : 0); print k, $2, $1 }' | sort -s -k1,1n | awk '{ print $2, $3 }'
}

# summarize <results file: one PROBE_RESULT json per line> -> {ok, n_ok, n_skip, n_fail, failed:[step/engine: reason], skipped:[...]}
summarize() {
  jq -cs '(map(select(.status == "ok")) | length) as $ok
    | (map(select(.status == "skip"))) as $sk | (map(select(.status == "fail"))) as $f | (map(select(.status == "infra"))) as $in
    | {ok: (($f | length) == 0 and ($in | length) == 0 and $ok > 0), n_ok: $ok, n_skip: ($sk | length), n_fail: ($f | length), n_infra: ($in | length),
       infra: ($in | map(.step + "/" + .engine + ": " + .reason)),
       failed: ($f | map(.step + "/" + .engine + ": " + .reason)), skipped: ($sk | map(.step + "/" + .engine + ": " + .reason))}' "$1"
}

# status_text <summary json>: the description of the commit status (140 characters at most)
status_text() {
  jq -r 'if .ok then "matrix ok: \(.n_ok) cells ok, \(.n_skip) skipped (engine without credentials/limit/route)"
    elif .n_fail == 0 and (.n_infra // 0) > 0 then "gate error: \(.n_infra) cells could not be run (API/Job creation), retried by the next tick"
    elif .n_ok == 0 and .n_fail == 0 then "matrix inconclusive: every cell skipped (no engine available), not blocking; engine-return smoke follows"
    else "matrix FAILED: " + (.failed | map(split(":")[0]) | join(", ")) end' <<<"$1" | cut -c1-140
}

# pin_changed <pull request files json>: true when a patch of PIN_FILE changes a ?ref=, newTag or digest
pin_changed() {
  jq -e --arg f "$PIN_FILE" '[.[] | select(.filename == $f) | .patch // "" | split("\n")[] | select(test("^[+-]")) | select(test("\\?ref=[0-9a-f]{40}|newTag:|digest:"))] | length > 0' "$1" >/dev/null
}

# blocked_until_epoch <engine> <leases json>: 0 or the epoch until which the engine is used up (Lease llm-block-<engine>; agy: the pools)
blocked_until_epoch() {
  jq -r --arg e "$2" '[.items[] | select(.metadata.name == ("llm-block-" + $e) or ($e == "agy" and (.metadata.name | test("^llm-block-agy(-gemini|-claude)?$"))) or ($e == "opencode-free" and (.metadata.name | test("^llm-block-opencode-free$"))))
    | .metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0] | max // 0' "$1"
}

# job_json <id> <step> <engine> <image> <config sources (json array of configmap names)> -> Job manifest
job_json() {
  local id="$1" step="$2" eng="$3" image="$4" sources="$5" name
  name="pg-${id}-${step}-${eng}"; name="${name:0:63}"; name="${name%-}"
  jq -cn --arg n "$name" --arg id "$id" --arg step "$step" --arg eng "$eng" --arg image "$image" --argjson src "$sources" --arg ns "$NS" --arg script "$SCRIPT_CM" '
    def sec(env; name; key): {name: env, valueFrom: {secretKeyRef: {name: name, key: key, optional: true}}};
    {apiVersion: "batch/v1", kind: "Job",
     metadata: {name: $n, namespace: $ns, labels: {"ai-factory/pin-gate": $id, "ai-factory/pin-step": $step, "ai-factory/pin-engine": $eng}},
     spec: {backoffLimit: 0, activeDeadlineSeconds: 540, ttlSecondsAfterFinished: 7200,
       template: {metadata: {labels: {"ai-factory/pin-gate": $id}}, spec: {
         serviceAccountName: "pipeline", automountServiceAccountToken: false, restartPolicy: "Never",
         affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchExpressions: [{key: "topology.kubernetes.io/zone", operator: "In", values: ["ldc", "sysclay"]}]}]}}},
         volumes: [
           {name: "script", configMap: {name: $script}},
           {name: "config", projected: {sources: ($src | map({configMap: {name: .}}))}},
           {name: "anthropic-wif-token", projected: {sources: [{serviceAccountToken: {path: "token", audience: "https://api.anthropic.com", expirationSeconds: 600}}]}},
           {name: "work", emptyDir: {}}],
         containers: [{name: "probe", image: $image, workingDir: "/workspace", command: ["bash", "/script/step-engine-probe.sh"],
           resources: {requests: {cpu: "100m", memory: "256Mi"}, limits: {cpu: "2", memory: "2Gi"}},
           volumeMounts: [{name: "script", mountPath: "/script", readOnly: true}, {name: "config", mountPath: "/config", readOnly: true},
             {name: "anthropic-wif-token", mountPath: "/var/run/secrets/anthropic", readOnly: true}, {name: "work", mountPath: "/workspace"}],
           env: [{name: "PROBE_STEP", value: $step}, {name: "PROBE_ENGINE", value: $eng}, {name: "PROBE_WORK", value: "/workspace"}, {name: "PROBE_RUN", value: "/config/agent-run.sh"},
             {name: "HOME", value: "/workspace/home"},
             sec("OPENCODE_API_KEY"; "opencode-go"; "api-key"), sec("CLAUDE_CODE_OAUTH_TOKEN"; "claude-code-oauth"; "token"),
             {name: "ANTHROPIC_IDENTITY_TOKEN_FILE", value: "/var/run/secrets/anthropic/token"},
             sec("ANTHROPIC_ORGANIZATION_ID"; "claude-api-wif"; "org-id"), sec("ANTHROPIC_SERVICE_ACCOUNT_ID"; "claude-api-wif"; "service-account-id"),
             sec("ANTHROPIC_FEDERATION_RULE_ID"; "claude-api-wif"; "federation-rule-id"), sec("ANTHROPIC_WORKSPACE_ID"; "claude-api-wif"; "workspace-id"),
             sec("AGY_AUTH"; "antigravity-auth"; "auth.tgz.b64"), sec("AGY_AUTH_2"; "antigravity-auth-2"; "auth.tgz.b64")]}]}}}}'
}

# run_cell <id> <step> <engine> <image> <sources json> -> echoes one PROBE_RESULT json (also when the Job never produced one)
run_cell() {
  local id="$1" step="$2" eng="$3" image="$4" sources="$5" name phase="" i res
  if ! job_json "$id" "$step" "$eng" "$image" "$sources" > "$work/job-$id-$step-$eng.json" 2>"$work/err-$id-$step-$eng" || [ ! -s "$work/job-$id-$step-$eng.json" ]; then
    jq -cn --arg s "$step" --arg e "$eng" --arg r "cannot create the Job: bad manifest input ($(head -c 100 "$work/err-$id-$step-$eng" | tr '\n' ' '))" '{step: $s, engine: $e, status: "infra", reason: $r}'; return
  fi
  name="$(jq -r .metadata.name "$work/job-$id-$step-$eng.json")"
  k delete job "$name" --ignore-not-found >/dev/null 2>&1
  # a Job that cannot be created is the gate's (API) fault, never a verdict on the candidate: "infra", the status stays open and a later tick retries
  if ! k create -f "$work/job-$id-$step-$eng.json" >/dev/null 2>"$work/err-$id-$step-$eng"; then
    jq -cn --arg s "$step" --arg e "$eng" --arg r "cannot create the Job: $(head -c 120 "$work/err-$id-$step-$eng")" '{step: $s, engine: $e, status: "infra", reason: $r}'; return
  fi
  for ((i = 0; i < CELL_WAIT_S / 10; i++)); do
    phase="$(k get job "$name" -o json 2>/dev/null | jq -r 'if (.status.succeeded // 0) > 0 then "done" elif (.status.failed // 0) > 0 then "failed" else "wait" end')"
    case "$phase" in done|failed) break ;; esac
    sleep 10
  done
  # the read is retried: a blip of the API (or a pod not listed yet) must not turn a cell red
  for i in 1 2 3 4; do
    res="$(k logs "job/$name" --tail=200 2>/dev/null | sed -n 's/^PROBE_RESULT //p' | tail -n 1 || true)"
    [ -z "$res" ] || break
    sleep 5
  done
  if [ -n "$res" ]; then echo "$res"; return; fi
  # no result: the pod never ran the probe (image not pullable, config missing, node trouble) or timed out: the candidate is red
  local why pods_ok=0
  for i in 1 2 3; do
    if k get pods -l "job-name=$name" -o json > "$work/pods-$name.json" 2>/dev/null; then pods_ok=1; break; fi
    sleep 5
  done
  why=""
  if [ "$pods_ok" = 1 ]; then why="$(jq -r '[.items[].status | (.containerStatuses[]?.state | (.waiting.reason // .terminated.reason // empty)), (.conditions[]? | select(.status == "False") | .reason // empty)] | unique | join(",")' "$work/pods-$name.json")"; fi
  # no pod at all after a SUCCESSFUL Job (read fine, empty list): the pod was removed (node eviction, drain), the cell was NOT tested: a skip.
  # A failed or timed-out Job, an unreadable API or a pod that is visible without a result stay red: a hung candidate must not pass.
  if [ "$pods_ok" = 1 ] && [ -z "$why" ] && [ "${phase:-}" = done ] && [ "$(jq '.items | length' "$work/pods-$name.json")" = 0 ]; then
    jq -cn --arg s "$step" --arg e "$eng" '{step: $s, engine: $e, status: "skip", reason: "probe pod vanished after the Job succeeded (eviction or drain): not tested"}'; return
  fi
  [ "$pods_ok" = 1 ] || why="API read error"
  jq -cn --arg s "$step" --arg e "$eng" --arg r "no probe result (${why:-no pod}${phase:+, $phase})" '{step: $s, engine: $e, status: "fail", reason: $r}'
}

[ -z "${PIN_GATE_LIB:-}" ] || return 0 2>/dev/null || exit 0

# No timeout flag of kubectl itself here: in a pod kubectl then drops the ServiceAccount (in-cluster) configuration and falls back
# to http://localhost:8080 (verified: asf#823 broke every k call from 2026-12-23 01:00Z). The time limit is the external `timeout`.
k() { timeout 90 kubectl -n "$NS" "$@"; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
gh_token() { GH_APP_TOKEN_REPOSITORIES="${STATUS_REPO#*/}" GH_APP_TOKEN_PERMISSIONS="${1:-contents=read,pull_requests=read,statuses=write}" GH_APP_TOKEN_STRICT=1 timeout 60 bash "$GH_TOKEN_SH"; }

# run_matrix <id> <agent image> <review image> <sources json> <engines> -> results file path in $work
run_matrix() {
  local id="$1" image="$2" rimage="$3" sources="$4" engines="$5" out="$work/results-$1.jsonl" lease="$work/leases.json" line step eng until img running=0
  : > "$out"
  # an unreadable Lease list is not "nothing is blocked": retried, then the whole matrix is a gate error (no probe may start on a blocked engine)
  local li=0
  until k get leases -o json > "$lease" 2>/dev/null; do
    li=$((li + 1)); [ "$li" -lt 3 ] || { jq -cn '{step: "*", engine: "*", status: "infra", reason: "cannot read the Leases"}' >> "$out"; echo "$out"; return; }
    sleep 5
  done
  while read -r step eng; do
    [ -n "$eng" ] || continue
    until="$(blocked_until_epoch "$lease" "$eng")"
    if [ "${until:-0}" -gt "$(date +%s)" ]; then
      jq -cn --arg s "$step" --arg e "$eng" --arg r "engine blocked until $(date -u -d "@$until" +%FT%TZ)" '{step: $s, engine: $e, status: "skip", reason: $r}' >> "$out"; continue
    fi
    img="$image"; [ "$step" = review ] && img="$rimage"
    while [ "$(jobs -rp | wc -l)" -ge "$MAX_PARALLEL" ]; do sleep 5; done
    # the claude (Max) cells run alone: its thresholds are shared with the production runs
    if [ "$eng" = claude ]; then wait; fi
    ( run_cell "$id" "$step" "$eng" "$img" "$sources" >> "$out" ) &
  done < <(cell_list "$engines" "$STEPS")
  wait
  echo "$out"
}

set_status() { # <sha> <state> <description>
  [ "$DRY_RUN" != true ] || { log "dry-run: status $2 on $1: $3"; return 0; }
  GH_TOKEN="$st_token" timeout 60 gh api "repos/$STATUS_REPO/statuses/$1" -f state="$2" -f context="$GATE_CONTEXT" -f description="${3:0:140}" >/dev/null || log "status not written"
}

cleanup_id() { k delete configmaps -l "ai-factory/pin-gate=$1" --ignore-not-found >/dev/null 2>&1; }

pin_gate_prs() {
  local prs n sha files ok=0
  prs="$(GH_TOKEN="$st_token" timeout 60 gh api "repos/$STATUS_REPO/pulls?state=open&per_page=50" --jq '[.[] | {number, sha: .head.sha, draft}]')" || { log "cannot list pull requests"; return 1; }
  while read -r n sha; do
    [ -n "$n" ] || continue
    [ -z "$DRY_RUN_PR" ] || [ "$DRY_RUN_PR" = "$n" ] || continue
    GH_TOKEN="$st_token" timeout 60 gh api "repos/$STATUS_REPO/pulls/$n/files?per_page=100" > "$work/files-$n.json" 2>/dev/null || continue
    pin_changed "$work/files-$n.json" || continue
    # already judged (any state of this context on this head commit, pending not older than 40 min)
    local have; have="$(GH_TOKEN="$st_token" timeout 60 gh api "repos/$STATUS_REPO/commits/$sha/statuses?per_page=100" --jq "[.[] | select(.context == \"$GATE_CONTEXT\")] | sort_by(.created_at) | last | (.state // \"none\") + \" \" + (.created_at // \"\") + \" \" + (.description // \"\")" 2>/dev/null || echo none)"
    case "$have" in
      success*|failure*|error*) continue ;;
      pending*gate\ error*) ;;  # a gate error is retried by the next tick
      pending*) local ts="${have#pending }"; ts="${ts%% *}"; [ $(( $(date +%s) - $(date -d "${ts:-1970-01-01}" +%s 2>/dev/null || echo 0) )) -gt 2400 ] || continue ;;
    esac
    local id="${sha:0:7}"
    log "PR #$n ($sha): the pin changes, running the matrix"
    set_status "$sha" pending "matrix running (about 15 min)"
    # the candidate: the pull request head rendered like ArgoCD does
    local d="$work/gitops-$n"; mkdir -p "$d"
    # the repository is public: an anonymous fetch (no token in an argument or a URL)
    local frc=0
    { git -C "$d" init -q && timeout 120 git -C "$d" fetch -q --depth 1 "https://github.com/${STATUS_REPO}.git" "pull/$n/head" && git -C "$d" checkout -q FETCH_HEAD; } 2>"$work/err" || frc=$?
    if [ "$frc" = 124 ]; then
      # a time limit is not a verdict on the candidate: no terminal status, the pending one expires and the next tick tries again
      log "PR #$n: fetch of the pull request timed out, retried by a later tick"; ok=1; continue
    elif [ "$frc" != 0 ]; then
      set_status "$sha" error "cannot fetch the pull request: $(head -c 80 "$work/err" | tr -d '\n')"; continue
    fi
    local krc=0
    timeout 300 kubectl kustomize "$d/$(dirname "$PIN_FILE")" > "$work/render-$n.yaml" 2>"$work/err" || krc=$?
    if [ "$krc" = 124 ]; then
      log "PR #$n: kustomize build of the candidate timed out, retried by a later tick"; ok=1; continue
    elif [ "$krc" != 0 ]; then
      set_status "$sha" failure "kustomize build of the candidate failed: $(head -c 90 "$work/err" | tr -d '\n')"; continue
    fi
    if ! python3 "$RENDER_PY" "$work/render-$n.yaml" "$id" > "$work/bundle-$n.json" 2>"$work/err"; then
      set_status "$sha" failure "$(head -c 130 "$work/err" | tr -d '\n')"; continue
    fi
    local capply=0
    while read -r cm; do printf '%s' "$cm" | k apply -f - >/dev/null || { log "cannot apply a ConfigMap of the candidate"; capply=1; }; done < <(jq -c '.configmaps[]' "$work/bundle-$n.json")
    if [ "$capply" = 1 ]; then ok=1; cleanup_id "$id"; set_status "$sha" pending "gate error: candidate ConfigMaps not applied, retried by the next tick"; continue; fi
    local out sum
    out="$(run_matrix "$id" "$(jq -r .agent_image "$work/bundle-$n.json")" "$(jq -r .review_image "$work/bundle-$n.json")" "$(jq -c .sources "$work/bundle-$n.json")" "$ENGINES")"
    sum="$(summarize "$out")"
    jq -c --argjson n "$n" --arg sha "$sha" '{suite: "pin-gate", trigger: "pin", pr: $n, sha: $sha} + .' <<<"$sum"
    if [ "$(jq -r '.n_fail' <<<"$sum")" = 0 ] && [ "$(jq -r '.n_infra' <<<"$sum")" != 0 ]; then ok=1; cleanup_id "$id"; set_status "$sha" pending "$(status_text "$sum")"; continue  # gate error: not a verdict, the next tick runs the matrix again
    elif jq -e .ok <<<"$sum" >/dev/null; then set_status "$sha" success "$(status_text "$sum")"
    elif [ "$(jq -r '.n_fail' <<<"$sum")" = 0 ]; then set_status "$sha" success "$(status_text "$sum")"  # inconclusive (every cell skipped, e.g. all engines limited): neutral, never a blocking error; the engine-return smoke tests each engine when it comes back
    else set_status "$sha" failure "$(status_text "$sum")"; fi  # a red matrix is a result (status + log), not a Job failure
    cleanup_id "$id"
  done < <(jq -r '.[] | "\(.number) \(.sha)"' <<<"$prs")
  return $ok
}

# engine-return: Leases llm-block-<engine> whose end passed within the last RETURN_WINDOW_S seconds and that were not tested yet (ConfigMap pin-gate-state)
engine_return() {
  local now rc=0 name until eng seen live_image
  now="$(date +%s)"
  k get leases -o json > "$work/leases-now.json" 2>/dev/null || return 0
  k get configmap "$STATE_CM" -o json > "$work/state.json" 2>/dev/null || echo '{"data":{}}' > "$work/state.json"
  live_image="$(k get deployment run-dispatcher -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  while read -r name until; do
    eng="${name#llm-block-}"
    case "$eng" in opencode|claude|claude-api|agy|agy-gemini|agy-claude|opencode-free|opencode-free-*) ;; *) continue ;; esac
    [ "$until" -le "$now" ] && [ $((now - until)) -le "${RETURN_WINDOW_S:-900}" ] || continue
    seen="$(jq -r --arg k "$name" '.data[$k] // ""' "$work/state.json")"
    [ "$seen" != "$until" ] || continue
    case "$eng" in agy-*) eng=agy ;; opencode-free-*) eng=opencode-free ;; esac
    log "engine $eng is back (Lease $name ended $(date -u -d "@$until" +%FT%TZ)): running its cells with the live configuration"
    # the live configuration: the ConfigMaps of the live review pipeline's config volume, as they are
    local sources; sources="$(k get pipeline pr-review-agent -o json | jq -c '[.. | objects | select(.name == "config" and (.projected? != null)) | .projected.sources[].configMap.name]')"
    # an empty or invalid list must not end as "tested": say it loudly (alert on "pin-gate: cannot") and try again next tick
    if ! jq -e 'type == "array" and length > 0' <<<"${sources:-}" >/dev/null 2>&1; then log "cannot read the config volume of the live pr-review-agent Pipeline (engine $eng not tested)"; rc=1; continue; fi
    local rimage; rimage="$(k get pipeline pr-review-agent -o json | jq -r '[.. | objects | select(.name == "review" and has("image") and has("script")) | .image] | first // ""')"
    local out sum
    out="$(run_matrix "live-$eng" "$live_image" "${rimage:-$live_image}" "$sources" "$eng")"
    sum="$(summarize "$out")"
    jq -c --arg e "$eng" '{suite: "pin-gate", trigger: "engine-return", engine: $e} + .' <<<"$sum"
    # red cells are reported by the log line above (alert factory-pin-gate-failed), not by the Job's exit code
    # marked as tested only when at least one cell really ran (a matrix of skips or of Jobs that could not be created is tried again)
    if [ "$(jq -r '.n_ok + .n_fail' <<<"$sum")" -gt 0 ] && [ "$(jq -r '.n_infra' <<<"$sum")" = 0 ]; then
      k create configmap "$STATE_CM" --dry-run=client -o yaml 2>"$work/err-state" | k apply -f - >/dev/null 2>"$work/err-state" || log "state ConfigMap not ensured: $(head -c 200 "$work/err-state" | tr '\n' ' ')"
      k patch configmap "$STATE_CM" --type merge -p "$(jq -cn --arg k "$name" --arg v "$until" '{data: {($k): $v}}')" >/dev/null 2>"$work/err-state" || { log "state not written: $(head -c 200 "$work/err-state" | tr '\n' ' ')"; rc=1; }
    fi
  done < <(jq -r '.items[] | select(.metadata.name | startswith("llm-block-")) | "\(.metadata.name) \(.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0)"' "$work/leases-now.json")
  return $rc
}

main() {
  log "tick $(date -u +%FT%TZ)"
  st_token="$(gh_token)" || { log "no GitHub token"; exit 2; }
  local rc=0
  pin_gate_prs || rc=1
  engine_return || rc=1
  exit $rc
}
main "$@"
