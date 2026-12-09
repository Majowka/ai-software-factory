---
name: shell-bash
description: "Write and verify Bash scripts safely: use set -euo pipefail, quote expansions, syntax-check with bash -n, and run only the targeted test script."
---

# Shell and Bash scripts

1. **Use strict mode in scripts.** Start standalone Bash scripts with `#!/usr/bin/env bash` and `set -euo pipefail` (or
   match the file's existing strict flags when editing a test harness that tracks `fails` itself). Do not silently ignore
   command failures unless an explicit fallback (`|| ...`) handles them.
2. **Quote variable expansions and command substitutions.** Write `"$var"`, `"${arr[@]}"`, and `"$(cmd)"` to prevent word
   splitting and globbing on spaces or empty values. Prefer `[[ ... ]]` or properly quoted `[ ... ]`, and use `printf`
   instead of `echo` for untrusted or arbitrary data.
3. **Syntax-check every edited script with `bash -n`.** Run `bash -n path/to/script.sh` immediately after editing (and
   extract embedded shell scripts from YAML ConfigMaps to check syntax when relevant) before running behaviour tests.
4. **Run only the targeted test script.** Execute the specific test covering your change, such as
   `bash agents/tests/<name>-test.sh`, rather than running every test script in the repository. Read failures from the
   first `FAIL` line and keep temp files inside `mktemp -d` cleaned up via `trap`.
5. **Keep scripts portable and non-destructive.** Use `local` inside functions, avoid unnecessary subshells or `eval`,
   and never hardcode host paths or credentials when environment variables or `repo_root` derivation are used.
