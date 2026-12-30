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

# A run that would start new work for the issue (bare `@ai implement`, an approved-plan `@ai go`, the label run) must not open a second pull
# request while another one of the issue is open. rival_gate_applies <approved-plan> <comment body>: 0 for such a comment run.
rival_gate_applies() {
  [ -n "${1:-}" ] && return 0
  printf '%s\n' "${2:-}" | tr -d '\r' | grep -qiE '^[[:space:]]*@ai[[:space:]]+implement([[:space:]]|$)'
}

# Open pull request of the issue (head issue-<n>-*) other than this run's own branch, checked right before publishing: prints its url, or
# nothing (also when gh fails: a lookup error never stops a run).
issue_rival_pr() {
  local repo="$1" issue="$2" own="$3"
  gh pr list --repo "$repo" --state open --limit 200 --json headRefName,url 2>/dev/null \
    | jq -r --arg p "issue-${issue}-" --arg own "$own" '.[] | select((.headRefName | startswith($p)) and .headRefName != $own) | .url' 2>/dev/null | head -n1 || true
}
