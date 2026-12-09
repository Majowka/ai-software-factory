---
name: python-style
description: "Match the conventions of a Python codebase when you change it. Use when you edit Python code: follow the existing style, types, imports and migrations, keep the public API and data formats stable, and run the repo's linters on what you touched."
---

# Python conventions

- **Follow the file you edit**: its naming, error handling, logging and typing style win over general preference. Check the
  repository's formatter and linter config (`ruff`, `black`, `flake8`, `mypy` in `pyproject.toml` or `setup.cfg`) and run them on
  the files you changed when they are installed; do not reformat code you did not change.
- **Types**: add annotations where the surrounding code has them; do not introduce a type checker's new errors.
- **Imports**: absolute or relative as the package already does; no circular imports (move the shared piece instead); no
  imports inside functions unless the module already does that to avoid a cycle.
- **Public contracts stay stable**: function signatures used by other modules, HTTP/API schemas, message formats and CLI flags
  change only when the task says so, together with their callers and tests. Use LSP `findReferences` (see `navigate-code`) before renaming.
- **Database migrations** (Alembic, Django and the like): a schema change needs a new migration file, never an edit of an
  applied one; keep it reversible when the repo's migrations are, and keep data migrations separate from schema ones.
- **Errors**: raise specific exceptions, no bare `except:`, no swallowing errors to make a test pass; log with the logger the
  module already uses and never log secrets or tokens.
- **Dependencies**: do not add or bump a dependency for a small change; if one is needed, change the lock/requirements file
  the repo uses and say why in the summary.
