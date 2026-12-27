#!/usr/bin/env bash
in="$(cat)" || exit 0
cmd="$(jq -r '.tool_input.command // empty' <<<"$in" 2>/dev/null)" || exit 0
[ -n "$cmd" ] || exit 0
# Redirects to a file are writes, not prints (cat > x.py <<EOF, cat a.txt > out.go): segments with one are skipped, after fd
# redirects (2>&1, >/dev/null) are cut out of the command.
# Heredoc bodies are data (a file being written, a script that is not run), not commands: dropped before the check, the line with << stays.
# Kept (checked like any command) when the body can be executed or expanded: the heredoc feeds a shell (bash, sh, zsh, dash, eval, source)
# or its delimiter is unquoted and the body has a command substitution ($( or a backtick). The shell may be path-qualified and follow sudo/env/exec/xargs/command/nohup/time
# without flags; a wrapper with flags (xargs -0 sh) is not recognised: its body stays data (limit, the hook is a guide for the agent, not a sandbox).
# A heredoc start is << not preceded or followed by another < (so not <<< here-strings); a body that is never closed is kept.
hit="$(printf '%s\n' "$cmd" | awk '
    function flush() { for (i = 0; i < n; i++) print held[i]; n = 0 }
    tag != "" { l = $0; sub(/^\t+/, "", l)
      if (l == tag) { if (shell || (!quoted && subst)) flush(); tag = ""; n = 0 } else { held[n++] = $0; if ($0 ~ /\$\(|`/) subst = 1 }
      next }
    { print }
    match($0, /(^|[^<])<<-?[[:space:]]*["'"'"']?[A-Za-z_][A-Za-z0-9_]*/) {
      t = substr($0, RSTART, RLENGTH); quoted = (t ~ /<<-?[[:space:]]*["'"'"']/); sub(/^[^<]?<<-?[[:space:]]*["'"'"']?/, "", t); tag = t; n = 0; subst = 0
      shell = ($0 ~ /(^|[;&|(])[[:space:]]*((sudo|env|exec|xargs|command|nohup|time)[[:space:]]+)*(\/[^[:space:]]*\/)?(bash|sh|zsh|dash|ksh|eval|source)([[:space:]]|$)/) }
    END { if (tag != "") flush() }' \
  | sed -E 's/[0-9]*>&[0-9-]+//g; s#[0-9]*>>?[[:space:]]*/dev/null##g' | tr ';&|()`' '\n' \
  | grep -v '[<>]' | grep -E "^[[:space:]]*(sed[[:space:]]+-n|nl|cat|head|tail)[[:space:]].*\.(go|py|pyi|ts|tsx|js|jsx|mjs|cjs)['\"]?([[:space:]]|$)" | grep -vE "[[:space:]]['\"]?(/workspace/[^/[:space:]]+|(\./)?\.git/[^[:space:]]*)['\"]?([[:space:]]|$)")" || {
  # nothing for the extension rules above: the quote-aware guard (bash-guard.py) looks for prints of any file in any part of a compound command
  # (loops, variables, sed -n with ; in its script) and for rewrites of tracked files through the shell (sed -i, tee, redirects, python heredocs)
  [ -f /config/bash-guard.py ] && command -v python3 >/dev/null 2>&1 && printf '%s' "$in" | python3 /config/bash-guard.py 2>/dev/null
  exit 0
}
# Only the printing parts are cut out when the command does more (mm round 4: 15 refusals in 4 fix runs, each one threw away the whole
# compound command and cost a turn): each printing part is replaced by an echo that tells the agent what to use, the rest runs.
# Done only when every part is found exactly once, as typed, in the command (not after a stripped fd redirect, not also inside a
# heredoc that writes a file) and something else is left; otherwise the whole command is refused as before. "allow" does not
# bypass the deny rules (git push, gh, sleep): Claude Code checks them against the new command (tested with Claude Code 2.1.335).
# The note has no quotes, brackets or shell operators, so it stays valid inside quotes too (bash -c 'x; cat a.go; y'); a part with an odd
# number of quotes (bash -c 'x; cat a.go') straddles a quoted string: the whole command is refused.
lsp_or=" or the LSP tool"; lsp_ask=" or ask the LSP tool"; lsp_dot=" or the LSP tool"
if [ -n "${FACTORY_LSP_OFF:-}" ]; then lsp_or=""; lsp_ask=""; lsp_dot=""; fi  # label lsp:off: no LSP tool in this run
note="echo factory: not run, printing a source file in bash is refused here, read it with the Read tool${lsp_or}"
new="$cmd"; left="$cmd"; ok=1
while IFS= read -r seg; do
  seg="${seg#"${seg%%[![:space:]]*}"}"; seg="${seg%"${seg##*[![:space:]]}"}"
  [ -n "$seg" ] || continue
  q="${seg//[!\']/}"; d="${seg//[!\"]/}"
  [ $(( ${#q} % 2 )) -eq 0 ] && [ $(( ${#d} % 2 )) -eq 0 ] || { ok=0; break; }
  rest="${new//"$seg"/}"
  [ $(( ${#new} - ${#rest} )) -eq ${#seg} ] || { ok=0; break; }
  new="${new/"$seg"/$note}"; left="${left/"$seg"/}"
done <<<"$hit"
if [ "$ok" = 1 ] && [ -n "$(printf '%s' "$left" | sed -E 's/[0-9]*>&[0-9-]+//g; s#[0-9]*>>?[[:space:]]*/dev/null##g' | tr -d '[:space:];&|()')" ]; then
  if [ -f /config/bash-guard.py ] && command -v python3 >/dev/null 2>&1; then
    bg_in="$(jq -c --arg c "$new" '.tool_input.command = $c' <<<"$in" 2>/dev/null)" || bg_in=""
    if [ -n "$bg_in" ] && bg_out="$(printf '%s' "$bg_in" | python3 /config/bash-guard.py 2>/dev/null)"; then
      if [ -n "$bg_out" ]; then
        printf '%s\n' "$bg_out"
        exit 0
      fi
      jq -c --arg c "$new" --arg l "$lsp_dot" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "allow", updatedInput: (.tool_input + {command: $c}),
        permissionDecisionReason: ("The parts of this command that print a source file were replaced by an echo; the rest ran. Read source files with the Read tool (offset and limit)" + $l + ".")}}' <<<"$in"
      exit 0
    fi
  fi
fi
hit="$(head -n 1 <<<"$hit")"
jq -cn --arg h "$(printf '%s' "$hit" | cut -c1-120)" --arg l "$lsp_ask" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
  permissionDecisionReason: ("Printing a source file through bash is not allowed here (" + $h + "). Nothing in this command ran. Read the file with the Read tool (offset and limit)" + $l + ", then run the command again WITHOUT that part (the rest of it is fine). Do not retry it unchanged.")}}'
