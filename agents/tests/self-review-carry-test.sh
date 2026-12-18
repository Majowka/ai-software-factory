#!/usr/bin/env bash
# self-review-carry.sh: open self-review remarks go to the independent review; and the wiring (needs-human, both review pipelines).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
s="$repo_root/agents/agent-config/self-review-carry.sh"
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }
body_fix=$'### Verification\n\nbuild ok\n\n<details><summary>Self-review</summary>\n\nVERDICT: fix\n\n1. [blocker] a.py:3: breaks X. Fix: y\n2. [major] b.py:9: Z\n\nNotes:\n- minor thing\n</details>\n\nrest'
out="$(printf '%s' "$body_fix" | bash "$s")"
grep -q '\[blocker\] a.py:3' <<<"$out" && grep -q '\[major\] b.py:9' <<<"$out" && ! grep -q 'minor thing' <<<"$out" && ok "blocker and major carried, Notes dropped" || bad "carry: $out"
out="$(printf '%s' $'<details><summary>Self-review</summary>\n\nVERDICT: ok\n\n</details>' | bash "$s")"
[ -z "$out" ] && ok "verdict ok: nothing" || bad "ok verdict gave: $out"
out="$(printf '%s' $'<details><summary>Self-review</summary>\n\nVERDICT: fix\n\nNotes:\n1. [blocker] fake\n</details>' | bash "$s")"
[ -z "$out" ] && ok "remark under Notes: nothing" || bad "notes gave: $out"
out="$(printf '%s' $'<details><summary>Self-review</summary>\n\n**fix**\nVERDICT: fix\n\n1. [blocker] c.py:1: boom\n</details>' | bash "$s")"
grep -q 'c.py:1' <<<"$out" && ok "verdict on the third line still carried" || bad "third-line verdict: $out"
out="$(printf 'no block at all' | bash "$s")"; [ -z "$out" ] && ok "no block: nothing" || bad "no block gave: $out"
for f in tekton/pipeline-pr-review-agent.yaml tekton/components/stateless-review/pipeline.yaml; do
  grep -q 'self-review-carry.sh' "$repo_root/$f" && ok "$f carries open self-review remarks" || bad "$f wiring"
done
grep -q 'self-review: otwarty bloker' "$repo_root/tekton/task-verify-build.yaml" && ok "verify-build: open blocker sets needs-human" || bad "needs-human"
grep -q 'self-review-carry.sh' "$repo_root/agents/agent-config/kustomization.yaml" && ok "in kustomization" || bad "kustomization"
exit $fail
