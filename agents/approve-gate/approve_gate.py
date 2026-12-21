#!/usr/bin/env python3
"""approve-gate of the PR reviewer (pr-review-agent). Built into the agent image (pinned by digest in gitops), not into a
ConfigMap: what decides an approval must not change with a pull request or an agent-config edit.

  approve_gate.py classify --repo R --pr N --base-sha S --head-sha H --clone DIR --diff FILE --review-json FILE --out gate.json
  approve_gate.py classify --preview ...     class only (API list and allowlist), for the context of the agent
  approve_gate.py advice   --gate gate.json --review-json FILE --findings FILE --repo R --clone DIR --out advice.md

Class of a pull request (stronger wins, B > C > A):
  A  every changed file (filename and previous_filename) is on the allowlist .github/factory-allowlist of the base commit;
     an approval is possible when all the deterministic checks below pass
  B  a changed file is on the fixed list of protected paths (below): a recommendation for a person, never an approval
  C  anything else: an ordinary review, no approval
Default-allow repositories (env REVIEW_DEFAULT_ALLOW_REPOS, set by the operator in review.env): no allowlist is needed. Every
change without a protected path is class A, except a path matched by a line of .github/factory-exclude (base tip; globs as in
the allowlist), which makes the change class C. Protected paths stay class B. Unreadable exclusions fail closed (class B).
Deterministic approve checks (approve_ok): class A, file list from the API complete (fail-closed on an error or 3000 files),
no symlink / submodule / mode change / binary in `git diff --raw`, at most 300 changed lines and 10 files, the agent declared
(`checked` in review.json) every changed file, no secret pattern in the added lines.
Standard library only; gh (GH_TOKEN) is the only way to the API.
"""
import argparse
import base64
import hashlib
import tempfile
import urllib.parse
import json
import os
import re
import subprocess
import sys

MAX_LINES = 300
MAX_FILES = 10
ADVICE_MAX_LINES = 500


def limits(repo):
    """(max lines, max files) of an approval. Fixed 300/10 unless the operator raises them for a repository in review.env
    (REVIEW_LIMITS="owner/repo:lines:files ..."); a malformed entry is ignored (the fixed limits stay: fail-closed)."""
    for ent in os.environ.get("REVIEW_LIMITS", "").split():
        m = re.fullmatch(r"([^:\s]+):(\d{1,5}):(\d{1,4})", ent)
        if m and m.group(1).lower() == (repo or "").lower():
            return max(MAX_LINES, int(m.group(2))), max(MAX_FILES, int(m.group(3)))
    return MAX_LINES, MAX_FILES
API_FILES_CAP = 3000
ADVICE_MAX_BYTES = 2000
MARKER = "<!-- factory:advice -->"
PENDING_WORD = "still running"  # review-publish.sh waits and asks again while the reason has this word

# Protected paths (class B), compared in lower case. (prefix, what it controls)
B_PREFIXES = [
    (".github/", "workflows, CODEOWNERS, rulesets, the allowlist of this gate"),
    ("tekton/", "pipelines, tasks and triggers of the factory"),
    ("agents/", "agent image, configuration, skills and scripts that hold the App key"),
    ("apps/ai-factory/", "deployment of the factory in the cluster (pins)"),
    ("workers/", "Cloudflare Workers (relay, webhook entry)"),
    ("noc/", "monitoring and alerting"),
    ("scripts/", "scripts that people and agents run with credentials"),
    ("terraform/", "infrastructure as code"),
    ("ans_", "Ansible inventory, playbooks and vault"),
    ("infragraph/", "infrastructure graph tooling"),
    ("secrets/", "secrets and their templates"),
    ("policy/", "policy"),
    ("policies/", "policy"),
    ("tailscale/", "Tailscale ACL"),
    ("deploy/", "deployment manifests"),
    ("install/", "installation scripts"),
    (".factory/", "configuration of the factory for this repository (read from the default branch)"),
    (".claude/", "instructions and settings of Claude Code"),
    (".agents/", "instructions of agents"),
    ("docs/runbooks/", "runbooks that agents follow"),
    ("docs/gotchas/", "rules that agents follow"),
    ("docs/conventions/", "conventions that agents follow"),
    ("docs/obsidian-wiki/", "wiki that agents read"),
    ("todo/", "task lists that agents read"),
]
# Narrow exemptions from class B (Kamil approved 2026-12-06: "bot approves and auto-merges factory PRs"). Fixed in the image on
# purpose: what widens the approve must not change with a pull request. The gate itself, the review gate, tekton/, the image,
# configmap-agent-config and the reconcile scripts stay class B (a person approves) so the bot never approves its own mechanism.
# A path here is treated as allowlisted (class A when every other check passes); the independent review has no blocker/major.
EXEMPT_FROM_B = {
    "majowka/ai-software-factory": [
        "agents/skills/", "agents/run-status/", "agents/canary/", "agents/learner/", "agents/standing/",
    ],
}
# agents/tests/ is not exempt at all: guard tests and the required `tests` check must not be weakened by an approved PR.
# The reviewer's own instructions stay protected too (the reviewer must not approve a rewrite of itself).
EXEMPT_DENY_PREFIXES = ("agents/skills/code-review/",)
# gitops pins: the only file and the only change allowed (a 40-hex ref swap of a factory kustomize base, or the 40-hex newTag of the factory-agent image entry), the new commit must be
# already on the default branch of ai-software-factory (merged after its own review) and a descendant of the old one.
PIN_REPOS = {"majowka/gitops": ("apps/ai-factory/manifests/kustomization.yaml", "Majowka/ai-software-factory")}
PIN_LINE_RE = re.compile(r"^\s*- https://github\.com/Majowka/ai-software-factory//([A-Za-z0-9_./\-]+)\?ref=([0-9a-f]{40})\s*$")
# the image tag of the agent (a factory commit too): the same swap rule as a ref, the only other line a pin may change
NEWTAG_ENTRY_RE = re.compile(r"^\s*- name:\s*ghcr\.io/majowka/factory-agent\s*$")
NEWTAG_RE = re.compile(r"^\s*newTag:\s*([0-9a-f]{40})\s*(#.*)?$")

B_BASENAMES = [
    ("claude.md", "instructions of Claude Code"),
    ("agents.md", "instructions of agents"),
    (".mcp.json", "MCP servers of agents"),
    ("opencode.json", "settings of OpenCode"),
    ("todo.md", "task list that agents read"),
]
B_CONTAINS = [("vault", "vault of Ansible"), ("acl.hujson", "Tailscale ACL"), (".hujson", "Tailscale ACL")]

