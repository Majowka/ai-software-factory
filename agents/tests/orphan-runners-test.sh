#!/usr/bin/env bash
# Test of agents/orphan-runners/orphan-runners.sh (CronJob orphan-runners) with a stubbed GitHub API. Needs jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

export ORPHAN_RUNNERS_LIB=1 WORK_DIR="$w/work" MIN_AGE_HOURS=2
source "$repo_root/agents/orphan-runners/orphan-runners.sh"
now="$(date +%s)"
iso() { date -u -d "@$(( now + $1 ))" +%FT%TZ; }

# EphemeralRunner NAME AGE_SECONDS PHASE RUNNER_ID ("" = none)
er() { jq -cn --arg n "$1" --arg c "$(iso "-$2")" --arg p "$3" --arg id "$4" \
  '{metadata: {name: $n, creationTimestamp: $c}, status: ({phase: $p} + (if $id == "" then {} else {runnerId: ($id | tonumber)} end))}'; }
list() { jq -cs '{items: .}'; }

# The case of 2026-12-24: tczd2 (Running 3.5 days, runnerId 522977 gone from GitHub) among live runners
{ er tczd2 302400 Running 522977; er ttzqt 1200 Running 565414; er fast-1 5000 Running 565440
  er fast-2 20000 Succeeded 111; er fast-3 600 Pending ""; er fast-4 90000 Running 565448; } | list > "$w/runners.json"
echo '[565414, 565440, 565448]' > "$w/ids.json"
out="$(find_orphans "$w/runners.json" "$w/ids.json" "$now")"; rc=$?
[ "$rc" = 0 ] && [ "$out" = "$(printf 'tczd2\t84\t522977')" ] && ok "only the Running runner older than 2 h that GitHub does not know is an orphan" || bad "orphans: $out"

# no orphan: the same runner registered; young one that is not registered yet; phase other than Running
echo '[522977, 565414, 565440, 565448]' > "$w/ids.json"
out="$(find_orphans "$w/runners.json" "$w/ids.json" "$now")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "a registered runner is no orphan" || bad "registered runner reported"
{ er young 3000 Running 999; er pend 90000 Pending 999; } | list > "$w/runners2.json"
out="$(find_orphans "$w/runners2.json" "$w/ids.json" "$now")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "a young or non-Running runner is no orphan" || bad "young/pending reported"
# Running for days without any runnerId is an orphan too
{ er noid 90000 Running ""; } | list > "$w/runners3.json"
out="$(find_orphans "$w/runners3.json" "$w/ids.json" "$now")"; rc=$?
[ "$rc" = 0 ] && [ "$out" = "$(printf 'noid\t25\tnone')" ] && ok "Running for days with no runnerId is an orphan" || bad "noid: $out"

# org_runner_ids: stubbed GitHub (curl_bearer answers from files; the page number is in the URL)
export GH_TOKEN_SCRIPT="$w/token.sh"; printf '#!/usr/bin/env bash\necho tok\n' > "$GH_TOKEN_SCRIPT"
gh_mode=ok
curl_bearer() {
  local url="${*: -1}" out="" i prev=""
  for i in "$@"; do [ "$prev" = -o ] && out="$i"; prev="$i"; done
  case "$gh_mode" in
    ok) case "$url" in
          *page=1) jq -cn '{total_count: 3, runners: [{id: 1}, {id: 2}]}' > "$out" ;;
          *page=2) jq -cn '{total_count: 3, runners: [{id: 3}]}' > "$out" ;;
        esac; printf 200 ;;
    e403) echo '{"message":"forbidden"}' > "$out"; printf 403 ;;
    e502) printf 502 ;;
    short) jq -cn '{total_count: 5, runners: [{id: 1}]}' > "$out"; printf 200 ;;
    nototal) jq -cn '{runners: []}' > "$out"; printf 200 ;;
  esac
}
gh_mode=ok; org_runner_ids "$w/o.json" >/dev/null && [ "$(jq -c . "$w/o.json")" = "[1,2,3]" ] && ok "org runner list is read over pages" || bad "paging: $(cat "$w/o.json")"
for m in e403 e502 nototal; do
  gh_mode=$m; msg="$(org_runner_ids "$w/o.json" 2>&1)" && bad "$m was taken for a list" || { grep -q '^.* ERROR' <<<"$msg" && ok "GitHub $m is an error, never an empty list"; } || bad "$m: $msg"
done
gh_mode=short; msg="$(MAX_PAGES=1 org_runner_ids "$w/o.json" 2>&1)" && bad "incomplete list accepted" || { grep -q 'incomplete: 1 of 5' <<<"$msg" && ok "an incomplete list is an error"; } || bad "short: $msg"
printf '#!/usr/bin/env bash\nexit 1\n' > "$GH_TOKEN_SCRIPT"
gh_mode=ok; msg="$(org_runner_ids "$w/o.json" 2>&1)" && bad "token failure accepted" || { grep -q 'cannot mint' <<<"$msg" && ok "a token failure is an error"; } || bad "token: $msg"

