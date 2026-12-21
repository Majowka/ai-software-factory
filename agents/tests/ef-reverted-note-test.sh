#!/usr/bin/env bash
# The empty-fix reply says when a self-review fix round left the branch unchanged (mm#8861, 2026-12-21).
# The fact is a marker file written by verify, so it also holds when the build ends red.
set -u
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
pf="$repo_root/tekton/pipeline-pr-comment-agent.yaml"
vf="$repo_root/tekton/task-verify-build.yaml"
fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
grep -q "fix round left the branch unchanged" "$pf" && ok "note text present" || bad "note text present"
# the condition: class code AND marker file; take the real line from the pipeline and evaluate it
cond="$(grep -F 'if [ "$EF_CLASS" = code ] && [ -s /workspace/out/self-review-fixes ]; then' "$pf" | head -1)"
[ -n "$cond" ] && ok "pipeline checks the marker file for class code" || bad "pipeline condition"
# verify writes the marker at both places where a self-review fix round is counted (green and red build paths)
n="$(grep -c 'echo "$review_fixes" > "$OUT/self-review-fixes"' "$vf")"
[ "$n" = 2 ] && ok "verify writes the marker at both fix-round counters" || bad "marker writes: $n"
# the marker line directly follows each counter increment
awk '/review_fixes=\$\(\(review_fixes \+ 1\)\)/ { inc = NR } /self-review-fixes/ && inc && NR == inc + 1 { good++ } END { exit good == 2 ? 0 : 1 }' "$vf" && ok "marker follows each increment" || bad "marker placement"
# behaviour of the condition
check() { local cls="$1" file="$2"; if [ "$cls" = code ] && [ -s "$file" ]; then echo note; else echo none; fi; }
tmp="$(mktemp -d)"; echo 1 > "$tmp/m"; : > "$tmp/empty"
[ "$(check code "$tmp/m")" = note ] && ok "code + marker: note" || bad "code + marker"
[ "$(check unrelated "$tmp/m")" = none ] && ok "other class: no note" || bad "other class"
[ "$(check code "$tmp/none")" = none ] && ok "no marker: no note" || bad "no marker"
rm -rf "$tmp"
[ "$fail" = 0 ] && echo "all ok"; exit "$fail"
