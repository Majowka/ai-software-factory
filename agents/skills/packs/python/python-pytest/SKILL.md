---
name: python-pytest
description: "Run and write pytest tests in a Python repository. Use when you change Python code or fix a Python bug: find how the repo runs its tests, run the narrowest tests first, and add a focused test that fails before the fix."
---

# Python and pytest

1. **Find the repository's own way to test.** Look at `.factory/verify.sh`, `Makefile`, `pyproject.toml` (`[tool.pytest]`),
   `pytest.ini`, `tox.ini` and CI files, and follow them (virtualenv, extras, environment variables). Do not guess a different
   runner. Use the interpreter and packages the verify step already prepared; do not install packages unless the task says so (a dependency bump is such a task: see the dependency rule).
2. **Run the narrowest tests first**: one test (`pytest path/to/test_x.py::test_name -x -q`), then its file, then the package.
   The verify step runs the full suite; do not run whole CI shards.
3. **Tests that need a database, network or other services** are marked or skipped in many repos: read the markers and
   conftest first. A skipped test is not a pass. If a needed service is not available, say which tests you could not run.
4. **Write the test for the behaviour, not the implementation.** Put it next to the existing tests of that module, reuse the
   fixtures, and name it after the case (`test_returns_empty_list_when_no_devices`). For a bug fix, write and run the
   failing test before applying the fix, then re-run it after (red → green).
5. **Keep tests deterministic**: no sleeps for synchronisation, no dependence on test order, no real clock, random or network
   unless the existing tests do and have a fixture for it. Use `tmp_path` and `monkeypatch` instead of touching real files or
   environment.
6. Read failures from the top: the first exception and the assertion diff (`-vv`) say more than the last line. Do not
   change an existing assertion to match new behaviour unless the behaviour change is the point of the task; say so then.
