#!/usr/bin/env bash
# Tests of the `@ai` mention in the CEL filters of tekton/eventlistener-new-issue.yaml (issue #74): every trigger that
# reads a comment or review body must match `@ai` as a whole word, so a mention of another account that starts with
# "ai" (`@aidevops`, `@aibot`) never starts a run. The regexes are checked with Python `re` (the same syntax as the
# RE2 subset the filters use); a prefix check (`startsWith('@ai')`) is refused outright.
# Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 - "$repo_root/tekton/eventlistener-new-issue.yaml" <<'PY'
import re, sys, yaml

fails = 0
def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += 0 if cond else 1

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "EventListener"]
filters = []
for el in docs:
    for trig in el["spec"]["triggers"]:
        for ic in trig.get("interceptors", []):
            for p in ic.get("params", []):
                if p["name"] == "filter" and "@ai" in p["value"]:
                    filters.append((trig["name"], p["value"]))
check("found the @ai triggers", len(filters) >= 5)

for name, f in filters:
    check(f"{name}: no prefix check startsWith('@ai')", not re.search(r"startsWith\('@ai", f))
    # CEL string literal -> regex: '\\s' in the YAML is \s for RE2
    pats = [m.replace("\\\\", "\\") for m in re.findall(r"\.matches\('([^']*@ai[^']*)'\)", f)]
    check(f"{name}: has an @ai regex", bool(pats))
    for pat in pats:
        for text in ("@aidevops approve issue 12", "@aibot hi", "@ai_x review", "hi @aidevops review"):
            check(f"{name}: {pat!r} ignores {text!r}", re.search(pat, text) is None)
    # a trigger without a subcommand still answers a plain `@ai ...`
    plain = [p for p in pats if not re.search(r"triage|review", p)]
    for pat in plain:
        for text in ("@ai please fix", "@ai", "@ai\nsecond line"):
            check(f"{name}: {pat!r} matches {text!r}", re.search(pat, text) is not None)

print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
PY
