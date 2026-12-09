---
name: verify-before-done
description: "Check your own work before reporting it as done. Use before you finish an implementation or a fix: run what the repository runs, read the result, review your diff, and report honestly what passed, failed or was not run."
---

# Verify before you say done

1. **Run only the narrowest checks**, using the repository's own test runner, environment, and language pack when
   installed: the unit test(s) closest to your change and a fast targeted linter or type check for the files you touched
   (look in `README`, `Makefile`, `package.json`, `pyproject.toml`, `.factory/verify.sh`, CI files). Do **not** run the
   full test suite, whole CI shards, or long integration tests — the pipeline's `verify` step runs the full gates
   after your run. Never run something that needs credentials or the network unless the task says so.
2. **Read the output.** A command that printed nothing is not a pass: look at the exit code and the summary line
   (`N passed`). A skipped or "no tests collected" result is not green.
3. **Read your own diff** (`git diff`) as a reviewer: leftover debug code, unrelated edits, files you did not mean to
   change, secrets, a test that cannot fail. Remove what does not belong.
4. **Do not make a failure disappear.** Never delete, skip, loosen or mark a test as expected-failure to get green, and do
   not edit CI or verify scripts for that purpose. If a test fails for a reason outside your change, say so.
5. **Report plainly** in the summary: the command, whether it passed, and anything not run or not working (with the
   reason). Say "not verified" rather than implying a pass.
