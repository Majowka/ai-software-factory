#!/usr/bin/env bash
# review-diff-parts.py (the diff in parts with receipts, prepare of pr-review-agent) and review_diff_missing / review_diff_note
# (review-complete.sh): no part is lost, generated files are skipped and listed, the receipts are exactly the ones in the files, a review counts
# a part as read only with its exact receipt. Needs bash, python3, jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
split="$repo_root/agents/agent-config/review-diff-parts.py"
python3 - "$w/pr.diff" <<'PY'
import sys
L = []
for f in range(3):
    L += [f"diff --git a/f{f}.py b/f{f}.py", f"--- a/f{f}.py", f"+++ b/f{f}.py"]
    for h in range(4):
        L.append(f"@@ -{h*200},100 +{h*200},100 @@")
        L += [f"+f{f}h{h}l{i}" for i in range(150)]
L += ["diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml", "--- a/pnpm-lock.yaml", "+++ b/pnpm-lock.yaml", "@@ -1 +1 @@", "+locked"]
L += ["diff --git a/small.txt b/small.txt", "--- a/small.txt", "+++ b/small.txt", "@@ -1 +1 @@", "+small"]
L += ['diff --git a/"q uote.py" b/"q uote.py"', "--- a/x", "+++ b/x", "@@ -1 +1 @@", "+quoted"]
open(sys.argv[1], "w").write("\n".join(L) + "\n")
PY
rc="$(python3 -I "$split" "$w/pr.diff" "$w/parts")"
n="$(wc -w <<<"$rc")"
check "the diff is split into several parts, each at most 500 lines and 40 KB" '[ "$n" -ge 4 ] && for f in "$w"/parts/part-*.diff; do [ "$(wc -l < "$f")" -le 506 ] && [ "$(wc -c < "$f")" -le 40000 ] || exit 1; done'
check "every part ends with exactly its receipt and the receipts are the printed ones" 'for r in $rc; do [ "$(tail -n 1 "$w/parts/part-${r%%:*}.diff")" = "RECEIPT $r" ] || exit 1; done'
check "receipts are 6 hex characters and differ between runs" 'rc2="$(python3 -I "$split" "$w/pr.diff" "$w/parts2")"; [ "$rc" != "$rc2" ] && grep -Eq "^001:[0-9a-f]{6}( |\$)" <<<"$rc"'
check "no added line is lost: every + line of the diff is in some part (lock file excepted)" '[ "$(cat "$w"/parts/part-*.diff | grep -c "^+f[0-9]h")" = 1800 ] && cat "$w"/parts/part-*.diff | grep -q "^+small" && cat "$w"/parts/part-*.diff | grep -q "^+quoted"'
check "the lock file is not in any part and is listed as skipped" '! cat "$w"/parts/part-*.diff | grep -q "locked" && grep -q "^pnpm-lock.yaml" "$w/parts/SKIPPED.txt"'
check "the index lists every part and carries no receipt" '[ "$(grep -c "part-0" "$w/parts/index.md")" = "$n" ] && ! grep -q "RECEIPT [0-9]" "$w/parts/index.md" && ! grep -Eq "[0-9]{3}:[0-9a-f]{6}" "$w/parts/index.md"'
check "parts.json names the files of each part" 'jq -e "length == $n and (.[0].files | length) >= 1" "$w/parts/parts.json" >/dev/null'
: > "$w/empty.diff"
check "an empty diff gives no part and no receipt" '[ -z "$(python3 -I "$split" "$w/empty.diff" "$w/e")" ]'
# a single hunk of 1200 lines is cut by lines, nothing is lost
python3 - "$w/big.diff" <<'PY'
import sys
L = ["diff --git a/big.py b/big.py", "--- a/big.py", "+++ b/big.py", "@@ -1,1200 +1,1200 @@"] + [f"+row{i}" for i in range(1200)]
open(sys.argv[1], "w").write("\n".join(L) + "\n")
PY
python3 -I "$split" "$w/big.diff" "$w/b" >/dev/null
check "one huge hunk is cut by lines and every line is kept" '[ "$(cat "$w"/b/part-*.diff | grep -c "^+row")" = 1200 ] && [ "$(ls "$w"/b/part-*.diff | wc -l)" -ge 3 ]'

. "$repo_root/agents/agent-config/review-complete.sh"
echo "{\"verdict\":\"approve\",\"read_parts\":[$(for r in $rc; do printf '"RECEIPT %s",' "$r"; done | sed 's/,$//')],\"findings\":[]}" > "$w/full.json"
check "every receipt present: nothing missing" '[ -z "$(review_diff_missing "$w/full.json" "$rc")" ]'
first="${rc%% *}"; rest="${rc#* }"
echo "{\"read_parts\":[\"RECEIPT $first\"]}" > "$w/part.json"
check "one receipt: the others are missing" '[ "$(review_diff_missing "$w/part.json" "$rc")" = "$(for r in $rest; do printf "%s " "${r%%:*}"; done | sed "s/ \$//")" ]'
echo "{\"read_parts\":[\"RECEIPT ${first%%:*}:ffffff\"]}" > "$w/wrong.json"
check "a wrong receipt does not count" 'review_diff_missing "$w/wrong.json" "$first" | grep -q "^${first%%:*}$"'
echo '{"verdict":"approve","findings":[]}' > "$w/none.json"
check "no read_parts: every part is missing" '[ "$(review_diff_missing "$w/none.json" "$rc" | wc -w)" = "$n" ]'
echo '{bad' > "$w/bad.json"
check "an invalid review.json: every part is missing" '[ "$(review_diff_missing "$w/bad.json" "$rc" | wc -w)" = "$n" ]'
check "receipts of a part copied in other forms (bare, with spaces) still match" 'echo "{\"read_parts\":[\"  $first \"]}" > "$w/bare.json"; [ "$(review_diff_missing "$w/bare.json" "$first")" = "" ]'
check "no receipts (no parts): nothing to check" '[ -z "$(review_diff_missing "$w/none.json" "")" ]'
note="$(review_diff_note 001 "$w/parts/parts.json" "$w/parts/SKIPPED.txt")"
check "the Not reviewed note names the files of the missing part and the skipped files" 'grep -q "part 001: f0.py" <<<"$note" && grep -q "pnpm-lock.yaml" <<<"$note"'

