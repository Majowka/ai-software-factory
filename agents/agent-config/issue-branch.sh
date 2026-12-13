issue_branch_pick() {
  local repo="$1" issue="$2" branch="$3" open n cand
  open="$(gh pr list --repo "$repo" --state open --limit 200 --json headRefName,url 2>/dev/null \
    | jq -r --arg p "issue-${issue}-" '.[] | select(.headRefName | startswith($p)) | .url' 2>/dev/null | head -n1)" || open=""
  if [ -n "$open" ]; then echo "SKIP $open"; return 0; fi
  cand="$branch"; n=1
  while git ls-remote --exit-code --heads origin "refs/heads/$cand" >/dev/null 2>&1; do
    n=$((n + 1)); cand="${branch}-r${n}"
    if [ "$n" -ge 20 ]; then cand="${branch}-r$(date +%s)"; break; fi
  done
  echo "$cand"
}
