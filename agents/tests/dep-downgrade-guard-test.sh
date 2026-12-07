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
# wiring
grep -q 'dep_guard_run' "$w/agent-run.sh" && grep -q 'IMPLEMENT|FIX|CI_FIX' "$w/agent-run.sh" && grep -q '/workspace/dep-pr' "$w/agent-run.sh" && ok "agent-run.sh runs it for implement/fix/ci-fix on dependency PRs" || bad "not wired"
grep -q 'dep-pr' "$repo_root/tekton/pipeline-pr-comment-agent.yaml" && ok "pr-comment-agent marks dependency pull requests" || bad "no marker"
exit "$fail"
