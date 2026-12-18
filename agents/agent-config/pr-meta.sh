pr_meta() {
  local file=/workspace/out/pr.txt title="" scope=""
  if [ -f "$file" ]; then
    title="$(sed -nE 's/^[[:space:]]*title:[[:space:]]*//p' "$file" | head -n 1 | tr -d '\r' | sed -E 's/[[:space:]]+$//')"
    scope="$(sed -nE 's/^[[:space:]]*scope:[[:space:]]*//p' "$file" | head -n 1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
  fi
  local re='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([a-z0-9._/-]+\))?!?: [^[:space:]][^[:cntrl:]]*$'
  # Count characters, not bytes: the step has no UTF-8 locale, so ${#title} would reject valid titles with Polish letters
  local title_chars
  title_chars="$(printf '%s' "$title" | python3 -c 'import sys; print(len(sys.stdin.buffer.read().decode("utf-8", "replace")))')"
  if [ "$title_chars" -le 100 ] && printf '%s' "$title" | grep -qE "$re"; then
    PR_TITLE="$title"
  else
    [ -n "$title" ] && echo "pr-meta: rejected title proposed by the agent: $title" >&2
    PR_TITLE="$1"
  fi
  # A full change resolves the issue (`Resolves #N`); only a change the agent calls partial, or whose acceptance criteria are
  # not all accounted for in the summary (criteria_gap, a rule of code, not of the prompt), says `Refs #N` and never closes it
  PR_CRITERIA_GAP=""
  case "$scope" in partial*) PR_KEYWORD="Refs" ;; *) PR_KEYWORD="Resolves" ;; esac
  if [ "$PR_KEYWORD" = "Resolves" ] && [ "${CRITERIA_GATE:-enforce}" = "enforce" ]; then
    PR_CRITERIA_GAP="$(criteria_gap)"
    [ -z "$PR_CRITERIA_GAP" ] || { PR_KEYWORD="Refs"; echo "pr-meta: acceptance criteria not accounted for in the summary: $PR_CRITERIA_GAP -> Refs" >&2; }
  fi
  echo "pr-meta: title='$PR_TITLE' keyword=$PR_KEYWORD"
}

# criteria_gap [PLAN] [SUMMARY]: the numbers of the plan's `### Acceptance criteria` that the `### Testing` section of the
# agent's summary does not answer (a line that starts with "N." / "N)" / "Criterion N"), as "1 3"; empty when all are
# answered or the plan has no criteria (the check then has nothing to hold the change against)
criteria_gap() {
  local plan="${1:-/workspace/out/plan.md}" sum="${2:-/workspace/out/summary.agent.md}" n i testing gap=""
  [ -s "$plan" ] && [ -s "$sum" ] || return 0
  n="$(awk '/^### Acceptance criteria/{f=1;next} /^### /{f=0} f && /^[[:space:]]*[0-9]+[.)][[:space:]]/{c++} END{print c+0}' "$plan")"
  [ "$n" -gt 0 ] || return 0
  testing="$(awk '/^### Testing/{f=1;next} /^### /{f=0} f' "$sum")"
  for i in $(seq 1 "$n"); do
    # "Criterion N", "Acceptance criterion N", "**N.**", "N)", "N:", "N -" (a bare number needs a separator, so "3 files changed" is no answer)
    printf '%s\n' "$testing" | grep -qiE "^[[:space:]]*[-*]?[[:space:]]*(\\*\\*)?((acceptance[[:space:]]+)?criterion[[:space:]]+#?${i}([^0-9]|$)|#?${i}(\\*\\*)?([.):]|[[:space:]]+[-–]))" || gap="${gap:+$gap }$i"
  done
  printf '%s' "$gap"
}
