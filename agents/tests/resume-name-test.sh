#!/usr/bin/env bash
# resume_fit (agents/reconcile/resume.sh): the name of a resumed run is a valid resource name (<= 63 characters), stable and unique.
# mm#9788 / mm#9779 (25.12): pr-comment-agent-conflict-majowka-mesh-manager-978...-5e1b697d-resume1 was 67 characters, HTTP 400 on every tick.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0
source <(sed -n '/^resume_fit() {/,/^}/p' "$repo_root/agents/reconcile/resume.sh")
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
short=issue-agent-run-t-resume1
check "a name that fits is left alone" '[ "$(resume_fit "$short")" = "$short" ]'
conflict=pr-comment-agent-conflict-majowka-mesh-manager-9788-5e1b697d       # 59 characters from conflict.sh (24 of the repo + number, sha8)
for n in 1 2 3 9 10 12; do
  r="$(resume_fit "${conflict}-resume${n}")"
  check "conflict run, resume ${n}: at most 63 characters (${#r})" '[ "${#r}" -le 63 ]'
  check "conflict run, resume ${n}: ends in the sha8 and -resume${n}" '[[ "$r" == *-5e1b697d-resume${n} ]]'
  check "conflict run, resume ${n}: valid DNS label" '[[ "$r" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]'
  check "conflict run, resume ${n}: stable" '[ "$r" = "$(resume_fit "${conflict}-resume${n}")" ]'
done
a="$(resume_fit "${conflict}-resume1")"; b="$(resume_fit "pr-comment-agent-conflict-majowka-mesh-manager-9779-5e1b697d-resume1")"
check "two PRs with the same sha8 get different names" '[ "$a" != "$b" ]'
# the second resume of the first resume's name: the dispatcher strips -resume<n> from the run and adds the next one
run1="$a"; base="${run1%-resume1}"; r2="$(resume_fit "${base}-resume2")"
check "resume of a resume: fits, keeps the hash and the tail" '[ "${#r2}" -le 63 ] && [[ "$r2" == *-5e1b697d-resume2 ]] && [ "${r2%-resume2}" = "${run1%-resume1}" ]'
# a review run: the sha12 at the end must survive (review-ci.sh reads it)
review=pr-review-agent-majowka-mesh-manager-pull-9788-5e1b697d1234
r="$(resume_fit "${review}-resume1")"
check "review run: fits and keeps -<sha12>-resume1" '[ "${#r}" -le 63 ] && [[ "$r" =~ -5e1b697d1234-resume1$ ]]'
exit $fail
