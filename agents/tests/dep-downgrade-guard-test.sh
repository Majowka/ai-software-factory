#!/usr/bin/env bash
# dep-downgrade-guard.py (mm #7179: a fix lowered the TypeScript 7 bump to ^5 and the build went green). Needs bash, git, python3 with PyYAML.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1] + "/agents/configmap-agent-config.yaml"))["data"]
open(sys.argv[2] + "/guard.py", "w").write(d["dep-downgrade-guard.py"])
open(sys.argv[2] + "/agent-run.sh", "w").write(d["agent-run.sh"])
open(sys.argv[2] + "/agent-policy.sh", "w").write(d["agent-policy.sh"])
open(sys.argv[2] + "/llm-slot.sh", "w").write(d["llm-slot.sh"])
PY
mkdir "$w/r" && cd "$w/r" && git init -q && git config user.email a@b && git config user.name a
mkdir -p frontend e2e backend
echo '{"devDependencies":{"typescript":"^7.0.0","vitest":"^2.1.0"},"dependencies":{"react":"^18.2.0"}}' > frontend/package.json
echo '{"lock":7}' > frontend/package-lock.json
echo '{"devDependencies":{"typescript":"^7.0.0"}}' > e2e/package.json
printf 'fastapi==0.115.0\nrequests>=2.32.0\n' > backend/requirements.txt
git add -A && git commit -qm init && start="$(git rev-parse HEAD)"
# the agent: lowers typescript in frontend, raises vitest (fine), edits the lock
echo '{"devDependencies":{"typescript":"^5.2.2","vitest":"^3.0.0"},"dependencies":{"react":"^18.2.0"}}' > frontend/package.json
echo '{"lock":5}' > frontend/package-lock.json
echo '{"devDependencies":{"typescript":"^7.1.0"}}' > e2e/package.json
printf 'fastapi==0.116.0\nrequests>=2.31.0\n' > backend/requirements.txt
out="$w/out"; python3 "$w/guard.py" "$w/r" "$start" "$out" > "$w/log"
grep -q "typescript ^7.0.0 -> ^5.2.2" "$w/log" && grep -q "requests 2.32.0 -> 2.31.0" "$w/log" && ok "downgrades named: $(tr '\n' ' ' < "$w/log" | cut -c1-160)" || bad "log: $(cat "$w/log")"
grep -q '"typescript":"^7.0.0"' frontend/package.json && grep -q '"lock":7' frontend/package-lock.json && ok "package.json and lock file put back" || bad "frontend not restored"
grep -q "\^7.1.0" e2e/package.json && ok "raises in files without a downgrade are kept" || bad "a raise was lost"
grep -q 'requests>=2.32.0' backend/requirements.txt && ok "requirements with a downgrade put back" || bad "requirements not restored"
[ -s "$out/needs-human" ] && [ -f "$out/no-auto-merge" ] && ok "needs-human and no-auto-merge written" || bad "markers missing"
# no downgrade: silent, nothing changes
git checkout -q . ; echo '{"devDependencies":{"typescript":"^7.1.0"}}' > e2e/package.json; rm -rf "$out"
[ -z "$(python3 "$w/guard.py" "$w/r" "$start" "$out")" ] && [ ! -e "$out/needs-human" ] && ok "a raise only: nothing happens" || bad "false positive"
# one unparsable package.json does not disable the guard for the others
git checkout -q . ; rm -rf "$out"; echo '{ broken' > e2e/package.json; echo '{"devDependencies":{"typescript":"^5.0.0"}}' > frontend/package.json
python3 "$w/guard.py" "$w/r" "$start" "$out" > "$w/log2"
grep -q "typescript ^7.0.0 -> ^5.0.0" "$w/log2" && ok "an invalid package.json is skipped, the downgrade elsewhere is still caught" || bad "invalid json disabled the guard: $(cat "$w/log2")"
# head check (mm #7179, an earlier run lowered the bump): no diff in this run, the PR title says typescript to v7, the head holds ^5.2.2
git checkout -q . ; rm -rf "$out"; echo '{"devDependencies":{"typescript":"^5.2.2"}}' > frontend/package.json; git commit -qam "earlier run lowered ts"; start2="$(git rev-parse HEAD)"
printf 'Update dependency typescript to v7\n' > "$w/title"
python3 "$w/guard.py" "$w/r" "$start2" "$out" "$w/title" > "$w/log3"
grep -q "Not fixable" "$out/needs-human" 2>/dev/null && [ -f "$out/no-auto-merge" ] && grep -q "typescript" "$w/log3" && ok "an earlier downgrade (no diff in this run) is caught from the PR title" || bad "head check missed: $(cat "$w/log3")"
rm -rf "$out"; printf 'Bump typescript from 5.0.0 to 7.0.1\n' > "$w/title"
python3 "$w/guard.py" "$w/r" "$start2" "$out" "$w/title" >/dev/null
[ -s "$out/needs-human" ] && [ -f "$out/dep-hold" ] && ok "'bump x from a to b' title is understood; dep-hold written" || bad "from-to title missed"
rm -rf "$out"; mkdir -p "$out"; printf 'agent note\n' > "$out/needs-human"; printf 'Update dependency typescript to v7\n' > "$w/title"
python3 "$w/guard.py" "$w/r" "$start2" "$out" "$w/title" >/dev/null
[ "$(cat "$out/needs-human")" = "agent note" ] && [ -f "$out/no-auto-merge" ] && [ -f "$out/dep-hold" ] && ok "existing needs-human kept; no-auto-merge and dep-hold written" || bad "existing needs-human kept failed"
grep -q 'dep-hold' "$repo_root/tekton/task-verify-build.yaml" && ok "verify-build keeps the merge hold" || bad "verify-build drops the hold"
rm -rf "$out"; printf 'Update dependency typescript to v5\n' > "$w/title"
[ -z "$(python3 "$w/guard.py" "$w/r" "$start2" "$out" "$w/title")" ] && [ ! -e "$out/needs-human" ] && ok "head matches the target: silent" || bad "head check false positive"
rm -rf "$out"; printf 'Update dependency eslint to v9\n' > "$w/title"
[ -z "$(python3 "$w/guard.py" "$w/r" "$start2" "$out" "$w/title")" ] && ok "package not in the repo: silent" || bad "false positive on another package"
# peerDependencies and open-ended ranges are not "the version the repository builds with": no false positive
git checkout -q . ; rm -rf "$out"; mkdir -p lib; echo '{"peerDependencies":{"typescript":">=4.5"},"devDependencies":{"typescript":">=5.0.0"}}' > lib/package.json
echo '{"devDependencies":{"typescript":"^7.0.0"}}' > frontend/package.json
printf 'Update dependency typescript to v7\n' > "$w/title"
[ -z "$(python3 "$w/guard.py" "$w/r" "$(git rev-parse HEAD)" "$out" "$w/title")" ] && [ ! -e "$out/needs-human" ] && ok "peer and open-ended ranges are ignored by the head check" || bad "false positive on a peer range"
rm -f lib/package.json; git checkout -q .
# a full-version title against a same-major caret range is not a downgrade
git checkout -q . ; rm -rf "$out"; echo '{"devDependencies":{"typescript":"^7.0.0"}}' > frontend/package.json; printf 'Update dependency typescript to v7.0.1\n' > "$w/title"
[ -z "$(python3 "$w/guard.py" "$w/r" "$(git rev-parse HEAD)" "$out" "$w/title")" ] && ok "same major, caret range: silent" || bad "false positive on ^7.0.0 vs 7.0.1"
git checkout -q .
# wiring
grep -q 'dep-downgrade-guard.py /workspace/repo .* /workspace/out /workspace/dep-pr' "$w/agent-run.sh" && ok "the title file is the 4th argument" || bad "title file not passed"
grep -q 'dep_guard_run' "$w/agent-run.sh" && grep -q 'IMPLEMENT|FIX|CI_FIX' "$w/agent-run.sh" && grep -q '/workspace/dep-pr' "$w/agent-run.sh" && ok "agent-run.sh runs it for implement/fix/ci-fix on dependency PRs" || bad "not wired"
grep -q 'dep-pr' "$repo_root/tekton/pipeline-pr-comment-agent.yaml" && ok "pr-comment-agent marks dependency pull requests" || bad "no marker"
# slotted agent-run.sh run: llm_slot_acquire must not wipe out dep_guard_run or prompt_file cleanup on EXIT
s="$w/slotted"
mkdir -p "$s/cfg" "$s/ws/repo/frontend" "$s/ws/out" "$s/sa" "$s/bin" "$s/leases" "$s/tmp"
cp "$w/agent-policy.sh" "$s/cfg/agent-policy.sh"
cp "$w/guard.py" "$s/cfg/dep-downgrade-guard.py"
cat > "$s/cfg/routing.env" <<'ENV'
AGENT_ENGINE_IMPLEMENT=opencode
LLM_SLOTS_OPENCODE=1
LLM_SLOT_RENEW_SECONDS=60
AGENT_STALL_MINUTES=0
AGENT_DEBUG=0
ROUTER=off
ENV
cat "$w/llm-slot.sh" > "$s/cfg/llm-slot.sh"
cat >> "$s/cfg/llm-slot.sh" <<'STUB'
llm_block_until() { echo 0; }
_llm_k() {
  local m="$1" p="$2" b="${3:-}" name
  case "$m" in
    POST)
      name="$(jq -r '.metadata.name' <<<"$b")"
      printf '%s\n' "$b" > "$SLOTTED_LEASES/$name.json"
      printf '%s\n' "$b" > "$_llm_out"
      echo "POST /$name" >> "$SLOTTED_K_LOG"
      echo 201 ;;
    GET)
      if [[ "$p" == \?labelSelector=* ]]; then
        local pat='*.json'
        case "$p" in
          *llm-queue*) pat='llm-q-*.json' ;;
          *llm-slot*) pat='llm-slot-*.json' ;;
        esac
        local files=() f
        shopt -s nullglob
        for f in "$SLOTTED_LEASES"/$pat; do files+=("$f"); done
        shopt -u nullglob
        if [ "${#files[@]}" -gt 0 ]; then jq -cs '{items: .}' "${files[@]}" > "$_llm_out"; else echo '{"items":[]}' > "$_llm_out"; fi
        echo 200
      else
        name="${p#/}"
        if [ -f "$SLOTTED_LEASES/$name.json" ]; then cp "$SLOTTED_LEASES/$name.json" "$_llm_out"; echo 200; else echo 404; fi
      fi ;;
    PUT)
      name="${p#/}"
      printf '%s\n' "$b" > "$SLOTTED_LEASES/$name.json"
      printf '%s\n' "$b" > "$_llm_out"
      echo "PUT /$name holder=$(jq -r '.spec.holderIdentity // "null"' <<<"$b")" >> "$SLOTTED_K_LOG"
      echo 200 ;;
    DELETE)
      name="${p#/}"
      rm -f "$SLOTTED_LEASES/$name.json"
      echo "DELETE /$name" >> "$SLOTTED_K_LOG"
      echo 200 ;;
  esac
}
STUB
python3 - "$w/agent-run.sh" "$s/cfg/agent-run.sh" "$s/cfg" "$s/ws" <<'PY'
import sys
src = open(sys.argv[1]).read()
src = src.replace("/config/", sys.argv[3] + "/").replace("/workspace/", sys.argv[4] + "/")
open(sys.argv[2], "w").write(src)
PY
printf 'tok' > "$s/sa/token"; printf 'test-ns' > "$s/sa/namespace"; : > "$s/sa/ca.crt"
(
  cd "$s/ws/repo"
  git init -q && git config user.email a@b && git config user.name a
  echo '{"devDependencies":{"typescript":"^7.0.0"}}' > frontend/package.json
  git add -A && git commit -qm init && git rev-parse HEAD > "$s/ws/start-sha"
)
touch "$s/ws/dep-pr"
cat > "$s/bin/opencode" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = run ]; then
  cat >/dev/null
  echo '{"devDependencies":{"typescript":"^5.0.0"}}' > "$s/ws/repo/frontend/package.json"
  printf '%0600d\n' 0