# a total that changes between pages, and a transfer error behind HTTP 200, are errors
printf '#!/usr/bin/env bash\necho tok\n' > "$GH_TOKEN_SCRIPT"
gh_mode=shift
curl_bearer() {
  local url="${*: -1}" out="" i prev=""
  for i in "$@"; do [ "$prev" = -o ] && out="$i"; prev="$i"; done
  case "$gh_mode" in
    shift) case "$url" in *page=1) jq -cn '{total_count: 101, runners: [range(100)|{id: .}]}' > "$out" ;; *) jq -cn '{total_count: 100, runners: []}' > "$out" ;; esac; printf 200 ;;
    partial) jq -cn '{total_count: 0, runners: []}' > "$out"; printf 200; return 18 ;;
  esac
}
gh_mode=shift; msg="$(org_runner_ids "$w/o.json" 2>&1)" && bad "a shrinking total was accepted" || { grep -q 'changed while it was read' <<<"$msg" && ok "a total that changes between pages is an error"; } || bad "shift: $msg"
gh_mode=partial; msg="$(org_runner_ids "$w/o.json" 2>&1)" && bad "a partial transfer was accepted" || { grep -q 'transfer failed (curl 18' <<<"$msg" && ok "a transfer error behind HTTP 200 is an error"; } || bad "partial: $msg"
printf '#!/usr/bin/env bash\necho tok\n' > "$GH_TOKEN_SCRIPT"

# main(): Kubernetes and GitHub stubbed by URL. tczd2 is gone for good (404), "moved" is only missing from the paged list (200 on its own URL)
sa="$w/sa"; mkdir -p "$sa"; echo kube-token > "$sa/token"; : > "$sa/ca.crt"
{ er tczd2 302400 Running 522977; er moved 302400 Running 777; er noid 302400 Running ""; er ok1 1200 Running 565414; } | list > "$w/k8s.json"
main_mode=ok; k8s_calls=0; : > "$w/k8s.calls"; export RETRY_SLEEP_SECONDS=0
curl_bearer() {
  local url="${*: -1}" out="" i prev=""
  for i in "$@"; do [ "$prev" = -o ] && out="$i"; prev="$i"; done
  case "$url" in
    */ephemeralrunners) echo x >> "$w/k8s.calls"; k8s_calls="$(wc -l < "$w/k8s.calls")"
      if [ "$main_mode" = busy ] && [ "$k8s_calls" -lt 3 ]; then printf 429; elif [ "$main_mode" = busy3 ]; then printf 429; else cp "$w/k8s.json" "$out"; printf 200; fi ;;
    */actions/runners/522977) printf 404 ;;
    */actions/runners/777) if [ "$main_mode" = e500 ]; then printf 500; else printf 200; fi ;;
    */actions/runners\?per_page=100\&page=1) jq -cn '{total_count: 1, runners: [{id: 565414}]}' > "$out"; printf 200 ;;
  esac
}
out="$(main 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'ALERT orphan-runner name=tczd2 ' <<<"$out" && grep -q 'ALERT orphan-runner name=noid ' <<<"$out" \
  && ! grep -q 'ALERT orphan-runner name=moved' <<<"$out" && grep -q 'moved (runnerId 777) is registered after all' <<<"$out" \
  && ok "main alerts on tczd2 (404 confirmed) and not on a runner that is only missing from the paged list" || bad "main (rc $rc): $out"
main_mode=e500; out="$(main 2>&1)"; rc=$?
[ "$rc" = 2 ] && ! grep -q ALERT <<<"$out" && ok "an unclear answer for a candidate is ERROR (exit 2), no alert" || bad "main e500 (rc $rc): $out"

main_mode=busy; : > "$w/k8s.calls"; out="$(main 2>&1)"; rc=$?
[ "$rc" = 1 ] && [ "$(wc -l < "$w/k8s.calls")" = 3 ] && grep -c 'retry: list EphemeralRunners answered HTTP 429' <<<"$out" | grep -qx 2 && grep -q 'ALERT orphan-runner name=tczd2 ' <<<"$out" \
  && ok "HTTP 429 from the apiserver is retried and the third try succeeds" || bad "main busy (rc $rc, calls $(wc -l < "$w/k8s.calls")): $out"
main_mode=busy3; : > "$w/k8s.calls"; out="$(main 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ "$(wc -l < "$w/k8s.calls")" = 3 ] && grep -q 'ERROR cannot list EphemeralRunners (HTTP 429)' <<<"$out" && ok "three 429 answers in a row are ERROR (exit 2)" || bad "main busy3 (rc $rc, calls $(wc -l < "$w/k8s.calls")): $out"

# structure: the CronJob, ServiceAccount and ConfigMap are wired, and nothing in the script deletes
grep -q 'cronjob-orphan-runners.yaml' "$repo_root/tekton/kustomization.yaml" && grep -q 'serviceaccount-orphan-runners.yaml' "$repo_root/tekton/kustomization.yaml" \
  && grep -q 'orphan-runners' "$repo_root/agents/kustomization.yaml" && ok "wired into the kustomizations" || bad "kustomization wiring"
! grep -nE 'X ?DELETE|-X DELETE|kubectl .*delete [a-z]+ ' <(grep -v '^ *log "ALERT' "$repo_root/agents/orphan-runners/orphan-runners.sh" | grep -v '^#') >/dev/null \
  && ok "the script deletes nothing" || bad "the script contains a delete"
exit $fail
