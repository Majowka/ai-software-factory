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
run() { printf '{"metadata":{"name":"%s","annotations":{"ai-factory/reconciled":"1"}},"status":{"completionTime":"%s","conditions":[{"status":"%s"}]}}' "$1" "$(iso "$2")" "$3"; }
{ echo '{"items":['; run stuck-run $((now - 9000)) False; echo ,; run fresh-run $((now - 300)) False; echo ,; run clean-run $((now - 1800)) False; echo ']}'; } > "$w/runs.json"
echo '{"items":[{"metadata":{"labels":{"tekton.dev/pipelineRun":"stuck-run"}}},{"metadata":{"labels":{"tekton.dev/pipelineRun":"fresh-run"}}}]}' > "$w/pods.json"
cat > "$w/pre.sh" <<P
api() { case "\$2" in
  *pipelineruns*) cp "$w/runs.json" "\$3"; echo 200 ;;
  *fieldSelector=status.phase*) cp "$w/pods.json" "\$3"; echo 200 ;;
  *) echo '{"items":[]}' > "\$3"; echo 200 ;; esac; }
sleep() { :; }
P
export NAMESPACE=t KEEP_LAST=10 RUN_KEEP_HOURS=3 DRY_RUN=true RUN_STUCK_POD_MINUTES=20 HOME="$w"
out="$(cat "$w/pre.sh" "$w/script.sh" | bash 2>&1)"
echo "$out" | sed 's/^/  | /'
check "stuck run is deleted (even within KEEP_LAST)" "grep -q 'would delete PipelineRun stuck-run' <<<\"\$out\""
check "fresh finished run with a Running pod stays" "! grep -q 'fresh-run$' <<<\"\$(grep 'would delete' <<<\"\$out\")\""
check "run without a Running pod stays (KEEP_LAST)" "! grep -q 'clean-run' <<<\"\$(grep 'would delete' <<<\"\$out\")\""
# Run log on but the run is not in it (no S3 key here): a stuck run waits for the normal keep time + LOG_GRACE_HOURS, not 2 h after completion
out2="$(cat "$w/pre.sh" "$w/script.sh" | RUN_LOG_URL=https://example.invalid/bucket LOG_GRACE_HOURS=2 bash 2>&1)"
check "stuck run not in the run log is kept (grace from the normal keep time)" "! grep -q 'would delete PipelineRun stuck-run' <<<\"\$out2\""
[ "$fails" -eq 0 ] || { echo "$out2"; exit 1; }