SECRET_RES = [
    re.compile(r"sk-ant-[A-Za-z0-9_\-]{10,}"), re.compile(r"\bsk-[A-Za-z0-9]{20,}"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"), re.compile(r"github_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"), re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\bxox[abprs]-[A-Za-z0-9\-]{10,}"), re.compile(r"[A-Za-z0-9+/]{60,}={0,2}"),
]


def gh(*args, check=True):
    p = subprocess.run(["gh", *args], capture_output=True, text=True)
    if p.returncode != 0 and check:
        raise RuntimeError(f"gh {' '.join(args[:3])}: {p.stderr.strip()[:200]}")
    return p


def is_exempt(repo, path):
    low = (path or "").lower()
    if not repo or low.startswith(EXEMPT_DENY_PREFIXES) or ".." in low.split("/"):
        return False
    return any(low.startswith(x) for x in EXEMPT_FROM_B.get(repo.lower(), []))


def pin_change_ok(repo, names, diff_text, gh_fn=None):
    """gitops pin: only the pin file, every removed line paired with an added line that differs in the 40-hex ref of a factory base or in the 40-hex agent newTag only,
    new commit reachable from the default branch of the factory repo and ahead of the old one. Returns (ok, reason)."""
    spec = PIN_REPOS.get((repo or "").lower())
    if not spec:
        return False, "not a pin repository"
    path, src = spec
    if set(names) != {path}:
        return False, "not only the pin file"
    gh_fn = gh_fn or gh
    rem, add, rem_prev, add_prev = [], [], [], []
    started, prev_old, prev_new = False, "", ""  # the line before in the old file / in the new file
    for ln in diff_text.splitlines():
        if ln.startswith("@@"):
            started, prev_old, prev_new = True, "", ""
            continue
        if not started:  # file headers only; a content line such as "----" (a removed YAML "---") must count
            continue
        if ln.startswith("-"):
            rem.append(ln[1:]); rem_prev.append(prev_old); prev_old = ln[1:]
        elif ln.startswith("+"):
            add.append(ln[1:]); add_prev.append(prev_new); prev_new = ln[1:]
        else:
            prev_old = prev_new = ln[1:]
    if not rem or len(rem) != len(add):
        return False, "removed and added lines do not pair"
    for r, a, before, before_new in zip(rem, add, rem_prev, add_prev):
        mr, ma = PIN_LINE_RE.match(r), PIN_LINE_RE.match(a)
        if mr and ma and mr.group(1) == ma.group(1):
            new, old = ma.group(2), mr.group(2)
        else:
            tr, ta = NEWTAG_RE.match(r), NEWTAG_RE.match(a)
            if not tr or not ta:
                return False, "a changed line is not a ref swap of a factory base or a newTag swap"
            # only the tag of the agent image entry: same indentation, directly under its `- name:` line (a tag moved to
            # another entry, such as the reviewer's, would leave the agent on :latest)
            ind = lambda x: len(x) - len(x.lstrip())
            if (ind(r) != ind(a) or not NEWTAG_ENTRY_RE.match(before) or ind(r) != ind(before) + 2
                    or not NEWTAG_ENTRY_RE.match(before_new) or ind(a) != ind(before_new) + 2):
                return False, "the newTag line is not the tag of the factory-agent image entry"
            new, old = ta.group(1), tr.group(1)
        up = gh_fn("api", f"repos/{src}/compare/{old}...{new}", "--jq", ".status", check=False)
        if up.returncode != 0 or up.stdout.strip() not in ("ahead", "identical"):
            return False, f"{new[:7]} is not ahead of {old[:7]}"
        br = gh_fn("api", f"repos/{src}", "--jq", ".default_branch", check=False)
        on_master = gh_fn("api", f"repos/{src}/compare/{new}...{br.stdout.strip() or 'master'}", "--jq", ".status", check=False)
        if on_master.returncode != 0 or on_master.stdout.strip() not in ("ahead", "identical"):
            return False, f"{new[:7]} is not on the default branch of {src}"
    return True, ""


def b_reason(path, repo=""):
    """Why a path is protected (class B), or None."""
    if is_exempt(repo, path):
        return None
    low = path.lower()
    for prefix, why in B_PREFIXES:
        if low.startswith(prefix):
            return why
    base = low.rsplit("/", 1)[-1]
    for name, why in B_BASENAMES:
        if base == name:
            return why
    if "/.claude/" in "/" + low or "/.agents/" in "/" + low:
        return "instructions of agents"
    for part, why in B_CONTAINS:
        if part in base or part in low.split("/")[0]:
            return why
    if "/" not in low and low.endswith(".md"):
        return "documentation in the root that agents read"
    return None


def literal_prefix(pattern):
    m = re.search(r"[*?\[]", pattern)
    return pattern if not m else pattern[: m.start()]


def pattern_regex(pattern):
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**", i):
            out += ".*"; i += 2
        elif pattern[i] == "*":
            out += "[^/]*"; i += 1
        elif pattern[i] == "?":
            out += "[^/]"; i += 1
        else:
            out += re.escape(pattern[i]); i += 1
    return re.compile("^" + out + r"\Z", re.S)


def parse_allowlist(text):
    """-> (patterns, errors). A pattern: full path or glob (* in a segment, ** over directories), case sensitive."""
    patterns, errors = [], []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("/") or ".." in line.split("/") or "\\" in line:
            errors.append(f"{line}: absolute path or '..'"); continue
        if line.startswith("**") or line.startswith("*"):
            errors.append(f"{line}: wildcard in the root"); continue
        lp = literal_prefix(line).lower()
        clash = None
        for prefix, _ in B_PREFIXES:
            if lp.startswith(prefix) or prefix.startswith(lp):
                clash = prefix
                break
        if clash is None and b_reason(line) is not None and "*" not in line and "?" not in line:
            clash = line
        if clash is None and "/" not in lp.rstrip("/") and re.search(r"[*?]", line) and "/" not in line:
            clash = "root"
        if clash is None and re.search(r"(^|/)\*[^/]*\.md$", line) is None and re.search(r"claude|agents|vault|\.mcp|opencode|hujson", line, re.I):
            clash = "name of a protected file"
        if clash is not None:
            errors.append(f"{line}: covers protected path {clash}"); continue
        patterns.append(line)
    return patterns, errors


