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
6. **Watch `EXIT` traps, `pipefail` + `grep -q`, and `read` field splitting.**
   - Variables read by `trap cleanup EXIT` must be script-scoped (not `local` inside `main()`), because `local` variables
     go out of scope before the `EXIT` trap runs on normal function return.
   - Under `set -o pipefail`, avoid `grep -q` on pipes whose writer may output more data (early exit triggers `SIGPIPE`
     and fails the pipeline); drain with `grep ... >/dev/null` instead.
   - When sanitizing fields for `while read -r a b rest`, do not replace `\r`/`\n` with spaces in fields before `rest`
     (a space splits the field and leaks its tail into `rest`); replace whitespace with `-`/`_`, or use structured JSON/NUL
     parsing (note: even `IFS=$'\t' read -r` collapses consecutive tabs when a middle field is empty).
