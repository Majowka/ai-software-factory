# Shared by the dispatcher tests: curl stub that answers the run-dispatcher API calls from files in $D (copy of the stub of reconcile-test.sh).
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
  [ "$method" = PATCH ] && printf '%s' "$body" > "$D/patch-${url##*/}.json"
  # Tekton's admission webhook refuses a spec change of a Pending run (2026-12-19): with $D/reject-spec a PATCH of a run that changes more than
  # the status (here: the pod template of the egress pinning) answers 400 like the real API server
  if [ "$method" = PATCH ] && [ -e "$D/reject-spec" ] && [ -n "$body" ] && printf '%s' "$body" | jq -e '.spec.taskRunTemplate' >/dev/null 2>&1; then
    jq -n '{message: "admission webhook \"validation.webhook.pipeline.tekton.dev\" denied the request: validation failed: only status updates are allowed: spec"}' > "$out"
    printf 400; return
  fi
  # a deleted PipelineRun (the re-creation of a Pending run with the egress pinning) is gone until it is created again
  [ "$method" = DELETE ] && case "$url" in *pipelineruns/*) nm="${url##*/}"; : > "$D/gone-${nm%%\?*}"; echo '{}' > "$out"; printf 200; return ;; esac
  [ "$method" = GET ] && case "$url" in *pipelineruns/*) [ ! -e "$D/gone-${url##*/}" ] || { echo '{}' > "$out"; printf 404; return; } ;; esac
  [ "$method" = POST ] && [ -e "$D/reject-create" ] && case "$url" in *pipelineruns) if [ -e "$D/reject-create-all" ] || printf '%s' "$body" | jq -e '.spec.taskRunTemplate.podTemplate.affinity' >/dev/null 2>&1; then echo '{}' > "$out"; printf 500; return; fi ;; esac
  [ "$method" = POST ] && case "$url" in *pipelineruns) nm="$(printf '%s' "$body" | jq -r .metadata.name)"; rm -f "$D/gone-$nm"; printf '%s' "$body" > "$D/created-$nm.json"; echo '{}' > "$out"; printf 201; return ;; esac
  case "$method $url" in
    "GET "*taskruns*) cp "$D/taskruns.json" "$out" ;;
    "GET "*pipelineruns/*-g404) echo '{}' > "$out"; printf 404; return ;;
    "GET "*pipelineruns/*) a="${url##*/}"; jq --arg n "$a" '.items[] | select(.metadata.name == $n)' "$D/runs.json" > "$out" ;;
    "GET "*pipelineruns*) cp "$D/runs.json" "$out" ;;
    "GET "*"/leases?labelSelector=ai-factory%2Fllm-slot%3D"*) jq -s '{items: [.[] | select(.metadata.labels["ai-factory/llm-slot"] != null)]}' "$D"/leases/*.json > "$out" ;;
    "GET "*"/leases?labelSelector=ai-factory%2Fllm-queue%3D"*) jq -s '{items: [.[] | select(.metadata.labels["ai-factory/llm-queue"] != null)]}' "$D"/leases/*.json > "$out" ;;
    "GET "*"/leases?"*) jq -s '{items: .}' "$D"/leases/*.json > "$out" ;;
    "GET "*/leases/*) a="${url##*/}"; [ -f "$D/leases/$a.json" ] || { echo '{}' > "$out"; printf 404; return; }; cp "$D/leases/$a.json" "$out" ;;
    "POST "*/leases) a="$(jq -r .metadata.name "$body")"; echo '{}' > "$out"
      [ -f "$D/leases/$a.json" ] && { printf 409; return; }
      jq '.metadata.resourceVersion = "1"' "$body" > "$D/leases/$a.json"; printf 201; return ;;
    "PUT "*/leases/*) a="${url##*/}"; echo '{}' > "$out"
      [ "$(jq -r .metadata.resourceVersion "$body")" = "$(jq -r .metadata.resourceVersion "$D/leases/$a.json")" ] || { printf 409; return; }
      jq '.metadata.resourceVersion |= (tonumber + 1 | tostring)' "$body" > "$D/leases/$a.json"; printf 200; return ;;
    "DELETE "*/leases/*) rm -f "$D/leases/${url##*/}.json"; echo '{}' > "$out" ;;
    "POST "*) cp "$body" "$D/posted.json"; grep -q 'issue-agent-run-qq-resume' "$body" && cp "$body" "$D/quota.json"; echo '{}' > "$out"; printf 201; return ;;
    *) echo '{}' > "$out" ;;
  esac
  printf 200
}
n=0
sleep() { [ "${1:-}" = 1 ] && return 0; n=$((n + 1)); [ "$n" -le 1 ] || exit 0; }   # "sleep 1" = the short waits of the re-creation, not the round pause
