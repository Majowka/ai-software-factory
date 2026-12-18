# merge_integrity_repair <start sha>: while a merge is staged (MERGE_HEAD), a file that the base changed since the fork
# point, that the branch never touched (same blob at <start sha> and at the fork point), and that the tree holds again
# exactly as at the fork point, is a base change that was thrown away (mm PR 7279: a fix round put the pre-merge files
# back while MERGE_HEAD stayed, and the push reverted 5 fixes of develop). It is restored from the merged commit: what
# git merge itself would have taken. A file the tree holds in any other state (a real edit or a resolution) is left alone.
merge_integrity_repair() {
  local start="$1" gd mh mb f bm bb n=0 lst=""
  [[ "$start" =~ ^[0-9a-f]{40}$ ]] || return 0
  gd="$(git rev-parse --git-dir 2>/dev/null)" || return 0
  [ -s "$gd/MERGE_HEAD" ] || return 0
  local -A mine=()
  while read -r mh; do
    [ -n "$mh" ] || continue
    mb="$(git merge-base "$start" "$mh" 2>/dev/null)" || continue
    while IFS= read -r -d '' f; do mine["$f"]=1; done < <(git diff --name-only --no-renames -z "$mb" "$start" 2>/dev/null)
    while IFS= read -r -d '' f; do
      [ -n "${mine[$f]:-}" ] && continue
      bm="$(git rev-parse -q --verify "${mb}:${f}" 2>/dev/null || true)"
      bb="$(git rev-parse -q --verify "${mh}:${f}" 2>/dev/null || true)"
      [ "$bm" != "$bb" ] || continue
      local cur=""
      if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then continue; fi  # a symlink or a directory is not a reverted file
      if [ -f "$f" ]; then cur="$(git hash-object -- "$f" 2>/dev/null || true)"; fi
      [ "$cur" = "$bm" ] || continue
      if [ -n "$bb" ]; then git checkout -q "$mh" -- "$f" 2>/dev/null || continue
      else git rm -qf -- "$f" 2>/dev/null || continue; fi
      n=$((n + 1)); lst="$lst ${f}"
    done < <(git diff --name-only --no-renames -z "$mb" "$mh" 2>/dev/null)
  done < "$gd/MERGE_HEAD"
  [ "$n" -eq 0 ] || echo "merge integrity: ${n} file(s) of the merged base had been put back to the state before the merge; restored from it:${lst:0:600}"
  return 0
}
agent_commits_unwind() { _agent_commits_unwind "$@"; merge_integrity_repair "${1:-}"; return 0; }
_agent_commits_unwind() {
  local start="$1" head gd p line extra=() old=() all=() seen=" "
  [[ "$start" =~ ^[0-9a-f]{40}$ ]] || return 0
  head="$(git rev-parse -q --verify HEAD 2>/dev/null)" || return 0
  [ "$head" = "$start" ] && return 0
  gd="$(git rev-parse --git-dir)" || return 0
  if git merge-base --is-ancestor "$start" "$head" 2>/dev/null; then
    if [ -n "$(git for-each-ref --contains "$head" --count=1 refs/remotes 2>/dev/null)" ]; then
      extra=("$head")  # commits that already exist upstream (a fast-forward to the base): merged in, not copied
    # no "rev-list | grep -q": grep exits at the first hit, rev-list dies of SIGPIPE and under pipefail the test failed on a long
    # history, so MERGE_HEAD became the agent's own merge and the self-review diff was empty
    elif [ "$(git rev-list --first-parent "${start}..${head}" 2>/dev/null | tail -n 1 | xargs -r -I{} git rev-parse -q --verify "{}^" 2>/dev/null)" = "$start" ]; then
      while read -r line; do
        set -- $line; shift 2
        for p in "$@"; do git merge-base --is-ancestor "$p" "$start" 2>/dev/null || extra+=("$p"); done
      done < <(git rev-list --first-parent --parents "${start}..${head}")
    else
      extra=("$head")  # the start is not on the first-parent line: the head itself is merged in
    fi
  else
    echo "the agent moved the branch off ${start:0:12} (rebase or reset): its tree is kept as a plain change"
  fi
  if [ -f "$gd/MERGE_HEAD" ]; then mapfile -t old < "$gd/MERGE_HEAD"; rm -f "$gd/MERGE_HEAD"; fi
  git reset -q --soft "$start" || { echo "agent_commits_unwind: reset to ${start:0:12} failed" >&2; return 0; }
  for p in "${extra[@]}" "${old[@]}"; do
    [ -n "$p" ] && [[ "$seen" != *" $p "* ]] && ! git merge-base --is-ancestor "$p" "$start" 2>/dev/null || continue
    seen+="$p "; all+=("$p")
  done
  [ "${#all[@]}" -eq 0 ] || printf '%s\n' "${all[@]}" > "$gd/MERGE_HEAD"
  echo "The agent committed ${head:0:12} itself ($(git rev-list --count "${start}..${head}" 2>/dev/null || echo '?') commit(s) since ${start:0:12}): turned back into a staged change$([ "${#all[@]}" -eq 0 ] || echo ", merging ${all[*]}")"
  return 0
}