def on_allowlist(path, patterns):
    return any(pattern_regex(p).match(path) for p in patterns)


def parse_stream(text):
    """A stream of JSON values (one per line from gh, possibly pretty-printed)."""
    out, dec, i = [], json.JSONDecoder(), 0
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            return out
        obj, i = dec.raw_decode(text, i)
        out.append(obj)


def fetch_files(repo, pr):
    p = gh("api", "--paginate", f"repos/{repo}/pulls/{pr}/files?per_page=100", "--jq",
           ".[] | {filename, previous_filename, status, additions, deletions}")
    files = parse_stream(p.stdout)
    if len(files) >= API_FILES_CAP:
        raise RuntimeError(f"{len(files)} files: the API list may be cut")
    return files


def allowlist_ref(repo, pr):
    """The allowlist is read from the CURRENT tip of the PR's base branch, not from the PR's own base.sha: a pull request that is
    behind its base (rulesets without strict checks) keeps the base.sha of the time it was opened and would not see an allowlist
    merged since. The tip is a commit of the protected branch (a person merged it), never of the PR. Unreadable raises (class B)."""
    ref = gh("api", f"repos/{repo}/pulls/{pr}", "--jq", ".base.ref").stdout.strip()
    sha = gh("api", f"repos/{repo}/commits/{urllib.parse.quote(ref, safe='')}", "--jq", ".sha").stdout.strip()
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise RuntimeError(f"tip of {ref} unreadable")
    return sha


def fetch_allowlist(repo, base_sha):
    p = gh("api", "-H", "Accept: application/vnd.github.raw", f"repos/{repo}/contents/.github/factory-allowlist?ref={base_sha}", check=False)
    if p.returncode != 0:
        if "404" in p.stderr or "Not Found" in p.stderr:
            return ""
        raise RuntimeError("allowlist unreadable: " + p.stderr.strip()[:120])
    return p.stdout


def diff_modes(clone, base_sha, head_sha):
    """Reasons against an approval from git itself: symlinks, submodules, mode changes, binaries."""
    reasons = []
    g = ["git", "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null", "-c", "safe.directory=*", "-C", clone]
    raw = subprocess.run(g + ["diff", "--raw", "--no-renames", "--no-ext-diff", "--no-textconv", "-z", f"{base_sha}...{head_sha}"],
                         capture_output=True)
    if raw.returncode != 0:
        raise RuntimeError("git diff --raw failed: " + raw.stderr.decode(errors="replace")[:150])
    parts = raw.stdout.decode(errors="replace").split("\0")
    i = 0
    while i + 1 < len(parts) and parts[i].startswith(":"):
        meta = parts[i][1:].split(" ")
        path = parts[i + 1]
        old, new = meta[0], meta[1]
        if "120000" in (old, new):
            reasons.append(f"{path}: symlink")
        elif "160000" in (old, new):
            reasons.append(f"{path}: submodule")
        elif old != "000000" and new != "000000" and old != new:
            reasons.append(f"{path}: mode change {old} -> {new}")
        i += 2
    num = subprocess.run(g + ["diff", "--numstat", "--no-renames", "--no-ext-diff", "--no-textconv", "-z", f"{base_sha}...{head_sha}"],
                         capture_output=True)
    if num.returncode != 0:
        raise RuntimeError("git diff --numstat failed")
    for rec in num.stdout.decode(errors="replace").split("\0"):
        if rec.startswith("-\t-\t"):
            reasons.append(f"{rec[4:]}: binary file")
    return reasons


def git_names(clone, base_sha, head_sha):
    """Changed paths of the reviewed commit itself (not the live API list)."""
    g = ["git", "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null", "-c", "safe.directory=*", "-C", clone]
    p = subprocess.run(g + ["diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-textconv", "-z", f"{base_sha}...{head_sha}"],
                       capture_output=True)
    if p.returncode != 0:
        raise RuntimeError("git diff --name-only failed: " + p.stderr.decode(errors="replace")[:150])
    return {n for n in p.stdout.decode(errors="replace").split("\0") if n}


def git_numstat(clone, base_sha, head_sha):
    """Changed lines and files of the reviewed commit itself."""
    g = ["git", "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null", "-c", "safe.directory=*", "-C", clone]
    p = subprocess.run(g + ["diff", "--numstat", "--no-renames", "--no-ext-diff", "--no-textconv", "-z", f"{base_sha}...{head_sha}"],
                       capture_output=True)
    if p.returncode != 0:
        raise RuntimeError("git diff --numstat failed: " + p.stderr.decode(errors="replace")[:150])
    lines = files = 0
    for rec in p.stdout.decode(errors="replace").split("\0"):
        if not rec:
            continue
        add, dele, _ = (rec.split("\t", 2) + ["", ""])[:3]
        files += 1
        lines += (int(add) if add.isdigit() else 0) + (int(dele) if dele.isdigit() else 0)
    return lines, files


def added_lines(diff_text):
    """Added content lines. A `+++` line is a file header only right after a `--- ` line outside a hunk: an added
    line `++x` shows as `+++x` in a hunk and is still content (and so is every `+` line when headers are missing)."""
    out, in_hunk, prev = [], False, ""
    for l in diff_text.splitlines():
        if l.startswith("diff --git "):
            in_hunk = False
        elif l.startswith("@@"):
            in_hunk = True
        elif not in_hunk and l.startswith("+++ ") and prev.startswith("--- "):
            pass  # file header
        elif l.startswith("+"):
            out.append(l[1:])
        prev = l
    return out


def secret_hits(diff_text):
    hits = 0
    for line in added_lines(diff_text):
        if any(r.search(line) for r in SECRET_RES):
            hits += 1
    return hits


def default_allow(repo):
    return bool(repo) and f" {repo.lower()} " in f" {' '.join(os.environ.get('REVIEW_DEFAULT_ALLOW_REPOS', '').lower().split())} "


def parse_excludes(text):
    """Exclusion globs of a default-allow repository: any non-comment line (a root wildcard is fine here, an exclusion only narrows)."""
    out = []
    for raw in text.splitlines():
        line = raw.strip()
        if line and not line.startswith("#") and not line.startswith("/") and ".." not in line.split("/") and "\\" not in line:
            out.append(line)
    return out