# pipeline wiring: result, parameter, env, completion pass, prompt
y="$repo_root/tekton/pipeline-pr-review-agent.yaml"
check "prepare splits the diff and sets the result diff-receipts" 'grep -q "review-diff-parts.py /workspace/pr.diff" "$y" && grep -q "name: diff-receipts" "$y"'
check "review and publish get the receipts as a parameter" '[ "$(grep -c "tasks.prepare.results.diff-receipts" "$y")" = 2 ] && [ "$(grep -c "name: DIFF_RECEIPTS" "$y")" = 2 ]'
check "the review step has the completion pass" 'grep -q "# --- diff coverage (start) ---" "$y" && grep -q "review_diff_missing /workspace/out/review.json" "$y"'
check "the receipts are never written to a file of the workspace" '! grep -n "diff-receipts.json\|> /workspace/.*RECEIPT" "$y"'
check "the skill asks for read_parts and every part" 'grep -q "read_parts" "$repo_root/agents/skills/code-review/SKILL.md" && grep -q "every part" "$repo_root/agents/skills/code-review/SKILL.md"'
check "the script is in the ConfigMap of the review scripts" 'grep -q "review-diff-parts.py" "$repo_root/agents/agent-config/kustomization.yaml"'

# the completion pass of the review step, run with a stub agent-run.sh: it reads the missing part on the second call
awk '/# --- diff coverage \(start\) ---/ { on = 1; next } /# --- diff coverage \(end\) ---/ { on = 0 } on { sub(/^              /, ""); print }' "$y" > "$w/cov.sh"
mkdir -p "$w/cfg" "$w/out"
cat > "$w/cfg/agent-run.sh" <<'AR'
#!/usr/bin/env bash
cat > "$W/prompt.$(ls "$W"/prompt.* 2>/dev/null | wc -l)"
echo call >> "$W/calls"
[ "${COMPLETE:-1}" = 1 ] && echo "{\"verdict\":\"comment\",\"read_parts\":[\"RECEIPT 001:aaaaaa\",\"RECEIPT 002:bbbbbb\"],\"findings\":[]}" > "$W/out/review.json"
[ "${COMPLETE:-1}" = break ] && { echo '{bad' > "$W/out/review.json"; : > "$W/out/review.md"; }
exit 0
AR
sed -i "s#/workspace/out#$w/out#g; s#/workspace/review.log#$w/review.log#g; s#/config/agent-run.sh#$w/cfg/agent-run.sh#g; s#/tmp/review\\.#$w/review.#g" "$w/cov.sh"
run_cov() { rm -f "$w"/calls "$w"/prompt.*; echo '# review' > "$w/out/review.md"; echo '{"verdict":"approve","read_parts":["RECEIPT 001:aaaaaa"],"findings":[]}' > "$w/out/review.json"
  ( . "$repo_root/agents/agent-config/review-complete.sh"; ENG=claude; export W="$w" COMPLETE="$1"; DIFF_RECEIPTS_KEPT="001:aaaaaa 002:bbbbbb"; . "$w/cov.sh" ) > "$w/cov.log" 2>&1; }
run_cov 1
check "a missing part: one completion pass, then nothing is missing" '[ "$(wc -l < "$w/calls")" = 1 ] && grep -q "has not read: nothing" "$w/cov.log" && grep -q "part(s) 002" "$w/prompt.0"'
run_cov 0
check "still missing after the pass: only one pass, the review stays" '[ "$(wc -l < "$w/calls")" = 1 ] && grep -q "has not read: 002" "$w/cov.log"'
run_cov break
check "a pass that breaks review.json: the first review is restored" 'jq -e .verdict "$w/out/review.json" >/dev/null && [ -s "$w/out/review.md" ]'
echo '{"verdict":"approve","read_parts":["RECEIPT 001:aaaaaa","RECEIPT 002:bbbbbb"],"findings":[]}' > "$w/out/review.json"; rm -f "$w/calls"
( . "$repo_root/agents/agent-config/review-complete.sh"; ENG=claude; export W="$w"; DIFF_RECEIPTS_KEPT="001:aaaaaa 002:bbbbbb"; . "$w/cov.sh" ) > "$w/cov.log" 2>&1
check "everything read: no completion pass" '[ ! -f "$w/calls" ] && grep -q "read every part" "$w/cov.log"'

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
