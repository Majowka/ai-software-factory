#!/usr/bin/env bash
# git-error-tail.sh: the last lines of a git error for the "Not pushed" comment, without credentials
set -u
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
source "$repo_root/agents/agent-config/git-error-tail.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

in=$'remote: Permission to Majowka/x.git denied to klaudiuszai[bot].\r\nfatal: unable to access \'https://x-access-token:ghs_AbCdEf0123456789AbCdEf0123456789@github.com/Majowka/x.git/\': The requested URL returned error: 403\n\nremote: \n'
out="$(git_error_tail "$in")"
grep -q 'Permission to Majowka/x.git denied' <<<"$out" || fail "error text lost: $out"
grep -q '403' <<<"$out" || fail "403 lost: $out"
for secret in ghs_AbCdEf x-access-token:ghs ghs_; do grep -qF "$secret" <<<"$out" && fail "credential left ($secret): $out"; done
grep -qF 'https://github.com/Majowka/x.git' <<<"$out" || fail "URL without credentials expected: $out"
[ "$(wc -l <<<"$out")" = 2 ] || fail "blank and empty remote lines must go: $out"

out="$(git_error_tail $'a\nb\nc\nd\ne\nf\ng\nh' 3)"; [ "$out" = $'f\ng\nh' ] || fail "last 3 lines: $out"
out="$(git_error_tail 'http.extraheader: Authorization: basic dXNlcjpwYXNzd29yZDEyMzQ1Ng== Bearer abcdefghijklmnop12345 github_pat_11AAAAAAA0abcdefghijkl')"
for secret in dXNlcjpw abcdefghijklmnop github_pat_11A; do grep -qF "$secret" <<<"$out" && fail "credential left ($secret): $out"; done
out="$(git_error_tail "https://user:pa55w0rd@host.example/r.git: failed")"; [ "$out" = "https://host.example/r.git: failed" ] || fail "user:pass of a URL: $out"
out="$(git_error_tail "$(printf 'x%.0s' $(seq 1 500))")"; [ "${#out}" = 200 ] || fail "line cut to 200: ${#out}"
[ -z "$(git_error_tail '')" ] || fail "empty input gives empty output"
echo "git-error-tail OK"