def fetch_excludes(repo, base_sha):
    p = gh("api", "-H", "Accept: application/vnd.github.raw", f"repos/{repo}/contents/.github/factory-exclude?ref={base_sha}", check=False)
    if p.returncode != 0:
        if "404" in p.stderr or "Not Found" in p.stderr:
            return ""
        raise RuntimeError("exclusions unreadable: " + p.stderr.strip()[:120])
    return p.stdout


def decide_class(names, patterns, has_files=True, default_allow_mode=False, excludes=(), repo=""):
    """Class of a change from its paths and the validated allowlist patterns: B when any path is protected, A when every
    path is on the allowlist, else C. One definition for classify and for the diff gate (factory_gate_reasons)."""
    if any(b_reason(n, repo) for n in names):
        return "B"
    if default_allow_mode:
        if has_files and not any(on_allowlist(n, list(excludes)) for n in names):
            return "A"
        return "C"
    if has_files and (patterns or repo) and all(on_allowlist(n, patterns) or is_exempt(repo, n) for n in names):
        return "A"
    return "C"


def normalize_path(path):
    """A changed path from stdin: no surrounding whitespace and no leading `./` (git may not add one, a caller can)."""
    path = path.strip()
    while path.startswith("./"):
        path = path[2:]
    return path


def gate_paths(names, fetch_text, repo="", fetch_exclude=None):
    """Class of the paths of a change that is not a pull request yet (publish, before git commit), for the diff gate:
    {"class": A|B|C, "error": str|None}. Same rules as classify: a default-allow repository (REVIEW_DEFAULT_ALLOW_REPOS)
    needs no allowlist and its .github/factory-exclude decides class C (fetch_exclude), protected paths stay class B;
    otherwise the allowlist text comes from fetch_text() (base branch). A text that cannot be read is class B
    (fail-closed), as in classify."""
    names = sorted({p for p in (normalize_path(n) for n in names) if p})
    da = default_allow(repo)
    try:
        if da:
            if fetch_exclude is None:
                raise RuntimeError("exclusions of a default-allow repository were not provided")
            patterns, _ = [], []
            excl = parse_excludes(fetch_exclude())
        else:
            patterns, _ = parse_allowlist(fetch_text())
            excl = []
    except Exception as e:
        return {"class": "B", "error": str(e)[:120]}
    return {"class": decide_class(names, patterns, bool(names), da, excl), "error": None}


def factory_commits(repo, pr, bot=None):
    """Short shas of commits of the PR written or committed by the factory's own App. The factory must not approve code it
    wrote itself (e.g. `@ai fix` pushed to a person's PR); an unreadable list raises (fail-closed in the caller)."""
    bot = bot or BOT_LOGIN
    p = gh("api", "--paginate", f"repos/{repo}/pulls/{pr}/commits?per_page=100", "--jq",
           ".[] | {sha, author: .author.login, committer: .committer.login}")
    return [c["sha"][:8] for c in parse_stream(p.stdout) if bot in (c.get("author"), c.get("committer"))]


def classify(a):
    res = {"class": "C", "approve_ok": False, "reasons": [], "files": [], "b_files": [], "lines": 0, "n_files": 0,
           "checked": 0, "allowlist_errors": [], "error": None}
    try:
        files = fetch_files(a.repo, a.pr)
        names = []
        for f in files:
            names.append(f["filename"])
            if f.get("previous_filename"):
                names.append(f["previous_filename"])
        res["files"] = sorted(set(names))
        res["n_files"] = len(files)
        res["lines"] = sum(int(f.get("additions") or 0) + int(f.get("deletions") or 0) for f in files)
        b = []
        for n in res["files"]:
            why = b_reason(n, a.repo)
            if why:
                b.append({"path": n, "controls": why})
        res["b_files"] = b
        ref = allowlist_ref(a.repo, a.pr)
        da = default_allow(a.repo)
        patterns, errors = ([], []) if da else parse_allowlist(fetch_allowlist(a.repo, ref))
        res["allowlist_errors"] = errors
        excl = parse_excludes(fetch_excludes(a.repo, ref)) if da else []
        res["class"] = decide_class(res["files"], patterns, bool(files), da, excl, a.repo)
        if res["class"] == "B" and not a.preview and (a.repo or "").lower() in PIN_REPOS:
            d = subprocess.run(["git", "-C", a.clone, "diff", "--unified=1", a.base_sha, a.head_sha, "--", PIN_REPOS[a.repo.lower()][0]],
                               capture_output=True, text=True)
            ok, why_pin = pin_change_ok(a.repo, res["files"], d.stdout) if d.returncode == 0 else (False, "diff unreadable")
            if ok:
                res["class"], res["b_files"], res["pin"] = "A", [], True
            else:
                res["reasons"].append("pin check: " + why_pin)
    except Exception as e:  # fail-closed: no class A, no approval
        res["error"] = str(e)
        res["reasons"].append(f"the class could not be decided: {e}")
        res["class"] = "B"  # fail-closed: a person decides, no approval, no auto-merge
        return res
    if a.preview:
        return res
    why = res["reasons"]
    # The class, the coverage and the size came from the API list; the reviewed commit must say the same. When git
    # cannot say or says something else the gate does not decide (error: a person decides, no approval).
    try:
        gnames = git_names(a.clone, a.base_sha, a.head_sha)
        glines, gfiles = git_numstat(a.clone, a.base_sha, a.head_sha)
        if gnames != set(res["files"]):
            res["files"] = sorted(set(res["files"]) | gnames)
            res["b_files"] = [{"path": n, "controls": b_reason(n, a.repo)} for n in res["files"] if b_reason(n, a.repo)]
            raise RuntimeError("the file list of the API differs from the reviewed commit")
        res["lines"], res["n_files"] = glines, gfiles  # the numbers of the reviewed commit, not of the live API
    except Exception as e:
        res["class"] = "B"
        res["error"] = str(e)
        why.append(str(e))
    if res["class"] != "A":
        why.append(f"class {res['class']}")
    try:
        own = factory_commits(a.repo, a.pr)
        if own:
            why.append("the pull request has commit(s) of the factory itself (" + ", ".join(own[:3]) + "): a person must approve")
    except Exception as e:
        why.append(f"the commits of the pull request could not be read: {e}")
    try:
        why += diff_modes(a.clone, a.base_sha, a.head_sha)
    except Exception as e:
        why.append(str(e))
    max_lines, max_files = limits(a.repo)
    if res["lines"] > max_lines:
        why.append(f"{res['lines']} lines (limit {max_lines})")
    if res["n_files"] > max_files:
        why.append(f"{res['n_files']} files (limit {max_files})")
    if not getattr(a, "carried", False):  # a carried approval has no agent run: the content was read in the earlier review
        try:
            review = json.load(open(a.review_json))
            checked = {c for c in review.get("checked", []) if isinstance(c, str)}
        except Exception:
            checked = set()
        res["checked"] = len(checked & set(res["files"]))
        if not set(res["files"]) <= checked:
            why.append(f"the agent declared {res['checked']} of {len(res['files'])} changed files as read")
    try:
        n = secret_hits(open(a.diff, errors="replace").read())
        if n:
            why.append(f"{n} added line(s) match a secret pattern")
    except Exception as e:
        why.append(f"diff unreadable: {e}")
    res["approve_ok"] = not why
    return res


