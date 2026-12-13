---
name: check-breaking-on-major-upgrade
description: "Use when bumping a major dependency or runtime version. Search the repo for removed classes, renamed symbols, and changed defaults before editing."
metadata:
  lesson_id: "check-breaking-on-major-upgrade"
  origin: "transcript-review-2026-12-07"
  pattern: "gate-fail,fix-rounds"
  target_metric: "gate_fail_rate"
---

# Check breaking changes on major upgrades

When bumping a major version of a framework, library, or runtime:

1. Before editing code, list the breaking changes relevant to this repository: removed classes/functions, renamed imports, and changed defaults (timeouts, strict mode, serialization, auth).
2. Search the whole repository (`grep` or LSP `findReferences`) for every removed or renamed symbol and every implicit default affected by the upgrade.
3. Update all affected call sites and configs in one pass rather than chasing one failing test at a time.
4. Run the narrow tests covering the upgraded area before handing off to verify.
