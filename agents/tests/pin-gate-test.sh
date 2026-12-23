#!/usr/bin/env bash
# Test of the pure parts of agents/canary/pin-gate.sh (CronJob factory-pin-gate): which cells run, how results become a status, which pull requests
# count as pin changes, which engines are blocked, and the render of a candidate (pin-render.py).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
export PIN_GATE_LIB=1
source "$repo_root/agents/canary/pin-gate.sh"
bash -n "$repo_root/agents/canary/pin-gate.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# cells: claude last, every step of every engine once
c="$(cell_list "opencode claude agy" "plan review")"
[ "$(wc -l <<<"$c")" = 6 ] || fail "cell count: $c"
[ "$(tail -n 2 <<<"$c" | cut -d" " -f2 | sort -u)" = claude ] || fail "claude cells not last: $c"
# the consumer of cell_list (run_matrix) reads "step engine": a swapped read sent every cell to the probe as step=<engine> (first live run, 2026-12-19)
grep -q 'while read -r step eng; do' "$repo_root/agents/canary/pin-gate.sh" || fail "run_matrix does not read cell_list as: step engine"
[ "$(head -n 1 <<<"$c")" = "plan opencode" ] || fail "cell_list line format is not 'step engine': $(head -n 1 <<<"$c")"
ok "cell list"

# summary and status text
printf '%s\n' '{"step":"plan","engine":"opencode","status":"ok"}' '{"step":"review","engine":"claude","status":"skip","reason":"no Claude OAuth token"}' > "$w/r1"
s="$(summarize "$w/r1")"; [ "$(jq -c '[.ok,.n_ok,.n_skip,.n_fail]' <<<"$s")" = '[true,1,1,0]' ] || fail "ok summary: $s"
[[ "$(status_text "$s")" == "matrix ok: 1 cells ok, 1 skipped"* ]] || fail "text: $(status_text "$s")"
printf '%s\n' '{"step":"plan","engine":"opencode","status":"ok"}' '{"step":"review","engine":"opencode","status":"fail","reason":"agent-run.sh exit 1: invalid OPENCODE_EXPERIMENTAL_LSP_TOOL"}' > "$w/r2"
s="$(summarize "$w/r2")"; [ "$(jq -r .ok <<<"$s")" = false ] || fail "red summary: $s"
[ "$(status_text "$s")" = "matrix FAILED: review/opencode" ] || fail "red text: $(status_text "$s")"
printf '%s\n' '{"step":"plan","engine":"claude","status":"skip","reason":"x"}' > "$w/r3"
s="$(summarize "$w/r3")"; [ "$(jq -r .ok <<<"$s")" = false ] || fail "all skipped must not be green: $s"
[[ "$(status_text "$s")" == "matrix inconclusive"* ]] || fail "inconclusive text"
[ "$(status_text "$s" | wc -c)" -le 141 ] || fail "inconclusive text too long"
# an inconclusive matrix (every cell skipped) must never become a blocking error status
grep -q 'n_fail.* = 0 \]; then set_status "\$sha" success' "$repo_root/agents/canary/pin-gate.sh" || fail "inconclusive matrix must be a success status"
ok "summary: a failed cell is red, an all-skipped matrix is not green"

# pin_changed
cat > "$w/f1.json" <<'J'
[{"filename":"apps/ai-factory/manifests/kustomization.yaml","patch":"@@ -1 +1 @@\n-  - https://github.com/Majowka/ai-software-factory//agents?ref=1111111111111111111111111111111111111111\n+  - https://github.com/Majowka/ai-software-factory//agents?ref=2222222222222222222222222222222222222222"}]
J
pin_changed "$w/f1.json" || fail "ref change not seen"
cat > "$w/f2.json" <<'J'
[{"filename":"apps/ai-factory/manifests/kustomization.yaml","patch":"@@ -1 +1 @@\n-  suspend: true\n+  suspend: false"},{"filename":"README.md","patch":"+newTag: x"}]
J
! pin_changed "$w/f2.json" || fail "a patch without a pin line counted"
cat > "$w/f3.json" <<'J'
[{"filename":"apps/ai-factory/manifests/kustomization.yaml","patch":"@@ -1 +1 @@\n-    newTag: aaa\n+    newTag: bbb"}]
J
pin_changed "$w/f3.json" || fail "newTag change not seen"
ok "pin_changed"

