#!/usr/bin/env python3
"""Writes the reserved `@ai` command pattern (agents/reconcile/reserved-command.sh, RESERVED_CMD_RE) into the CEL
filters of tekton/eventlistener-new-issue.yaml. The pattern is the only CEL regex there that starts with \\A@ai; every
use of it is replaced. `--check` only compares (exit 1 on a difference), used by agents/tests/commands-test.sh.
Usage: python3 tekton/gen-reserved-command.py [--check]"""
import os, re, sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
src = open(os.path.join(root, "agents/reconcile/reserved-command.sh")).read()
pattern = re.search(r"^RESERVED_CMD_RE='([^']*)'$", src, re.M).group(1)
cel = pattern.replace("\\", "\\\\")  # a CEL string literal: every backslash doubled
path = os.path.join(root, "tekton/eventlistener-new-issue.yaml")
old = open(path).read()
new, n = re.subn(r"matches\('\\\\A@ai[^']*'\)", lambda m: "matches('%s')" % cel, old)
if n != 3:
    sys.exit("expected 3 uses of the reserved pattern (issue-comment, pr-conversation-comment, wake), found %d" % n)
if "--check" in sys.argv:
    sys.exit(0 if new == old else "eventlistener-new-issue.yaml is not generated from reserved-command.sh: run tekton/gen-reserved-command.py")
open(path, "w").write(new)
