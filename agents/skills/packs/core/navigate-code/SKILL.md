---
name: navigate-code
description: Find and read code in Go, Python and TypeScript with the lsp tool (LSP in Claude Code) instead of sed -n, cat or grep chains. Use before you read a source file larger than about 150 lines or look for who calls or defines a symbol.
---

# Navigate code with lsp, not with the shell

Printing a repository through `sed -n`, `cat`, `head` or `tail` is the most expensive way to work: every call puts a
slice of a file into the context and the next call repeats it. A language server already knows where everything is.
`sed -n`, `nl` and `cat`/`head`/`tail` of a source file (.go, .py, .ts, .tsx, .js) are refused in bash; use the steps below. Pipelines that
filter output (`grep ... | head`, `... | sed -n 1,20p`) and these tools on logs or config files are fine. In Claude Code a longer command runs with
the printing part replaced by a `factory: not run` line; elsewhere a refused command does not run at all, including the other parts of a
compound command (`a; b`, a heredoc). Either way do not retry the print: read the file with `read` and run the rest on its own if it did not run.

## The lsp tool

**Claude Code: the tool is `LSP`, its schema is loaded from the start (there is no ToolSearch). Use it, do not skip it:** `documentSymbol`
before you read a large file, `findReferences` before you change a symbol. A run that edits Go, Python or TypeScript without one LSP call did it the slow way.

Arguments: `operation`, `filePath`, `line`, `character`. **`line` and `character` you send count from 1; the line
numbers in the answer count from 0, so add 1 before you read or edit.** `line` and `character` are required for every
operation, even when it ignores them (send 1 and 1).

| You want | Call | Answer |
|---|---|---|
| The outline of a file (before you read any of it) | `documentSymbol`, the file, line 1, character 1 | every function and method with its start and end line (the whole body); methods are qualified, e.g. `(*Client).PostHeartbeat`; a type gives only its name line |
| Where is it defined | `goToDefinition` with the position of a use | file and line of the definition |
| Who uses it, what breaks if I change it | `findReferences` with the position of the name | every use, in every file |
| Who calls this function | `incomingCalls` (what it calls: `outgoingCalls`) | the calling functions |
| Type or signature | `hover` | the declaration and its doc |
| Which types implement an interface | `goToImplementation` | the implementations |

`workspaceSymbol` returns nothing in this setup: do not use it. To get a position, run one `grep -n 'func Name'` (or
`def name`, `class Name`) and take the line and the column of the name (1-based).

## Procedure

1. Know the file but not the code in it: `documentSymbol` first, then `read` only the range of the symbol you need
   (`offset` = its start line + 1, `limit` = its length).
2. Before you change a function, type or constant: `findReferences`, and read each use that your change touches.
3. Following a call: `goToDefinition` instead of grepping the name through the repository.
4. After you edit a file, a new `documentSymbol` gives the new ranges; do not trust line numbers from before the edit.
5. Read with the `read` tool (`offset`, `limit`), never twice the same range: write down what you learned.
   Several ranges or files: send several `read` calls in the same turn (they run in parallel) instead of one `sed -n` or `cat` chain
   that is refused.
6. Use grep for text that is not a symbol (a log message, a string, a config key, a file name), and for languages
   without a language server (shell, YAML, Markdown).

## Example (Go)

Task: change `(*Client).Big` in `client.go` and update its callers.

1. `documentSymbol` on `client.go`, line 1, character 1 → `(*Client).Big` from line 10 to line 15 in the answer
   (0-based), so lines 11 to 16 of the file.
2. `read client.go` with offset 11, limit 6.
3. `findReferences` with `filePath: client.go`, `line: 11`, `character: 18` (on the name `Big`) → every caller.
4. `read` each caller around the reported line + 1, edit, run the tests.

Four calls and a few dozen lines of context, instead of twenty slices of a 2500-line file.
