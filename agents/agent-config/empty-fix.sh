# The log lines that mean "the infrastructure, not the code" (one extended regex, used by empty_fix_class and ci_report_infra)
EMPTY_FIX_INFRA_RE='ECONNRESET|ETIMEDOUT|EAI_AGAIN|TLS handshake timeout|503 Service Unavailable|502 Bad Gateway|429 Too Many Requests|rate limit exceeded|no space left on device|lost communication with the server|received a shutdown signal|connection reset by peer|pull access denied|manifest unknown|toomanyrequests|ImagePullBackOff|ErrImagePull|gzip: .*unexpected end of file|early EOF|RPC failed|exceeded the maximum execution time|operation was canceled|job was canceled|devcontainer.*timed out|failed to register layer|error pulling image|failed to pull image|Cannot connect to the Docker daemon'
# ci_report_infra <ci-failures file>: exit 0 when the report is not empty and EVERY failed check in it looks like infrastructure
# (startup_failure, a known problem of the repository CI, or an infrastructure line in its log); a commit status section or a
# check that fails for any other reason is code. The pull request is then not touched by an agent: the jobs are run again.
ci_report_infra() {
  [ -s "$1" ] || return 1
  grep -q '^### Commit statuses' "$1" && return 1
  awk -v re="$EMPTY_FIX_INFRA_RE" '
    function flush() { if (n > 0 && !skip && !ok) bad = 1 }
    # an aggregate gate ("Bridge Platform Gate: failure") only repeats the jobs it waits for: it does not decide the class
    /^### / { flush(); if ($0 ~ /^### [^:]* Gate: / && $0 !~ /^### Maintainer Review/) { skip = 1; ok = 1; n_skip++; next } skip = 0; n++; ok = ($0 ~ /: startup_failure \(/); next }
    n > 0 && (/Known problem of the repository CI/ || tolower($0) ~ tolower(re)) { ok = 1 }
    END { flush(); exit (n > 0 && !bad) ? 0 : 1 }' "$1"
}
# ci_report_gate <ci-failures file>: exit 0 when every failed check is the "Maintainer Review & Assignee Gate" (it needs a person
# to assign the issue, no code change helps) and nothing else failed.
ci_report_gate() {
  [ -s "$1" ] || return 1
  grep -q '^### Commit statuses' "$1" && return 1
  grep '^### ' "$1" | grep -qv '^### Maintainer Review & Assignee Gate:' && return 1
  grep -q '^### ' "$1"
}
empty_fix_class() {
  local v
  v="$(grep -iE '^[[:space:]*_`-]*No-change reason:' "$1" 2>/dev/null | tail -n 1 | sed -E 's/^[^:]*:[[:space:]]*//' | tr '[:upper:]' '[:lower:]' | tr -d '*_`' | awk '{print $1}' | tr -d '.,;')"
  case "$v" in
    infra|infrastructure|flaky) echo infra; return 0 ;;
    # "env" (the agent could not reproduce it) on a failure the repository lists as known flaky: re-run the jobs, do not ask a person
    env|environment|tooling) if grep -q 'Known problem of the repository CI' "$2" 2>/dev/null; then echo infra; else echo env; fi; return 0 ;;
    code) echo code; return 0 ;;
  esac
  if grep -q 'Known problem of the repository CI' "$2" 2>/dev/null; then echo infra; return 0; fi
  if grep -qiE "$EMPTY_FIX_INFRA_RE" "$2" 2>/dev/null; then
    echo infra; return 0
  fi
  echo code
}
empty_fix_rerun() {
  local ids id n=0
  ids="$(gh api --paginate "repos/$1/commits/$2/check-runs?per_page=100" \
    --jq '.check_runs[] | select(.app.slug == "github-actions" and (.conclusion | IN("failure", "timed_out", "startup_failure", "cancelled"))) | .details_url' 2>/dev/null \
    | grep -oE '/actions/runs/[0-9]+' | cut -d/ -f4 | sort -u)" || return 1
  for id in $ids; do
    gh api -X POST "repos/$1/actions/runs/${id}/rerun-failed-jobs" >/dev/null 2>&1 && n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}
