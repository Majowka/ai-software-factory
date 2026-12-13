#!/usr/bin/env python3
import json, os, re, subprocess, sys
repo, start, out = sys.argv[1], sys.argv[2], sys.argv[3]
title_file = sys.argv[4] if len(sys.argv) > 4 else ""
def git(*a):
    r = subprocess.run(["git", "-C", repo, *a], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None
def ver(spec):
    spec = str(spec).rsplit("@", 1)[-1]   # npm:pkg@5 -> 5; a range keeps its first (lower) bound
    m = re.search(r"(\d+)(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?", str(spec))
    return tuple(int(g) if g and g.isdigit() else 0 for g in m.groups()) if m else None
SECTIONS = ("dependencies", "devDependencies", "peerDependencies", "optionalDependencies")
def pkg_deps(text):
    d = json.loads(text)
    return {(s, k): v for s in SECTIONS for k, v in (d.get(s) or {}).items()}
def req_deps(text):
    res = {}
    for line in text.splitlines():
        m = re.match(r"\s*([A-Za-z0-9_.\-\[\]]+)\s*(==|>=|~=|<=|>)\s*([0-9][^\s,;#]*)", line)
        if m: res[("req", m.group(1).lower())] = m.group(3)
    return res
found = []
try:
    names = (git("diff", "--name-only", start) or "").split()
    restore = set()
    for f in names:
        base = os.path.basename(f)
        if base == "package.json": parse = pkg_deps
        elif re.fullmatch(r"requirements[^/]*\.txt", base): parse = req_deps
        else: continue
        old = git("show", f"{start}:{f}")
        try: new = open(os.path.join(repo, f)).read()
        except OSError: continue
        if old is None: continue
        try: o, n = parse(old), parse(new)
        except Exception: continue   # one unparsable file must not disable the guard for the others
        for k, ov in o.items():
            nv = n.get(k)
            if nv is None: continue
            a, b = ver(ov), ver(nv)
            if a and b and b < a:
                found.append(f"{f}: {k[1]} {ov} -> {nv}"); restore.add(f)
    for f in sorted(restore):
        d = os.path.dirname(f)
        files = [f]
        if os.path.basename(f) == "package.json":
            files += [x for x in (os.path.join(d, "package-lock.json"), os.path.join(d, "npm-shrinkwrap.json")) if x in names]
        subprocess.run(["git", "-C", repo, "checkout", start, "--", *files], capture_output=True)
    if found:
        os.makedirs(out, exist_ok=True)
        msg = "The agent lowered a dependency version on a dependency pull request (" + "; ".join(found[:6]) + "): reverted, a person decides. The pull request must keep the version it bumps to; if the cause is a peer conflict (another package requires an older range) the answer of the agent should say so: package X requires Y."
        open(os.path.join(out, "needs-human"), "w").write(msg[:600] + "\n")
        open(os.path.join(out, "no-auto-merge"), "w").close()
        open(os.path.join(out, "dep-hold"), "w").close()   # verify-build clears no-auto-merge at its start and restores it from this
        print("dep-downgrade-guard: " + msg)
except Exception as e:
    print(f"dep-downgrade-guard: skipped ({e})", file=sys.stderr)
# Second check (mm #7179, run after the downgrade): an EARLIER run already lowered the bump, so this run changes nothing and the diff check above
# stays silent. The target comes from the pull request title ("Update dependency typescript to v7", "bump x from 1 to 2.3"): a package.json on the
# head that holds that package LOWER than the target means the pull request does not carry its bump (needs-human, nothing is changed here).
# Limits: only the MAJOR is compared (a minor-level downgrade such as ^5.2.2 against "to 5.9" is not caught; a same-major caret range counts as
# compatible), and lock files and companion packages are not looked at.
try:
    title = open(title_file).read() if title_file and os.path.isfile(title_file) else ""
    m = re.search(r"(?i)\b(?:update|bump|upgrade)\s+(?:dependency\s+)?(@?[\w.\-]+(?:/[\w.\-]+)?)\s+(?:from\s+\S+\s+)?to\s+(?:v|\^|~)?(\d+(?:\.\d+){0,2})", title)
    if m and not found:   # the diff check above already reported
        pkg, tv = m.group(1), m.group(2)
        target = tuple(int(x) for x in tv.split("."))
        low = []
        for f in (git("ls-files", "--", "package.json", "**/package.json") or "").split():
            if "node_modules" in f.split("/"): continue
            try: deps = pkg_deps(open(os.path.join(repo, f)).read())
            except Exception: continue
            for (sec, k), v in deps.items():
                if k != pkg or sec == "peerDependencies": continue   # a peer range (>=4.5) is a promise to users, not the version the repository builds with
                if str(v).strip().startswith((">", "<")): continue    # open-ended range: not comparable to a target
                cur = ver(v)
                if cur and cur[0] < target[0]:   # the major only: a caret range (^7.0.0) already allows 7.0.1
                    low.append(f"{f}: {k} {v}")
        if low:
            os.makedirs(out, exist_ok=True)
            msg = f"Not fixable: peer conflict or an earlier fix lowered the bump: the pull request title says {pkg} to {tv}, but the head still has " + "; ".join(low[:5]) + ". A person decides (check which package requires the older range)."
            nh = os.path.join(out, "needs-human")
            if not os.path.exists(nh):   # keep a note the agent already wrote in this run
                open(nh, "w").write(msg[:600] + "\n")
            open(os.path.join(out, "no-auto-merge"), "w").close()
            open(os.path.join(out, "dep-hold"), "w").close()
            print("dep-downgrade-guard: " + msg)
except Exception as e:
    print(f"dep-downgrade-guard: head check skipped ({e})", file=sys.stderr)
