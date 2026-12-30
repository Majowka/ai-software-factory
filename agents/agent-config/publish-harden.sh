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
    # a rejected push is deterministic, whatever words its branch name holds
    if grep -Eq '\[(remote )?rejected\]' "$err"; then break; fi
    [ "$rc" = 124 ] || [ "$rc" = 137 ] || grep -Eiq 'could not resolve host|failed to connect|connection (reset|refused|timed out)|operation (too slow|timed out)|early EOF|unexpected disconnect|hung up unexpectedly|RPC failed|TLS (handshake|connection)|gnutls_handshake|SSL_ERROR|returned error: 50[0234]' "$err" || break
    n=$((n+1))
    if [ "$n" -ge 3 ]; then
      # class network (run-resume.sh): a run that pushed nothing is resumed
      { mkdir -p "${PUBLISH_OUT:-/workspace/out}" && echo "network: git $1" > "${PUBLISH_OUT:-/workspace/out}/net-error"; } 2>/dev/null || true
      break
    fi
    echo "git $1: no answer or a network fault (try $n of 3), retrying in $((n * ${PUBLISH_RETRY_SLEEP:-10})) s" >&2
    sleep $((n * ${PUBLISH_RETRY_SLEEP:-10}))
  done
  rm -f "$err"
  return "$rc"
}

# publish_core_dump_gate: run after `git add -A`, before the commit. A crashed build or test leaves a core dump in the workspace (mm#10200,
# 2026-12-30: backend/core, 432.62 MB) and `git add -A` staged it: GitHub refused the push (GH001, 100 MB) and the run failed three times.
#  - a staged ELF core dump (magic 7f 45 4c 46 and e_type ET_CORE = 4, by content, never by name) above 1 MB is taken out of the index and
#    deleted, with a notice, whatever its size (a dump of 60 MB is as unwanted as one of 400 MB);
#  - any other staged file above PUBLISH_MAX_FILE_MB (default 90) stops the publish with a clear message (return 1): silently dropping it would
#    open a pull request without part of the change. A git failure also stops it (the gate never passes by default).
# Notices go to stdout and to $PUBLISH_OUT/core-dumps.txt.
publish_core_dump_gate() {
  local f sz max h t list out="${PUBLISH_OUT:-/workspace/out}" big=0
  max="${PUBLISH_MAX_FILE_MB:-90}"; case "$max" in ''|*[!0-9]*) max=90 ;; esac
  list="$(mktemp)" || return 1
  git diff --cached --name-only -z --no-renames --diff-filter=ACM > "$list" || { rm -f "$list"; echo "publish: STOPPED: the staged file list could not be read"; return 1; }
  while IFS= read -r -d '' f; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    sz="$(stat -c %s -- "$f" 2>/dev/null || echo 0)"
    [ "$sz" -gt 1048576 ] || continue
    h="$(head -c 18 -- "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    # 7f454c46 + 12 bytes (class, data, version, abi, pad) + e_type (little endian 0400, or big endian 0004)
    t="${h:32:4}"
    if [ "${h:0:8}" = 7f454c46 ] && { [ "$t" = 0400 ] || [ "$t" = 0004 ]; }; then
      echo "publish: dropped a core dump from the commit: $f ($((sz / 1048576)) MB). Something crashed in the build or tests of this run."
      { mkdir -p "$out" && echo "$f $((sz / 1048576)) MB" >> "$out/core-dumps.txt"; } 2>/dev/null || true
      git rm -q --cached -f -- "$f" 2>/dev/null || true
      rm -f -- "$f"
    elif [ "$sz" -gt $((max * 1024 * 1024)) ]; then
      echo "publish: STOPPED: $f is $((sz / 1048576)) MB, above the GitHub limit (PUBLISH_MAX_FILE_MB=$max). Not a core dump, so it is not dropped silently: the pull request would lose part of the change. Remove the file or use Git LFS."
      big=1
    fi
  done < "$list"
  rm -f "$list"
  [ "$big" = 0 ]
}
