---
name: diagnose-bug
description: "Fix a bug by finding its cause first. Use when the task is a bug report, a failing test or an unexpected behaviour: reproduce it, form one hypothesis, prove it, fix the cause and add a regression test that fails without the fix."
---

# Diagnose a bug

A fix that was not preceded by a proof of the cause is a guess. Work in this order and stop at the first step you
cannot complete: say so in the summary instead of skipping ahead.

1. **Reproduce.** Find the smallest input, command or test that shows the bug. Run it and read the actual output.
   If you cannot reproduce it, say what you tried; do not "fix" something you have not seen fail.
2. **Locate.** Follow the data from the failing point back to where it first goes wrong (read the code and the callers;
   use `git log -S` / `git blame` on the suspect lines when history helps). Name the file and line.
3. **One hypothesis at a time.** Write it as a sentence ("X is None here because Y runs before Z") and test it with a
   print, a debugger-free assertion or a tiny script. Discard it when the evidence disagrees; do not stack changes.
4. **Fix the cause, not the symptom.** No broad `try/except`, no special case for the failing input, no loosening of a
   check to make it pass. Keep the diff small. If the cause is elsewhere (another module, an external service), say so.
5. **Regression test (red → green).** Write and run the failing regression test *before* applying the fix (do not use
   `git stash` to test after fixing), then apply the fix and re-run it until green. A bug without a test needs a
   one-sentence reason in the summary.
6. **Check the neighbours.** Search for the same pattern elsewhere (`grep`); fix the same defect only where it is the
   same bug, and mention the rest instead of widening the change.

In the summary: the cause in one sentence, how you proved it, the test and its result.
