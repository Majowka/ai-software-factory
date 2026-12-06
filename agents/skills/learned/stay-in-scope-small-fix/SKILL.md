---
name: stay-in-scope-small-fix
description: "Use when the task is size S, a small fix. Keep the change minimal: one cause, one regression test, no refactors or cleanups, one verification pass."
metadata:
  lesson_id: "stay-in-scope-small-fix"
  origin: "catalog"
  pattern: "over-target"
  target_metric: "duration_s"
---

# Keep a small fix small

A size S task should finish in minutes. Time goes to scope that grew, not to the fix.

1. Read the issue once and write down the one change it asks for. Find the code with the lsp tool or one `grep`, not by
   reading files top to bottom.
2. Change only the lines that cause the problem. No renames, reformatting, refactors, dependency or CI edits. If you see
   another problem, mention it in the summary and leave it.
3. Add the single regression test that fails before the fix and passes after it. No extra test suites.
4. Run that test and the tests of the file you touched, once. Fix what fails, then stop: the verify step runs the full gates.
5. If the change grows past a few files, say so in the summary instead of widening the work.
