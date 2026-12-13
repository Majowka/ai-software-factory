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
  git() { command git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
  gh auth setup-git
}
