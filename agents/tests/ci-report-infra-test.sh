#!/usr/bin/env bash
# ci_report_infra (empty-fix.sh in agents/configmap-agent-config.yaml): a CI report where every failed check is infrastructure.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
cp "$repo_root/agents/agent-config/empty-fix.sh" "$w/ef.sh"
source "$w/ef.sh"
r() { printf '%b' "$1" > "$w/r.md"; ci_report_infra "$w/r.md"; }
r 'Failed checks of commit abc:\n\n### tests: startup_failure (github-actions)\nhttps://x\n' && ok "startup_failure only" || bad "startup_failure"
r 'Failed checks:\n\n### build: failure (github-actions)\nLast lines:\nError: pull access denied for foo\n' && ok "registry pull error" || bad "pull error"
r 'Failed checks:\n\n### build: failure (github-actions)\nLast lines:\nError: pull access denied\n\n### unit: failure (github-actions)\nFAIL TestFoo expected 1 got 2\n' && bad "one code failure" || ok "a code failure in one check: not infra"
r 'Failed checks:\n\n### b: failure (github-actions)\nERROR: Pull Access Denied\n' && ok "infra line in another case" || bad "case"
r 'Failed checks:\n\n### a: failure (x)\n> [!NOTE]\n> Known problem of the repository CI, most likely\n' && ok "known problem note" || bad "known"
r 'Failed checks:\n\n### a: startup_failure (github-actions)\n\n### Commit statuses\n- **ci**: failure\n' && bad "status section" || ok "commit status section: not infra"
r 'Failed checks:\n\n### build: timed_out (github-actions)\nLast lines:\nThe job running on runner X has exceeded the maximum execution time of 360 minutes.\n' && ok "job timeout" || bad "timeout"
r 'Failed checks:\n\n### Maintainer Review & Assignee Gate: failure (github-actions)\nissue has no assignee\n' && bad "gate is not infra (no re-run)" || ok "assignee gate alone is not infra"
g() { printf '%b' "$1" > "$w/r.md"; ci_report_gate "$w/r.md"; }
g 'Failed checks:\n\n### Maintainer Review & Assignee Gate: failure (github-actions)\nno assignee\n' && ok "gate only" || bad "gate only"
g 'Failed checks:\n\n### Maintainer Review & Assignee Gate: failure (github-actions)\n\n### unit: failure (github-actions)\nFAIL\n' && bad "gate and unit" || ok "gate plus a code failure: not gate-only"
r 'Failed checks:\n\n### Frontend: failure (github-actions)\nLast lines:\nerror: RPC failed; curl 18 transfer closed\nfatal: early EOF\n' && ok "git fetch RPC failure" || bad "rpc"
r 'Failed checks:\n\n### build: failure (github-actions)\ngzip: stdin: unexpected end of file\n' && ok "truncated archive" || bad "eof"
r 'Failed checks:\n\n### lint: failure (github-actions)\nscript.sh: line 9: syntax error: unexpected end of file\n' && bad "bash syntax error" || ok "bash syntax error stays code"
r 'Failed checks:\n\n### OpenWRT: failure (github-actions)\n> [!NOTE]\n> Known problem of the repository CI, most likely\n\n### Bridge Platform Gate: failure (github-actions)\nneeds OpenWRT\n' && ok "aggregate gate ignored next to a known flaky job" || bad "gate skip"
r 'Failed checks:\n\n### Bridge Platform Gate: failure (github-actions)\nneeds OpenWRT\n' && bad "gate alone" || ok "aggregate gate alone is not infra"
printf '' > "$w/r.md"; ci_report_infra "$w/r.md" && bad "empty" || ok "empty report: not infra"
exit $fail
