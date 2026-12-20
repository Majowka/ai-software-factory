# gh with a retry on network faults (source this file; the function is exported to child bash scripts too).
# GitHub was unreachable for a few seconds from fresh Karpenter nodes (kamil-poc-*, "error connecting to api.github.com",
# "connection reset by peer", "Could not resolve host", 2026-12-20: mm#8632, #8643, #8650); one call without retry ended the run.
# Only a call that failed with a network message is repeated (3 tries, 5 s and 10 s apart); an HTTP error (403, 404, 422) is returned at once.
# stdout and stderr of a try are buffered and printed once the try is final, so a cut stream never leaves partial output before the next try.
# Calls that read stdin (--input -, --body-file -) are not repeated (the input is gone after the first try).
gh() {
  local n=0 rc a prev="" out err
  for a in "$@"; do
    case "$a" in --input=-|--body-file=-) command gh "$@"; return $?;; esac
    case "$prev" in --input|--body-file) [ "$a" = "-" ] && { command gh "$@"; return $?; };; esac
    prev="$a"
  done
  out="$(mktemp 2>/dev/null)" && err="$(mktemp 2>/dev/null)" || { rm -f "$out"; command gh "$@"; return $?; }
  while :; do
    rc=0; command gh "$@" > "$out" 2> "$err" || rc=$?
    [ "$rc" -ne 0 ] || break
    grep -Eiq 'error connecting to|connection reset|could not resolve host|no such host|i/o timeout|TLS handshake timeout|unexpected EOF|connection refused|temporary failure in name resolution|dial tcp' "$err" || break
    n=$((n+1)); [ "$n" -lt 3 ] || break
    echo "gh: network fault (try $n of 3), retrying in $((n*5)) s" >&2
    sleep $((n*5))
  done
  cat "$out"; cat "$err" >&2
  rm -f "$out" "$err"
  return "$rc"
}
export -f gh 2>/dev/null || true
