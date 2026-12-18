#!/usr/bin/env bash
# self-review-carry.sh: the remarks the last self-review of verify-build left open, taken from the pull request body
# (the "Self-review" details block that verify-note / pr-body.sh write). Reads the body on stdin; prints nothing unless the
# block says VERDICT: fix and has a numbered [blocker] or [major] remark; the Notes part is dropped. At most 6000 bytes.
# The independent review gets no description of the agent that wrote the code (REVIEW_MODE=auto); this is the one thing
# from it that it must see: a remark that nobody settled.
set -uo pipefail
block="$(awk '
  /<summary>Self-review<\/summary>/ { inb = 1; next }
  inb && /<\/details>/ { exit }
  inb && !started && /^[[:space:]]*$/ { next }
  inb { started = 1; print }
')"
head -n 1 <<<"$block" | grep -qiE '^[[:space:]]*VERDICT:[[:space:]]*fix' || exit 0
remarks="$(printf '%s\n' "$block" | sed '/^[[:space:]#*]*Notes:/,$d')"
grep -qiE '^[[:space:]]*[0-9]+[.)][[:space:]]*\[(blocker|major)\]' <<<"$remarks" || exit 0
printf '%s\n' "$remarks" | head -c 6000
exit 0
