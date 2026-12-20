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
run_note() {
  local sa="${RUN_NOTE_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}" pod="${HOSTNAME:-}" url patch code out
  [ -r "$sa/token" ] && [ -n "$pod" ] && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || return 0
  url="https://${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}:${KUBERNETES_SERVICE_PORT:-443}/apis/coordination.k8s.io/v1/namespaces/$(cat "$sa/namespace")/leases"
  patch="$(jq -cn --args '[$ARGS.positional | _nwise(2) | {key: ("ai-factory/" + .[0]), value: ((.[1] // "") | .[0:1000])}]
    | from_entries | . + {"ai-factory/updated": (now | todate)} | {metadata: {annotations: .}}' "$@" 2>/dev/null)" || return 0
  out="$(mktemp)" || return 0
  code="$(curl_bearer "$(cat "$sa/token")" -sS -o "$out" -w '%{http_code}' -X PATCH --max-time 10 --cacert "$sa/ca.crt" \
    -H 'Content-Type: application/merge-patch+json' --data "$patch" "${url}/run-note-${pod}" 2>/dev/null || echo 000)"
  if [ "$code" = 404 ]; then
    curl_bearer "$(cat "$sa/token")" -sS -o "$out" -X POST --max-time 10 --cacert "$sa/ca.crt" \
      -H 'Content-Type: application/json' --data "$(jq -c --arg n "run-note-${pod}" --arg p "$pod" \
        '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", spec: {},
          metadata: {name: $n, labels: {"ai-factory/run-note": "true"}, annotations: (.metadata.annotations + {"ai-factory/pod": $p})}}' <<<"$patch")" \
      "$url" >/dev/null 2>&1 || true
  fi
  rm -f "$out"
  return 0
}
# run_note_count <task>: how many times this container ran the agent task (calls-<task>)
run_note_count() {
  local f="${TMPDIR:-/tmp}/run-note-calls-$1" n
  n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$f" 2>/dev/null; echo "$n"
}
