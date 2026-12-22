# gh with a retry on network faults (source this file; the function is exported to child bash scripts too).
# GitHub was unreachable for a few seconds from fresh Karpenter nodes (kamil-poc-*, "error connecting to api.github.com",
# "connection reset by peer", "Could not resolve host", 2026-12-20: mm#8632, #8643, #8650); one call without retry ended the run.
# Only a call that failed with a network message is repeated (3 tries, 5 s and 10 s apart); an HTTP error (403, 404, 422) is returned at once.
# A read-only call (gh api GET without a body, gh pr|issue|run view|list|diff|checks|status) is repeated also on HTTP 502, 503 and 504
# of GitHub (mm#9253, 2026-12-22 15:18Z: 30 x 503 in 13 min, the prepare step ended the run); a call that writes is not (it may have been applied).
# stdout and stderr of a try are buffered and printed once the try is final, so a cut stream never leaves partial output before the next try.
# Calls that read stdin (--input -, --body-file -) are not repeated (the input is gone after the first try).
_gh_is_read() { # 0 when the gh call only reads (safe to repeat after an HTTP 5xx)
  local a prev="" method=GET
  case "${1:-}" in
    api)
      shift
      for a in "$@"; do
        case "$a" in -f*|-F*|--field|--raw-field|--input|--input=*|--field=*|--raw-field=*|-X*|--method*)
          case "$a" in -X|--method) ;; -XGET|--method=GET) ;; *) return 1 ;; esac ;;
        esac
        case "$prev" in -X|--method) [ "$a" = GET ] || return 1 ;; esac
        prev="$a"
      done
      return 0 ;;
    pr|issue|run|release) case "${2:-}" in view|list|diff|checks|status) return 0 ;; esac ;;
  esac
  return 1
}
gh() {
  local n=0 rc a prev="" out err read=0 fault=0
  _gh_is_read "$@" && read=1
  for a in "$@"; do
    case "$a" in --input=-|--body-file=-) command gh "$@"; return $?;; esac
    case "$prev" in --input|--body-file) [ "$a" = "-" ] && { command gh "$@"; return $?; };; esac
    prev="$a"
  done
  out="$(mktemp 2>/dev/null)" && err="$(mktemp 2>/dev/null)" || { rm -f "$out"; command gh "$@"; return $?; }
  while :; do
    rc=0; command gh "$@" > "$out" 2> "$err" || rc=$?
    [ "$rc" -ne 0 ] || break
    fault=0
    if grep -Eiq 'error connecting to|connection reset|could not resolve host|no such host|i/o timeout|TLS handshake timeout|unexpected EOF|connection refused|temporary failure in name resolution|dial tcp' "$err" \
       || { [ "$read" = 1 ] && grep -Eq 'HTTP 50[234]' "$err"; }; then fault=1; fi
    [ "$fault" = 1 ] || break
    n=$((n+1)); [ "$n" -lt 3 ] || break
    echo "gh: network or GitHub 5xx fault (try $n of 3), retrying in $((n*5)) s" >&2
    sleep $((n*5))
  done
  # A read that stayed down after the 3 tries: class network (run-resume.sh reads out/net-error; a run that already pushed or opened a
  # pull request is never resumed, so a write is not repeated). Not for a call that writes: it may have been applied.
  if [ "$rc" -ne 0 ] && [ "$fault" = 1 ] && [ "$read" = 1 ] && { [ -n "${GH_NET_MARKER:-}" ] || [ -d /workspace ]; }; then
    local marker="${GH_NET_MARKER:-/workspace/out/net-error}"
    { mkdir -p "$(dirname "$marker")" && echo "network: gh $1 $2" > "$marker"; } 2>/dev/null || true
  fi
  cat "$out"; cat "$err" >&2
  rm -f "$out" "$err"
  return "$rc"
}
export -f gh _gh_is_read 2>/dev/null || true