fi
exit 0
EOF
chmod +x "$s/bin/opencode"
: > "$s/k.log"
(
  cd "$s/ws/repo"
  PATH="$s/bin:$PATH" TMPDIR="$s/tmp" LLM_SLOT_SA_DIR="$s/sa" SLOTTED_LEASES="$s/leases" SLOTTED_K_LOG="$s/k.log" AGENT_ISOLATED=0 \
    bash "$s/cfg/agent-run.sh" implement 60 "$s/run.log" "slotted-prompt-sentinel" >/dev/null 2>&1
)
grep -q 'POST /llm-slot-opencode-0' "$s/k.log" && grep -q 'PUT /llm-slot-opencode-0 holder=null' "$s/k.log" \
  && [ "$(jq -r '.spec.holderIdentity // ""' "$s/leases/llm-slot-opencode-0.json")" = "" ] \
  && ok "slotted run acquired and released the LLM slot" || bad "slot not acquired/released: $(cat "$s/k.log")"
grep -q '"typescript":"^7.0.0"' "$s/ws/repo/frontend/package.json" && [ -s "$s/ws/out/needs-human" ] && grep -q 'dep-downgrade-guard:' "$s/run.log" \
  && ok "slotted run still executed dep_guard_run on EXIT" || bad "dep_guard_run did not run on EXIT (pkg=$(cat "$s/ws/repo/frontend/package.json"))"
! grep -rq 'slotted-prompt-sentinel' "$s/tmp" && [ -z "$(ls -A "$s/tmp")" ] \
  && ok "slotted run removed prompt_file and temp files on EXIT" || bad "temp files leaked in $s/tmp: $(ls -A "$s/tmp")"
exit "$fail"
