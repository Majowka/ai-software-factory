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
  case "$scope" in partial*) PR_KEYWORD="Refs" ;; *) PR_KEYWORD="Closes" ;; esac
  echo "pr-meta: title='$PR_TITLE' keyword=$PR_KEYWORD"
}
