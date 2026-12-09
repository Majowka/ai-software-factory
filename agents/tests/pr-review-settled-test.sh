#!/usr/bin/env bash
# pr-review-settled.sh (agents/configmap-agent-config.yaml): a reviewer whose newest deciding review is APPROVED on the current head.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1:3]
d = next(x for x in yaml.safe_load_all(open(root + "/agents/configmap-agent-config.yaml")) if x and x.get("kind") == "ConfigMap" and "pr-review-settled.sh" in x.get("data", {}))["data"]
open(w + "/s.sh", "w").write(d["pr-review-settled.sh"])
PY
mkdir -p "$w/bin"
printf '#!/usr/bin/env bash\n[ -f "$FIX/fail" ] && exit 1\ncat "$FIX/reviews.json"\n' > "$w/bin/gh"; chmod +x "$w/bin/gh"
export PATH="$w/bin:$PATH" FIX="$w/fix"; mkdir -p "$FIX"
run() { bash "$w/s.sh" o/r 7 "$1" "$2"; }
cat > "$FIX/reviews.json" <<'J'
[{"user":{"login":"k"},"state":"APPROVED","commit_id":"abc","submitted_at":"2026-12-07T22:44:00Z"},
 {"user":{"login":"k"},"state":"COMMENTED","commit_id":"abc","submitted_at":"2026-12-07T22:55:00Z"}]
J
run abc k && ok "approved on head, then a comment: settled" || bad "settled"
run def k && bad "other head" || ok "approved an older commit: not settled"
run abc other && bad "other reviewer" || ok "another reviewer: not settled"
cat > "$FIX/reviews.json" <<'J'
[{"user":{"login":"k"},"state":"APPROVED","commit_id":"abc","submitted_at":"2026-12-07T22:44:00Z"},
 {"user":{"login":"k"},"state":"CHANGES_REQUESTED","commit_id":"abc","submitted_at":"2026-12-07T22:50:00Z"}]
J
run abc k && bad "changes requested later" || ok "changes requested after the approval: not settled"
touch "$FIX/fail"; run abc k && bad "api error" || ok "API error: not settled (run goes on)"
exit $fail
