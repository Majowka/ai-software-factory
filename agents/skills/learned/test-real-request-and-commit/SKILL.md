---
name: test-real-request-and-commit
description: "Use when writing or fixing tests for endpoints, services, or persistence. Exercise the real request path and commit/transaction, not an empty mock."
metadata:
  lesson_id: "test-real-request-and-commit"
  origin: "transcript-review-2026-12-07"
  pattern: "gate-fail,fix-rounds"
  target_metric: "fix_rounds"
---

# Test the real request path and commit

Mocking out the handler, router, or database commit hides serialization, validation, and transaction bugs until verify or production.

1. For HTTP endpoints or handlers, drive the test through the real request/router layer (not a direct call with hand-crafted dummy objects).
2. For persistence or state changes, execute the real commit/transaction and assert on the persisted state read back after commit.
3. Mock only external network boundaries you cannot run locally; never replace the unit under test with an empty mock that always succeeds.
