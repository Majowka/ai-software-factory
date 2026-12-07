---
name: typescript-check
description: "Check and test TypeScript and frontend code: run targeted vitest or jest specs, type-check with tsc --noEmit, lint changed files with eslint, and avoid full production builds."
---

# TypeScript and frontend checks

1. **Find the repository's own scripts.** Inspect `package.json` (`scripts`), `tsconfig.json`, and `.factory/verify.sh`
   or CI files to see which package manager (`npm`, `pnpm`, `yarn`), test runner (`vitest`, `jest`), and linter are used.
   Use the installed dependencies in `node_modules`; do not install packages unless the task is a dependency change.
2. **Run targeted tests first.** Run only the test file or test name covering your change (for example
   `npx vitest run path/to/file.test.ts -t "case"` or `npx jest path/to/file.test.ts -t "case"`). Pass `--run` /
   `--watchAll=false` so the runner exits instead of entering watch mode.
3. **Type-check without emitting.** Run `npx tsc --noEmit` (or the workspace's typecheck script such as `tsc -p tsconfig.json --noEmit`)
   to catch type errors across the project without triggering a slow bundler build.
4. **Lint only the files you changed.** Run `npx eslint <changed files>` (never project-wide formatting or lint across
   untouched files). Fix diagnostics in the lines you touched instead of adding `eslint-disable` or `@ts-ignore` comments.
5. **Avoid full production builds during iteration.** Skip `vite build`, `next build`, `webpack`, or full workspace builds
   unless the task specifically modifies build configuration or bundle output; the verify step runs full builds.
6. **Keep tests deterministic.** Avoid real network calls, arbitrary `setTimeout` sleeps, or brittle snapshot churn;
   mock external boundaries and assert on user-visible behaviour or return values.
