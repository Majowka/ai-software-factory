#!/usr/bin/env bash
# Test of resume_superseded (agents/reconcile/resume.sh): which newer run of the same issue / PR replaces a planned resume.
# An automatic review of a push (pr-review-agent) answers no request, so it must not cancel the resume of a person's comment run
# that died on an engine limit (2026-12-20: 3 such resumes were dropped). Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail=0
t() { # <name> <expected 0|1> <run>: resume_superseded exit code
  local rc=0
  ( source <(sed -n '/^resume_superseded() {/,/^}/p' "$repo_root/agents/reconcile/resume.sh"); resume_superseded "$3" "$w/runs.jsonl" ) || rc=$?
  if [ "$rc" = "$2" ]; then echo "ok: $1"; else echo "FAIL: $1 (rc $rc, wanted $2)"; fail=1; fi
}
# The fixture goes through resume_prepare (the projection that writes the runs.jsonl resume_superseded reads), so a field the
# projection drops (it once dropped `pipe`) fails the test
row() { jq -cn --arg n "$1" --arg k "$2" --arg c "$3" --arg p "$4" '{name: $n, key: $k, created: $c, pipe: $p}'; }
{
  row fix-1 o/r#1 2026-12-20T22:00:00Z pr-comment-agent
  row auto-review-1 o/r#1 2026-12-20T22:10:00Z pr-review-agent
  row fix-2 o/r#2 2026-12-20T22:00:00Z pr-comment-agent
  row fix-2b o/r#2 2026-12-20T22:10:00Z pr-comment-agent
  row rev-3 o/r#3 2026-12-20T22:00:00Z pr-review-agent
  row rev-3b o/r#3 2026-12-20T22:10:00Z pr-review-agent
  row fix-4 o/r#4 2026-12-20T22:00:00Z pr-comment-agent
  row auto-review-4 o/r#4 2026-12-20T22:05:00Z pr-review-agent
  row fix-4b o/r#4 2026-12-20T22:10:00Z pr-comment-agent
  row fix-5 o/r#5 2026-12-20T22:00:00Z pr-comment-agent
} > "$w/state-runs.jsonl"
mkdir -p "$w/state"; cp "$w/state-runs.jsonl" "$w/state/runs.jsonl"; : > "$w/task-of.txt"
( STATE="$w/state" RS_DIR="$w/rs" TASK_OF_FILE="$w/task-of.txt" CLOSED_FILE="$w/closed.txt"
  mode() { echo observe; }
  source <(sed -n '/^resume_prepare() {/,/^}/p' "$repo_root/agents/reconcile/resume.sh")
  mkdir -p "$RS_DIR"; resume_prepare ) || { echo "FAIL: resume_prepare"; exit 1; }
cp "$w/rs/runs.jsonl" "$w/runs.jsonl"
t "a newer auto review does not replace a comment run's resume" 1 fix-1
t "a newer comment run replaces it" 0 fix-2
t "a newer review replaces the resume of a review" 0 rev-3
t "a newer comment run still replaces it next to a review" 0 fix-4
t "no newer run: resume" 1 fix-5
t "unknown run: not superseded" 1 nope
exit $fail
