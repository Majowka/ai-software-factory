#!/usr/bin/env bash
in="$(cat)" || exit 0
d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(printf '%s' "$in" | bash "$d/lsp-gate.sh" read)"
if [ -n "$out" ]; then printf '%s\n' "$out"; exit 0; fi
printf '%s' "$in" | bash "$d/deny-reread.sh"