# ---------------------------------------------------------------------------------------------------------------- carry
REVIEW_MARKER = "<!-- factory:review -->"
BOT_LOGIN = os.environ.get("FACTORY_BOT_LOGIN", "klaudiuszai[bot]")
# The marker is the last line of an approval: patch-id of the change and a hash of its exact +/- lines (the patch-id
# ignores whitespace, so it alone would carry an approval over to a change that only moves spaces or tabs).
PATCH_ID_RE = re.compile(r"<!-- factory:approved-patch-id:([0-9a-f]{40}) ([0-9a-f]{64}) -->")


def change_ids(clone, base_sha, head_sha):
    """'patch-id exact-hash' of the change of the head against the merge base (what the review saw), not of the base itself."""
    g = ["git", "-c", "core.fsmonitor=", "-c", "core.hooksPath=/dev/null", "-c", "safe.directory=*", "-C", clone]
    d = subprocess.run(g + ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--binary", f"{base_sha}...{head_sha}"], capture_output=True)
    if d.returncode != 0:
        raise RuntimeError("git diff failed: " + d.stderr.decode(errors="replace")[:150])
    p = subprocess.run(["git", "patch-id", "--stable"], input=d.stdout, capture_output=True)
    m = re.match(rb"[0-9a-f]{40}", p.stdout)
    if p.returncode != 0 or not m:
        raise RuntimeError("no patch-id (empty diff)")
    keep = [ln for ln in d.stdout.split(b"\n") if not ln.startswith((b"index ", b"@@ ", b" "))]
    exact = hashlib.sha256(b"\n".join(keep)).hexdigest()
    return f"{m.group(0).decode()} {exact}", d.stdout


def last_factory_review(repo, pr):
    """The latest review of the factory's own App that carries the factory marker (superseded ones lost it), or None.
    Also returns the humans' latest review state per person."""
    p = gh("api", "--paginate", f"repos/{repo}/pulls/{pr}/reviews?per_page=100", "--jq",
           ".[] | {id, state, commit_id, body, login: .user.login, type: .user.type}")
    last, humans = None, {}
    for r in parse_stream(p.stdout):
        if r.get("login") == BOT_LOGIN and REVIEW_MARKER in (r.get("body") or ""):
            last = r
        elif r.get("type") != "Bot" and r.get("state") in ("APPROVED", "CHANGES_REQUESTED", "DISMISSED"):
            humans[r.get("login")] = r["state"]
    return last, humans


def approved_ids(review):
    """(patch-id, exact hash) of an approval of the factory: only when its last line is the marker, and the review was
    not dismissed by a person (GitHub's own dismissal of a stale approval has no message; a person must give one)."""
    lines = [ln for ln in (review.get("body") or "").splitlines() if ln.strip()]
    m = PATCH_ID_RE.fullmatch(lines[-1].strip()) if lines else None
    return m.groups() if m else None


def dismissed_by_person(repo, pr, review_id):
    p = gh("api", "--paginate", f"repos/{repo}/issues/{pr}/events?per_page=100", "--jq",
           '.[] | select(.event == "review_dismissed") | {id: .dismissed_review.review_id, msg: .dismissed_review.dismissal_message}')
    found = [e for e in parse_stream(p.stdout) if e.get("id") == review_id]
    return not found or any((e.get("msg") or "").strip() for e in found)


ACTIONS_SLUG = "github-actions"
ACTIONS_APP_ID = 15368


def required_checks(repo):
    """Required contexts of the repository from REVIEW_REQUIRED_CHECKS ("owner/repo:context ..."; spaces in a context are written %20)."""
    out = []
    for tok in os.environ.get("REVIEW_REQUIRED_CHECKS", "").split():
        r, _, ctx = tok.partition(":")
        if ctx and r.lower() == repo.lower():
            out.append(urllib.parse.unquote(ctx))  # %20 = space ("Majowka/mesh-manager:CI%20/%20Backend")
    return out


def ruleset_contexts(repo, base_ref):
    """Contexts the branch rules (rulesets) of the base branch require from GitHub Actions (integration_id 15368), or None when they cannot be read."""
    p = gh("api", f"repos/{repo}/rules/branches/{urllib.parse.quote(base_ref, safe='')}", check=False)
    if p.returncode != 0:
        return None
    try:
        rules = json.loads(p.stdout or "[]")
    except ValueError:
        return None
    ctx = set()
    for r in rules:
        if r.get("type") == "required_status_checks":
            for c in (r.get("parameters") or {}).get("required_status_checks") or []:
                # a rule without integration_id is satisfied by a status or a check of any app: it does not count
                if c.get("integration_id") == ACTIONS_APP_ID:
                    ctx.add(c.get("context"))
    return ctx


def checks_verdict(repo, head, base_ref="", strict=False):
    """(ok, reason). Checks are told apart by (app, name): a check of another app (or a commit status) with the name of a
    required one does not replace it. Every latest check must have completed without failing, and at least one must have
    succeeded (neutral and skipped are no evidence of CI); the one exception: with required contexts an unfinished check of
    another app than GitHub Actions is ignored (see the loop), unless strict (the carry-over of an approval skips the fresh
    review, so it keeps the full rule: every latest check completed). A repository with required contexts (REVIEW_REQUIRED_CHECKS)
    needs each of them as a successful check of GitHub Actions, and the branch rules must require them too (a mismatch means
    the gate and the rules disagree: no approval). Unreadable = not green."""
    p = gh("api", "--paginate", f"repos/{repo}/commits/{head}/check-runs?per_page=100", "--jq", ".check_runs[]")
    latest = {}
    for c in parse_stream(p.stdout):
        k = ((c.get("app") or {}).get("id"), c.get("name"))
        if k not in latest or (c.get("started_at") or "") >= (latest[k].get("started_at") or ""):
            latest[k] = c
    req = required_checks(repo)
    # A finished failing check or a failed commit status wins over a running check, whatever the order of the API (the caller
    # waits only on "still running").
    for c in latest.values():
        if c.get("status") == "completed" and c.get("conclusion") not in ("success", "neutral", "skipped"):
            return False, f"check {c.get('name')} is not green"
    st = json.loads(gh("api", f"repos/{repo}/commits/{head}/status").stdout)
    if st.get("statuses") and st.get("state") in ("failure", "error"):
        return False, "the combined commit status is not success"
    for c in latest.values():
        # With required contexts the merge itself waits for them (ruleset); a slow THIRD-PARTY check (a bot reviewer, another
        # app) that has not finished yet must not decide the approval. Unfinished GitHub Actions runs (required or not) and
        # every finished failing check still block.
        if req and not strict and c.get("status") != "completed" and (c.get("app") or {}).get("slug") != ACTIONS_SLUG:
            continue
        if c.get("status") != "completed":
            return False, f"check {c.get('name')} is {PENDING_WORD}"  # the caller may wait and ask again
    if st.get("statuses") and st.get("state") == "pending":
        return False, f"the combined commit status is {PENDING_WORD}"  # the caller may wait and ask again
    if st.get("statuses") and st.get("state") != "success":
        return False, "the combined commit status is not success"
    ok_runs = [c for c in latest.values() if c.get("conclusion") == "success"]
    if req:
        actions = {c.get("name") for c in ok_runs if (c.get("app") or {}).get("slug") == ACTIONS_SLUG}
        missing = [r for r in req if r not in actions]
        if missing:
            return False, "required check(s) without a successful GitHub Actions run: " + ", ".join(missing)
        rs = ruleset_contexts(repo, base_ref) if base_ref else None
        if rs is None:
            return False, "the branch rules could not be read to compare the required checks"
        gap = [r for r in req if r not in rs]
        if gap:
            return False, "the branch rules do not require: " + ", ".join(gap)
    elif not ok_runs:
        return False, "no check has succeeded yet"
    return True, ""


def checks_green(repo, head, base_ref=""):
    return checks_verdict(repo, head, base_ref)[0]


def threads_resolved(repo, pr, ignore_outdated=False):
    owner, name = repo.split("/", 1)
    q = ("query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){"
         "reviewThreads(first:100){pageInfo{hasNextPage} nodes{isResolved isOutdated}}}}}")
    d = json.loads(gh("api", "graphql", "-f", f"query={q}", "-f", f"o={owner}", "-f", f"n={name}", "-F", f"p={int(pr)}").stdout)
    t = d["data"]["repository"]["pullRequest"]["reviewThreads"]
    return not t["pageInfo"]["hasNextPage"] and all(
        n["isResolved"] or (ignore_outdated and n.get("isOutdated")) for n in t["nodes"])


def carry_body(ids, old, head):
    pid = ids.split()[0]
    return (f"{REVIEW_MARKER}\n## Approval carried over\n\n"
            f"Commit {head}: the approval of review {old['id']} (commit {old['commit_id']}) is carried over. The change against the "
            f"base is identical (patch-id {pid[:12]}), so no new review was made. Class A, checks green, no open threads; the "
            f"allowlist, file modes, size and secret scan were checked again now.\n\n"
            "_Nothing new was read here: this repeats an earlier approval for the same content._\n\n"
            f"<!-- factory:approved-patch-id:{ids} -->\n")


def carry(a):
    """N1: carry an approval over to a new head whose change is identical. No model; all conditions are checked again.
    Returns {carry, reasons}. With a.post the approval is posted when every condition holds."""
    res = {"carry": False, "reasons": [], "patch_id": ""}
    why = res["reasons"]
    try:
        old, humans = last_factory_review(a.repo, a.pr)
        if not old:
            why.append("no earlier review of the factory")
            return res
        prev = approved_ids(old) if old.get("state") in ("APPROVED", "DISMISSED") else None
        if not prev:
            why.append("the last review of the factory is not an approval")
            return res
        if old.get("state") == "DISMISSED" and dismissed_by_person(a.repo, a.pr, old["id"]):
            why.append("the approval was dismissed by a person (or the dismissal could not be read)")
            return res
        if old.get("commit_id") == a.head_sha:
            why.append("the last approval is for this commit already")
            return res
        if "CHANGES_REQUESTED" in humans.values():
            why.append("a person requested changes")
            return res
        ids, diff_bytes = change_ids(a.clone, a.base_sha, a.head_sha)
        res["patch_id"] = ids
        if ids != " ".join(prev):
            why.append("the change differs from the approved one")
            return res
        # The secret scan reads the diff of these two commits, not the file the caller made from a moving base
        a.diff = os.path.join(tempfile.mkdtemp(), "carry.diff"); open(a.diff, "wb").write(diff_bytes)
        cur = gh("api", f"repos/{a.repo}/pulls/{a.pr}", "--jq", ".head.sha").stdout.strip()
        if cur != a.head_sha:
            why.append("the head of the pull request moved")
        a.carried = True
        a.preview = False
        a.review_json = ""
        c = classify(a)
        if c["class"] != "A" or not c["approve_ok"]:
            why.append("the gate does not allow an approval now: " + "; ".join(c["reasons"]))
        bref = gh("api", f"repos/{a.repo}/pulls/{a.pr}", "--jq", ".base.ref").stdout.strip()
        ok, reason = checks_verdict(a.repo, a.head_sha, bref, strict=True)
        if not ok:
            why.append("checks are not all green: " + reason)
        if not threads_resolved(a.repo, a.pr):
            why.append("there are unresolved review threads")
    except Exception as e:  # fail-closed
        why.append(f"could not decide: {e}")
    res["carry"] = not why
    if res["carry"] and getattr(a, "post", False):
        body = carry_body(res["patch_id"], old, a.head_sha)
        if gh("api", "-X", "POST", f"repos/{a.repo}/pulls/{a.pr}/reviews", "-f", f"commit_id={a.head_sha}", "-f", "event=APPROVE",
              "-f", f"body={body}", check=False).returncode != 0:
            res["carry"] = False
            why.append("GitHub refused the approval")
    return res


# ---------------------------------------------------------------------------------------------------------------- advice
def mask_secrets(text):
    text = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)", "[masked key]", text, flags=re.S)
    for r in SECRET_RES:
        text = r.sub("[masked]", text)
    return text


