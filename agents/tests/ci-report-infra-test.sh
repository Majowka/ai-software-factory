#!/usr/bin/env bash
# ci_report_infra (empty-fix.sh in agents/configmap-agent-config.yaml): a CI report where every failed check is infrastructure.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1:3]
d = next(x for x in yaml.safe_load_all(open(root + "/agents/configmap-agent-config.yaml")) if x and x.get("kind") == "ConfigMap" and "empty-fix.sh" in x.get("data", {}))["data"]
open(w + "/ef.sh", "w").write(d["empty-fix.sh"])
PY
source "$w/ef.sh"
r() { printf '%b' "$1" > "$w/r.md"; ci_report_infra "$w/r.md"; }
r 'Failed checks of commit abc:\n\n### tests: startup_failure (github-actions)\nhttps://x\n' && ok "startup_failure only" || bad "startup_failure"
r 'Failed checks:\n\n### build: failure (github-actions)\nLast lines:\nError: pull access denied for foo\n' && ok "registry pull error" || bad "pull error"
r 'Failed checks:\n\n### build: failure (github-actions)\nLast lines:\nError: pull access denied\n\n### unit: failure (github-actions)\nFAIL TestFoo expected 1 got 2\n' && bad "one code failure" || ok "a code failure in one check: not infra"
r 'Failed checks:\n\n### b: failure (github-actions)\nERROR: Pull Access Denied\n' && ok "infra line in another case" || bad "case"
r 'Failed checks:\n\n### a: failure (x)\n> [!NOTE]\n> Known problem of the repository CI, most likely\n' && ok "known problem note" || bad "known"
r 'Failed checks:\n\n### a: startup_failure (github-actions)\n\n### Commit statuses\n- **ci**: failure\n' && bad "status section" || ok "commit status section: not infra"
printf '' > "$w/r.md"; ci_report_infra "$w/r.md" && bad "empty" || ok "empty report: not infra"
exit $fail