# blocked engines
fut="$(date -u -d '+1 hour' +%FT%TZ)"; past="$(date -u -d '-1 hour' +%FT%TZ)"
cat > "$w/leases.json" <<J
{"items":[{"metadata":{"name":"llm-block-opencode","annotations":{"ai-factory/until":"$fut"}}},
          {"metadata":{"name":"llm-block-claude","annotations":{"ai-factory/until":"$past"}}},
          {"metadata":{"name":"llm-block-agy-gemini","annotations":{"ai-factory/until":"$fut"}}},
          {"metadata":{"name":"task-1","annotations":{}}}]}
J
[ "$(blocked_until_epoch "$w/leases.json" opencode)" -gt "$(date +%s)" ] || fail "opencode should be blocked"
[ "$(blocked_until_epoch "$w/leases.json" claude)" -lt "$(date +%s)" ] || fail "claude block is over"
[ "$(blocked_until_epoch "$w/leases.json" claude-api)" = 0 ] || fail "claude-api has no lease"
[ "$(blocked_until_epoch "$w/leases.json" agy)" -gt "$(date +%s)" ] || fail "an agy pool block counts for agy"
ok "blocked_until_epoch"

# job manifest: candidate image, no ServiceAccount token, candidate config, review image
j="$(job_json abc1234 review opencode ghcr.io/x/reviewer@sha256:1 '["pin-gate-abc1234-agent-config-h1","pin-gate-abc1234-agent-config-ops-h2"]')"
[ "$(jq -r .spec.template.spec.automountServiceAccountToken <<<"$j")" = false ] || fail "token must not be mounted"
[ "$(jq -r '.spec.template.spec.containers[0].image' <<<"$j")" = ghcr.io/x/reviewer@sha256:1 ] || fail "image"
[ "$(jq -r '.spec.template.spec.volumes[1].projected.sources | length' <<<"$j")" = 2 ] || fail "config sources"
[ "$(jq -r '.metadata.name' <<<"$j")" = pg-abc1234-review-opencode ] || fail "name $(jq -r .metadata.name <<<"$j")"
[ "$(jq -r .spec.ttlSecondsAfterFinished <<<"$j")" = 7200 ] || fail "probe Jobs live 2 h after finishing"
ok "job manifest"

# render of a candidate
cat > "$w/render.yaml" <<'Y'
apiVersion: v1
kind: ConfigMap
metadata: {name: agent-config-h1}
data: {agent-run.sh: "echo"}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: agent-config-ops-h2}
data: {a: b}
---
apiVersion: tekton.dev/v1
kind: Pipeline
metadata: {name: pr-review-agent}
spec:
  tasks:
    - name: review
      taskSpec:
        volumes:
          - name: config
            projected:
              sources:
                - configMap: {name: agent-config-h1}
                - configMap: {name: agent-config-ops-h2}
        steps:
          - name: review
            image: ghcr.io/majowka/factory-agent@sha256:aaa
            script: "x"
---
apiVersion: tekton.dev/v1
kind: Pipeline
metadata: {name: issue-agent}
spec:
  tasks:
    - name: t
      taskSpec:
        steps:
          - {name: s, image: "ghcr.io/majowka/factory-agent:fd1420e"}