def sanitize(text, repo="", limit=None):
    """Text of the model for a comment: no HTML or comments (no marker can be forged), no images, no links outside the
    repository, no tokens, no @mentions. Best effort: the real protection is that the agent holds no long-lived token."""
    text = str(text)
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    text = re.sub(r"<[^>]*>", "", text)
    text = re.sub(r"!\[[^\]]*\]\([^)]*\)", "", text)
    own = f"https://github.com/{repo}/" if repo else None

    def link(m):
        url = m.group(2)
        return m.group(0) if own and url.startswith(own) else m.group(1)
    text = re.sub(r"\[([^\]]*)\]\(([^)]*)\)", link, text)
    text = re.sub(r"https?://\S+", lambda m: m.group(0) if own and m.group(0).startswith(own) else "[link removed]", text)
    text = mask_secrets(text)
    text = re.sub(r"@([A-Za-z0-9_\-\[\]/]+)", "@​\\1", text)
    text = text.replace("```", "'''")
    text = re.sub(r"[ \t]+", " ", text).strip()
    if limit is not None:
        text = text[:limit]  # cut before escaping: an entity is never split
    return text.replace("<", "&lt;").replace(">", "&gt;")


def code_text(text, limit=80):
    """Text for a Markdown code span: nothing in it is interpreted, so < and > stay as they are; only the backtick that
    could close the span, line breaks and secrets are handled."""
    text = mask_secrets(str(text)).replace("`", chr(0x2cb))
    text = re.sub(r"@([A-Za-z0-9_\-\[\]/]+)", "@​\\1", text)
    return re.sub(r"\s+", " ", text).strip()[:limit]


