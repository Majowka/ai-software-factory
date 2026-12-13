#!/usr/bin/env bash
[ "${FACTORY_TARGETED_TESTS:-}" = 1 ] || exit 0
in="$(cat)" || exit 0
sid="$(jq -r '.session_id // empty' <<<"$in" 2>/dev/null)" || exit 0
[[ "$sid" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || exit 0
path="$(jq -r '.tool_input.file_path // empty' <<<"$in" 2>/dev/null)" || exit 0
[ -f "$path" ] || exit 0
rng="$(jq -r '"\(.tool_input.offset // 0):\(.tool_input.limit // 0)"' <<<"$in" 2>/dev/null)" || exit 0
dir="${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/$sid"
mkdir -p "$dir" 2>/dev/null || exit 0
key="$(printf '%s|%s' "$path" "$rng" | cksum | cut -d' ' -f1)"
mt="$(stat -c %.9Y:%s "$path" 2>/dev/null)" || exit 0
if [ "$(cat "$dir/read-$key" 2>/dev/null)" = "$mt" ]; then
  t="$(cat "$dir/rereads" 2>/dev/null || echo 0)"; [[ "$t" =~ ^[0-9]+$ ]] || t=0
  [ "$t" -lt 3 ] || exit 0
  echo $((t + 1)) > "$dir/rereads" 2>/dev/null || exit 0
  jq -cn --arg f "$(basename "$path")" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
    permissionDecisionReason: ("Not read again: this range of " + $f + " is already in your context and the file has not changed since. This is not allowed here, use what you read (look further up in this conversation) or read a different range.")}}'
  exit 0
fi
echo "$mt" > "$dir/read-$key" 2>/dev/null