Y
b="$(python3 "$repo_root/agents/canary/pin-render.py" "$w/render.yaml" abc1234)"
[ "$(jq -c '[.sources, .agent_image, .review_image]' <<<"$b")" = '[["pin-gate-abc1234-agent-config-h1","pin-gate-abc1234-agent-config-ops-h2"],"ghcr.io/majowka/factory-agent:fd1420e","ghcr.io/majowka/factory-agent@sha256:aaa"]' ] || fail "bundle: $b"
[ "$(jq -r '.configmaps[0].metadata.labels["ai-factory/pin-gate"]' <<<"$b")" = abc1234 ] || fail "label"
sed '/name: agent-config-ops-h2}/,/^---/d' "$w/render.yaml" > "$w/render-bad.yaml"
! python3 "$repo_root/agents/canary/pin-render.py" "$w/render-bad.yaml" abc1234 >/dev/null 2>&1 || fail "a render without a ConfigMap of the config volume must be red"
ok "pin-render"
# the live config sources filter of engine_return must give an ARRAY of names (an earlier `| first` gave a string and every Job failed to build)
f="$(grep -o "jq -c '\[\.\. | objects | select(.name == \"config\"[^']*'" "$repo_root/agents/canary/pin-gate.sh" | head -n1 | sed "s/^jq -c '//; s/'$//")"
[ -n "$f" ] || fail "cannot find the live sources filter in pin-gate.sh"
cat > "$w/pl.json" <<'J'
{"spec":{"tasks":[{"taskSpec":{"volumes":[{"name":"config","projected":{"sources":[{"configMap":{"name":"agent-config"}},{"configMap":{"name":"agent-config-ops"}}]}}]}}]}}
J
[ "$(jq -c "$f" "$w/pl.json")" = '["agent-config","agent-config-ops"]' ] || fail "live sources filter: $(jq -c "$f" "$w/pl.json")"
ok "live config sources are an array"
# run_cell: a SUCCEEDED Job whose pod vanished is a skip (not tested); a failed/timed-out Job without a pod, an unreadable pod list, a visible pod without a result stay red
(
  w2="$(mktemp -d)"; work="$w2"; CELL_WAIT_S=20
  sleep() { :; }
  PODS_JSON='{"items":[]}'; JOB_JSON='{"status":{"succeeded":1}}'; PODS_RC=0
  k() {
    case "$1" in
      delete|create) return 0 ;;
      get) case "$2" in job) echo "$JOB_JSON" ;; pods) [ "$PODS_RC" = 0 ] || return 1; echo "$PODS_JSON" ;; esac ;;
      logs) return 1 ;;
    esac
  }
  st() { run_cell abc1234 ci-fix opencode-free img '["cm"]' | jq -r .status; }
  [ "$(st)" = skip ] || fail "succeeded Job with a vanished pod must be a skip"
  JOB_JSON='{"status":{"failed":1}}'
  [ "$(st)" = fail ] || fail "failed/timed-out Job without a pod must stay red"
  JOB_JSON='{"status":{"succeeded":1}}'; PODS_RC=1
  [ "$(st)" = fail ] || fail "unreadable pod list must stay red"
  PODS_RC=0; PODS_JSON='{"items":[{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff"}}}]}}]}'
  [ "$(st)" = fail ] || fail "visible pod without a result must be a fail"
  rm -rf "$w2"
)
ok "run_cell: only a vanished pod of a succeeded Job is a skip"
# gate errors (Job not creatable, Leases unreadable) are no verdict: status "infra", never a red matrix; a real red cell next to them still wins
printf '%s\n' '{"step":"plan","engine":"opencode","status":"infra","reason":"cannot create the Job: failed to download openapi"}' '{"step":"plan","engine":"claude","status":"skip","reason":"engine blocked"}' > "$w/r4"
s="$(summarize "$w/r4")"
[ "$(jq -c '[.ok,.n_fail,.n_infra]' <<<"$s")" = '[false,0,1]' ] || fail "infra summary: $s"
[[ "$(status_text "$s")" == "gate error:"* ]] || fail "infra text: $(status_text "$s")"
printf '%s\n' '{"step":"plan","engine":"opencode","status":"infra","reason":"x"}' '{"step":"review","engine":"opencode","status":"fail","reason":"real"}' > "$w/r5"
s="$(summarize "$w/r5")"; [ "$(status_text "$s")" = "matrix FAILED: review/opencode" ] || fail "real failure must stay red next to infra cells: $(status_text "$s")"
(
  w3="$(mktemp -d)"; work="$w3"
  k() { case "$1" in create) echo "error validating data: failed to download openapi" >&2; return 1 ;; *) return 0 ;; esac; }
  [ "$(run_cell abc1234 plan opencode img '["cm"]' | jq -r .status)" = infra ] || fail "a Job that cannot be created must be infra, not fail"
  rm -rf "$w3"
)
grep -q 'cannot read the Leases' "$repo_root/agents/canary/pin-gate.sh" || fail "an unreadable Lease list must not mean 'nothing blocked'"
! grep -q "echo '{\"items\":\[\]}' > \"\$lease\"" "$repo_root/agents/canary/pin-gate.sh" || fail "empty Lease list substitute is back"
ok "infra errors are gate errors, real failures stay red"
# kubectl in a pod: a --request-timeout flag makes it ignore the in-cluster ServiceAccount config (it dials localhost:8080); the time limit is the external `timeout`
! grep -rnE '^[^#]*kubectl[^|;&]*--(request-timeout|server)[ =]' "$repo_root/agents/canary" "$repo_root/tekton" >/dev/null || fail "kubectl with --request-timeout/--server in a pod script: it falls back to localhost:8080 instead of the ServiceAccount"
grep -qE '^k\(\) \{ timeout [0-9]+ kubectl -n "\$NS" "\$@"; \}' "$repo_root/agents/canary/pin-gate.sh" || fail "k() must be: timeout N kubectl -n \"\$NS\" \"\$@\""
ok "kubectl keeps the in-cluster configuration"
echo "all pin-gate tests passed"
