---
name: fix-from-failed-gate
description: "Use when verify reports a red CI gate, or a fix needs a second round. Fix from the first red gate's own output and re-run only the narrow check for it, not the whole suite."
metadata:
  lesson_id: "fix-from-failed-gate"
  origin: "catalog"
  pattern: "fix-rounds,gate-fail"
  target_metric: "fix_rounds"
---

# Fix from the first red gate

Use this only after a verify round came back red. Otherwise ignore it.

1. Open the CI gates table (`/workspace/out/ci-gates.md`) and take the **first** red gate (`:x:`). The table is only a summary: read that gate's
   output lines in `/workspace/verify.log` (or the log tail in the prompt), not the whole log.
2. Reproduce it with the narrowest command: the failing test file or directory, run the way the repository runs its tests
   (see how tests run here). Do not run whole CI shards or full suites: verify does that.
3. Fix the cause that output shows, with one change per round. Leave the other gates alone until this one is green.
4. Re-run only that narrow command until it passes, then stop and let verify run all gates again.
5. If the same gate fails again with the same message, your hypothesis was wrong: re-read the output and diagnose again.
   Do not patch around the check, skip it or loosen it.
Report in your final message which gate was red, the command you ran and its result (do not write `.agent-summary.md`
during a fix round; verify removes it).
