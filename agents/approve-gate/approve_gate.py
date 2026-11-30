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
Deterministic approve checks (approve_ok): class A, file list from the API complete (fail-closed on an error or 3000 files),
no symlink / submodule / mode change / binary in `git diff --raw`, at most 300 changed lines and 10 files, the agent declared
(`checked` in review.json) every changed file, no secret pattern in the added lines.
Standard library only; gh (GH_TOKEN) is the only way to the API.
"""
import argparse
import base64
import json
import os
import re
import subprocess
import sys

MAX_LINES = 300
MAX_FILES = 10
ADVICE_MAX_LINES = 500
API_FILES_CAP = 3000
ADVICE_MAX_BYTES = 2000
MARKER = "<!-- factory:advice -->"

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
    (".claude/", "instructions and settings of Claude Code"),
    (".agents/", "instructions of agents"),
    ("docs/runbooks/", "runbooks that agents follow"),
    ("docs/gotchas/", "rules that agents follow"),
    ("docs/conventions/", "conventions that agents follow"),
    ("docs/obsidian-wiki/", "wiki that agents read"),
    ("todo/", "task lists that agents read"),
]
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


def b_reason(path):
    """Why a path is protected (class B), or None."""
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
    return re.compile("^" + out + "$")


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


def fetch_files(repo, pr):
    p = gh("api", "--paginate", f"repos/{repo}/pulls/{pr}/files?per_page=100", "--jq",
           ".[] | {filename, previous_filename, status, additions, deletions}")
    files, dec, text, i = [], json.JSONDecoder(), p.stdout, 0
    while True:  # a stream of JSON values (one per line from gh, possibly pretty-printed)
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            break
        obj, i = dec.raw_decode(text, i)
        files.append(obj)
    if len(files) >= API_FILES_CAP:
        raise RuntimeError(f"{len(files)} files: the API list may be cut")
    return files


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
            why = b_reason(n)
            if why:
                b.append({"path": n, "controls": why})
        res["b_files"] = b
        patterns, errors = parse_allowlist(fetch_allowlist(a.repo, a.base_sha))
        res["allowlist_errors"] = errors
        if b:
            res["class"] = "B"
        elif patterns and files and all(on_allowlist(n, patterns) for n in res["files"]):
            res["class"] = "A"
        else:
            res["class"] = "C"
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
            res["b_files"] = [{"path": n, "controls": b_reason(n)} for n in res["files"] if b_reason(n)]
            raise RuntimeError("the file list of the API differs from the reviewed commit")
        res["lines"], res["n_files"] = glines, gfiles  # the numbers of the reviewed commit, not of the live API
    except Exception as e:
        res["class"] = "B"
        res["error"] = str(e)
        why.append(str(e))
    if res["class"] != "A":
        why.append(f"class {res['class']}")
    try:
        why += diff_modes(a.clone, a.base_sha, a.head_sha)
    except Exception as e:
        why.append(str(e))
    if res["lines"] > MAX_LINES:
        why.append(f"{res['lines']} lines (limit {MAX_LINES})")
    if res["n_files"] > MAX_FILES:
        why.append(f"{res['n_files']} files (limit {MAX_FILES})")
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


# ---------------------------------------------------------------------------------------------------------------- advice
def mask_secrets(text):
    text = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)", "[masked key]", text, flags=re.S)
    for r in SECRET_RES:
        text = r.sub("[masked]", text)
    return text


def sanitize(text, repo=""):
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
    return re.sub(r"[ \t]+", " ", text).strip()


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
        return sanitize(item, repo)[:300]
    text = sanitize(item.get("text", ""), repo)[:300]
    path = item.get("path")
    if path:
        quote = item.get("quote", "")
        ok = with_check and verify_quote(clone, path, item.get("line", 0), quote)
        loc = f"`{sanitize(path)[:80]}:{int(item['line']) if str(item.get('line', '')).isdigit() else 0}`"
        # a quote that holds a secret is not cited
        shown = ""
        if ok and quote and mask_secrets(quote) == quote:
            shown = f" > `{sanitize(quote)[:80].replace('`', chr(0x2cb))}`"
        text += f" {loc}{'' if ok else ' (niezweryfikowane)'}{shown}"
    return text


OPINIONS = ("raczej tak", "raczej nie", "niepewna")


def decide_opinion(adv, gate, findings, lines):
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
        if lines > MAX_LINES:
            return "niepewna", f"zmiana ma {lines} linii (powyżej {MAX_LINES})"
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
        det.append(f"- `{sanitize(f['path']).replace(chr(96), chr(0x2cb))[:80]}`: {f['controls']}")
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
    op, why = decide_opinion(adv, gate, findings, lines)
    reason = sanitize(adv.get("reason", ""), repo)[:200]
    conf = sanitize(adv.get("confidence", ""), repo)[:20]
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
