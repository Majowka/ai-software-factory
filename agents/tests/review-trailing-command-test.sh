#!/usr/bin/env bash
# `@ai review` as the last words of a comment (tekton/eventlistener-new-issue.yaml, trigger pr-review-request): the regex of the filter on the
# cases that must and must not start a review, and the guard that bots never do (body.sender.type != 'Bot').
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"; f="$here/../tekton/eventlistener-new-issue.yaml"
python3 - "$f" <<'P'
import re, sys, yaml
el = yaml.safe_load(open(sys.argv[1]))
trig = [t for t in el["spec"]["triggers"] if t.get("name") == "pr-review-request-tail"][0]
flt = [p["value"] for i in trig["interceptors"] for p in i.get("params", []) if p["name"] == "filter"][0]
fails = 0
def check(ok, what):
    global fails
    print(("ok   " if ok else "FAIL ") + what); fails += (not ok)
check("body.sender.type != 'Bot'" in flt, "the filter rejects bots (their hints that end in `@ai review` start nothing)")
pats = re.findall(r"matches\('((?:[^'\\]|\\.)*)'\)", flt)
pats = [p.replace("\\\\", "\\").replace("\\z", "\\Z") for p in pats]
def to_py(p):  # RE2 (?i:...) groups and (?i) flags are the same in Python 3.11+
    return p
neg_start = [p for p in pats if p.startswith("^@ai(")][0]
tail = [p for p in pats if p.startswith("\\s@ai")][0]
quote = [p for p in pats if p.startswith("(?i)(?:^|\\n)>")][0]
def fires(b):  # the tail trigger; a comment that starts with @ai is left to the older triggers
    return bool(not re.search(neg_start, b) and re.search(tail, b) and not re.search(quote, b))
for b, want in [("@ai review", 0), ("@ai review check x", 0), ("Poprawione 5 uwag. @ai review", 1), ("x\n@ai Review \n", 1), ("a\n@ai review", 1), ("Fixed. @ai review.", 1),
                ("> @ai review", 0), ("a\n> cytat @ai review", 0), ("hint: `@ai review`", 0), ("@ai fix, then @ai review", 0),
                ("@ai review is the command", 0), ("please @ai reviewer", 0), ("say @ai review now", 0), ("no command", 0)]:
    check(fires(b) == bool(want), f"{'starts' if want else 'does not start'} a review: {b!r}")
sys.exit(1 if fails else 0)
P
