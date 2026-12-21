#!/usr/bin/env bash
# Test of review-spec-origin.sh and SPEC_NOTE in review-publish.sh (#273).
# Needs bash, jq, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$w/cfg" "$w/bin" "$w/issues"
for n in review-spec-origin.sh review-publish.sh review-cite.sh review-gate.sh factory-event.sh review.env factory-protected.sh; do
  cp "$repo_root/agents/agent-config/$n" "$w/cfg/$n"
done
source "$w/cfg/review-spec-origin.sh"

# 1. Human-authored issue -> not flagged
h_json='{"number":10,"author":{"login":"kamcio2603","is_bot":false},"body":"Fix a real bug","comments":[]}'
printf '%s' "$h_json" | issue_is_factory_authored && fail "human issue flagged as factory" || ok "human-authored issue is not factory-authored"

# 2. requirements-agent marker or bot-authored issue with no confirmation -> flagged
r_json='{"number":11,"author":{"login":"kamcio2603","is_bot":false},"body":"<!-- requirements:5:booking-api -->\nDo something","comments":[]}'
printf '%s' "$r_json" | issue_is_factory_authored && ok "requirements marker detected as factory-authored" || fail "requirements marker missed"

b_json='{"number":12,"author":{"login":"klaudiuszai","is_bot":true},"body":"Task body","comments":[]}'
printf '%s' "$b_json" | issue_is_factory_authored && ok "bot author detected as factory-authored" || fail "bot author missed"

# 3. @ai go from authorAssociation NONE -> still unconfirmed
none_json='{"number":13,"author":{"login":"klaudiuszai","is_bot":true},"body":"<!-- requirements:5:a -->\nTask","comments":[{"author":{"login":"stranger"},"authorAssociation":"NONE","body":"@ai go"}]}'
printf '%s' "$none_json" | issue_human_confirmed && fail "NONE user confirmed issue" || ok "@ai go from NONE does not confirm"

# 4. @ai go from OWNER / MEMBER / COLLABORATOR -> confirmed
for assoc in OWNER MEMBER COLLABORATOR; do
  ok_json="{\"number\":14,\"author\":{\"login\":\"klaudiuszai\",\"is_bot\":true},\"body\":\"<!-- requirements:5:a -->\\nTask\",\"comments\":[{\"author\":{\"login\":\"kamcio2603\"},\"authorAssociation\":\"$assoc\",\"body\":\"@ai go\"}]}"
  printf '%s' "$ok_json" | issue_human_confirmed && ok "@ai go from $assoc confirms issue" || fail "$assoc did not confirm"
done

# 5. Bot comment saying @ai go -> ignored
botc_json='{"number":15,"author":{"login":"klaudiuszai","is_bot":true},"body":"<!-- requirements:5:a -->\nTask","comments":[{"author":{"login":"klaudiuszai[bot]"},"authorAssociation":"MEMBER","body":"@ai go"}]}'
printf '%s' "$botc_json" | issue_human_confirmed && fail "bot comment confirmed issue" || ok "bot comment @ai go is ignored"

# 5b. review_unconfirmed_factory_issues integration with stubbed gh
printf '%s' "$h_json" > "$w/issues/10.json"
printf '%s' "$r_json" > "$w/issues/11.json"
printf '%s' "$none_json" > "$w/issues/13.json"
printf '%s' '{"number":14,"author":{"login":"klaudiuszai","is_bot":true},"body":"<!-- requirements:5:a -->\nTask","comments":[{"author":{"login":"kamcio2603"},"authorAssociation":"MEMBER","body":"@ai go"}]}' > "$w/issues/14.json"
gh() {
  if [ "$1 $2" = "issue view" ]; then
    cat "$w/issues/${3}.json"
    return 0
  fi
  return 1
}
export -f gh 2>/dev/null || true
got="$(review_unconfirmed_factory_issues o/r 10 11 13 14 | tr -d '\r' | tr '\n' ' ')"
[ "$got" = "#11 #13 " ] && ok "review_unconfirmed_factory_issues flags only unconfirmed factory issues" || fail "unconfirmed list: '$got'"

# 6. review-publish.sh includes SPEC_NOTE when unconfirmed-factory-issues.txt is non-empty, omits when empty
unset -f gh 2>/dev/null || true
cat > "$w/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2" = "pr view" ]; then
  echo '{"state":"OPEN","isDraft":false,"headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","baseRefName":"master","title":"feat: x"}'
  exit 0
