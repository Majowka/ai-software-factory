publish_harden() {
  local d="$1" url="$2"
  [[ "$url" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git$ ]] || { echo "publish_harden: bad remote url"; return 1; }
  [ -d "$d/.git" ] && [ ! -L "$d/.git" ] || { echo "publish_harden: $d/.git is not a plain directory"; return 1; }
  case "$HOME" in /workspace|/workspace/*) echo "publish_harden: HOME is on the workspace"; return 1 ;; esac
  mkdir -p "$HOME"
  unset GITHUB_APP_PRIVATE_KEY GITHUB_APP_ID GITHUB_APP_INSTALLATION_ID
  rm -rf "$d/.git/hooks" "$d/.git/config.worktree" "$d/.git/info/attributes" "$d/.git/objects/info/alternates"
  printf '[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n[remote "origin"]\n\turl = %s\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n' "$url" > "$d/.git/config"
  export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
  unset GIT_DIR GIT_WORK_TREE GIT_SSH_COMMAND GIT_ASKPASS GIT_EXTERNAL_DIFF GIT_PAGER GIT_EDITOR GIT_CONFIG_COUNT
  git() {
    case "${1:-}" in
      push|fetch) _publish_git_net "$@" ;;
      *) command git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@" ;;
    esac
  }
  # Every gh call of the step is bounded too (gh-retry.sh): gh itself waits for an answer without a limit
  export GH_CALL_TIMEOUT="${GH_CALL_TIMEOUT:-120}"
  gh auth setup-git
}

# git push / fetch of the publish step, bounded: without a limit a stalled connection held the step for 54 and 60 minutes
# (2026-12-29, mm#10133 and #10148) until Tekton killed it with the agent's work. Only a time-out or a network message is
# repeated (3 tries, PUBLISH_GIT_TIMEOUT s each); a rejected push is returned at once. Repeating a push of the same commit
# cannot duplicate it: when the cut-off try had arrived, the next one answers "Everything up-to-date".
_publish_git_net() {
  local n=0 rc err
  err="$(mktemp)" || return 1
  while :; do
    rc=0
    GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60 timeout -k 10 "${PUBLISH_GIT_TIMEOUT:-180}" \
      git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@" 2> "$err" || rc=$?
    cat "$err" >&2
    [ "$rc" != 0 ] || break
    [ "$rc" = 124 ] || [ "$rc" = 137 ] || grep -Eiq 'could not resolve host|failed to connect|connection (reset|refused|timed out)|operation too slow|timed out|early EOF|unexpected disconnect|hung up unexpectedly|RPC failed|TLS|returned error: 50[0234]' "$err" || break
    n=$((n+1))
    if [ "$n" -ge 3 ]; then
      # class network (run-resume.sh): a run that pushed nothing is resumed
      { mkdir -p "${PUBLISH_OUT:-/workspace/out}" && echo "network: git $1" > "${PUBLISH_OUT:-/workspace/out}/net-error"; } 2>/dev/null || true
      [ "$1" != push ] || publish_rescue || true
      break
    fi
    echo "git $1: no answer or a network fault (try $n of 3), retrying in $((n * ${PUBLISH_RETRY_SLEEP:-10})) s" >&2
    sleep $((n * ${PUBLISH_RETRY_SLEEP:-10}))
  done
  rm -f "$err"
  return "$rc"
}

# publish_rescue: the push did not go through, so the change of the run is put on the issue / pull request as a patch
# (through api.github.com, another host than the one the push uses); the work volume is deleted some hours after the run.
publish_rescue() {
  local number="${PR_NUMBER:-${ISSUE_NUMBER:-}}" out="${PUBLISH_OUT:-/workspace/out}" base="" patch body size
  [ -n "$number" ] && [ -n "${REPO_FULL_NAME:-}" ] && [ ! -e "$out/rescue.posted" ] || return 0
  base="$(cat "${out%/out}/start-sha" 2>/dev/null || true)"
  [ -n "$base" ] || base="origin/${BASE_BRANCH:-HEAD}...HEAD"
  patch="$out/rescue.patch"; body="$out/rescue.md"
  if [[ "$base" == *...* ]]; then command git diff --binary --no-ext-diff --no-textconv "$base" > "$patch" 2>/dev/null || return 0
  else command git diff --binary --no-ext-diff --no-textconv "$base" HEAD > "$patch" 2>/dev/null || return 0; fi
  [ -s "$patch" ] || return 0
  # a marker copied from the diff into a comment of the bot must not be read as the factory's own
  bash "${AGENT_CONFIG_DIR:-/config}/scrub-markers.sh" "$patch" 2>/dev/null || true
  size="$(wc -c < "$patch")"
  if [ "$size" -le 60000 ]; then
    { printf ':floppy_disk: **The push did not go through; the change of this run is kept here.** Apply it with `git apply`.\n\n<details><summary>patch</summary>\n\n~~~~~~~~diff\n'
      cat "$patch"; printf '~~~~~~~~\n\n</details>\n'; } > "$body"
  else
    printf ':warning: **The push did not go through** and the change of this run (%s bytes) is too large for a comment. It stays on the work volume of the run for a few hours.\n' "$size" > "$body"
  fi
  gh api -X POST "repos/${REPO_FULL_NAME}/issues/${number}/comments" -F "body=@${body}" >/dev/null 2>&1 \
    && { : > "$out/rescue.posted"; echo "the change of this run is saved in a comment on #${number}" >&2; }
}
