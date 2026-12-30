# git_error_tail <text> [lines]: the last lines of a git error for a comment on a pull request ("Not pushed" shows why the push failed).
# Credentials never reach the comment: tokens of the known shapes, the user and password of a URL (https://user:pass@host), a
# basic or bearer Authorization header and a private key are replaced; blank and "remote: " noise lines are dropped, each line is cut to 200 characters.
git_error_tail() {
  local n="${2:-6}"
  printf '%s\n' "${1:-}" | tr -d '\r' \
    | sed -E -e 's#(https?|ssh|git)://[^/@[:space:]]+@#\1://#g' \
             -e 's/(gh[pousr]_|github_pat_|glpat-|sk-|sk-ant-|xox[a-z]-|AIza)[A-Za-z0-9._~+\/=-]+/[redacted]/g' \
             -e 's/([Bb]earer|[Bb]asic|[Tt]oken)[ :=]+[A-Za-z0-9._~+\/=-]{8,}/\1 [redacted]/g' \
             -e 's/(x-access-token|[Aa]uthorization)[:= ]+[^[:space:]]+/\1 [redacted]/g' \
             -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----.*/[redacted private key]/g' \
    | sed -E -e 's/^remote: ?//' -e 's/[[:space:]]+$//' | grep -v '^$' | tail -n "$n" | cut -c1-200
}
