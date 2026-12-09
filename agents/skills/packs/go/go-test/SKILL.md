---
name: go-test
description: "Build, test and change Go code. Use when you edit .go files or a Go module (go.mod, possibly in a subdirectory): find the module, run go vet and the narrowest go test first, keep tests deterministic, and respect the repo's formatting."
---

# Go modules and tests

0. **Navigate with `lsp` (gopls)**, not with `sed -n` or grep chains: `documentSymbol` for a file's outline, `findReferences`
   before you change a signature, `goToImplementation` for an interface (see the `navigate-code` skill).
1. **Find the module.** `go.mod` can be in a subdirectory (for example `bridge-go/`): run Go commands from the directory that holds
   the `go.mod` of the files you changed (`cd <module> && go test ./...`), not from the repository root.
2. **Run the narrowest check first**: `go test ./path/to/pkg -run TestName -count=1`, then the package, then `go vet ./...`.
   The verify step runs the full suite; do not run whole CI shards or long integration tests unless the task needs them. Use
   `-count=1` so a cached result is not mistaken for a pass, and `-race` when you touched concurrent code and it is cheap.
3. **Read the repository's own way** (`Makefile`, `.factory/verify.sh`, CI files): build tags, environment variables, required
   services. Tests behind a tag or that need a service are not a pass when they did not run; say which you could not run.
4. **Format and vet**: run `gofmt -l <dir>` (or `goimports` if the repo uses it) on what you changed and fix what it lists;
   do not reformat files you did not change.
5. **Tests**: table-driven where the neighbours are, `t.Helper()` in helpers, `t.TempDir()` instead of fixed paths, no
   `time.Sleep` for synchronisation (use channels, contexts or the repo's fake clock), no dependence on test order or on the
   network. For a bug fix, write and run the failing regression test before applying the fix (red → green).
6. **Errors and concurrency**: return errors instead of panicking, wrap with `%w`, check every returned error; pass a
   `context.Context` as the first parameter the way the surrounding code does; close what you open (`defer`); every goroutine
   you start has a way to stop.
7. **Dependencies**: do not add or bump a module for a small change; if you must, run `go mod tidy` in that module only and
   say why.