fi
method=GET
for ((i = 1; i <= $#; i++)); do
  if [ "${!i}" = "-X" ]; then
    j=$((i + 1))
    method="${!j}"
  fi
done
for a in "$@"; do
  case "$a" in
    repos/*/pulls/*/reviews*)
      if [ "$method" = POST ]; then
        # the request comes from stdin (--input -) or from a file (--input <file>, which gh-retry can repeat)
        inp=-; for ((k = 1; k < $#; k++)); do [ "${!k}" = "--input" ] && { n=$((k + 1)); inp="${!n}"; }; done
        if [ "$inp" = - ]; then cat > "$FIX_OUT/posted-review.json"; else cp "$inp" "$FIX_OUT/posted-review.json"; fi
        echo '{"id":1,"html_url":"https://example.test/r/1"}'
      else
        echo '[]'
      fi
      exit 0 ;;
    repos/*/pulls/*/merge|repos/*/pulls/*) echo '{}'; exit 0 ;;
  esac
done
echo '[]'
EOF
chmod +x "$w/bin/gh"
export PATH="$w/bin:$PATH"
rw="$w/rw"; mkdir -p "$rw/out" "$rw/repo/src"
printf 'x = 1\n' > "$rw/repo/src/a.py"
cat > "$rw/pr.diff" <<'EOF'
diff --git a/src/a.py b/src/a.py
--- /dev/null
+++ b/src/a.py
@@ -0,0 +1 @@
+x = 1
EOF
printf '### Summary\nAdds x.\n\n### Verdict\n**Looks good**, simple.\n\n### Remarks\n_No remarks._\n\n### Match with the issue\n1. Done.\n\n### Tests\nOk.\n' > "$rw/out/review.md"
printf '{"verdict":"approve","findings":[],"checked":["src/a.py"]}\n' > "$rw/out/review.json"
export AGENT_CONFIG_DIR="$w/cfg" REVIEW_CONFIG="$w/cfg/review.env" REVIEW_WORKDIR="$rw"
export REVIEW_HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" REVIEW_ENGINE_LABEL=claude REVIEW_MODE=comment COMMENT_AUTHOR=kamcio2603 REPO_FULL_NAME=o/r PR_NUMBER=7 FIX_OUT="$w"
export APPROVE_GATE="$repo_root/agents/approve-gate/approve_gate.py"

printf '#11\n#13\n' > "$rw/unconfirmed-factory-issues.txt"
bash "$w/cfg/review-publish.sh" > "$w/pub1.log" 2>&1 || { fail "review-publish with unconfirmed issues failed: $(cat "$w/pub1.log")"; }
jq -r .body "$w/posted-review.json" | grep -q 'Specification written by an agent, not a person.*#11, #13' \
  && ok "review-publish.sh includes SPEC_NOTE with #11, #13" || fail "missing SPEC_NOTE: $(jq -r .body "$w/posted-review.json")"

rm -f "$rw/unconfirmed-factory-issues.txt" "$w/posted-review.json"
bash "$w/cfg/review-publish.sh" > "$w/pub2.log" 2>&1 || { fail "review-publish without unconfirmed issues failed: $(cat "$w/pub2.log")"; }
jq -r .body "$w/posted-review.json" | grep -q 'Specification written by an agent' \
  && fail "SPEC_NOTE present when no unconfirmed issues" || ok "review-publish.sh omits SPEC_NOTE when list is empty"

# 7. Pipeline wiring in tekton/pipeline-pr-review-agent.yaml
python3 - "$repo_root/tekton/pipeline-pr-review-agent.yaml" <<'PY' || fails=$((fails + 1))
import sys, yaml
p = yaml.safe_load(open(sys.argv[1]))
prep = next(s for t in p["spec"]["tasks"] if t["name"] == "prepare" for s in t["taskSpec"]["steps"] if s["name"] == "prepare")["script"]
pub = next(s for t in p["spec"]["tasks"] if t["name"] == "publish" for s in t["taskSpec"]["steps"] if s["name"] == "publish")["script"]
assert "source /config/review-spec-origin.sh" in prep
assert "issue_is_factory_authored" in prep and "issue_human_confirmed" in prep
assert "Generated by the factory" in prep
assert "source /config/review-spec-origin.sh" in pub
assert "review_unconfirmed_factory_issues" in pub and "unconfirmed-factory-issues.txt" in pub
print("ok   pipeline-pr-review-agent.yaml wires review-spec-origin.sh in both prepare and publish")
PY

[ "$fails" = 0 ] && echo "all tests passed" || { echo "$fails test(s) failed"; exit 1; }