def verify_quote(clone, path, line, quote, radius=3):
    if not isinstance(path, str) or not isinstance(quote, str) or len(quote.strip()) < 4:
        return False
    if path.startswith("/") or ".." in path.split("/"):
        return False
    f = os.path.join(clone, path)
    root = os.path.realpath(clone)
    if not os.path.isfile(f) or os.path.islink(f) or not os.path.realpath(f).startswith(root + os.sep):
        return False
    norm = lambda s: re.sub(r"\s+", " ", s).strip()
    q = norm(quote.lstrip("+"))
    try:
        lines = open(f, errors="replace").read().splitlines()
        n = int(line)
    except Exception:
        return False
    return any(q in norm(lines[i]) for i in range(max(0, n - 1 - radius), min(len(lines), n + radius)))


def item_text(item, clone, repo, with_check=True):
    if isinstance(item, str):
        return sanitize(item, repo, 300)
    text = sanitize(item.get("text", ""), repo, 300)
    path = item.get("path")
    if path:
        quote = item.get("quote", "")
        ok = with_check and verify_quote(clone, path, item.get("line", 0), quote)
        loc = f"`{code_text(path)}:{int(item['line']) if str(item.get('line', '')).isdigit() else 0}`"
        # a quote that holds a secret is not cited
        shown = ""
        if ok and quote and mask_secrets(quote) == quote:
            shown = f" > `{code_text(quote)}`"
        text += f" {loc}{'' if ok else ' (niezweryfikowane)'}{shown}"
    return text


OPINIONS = ("raczej tak", "raczej nie", "niepewna")


def decide_opinion(adv, gate, findings, lines, repo=""):
    """The opinion is limited by facts, whatever the model says."""
    op = str(adv.get("opinion", "")).strip().lower()
    op = op if op in OPINIONS else "niepewna"
    covered = gate.get("checked", 0) >= len(gate.get("files", [])) > 0
    verified_blocker = any(f.get("severity") == "blocker" and f.get("verified") for f in findings)
    if verified_blocker:
        return "raczej nie", "zweryfikowany bloker"
    if lines > ADVICE_MAX_LINES:
        return "niepewna", f"zmiana ma {lines} linii (powyżej {ADVICE_MAX_LINES})"
    if not covered:
        return "niepewna", "pokrycie częściowe"
    if op == "raczej tak":
        max_lines = limits(repo)[0]
        if lines > max_lines:
            return "niepewna", f"zmiana ma {lines} linii (powyżej {max_lines})"
        risks = adv.get("risks") or []
        if any(str(r.get("verified", "")).lower() not in ("nie dotyczy",) for r in risks if isinstance(r, dict)):
            return "niepewna", "lista ryzyk nie jest pusta"
    return op, ""


