#!/usr/bin/env bash
# docs_only_change (regression-test.sh): a bug fix of documentation only needs no regression test.
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
fail() { echo "FAIL: $*"; exit 1; }
eval "$(sed -n '/^docs_only_change() {$/,/^}$/p' "$repo_root/agents/agent-config/regression-test.sh" | tr -d '\r')"
yes_() { printf '%s\n' "$@" | docs_only_change || fail "documentation only: $*"; }
no_() { printf '%s\n' "$@" | docs_only_change && fail "not documentation only: $*"; return 0; }
yes_ docs/users/04-panel-navigation.md docs/users/05-system-settings.md
yes_ README.md docs/img/a.png
no_ docs/a.md backend/app/main.py
no_ requirements.txt
no_ frontend/public/logo.png
no_ ""
no_ AGENTS.md
no_ docs/CLAUDE.md
no_ .claude/commands/fix.md
no_ agents/skills/x/SKILL.md
no_ docs/prompts/review.md
no_ README.md .github/pull_request_template.md
echo "regression docs only OK"
