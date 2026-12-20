# gh with a retry on network faults (source this file; the function is exported to child bash scripts too).
# GitHub was unreachable for a few seconds from fresh Karpenter nodes (kamil-poc-*, "error connecting to api.github.com",
# "connection reset by peer", "Could not resolve host", 2026-12-20: mm#8632, #8643, #8650); one call without retry ended the run.
# Only a call that failed with a network message is repeated (3 tries, 5 s and 10 s apart); an HTTP error (403, 404, 422) is returned at once.
# Calls that read stdin (--input -) are not repeated (the input is gone after the first try).
gh() {
  local n=0 rc err
  case " $* " in *" --input "*) command gh "$@"; return $?;; esac
  err="$(mktemp 2>/dev/null)" || { command gh "$@"; return $?; }
  while :; do
    rc=0; command gh "$@" 2> >(tee "$err" >&2) || rc=$?
    # let the stderr copy finish before reading it
    wait 2>/dev/null
    [ "$rc" -ne 0 ] || break
    grep -Eiq 'error connecting to|connection reset|could not resolve host|no such host|i/o timeout|TLS handshake timeout|unexpected EOF|connection refused|temporary failure in name resolution|dial tcp' "$err" || break
    n=$((n+1)); [ "$n" -lt 3 ] || break
    echo "gh: network fault (try $n of 3), retrying in $((n*5)) s" >&2
    sleep $((n*5))
  done
  rm -f "$err"
  return "$rc"
}
export -f gh 2>/dev/null || true