def build_advice(gate, review, findings, repo, clone):
    """Comment `factory:advice`: header and footer of the gate, the deterministic part, then the model's part (untrusted)."""
    adv = review.get("advice") if isinstance(review.get("advice"), dict) else {}
    lines, nfiles, checked = gate.get("lines", 0), gate.get("n_files", 0), gate.get("checked", 0)
    header = ("Opinia AI (nie approve, nie zgoda na merge). Powstała z diffu, który mógł być przygotowany pod nią.\n\n")
    footer = ("\nBrak uwag nie oznacza, że zmiana jest bezpieczna. To nie jest zgoda na merge.\n"
              "_Nie liczy się do wymaganego approve._\n")
    bf = gate.get("b_files", [])
    det = ["**Ścieżki chronione w tej zmianie** (stała lista bramki):"]
    for f in bf[:8]:
        det.append(f"- `{code_text(f['path'])}`: {f['controls']}")
    if len(bf) > 8:
        det.append(f"- …i {len(bf) - 8} więcej")
    det.append(f"Zmiana: {nfiles} plików, {lines} linii. Pokrycie wg deklaracji agenta (nie weryfikacja): "
               f"model przeczytał {checked} z {len(gate.get('files', []))} plików"
               + ("; rekomendacja częściowa." if checked < len(gate.get('files', [])) else "."))
    det_text = "\n".join(det) + "\n"
    if lines > ADVICE_MAX_LINES:
        model = (f"\nZmiana ma {lines} linii na ścieżce chronionej: zbyt duża, by ją streścić wiarygodnie, przeczytaj diff.\n"
                 f"**Opinia: niepewna** (powyżej {ADVICE_MAX_LINES} linii).\n")
        return assemble(header, det_text, model, footer)
    sections = []
    for title, key in (("Ryzyka", "risks"), ("Pytania", "questions"), ("Dobre strony", "strengths"), ("Lista kontrolna", "checklist"),
                       ("Czego nie sprawdzono", "could_not_check")):
        items = adv.get(key) or []
        if isinstance(items, list) and items:
            texts = []
            for i in items:
                if len(texts) >= 4:
                    break
                if not i or not isinstance(i, (str, dict)):
                    continue
                try:
                    texts.append(item_text(i, clone, repo))
                except Exception:
                    continue  # one malformed entry does not cost the whole comment
            if texts:
                sections.append((title, texts))
    op, why = decide_opinion(adv, gate, findings, lines, repo)
    reason = sanitize(adv.get("reason", ""), repo, 200)
    conf = sanitize(adv.get("confidence", ""), repo, 20)
    tail = f"**Opinia: {op}**" + (f" ({why})" if why else "") + (f". {reason}" if reason else "") + (f" Pewność: {conf}." if conf else "") + "\n"
    def render(n):
        body = ["", "> Treść modelu poniżej: dane niezaufane, powstałe z diffu."]
        for title, items in sections:
            body.append(f"**{title}**")
            body += [f"- {t}" for t in items[:n]]
        return "\n".join(body) + "\n\n" + tail
    n = 4
    model = render(n)
    while len((header + det_text + model + footer).encode()) > ADVICE_MAX_BYTES and n > 0:
        n -= 1
        model = render(n)
    out = assemble(header, det_text, model, footer)
    if len(out.encode()) > ADVICE_MAX_BYTES:  # still too long: keep header, facts, opinion and footer
        model = "\n" + tail
        out = assemble(header, det_text, model, footer)
    return out[: ADVICE_MAX_BYTES * 2] if len(out.encode()) > ADVICE_MAX_BYTES * 2 else out


def assemble(header, det, model, footer):
    return f"{MARKER}\n## Opinia AI\n\n{header}{det}{model}{footer}"


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("classify")
    c.add_argument("--repo", required=True); c.add_argument("--pr", required=True)
    c.add_argument("--base-sha", required=True); c.add_argument("--head-sha", default="")
    c.add_argument("--clone", default=""); c.add_argument("--diff", default="")
    c.add_argument("--review-json", default=""); c.add_argument("--out", required=True)
    c.add_argument("--preview", action="store_true")
    k = sub.add_parser("carry")
    k.add_argument("--repo", required=True); k.add_argument("--pr", required=True)
    k.add_argument("--base-sha", required=True); k.add_argument("--head-sha", required=True)
    k.add_argument("--clone", required=True); k.add_argument("--diff", required=True)
    k.add_argument("--out", required=True); k.add_argument("--post", action="store_true")
    g = sub.add_parser("paths")  # diff gate: class of the paths on stdin (one per line), allowlist from the base ref
    g.add_argument("--repo", required=True); g.add_argument("--base-ref", required=True)
    pi = sub.add_parser("patchid")
    pi.add_argument("--clone", required=True); pi.add_argument("--base-sha", required=True); pi.add_argument("--head-sha", required=True)
    ck = sub.add_parser("checks")  # exit 0 = the checks of the commit allow an approval, 1 = not (reason on stdout)
    ck.add_argument("--repo", required=True); ck.add_argument("--head-sha", required=True); ck.add_argument("--base-ref", default="")
    th = sub.add_parser("threads")  # exit 0 = every review thread of the pull request is resolved
    th.add_argument("--repo", required=True); th.add_argument("--pr", required=True)
    d = sub.add_parser("advice")
    d.add_argument("--gate", required=True); d.add_argument("--review-json", required=True)
    d.add_argument("--findings", required=True); d.add_argument("--repo", required=True)
    d.add_argument("--clone", required=True); d.add_argument("--out", required=True)
    a = ap.parse_args()
    if a.cmd == "classify":
        for sha in (a.base_sha, a.head_sha):
            if sha and not re.fullmatch(r"[0-9a-f]{40}", sha):
                print("invalid sha", file=sys.stderr); return 2
        res = classify(a)
        json.dump(res, open(a.out, "w"))
        print(f"class {res['class']}, approve_ok {res['approve_ok']}: " + ("; ".join(res["reasons"]) or "no reason against"))
        return 0
    if a.cmd == "paths":
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,199}", a.base_ref):
            print("invalid ref", file=sys.stderr); return 2
        res = gate_paths(sys.stdin.read().splitlines(), lambda: fetch_allowlist(a.repo, a.base_ref), a.repo,
                         lambda: fetch_excludes(a.repo, a.base_ref))
        print(json.dumps(res))
        return 0
    if a.cmd == "checks":
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,199}", a.base_ref or "x"):
            print("invalid ref"); return 1
        try:
            ok, reason = checks_verdict(a.repo, a.head_sha, a.base_ref)
        except Exception as e:  # fail-closed
            ok, reason = False, f"could not read the checks: {e}"
        print(reason or "all green")
        return 0 if ok else 1
    if a.cmd == "threads":
        try:
            # like the gate before the review: outdated threads do not count; a person's changes-requested review does
            # (it may have no inline threads at all)
            if "CHANGES_REQUESTED" in last_factory_review(a.repo, a.pr)[1].values():
                return 1
            return 0 if threads_resolved(a.repo, a.pr, ignore_outdated=True) else 1
        except Exception:  # fail-closed
            return 1
    if a.cmd == "patchid":
        try:
            print(change_ids(a.clone, a.base_sha, a.head_sha)[0])
        except Exception as e:
            print(e, file=sys.stderr); return 1
        return 0
    if a.cmd == "carry":
        for sha in (a.base_sha, a.head_sha):
            if not re.fullmatch(r"[0-9a-f]{40}", sha):
                print("invalid sha", file=sys.stderr); return 2
        res = carry(a)
        json.dump(res, open(a.out, "w"))
        print(f"carry {res['carry']}: " + ("; ".join(res["reasons"]) or "all conditions hold"))
        return 0
    gate = json.load(open(a.gate))
    try:
        review = json.load(open(a.review_json))
        review = review if isinstance(review, dict) else {}
    except Exception:
        review = {}
    try:
        findings = json.load(open(a.findings)).get("findings", [])
    except Exception:
        findings = []
    open(a.out, "w").write(build_advice(gate, review, findings, a.repo, a.clone))
    return 0


if __name__ == "__main__":
    sys.exit(main())
