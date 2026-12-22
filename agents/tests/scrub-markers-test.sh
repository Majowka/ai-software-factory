#!/usr/bin/env bash
# scrub-markers.sh: agent text cannot carry a factory control marker
set -uo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL $*"; exit 1; }
S="$repo_root/agents/agent-config/scrub-markers.sh"
printf 'ok text\n<!-- factory:ci-rerun-pending abc -->\nmore <!--factory:ci-rerun abc--> end\n' > "$w/s.md"
bash "$S" "$w/s.md" || fail "exit"
grep -q '<!--' "$w/s.md" && fail "a comment survived: $(cat "$w/s.md")"
grep -q '&lt;!-- factory:ci-rerun-pending abc -->' "$w/s.md" && grep -q '^ok text$' "$w/s.md" || fail "text changed: $(cat "$w/s.md")"
# a carriage return inside the opener (the plan normalizer deletes it later and would restore the marker)
printf 'a <\r!-- factory:no-auto-merge --> b\n' > "$w/cr.md"; bash "$S" "$w/cr.md"
grep -q '<!--' "$w/cr.md" && fail "CR-split comment survived: $(cat "$w/cr.md")"
tr -d '\r' < "$w/cr.md" | grep -q '<!--' && fail "marker restored after CR removal"
bash "$S" "$w/none.md" || fail "missing file"
bash "$S" || fail "no argument"
# the comparison the sweep makes on a posted comment no longer matches
jq -e -n --arg b "$(cat "$w/s.md")" '$b | contains("<!-- factory:ci-rerun-pending abc -->") | not' >/dev/null || fail "marker still matches"
# thread replies: the same
cp "$repo_root/agents/agent-config/pr-thread-replies.sh" "$w/t.sh"
grep -q "sed 's/<!--/" "$w/t.sh" || fail "pr-thread-replies.sh does not scrub"

# Guard: no agent-written file reaches a comment without the scrub. Every pipeline that moves an agent file into out/ scrubs it right there, and every
# pipeline that reads the plan or the questions scrubs them after the plan agent ran.
cd "$repo_root/tekton" || fail "tekton dir"
for f in pipeline-*.yaml; do
  while IFS= read -r line; do
    dst="$(sed -n 's|.*mv \.agent-[a-z-]*\.md \(/workspace/out/[a-z.-]*\).*|\1|p' <<<"$line")"
    case "$dst" in *.json|"") continue ;; esac
    grep -qF "scrub-markers.sh $dst" <<<"$line" || fail "$f: $dst is moved without scrub-markers.sh: $line"
  done < <(grep -E 'mv \.agent-[a-z-]*\.md /workspace/out/' "$f")
  for o in plan.md questions.md; do
    # the agent writes these files (the prompt names them): the pipeline must scrub them
    if grep -qE "Write the result to /workspace/out/$o|/workspace/out/plan\.md or /workspace/out/questions\.md|Outputs: /workspace/out/plan.md.*$o" "$f" && ! grep -qF "scrub-markers.sh /workspace/out/$o" "$f"; then fail "$f: $o is written by the agent and not scrubbed"; fi
  done
  # pr-description.md that replaces the summary is scrubbed where it is copied or moved
  grep -E 'cp /workspace/out/pr-description.md /workspace/out/summary.md' "$f" | grep -vqF 'scrub-markers.sh /workspace/out/summary.md' && fail "$f: pr-description copied into the summary without scrub"
done
for f in pipeline-*.yaml; do
  # the verify note holds the agent-written regression command and is prepended to the summary
  if grep -qF 'cat /workspace/out/verify-note.md' "$f" && ! grep -qF 'scrub-markers.sh /workspace/out/verify-note.md' "$f"; then fail "$f: verify-note.md is posted without scrub"; fi
done
# the other agent text paths: the review and advice comments, the PR description sections, the pr-description refresh of the publish step
grep -q "sed -i 's/<!--/" "$repo_root/agents/agent-config/review-publish.sh" || fail "review-publish.sh does not scrub review.md"
grep -q 'gsub("<!--"' "$repo_root/agents/agent-config/review-publish.sh" || fail "review-publish.sh does not scrub review.json"
grep -q 'advice.scrubbed' "$repo_root/agents/agent-config/review-publish.sh" || fail "review-publish.sh does not scrub advice.md"
grep -q "sed 's/<!--/" "$repo_root/agents/agent-config/pr-body.sh" || fail "pr-body.sh does not scrub the verify sections"
grep -B1 'pr_body_refresh "$REPO_FULL_NAME" "$PR_NUMBER" /workspace/out/pr-description.md' pipeline-pr-comment-agent.yaml | grep -qF 'scrub-markers.sh /workspace/out/pr-description.md' || fail "publish refreshes the PR body without scrubbing pr-description.md"
# the sweep reads ci-cancel-ok--<repo>.txt: the CronJob must mount the ConfigMap that holds it
grep -q 'ci-cancel-ok--majowka--mesh-manager.txt' "$repo_root/agents/agent-config/kustomization.yaml" || fail "ci-cancel-ok file is not in a ConfigMap"
grep -q 'name: agent-config-repo-mesh-manager' cronjob-ci-sweep.yaml || fail "ci-sweep CronJob does not mount agent-config-repo-mesh-manager"
echo "agent files are scrubbed in every pipeline: OK"
echo "scrub-markers test passed"
