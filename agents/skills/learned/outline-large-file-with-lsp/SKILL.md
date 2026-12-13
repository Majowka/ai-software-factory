---
name: outline-large-file-with-lsp
description: "Use before reading or editing a large source file (>150 lines). Call LSP documentSymbol first to get exact symbol line ranges instead of slicing."
metadata:
  lesson_id: "outline-large-file-with-lsp"
  origin: "transcript-review-2026-12-07"
  pattern: "bash-reads,repeat-reads"
  target_metric: "bash_reads"
---

# Outline large files with LSP first

Before reading or editing a Go, Python, or TypeScript file larger than ~150 lines:

1. Call `LSP` with `operation: documentSymbol` (`line: 1`, `character: 1`) to get the exact start and end lines of every function, method, and type.
2. Read only the target symbol's line range once (remember: LSP answers are 0-based, so add 1 for `Read` offset).
3. Use `findReferences` before changing a symbol signature or behavior instead of scanning files with repeated reads or grep chains.
