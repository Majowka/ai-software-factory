---
name: no-repeat-reads
description: "Use before reading source files in any task that changes or fixes code. Read each range once, note what you need, and do not open the same lines again."
metadata:
  lesson_id: "no-repeat-reads"
  origin: "catalog"
  pattern: "repeat-reads"
  target_metric: "repeat_reads"
---

# Read once

Re-reading the same lines is the most common waste of time in factory runs.

1. Find the place first (lsp tool or `grep -n`), then read one range that is wide enough: the whole function plus its callers' lines, not 20 lines at a time.
2. After reading, note the facts you need (signature, line numbers, the cause) in your answer before the next tool call.
3. Do not open a range again to "check": after an edit, `git diff` shows what changed.
4. Read a file again only when something else changed it (a formatter, a generator) or the earlier output is truncated.
