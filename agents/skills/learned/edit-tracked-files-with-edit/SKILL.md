---
name: edit-tracked-files-with-edit
description: "Use when modifying tracked repository files. Use the edit/Edit tool instead of python or sed scripts in bash so diffs stay clean and reviewable."
metadata:
  lesson_id: "edit-tracked-files-with-edit"
  origin: "transcript-review-2026-12-07"
  pattern: "bash-reads,fix-rounds"
  target_metric: "bash_reads"
---

# Edit tracked files with edit/Edit, not bash scripts

Modifying tracked files via inline `python -c`, `sed -i`, or shell redirections hides formatting mistakes and triggers extra fix rounds.

1. Use the `edit`/`Edit` (or `write`/`Write` for new files) tool for all tracked source, config, and documentation files.
2. Reserve bash for running builds, linters, formatters, code generators, and tests — not for hand-patching tracked files.
3. After editing, check `git diff` to confirm only the intended lines changed.
