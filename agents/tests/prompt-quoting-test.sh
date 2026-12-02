#!/usr/bin/env bash
# Prompts are bash double-quoted strings in the Tekton/agent scripts. A literal backtick inside one is command substitution:
# bash runs the quoted word (e.g. `scope: partial` -> "scope:: command not found" on stderr) and the prompt gets a hole.
# This scans every *PROMPT*/PROMPT_INTRO/PROMPT_RULES="..." assignment in tekton/ and agents/ for an unescaped backtick.
# Intended $(...) substitutions are fine and not flagged. Needs python3.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(python3 - "$repo_root" <<'PY'
import glob, re, sys
root = sys.argv[1]
n = 0
for f in sorted(glob.glob(root + "/tekton/*.yaml") + glob.glob(root + "/agents/*.yaml")):
    s = open(f).read()
    for m in re.finditer(r'(?m)^\s*([A-Z_]*(?:PROMPT|INTRO|RULES)[A-Z_]*)="', s):
        i = j = m.end()
        while j < len(s):
            if s[j] == "\\":
                j += 2
                continue
            if s[j] == '"':
                break
            j += 1
        body = s[i:j]
        for b in re.finditer(r"(?<!\\)`", body):
            line = s[:i].count("\n") + 1 + body[:b.start()].count("\n")
            print("%s:%d %s: unescaped backtick in prompt string: %s" % (f[len(root) + 1:], line, m.group(1), body[b.start():b.start() + 40].replace("\n", " ")))
            n += 1
print("SCANNED_OK" if n == 0 else "")
PY
)"
if [ "$out" = "SCANNED_OK" ]; then echo "ok   no backticks in prompt strings"; exit 0; fi
echo "FAIL"; echo "$out"; exit 1
