#!/usr/bin/env bash
# run-pruner deletes a finished run whose pod is still Running (Tekton 1.6 CreateContainerConfigError: TaskRun Failed, pod never stopped,
# mm 8729: 69 min) once it is past RUN_STUCK_POD_MINUTES, even among the KEEP_LAST newest; a fresh finished run and a clean one stay.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
python3 - "$repo_root/tekton/cronjob-run-pruner.yaml" "$w/script.sh" <<'P'
import sys, yaml
d = list(yaml.safe_load_all(open(sys.argv[1])))[0]
c = d["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
open(sys.argv[2], "w").write(c["args"][0])
P
sed -i 's/^                api() {/api_real() {/; s/^api() {/api_real() {/' "$w/script.sh"
: > "$w/run-log-stub.sh"; sed -i "s#source /config/run-log.sh#source $w/run-log-stub.sh#" "$w/script.sh"
now=$(date +%s)
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# run <name> <age s> <ok> <annotations json>
run() { printf '{"metadata":{"name":"%s","annotations":%s},"status":{"completionTime":"%s","conditions":[{"status":"%s"}]}}' "$1" "$4" "$(iso $((now - $2)))" "$3"; }
rec='{"ai-factory/reconciled":"1"}'; logged='{"ai-factory/reconciled":"1","ai-factory/run-log":"k"}'; unrec='{"ai-factory/run-log":"k"}'
{ echo '{"items":['
  run stuck-run 9000 False "$rec"; echo ,; run pend-run 9000 False "$rec"; echo ,; run fresh-run 300 False "$rec"; echo ,
  run resume-window-run 2400 False "$rec"; echo ,; run clean-run 1800 False "$rec"; echo ,
  run logged-run 9000 False "$logged"; echo ,; run unrec-run 9000 False "$unrec"; echo ']}'; } > "$w/runs.json"
pod() { printf '{"metadata":{"labels":{"tekton.dev/pipelineRun":"%s"}},"status":{"phase":"%s"}}' "$1" "$2"; }
{ echo '{"items":['; pod stuck-run Running; echo ,; pod pend-run Pending; echo ,; pod fresh-run Running; echo ,; pod resume-window-run Running; echo ,
  pod logged-run Running; echo ,; pod unrec-run Running; echo ,; pod clean-run Succeeded; echo ']}'; } > "$w/pods.json"
cat > "$w/pre.sh" <<P
api() { case "\$2" in
  *pipelineruns*) cp "$w/runs.json" "\$3"; echo 200 ;;
  *pods?labelSelector=tekton.dev%2FpipelineRun) cp "$w/pods.json" "\$3"; echo 200 ;;
  *) echo '{"items":[]}' > "\$3"; echo 200 ;; esac; }
sleep() { :; }
P
export NAMESPACE=t KEEP_LAST=10 RUN_KEEP_HOURS=3 DRY_RUN=true RUN_STUCK_POD_MINUTES=60 HOME="$w"
out="$(cat "$w/pre.sh" "$w/script.sh" | bash 2>&1)"
echo "$out" | sed 's/^/  | /'
del() { grep 'would delete' <<<"$1"; }
check "stuck run (Running pod) is deleted, even within KEEP_LAST" "del \"\$out\" | grep -q 'stuck-run\$'"
check "stuck run with a Pending pod is deleted" "del \"\$out\" | grep -q 'pend-run'"
check "fresh finished run with a Running pod stays" "! del \"\$out\" | grep -q 'fresh-run'"
check "failed run inside the resume window (40 min) stays" "! del \"\$out\" | grep -q 'resume-window-run'"
check "run without a Running pod stays (KEEP_LAST)" "! del \"\$out\" | grep -q 'clean-run'"
# Run log on (no S3 key here, so nothing gets logged): a stuck run in the log and reconciled is deleted, one not in it or not reconciled waits
# for the normal keep time + LOG_GRACE_HOURS, not 2 h after completion
out2="$(cat "$w/pre.sh" "$w/script.sh" | RUN_LOG_URL=https://example.invalid/bucket LOG_GRACE_HOURS=2 bash 2>&1)"
check "log on: stuck run in the log and reconciled is deleted" "del \"\$out2\" | grep -q 'logged-run'"
check "log on: stuck run not in the run log is kept" "! del \"\$out2\" | grep -q 'stuck-run'"
check "log on: stuck run in the log but not reconciled is kept" "! del \"\$out2\" | grep -q 'unrec-run'"
[ "$fails" -eq 0 ] || { echo "$out"; echo "$out2"; exit 1; }
