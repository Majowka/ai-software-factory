#!/usr/bin/env python3
"""Splits the diff of a pull request into parts that a reviewer reads one by one, each ending with a random receipt.

usage: review-diff-parts.py <pr.diff> <outdir> [--max-lines N] [--max-bytes N]

Writes <outdir>/part-NNN.diff (a header line, the diff of whole files or of whole hunks, and a last line `RECEIPT NNN:xxxxxx`),
<outdir>/index.md (part, files, lines: no receipts), <outdir>/SKIPPED.txt (generated files and lock files that need no read),
<outdir>/parts.json ([{part, files, lines}], no receipts). Prints the receipts on stdout: `001:a1b2c3 002:...`.
Whether a reviewer read a part is then decided by the pipeline from the receipts it copies into review.json (read_parts): a receipt
cannot be guessed (24 random bits) and sits at the end of the part, so it is seen only by reading the whole part.
"""
import json
import pathlib
import re
import secrets
import sys

SKIP = re.compile(
    r"(^|/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|npm-shrinkwrap\.json|Cargo\.lock|poetry\.lock|uv\.lock|Pipfile\.lock|"
    r"composer\.lock|Gemfile\.lock|go\.sum|bun\.lockb?|[^/]*\.lock)$|\.min\.(js|css)$|\.(snap|map)$|(^|/)(dist|node_modules|__snapshots__)/"
)
HDR = re.compile(r"^diff --git a/(.*) b/(.*)$")
CUT = 3000


def blocks(lines):
    cur = None
    for ln in lines:
        m = HDR.match(ln)
        if m:
            if cur:
                yield cur
            cur = {"path": m.group(2), "lines": [ln]}
        elif cur is not None:
            cur["lines"].append(ln)
    if cur:
        yield cur


def units(block, max_lines, max_bytes):
    """A whole file when it fits, else groups of whole hunks, else cuts at the limits (the file header repeats)."""
    ls = block["lines"]
    size = lambda x: sum(len(i.encode("utf-8", "replace")) + 1 for i in x)
    if len(ls) <= max_lines and size(ls) <= max_bytes:
        return [ls]
    first = next((i for i, l in enumerate(ls) if l.startswith("@@")), len(ls))
    head, hunks, cur = ls[:first], [], []
    for l in ls[first:]:
        if l.startswith("@@") and cur:
            hunks.append(cur)
            cur = []
        cur.append(l)
    if cur:
        hunks.append(cur)
    out, acc = [], []
    room_l, room_b = max_lines - len(head) - 1, max_bytes - size(head) - 100
    for h in hunks:
        pieces = [h]
        if len(h) > room_l or size(h) > room_b:  # one hunk too big: cut it by lines
            pieces, p = [], []
            for l in h:
                if p and (len(p) >= room_l or size(p) + len(l) > room_b):
                    pieces.append(p)
                    p = ["(continued hunk)"]
                p.append(l)
            pieces.append(p)
        for p in pieces:
            if acc and (len(acc) + len(p) > room_l or size(acc) + size(p) > room_b):
                out.append(head + acc)
                acc = []
            acc = acc + p
            if len(acc) >= room_l:
                out.append(head + acc)
                acc = []
    if acc:
        out.append(head + acc)
    return out


def split(lines, max_lines, max_bytes):
    parts, skipped, cur = [], [], None
    for b in blocks(lines):
        if SKIP.search(b["path"]):
            skipped.append((b["path"], len(b["lines"])))
            continue
        for u in units(b, max_lines, max_bytes):
            u = [l if len(l) <= CUT else l[:CUT] + " [line cut at %d characters]" % CUT for l in u]
            n, sz = len(u), sum(len(i.encode("utf-8", "replace")) + 1 for i in u)
            if cur and cur["n"] + n <= max_lines and cur["sz"] + sz <= max_bytes:
                cur["lines"] += u
                cur["n"] += n
                cur["sz"] += sz
                if b["path"] not in cur["files"]:
                    cur["files"].append(b["path"])
            else:
                cur = {"lines": list(u), "files": [b["path"]], "n": n, "sz": sz}
                parts.append(cur)
    return parts, skipped


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, out = pathlib.Path(argv[1]), pathlib.Path(argv[2])
    max_lines, max_bytes = 500, 40000
    for i, a in enumerate(argv):
        if a == "--max-lines":
            max_lines = int(argv[i + 1])
        if a == "--max-bytes":
            max_bytes = int(argv[i + 1])
    lines = src.read_text(encoding="utf-8", errors="replace").split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    parts, skipped = split(lines, max_lines, max_bytes)
    while len(parts) > 99:  # three digits, and the receipts must fit the 4 KB of a Tekton result
        max_lines, max_bytes = max_lines * 2, max_bytes * 2
        parts, skipped = split(lines, max_lines, max_bytes)
    out.mkdir(parents=True, exist_ok=True)
    for old in list(out.glob("part-*.diff")):
        old.unlink()
    receipts, meta, index = [], [], ["# Parts of the diff", "",
        "Read EVERY part below in full (the Read tool, one file each). The last line of each part is `RECEIPT NNN:xxxxxx`: copy it into `read_parts` of review.json.", ""]
    total = len(parts)
    for i, p in enumerate(parts, 1):
        num = "%03d" % i
        rc = "%s:%s" % (num, secrets.token_hex(3))
        receipts.append(rc)
        head = "### diff part %s of %03d: %s" % (num, total, ", ".join(p["files"]))
        (out / ("part-%s.diff" % num)).write_text("\n".join([head] + p["lines"] + ["", "RECEIPT " + rc]) + "\n", encoding="utf-8")
        meta.append({"part": num, "files": p["files"], "lines": p["n"]})
        index.append("- `%s/part-%s.diff`: %d lines: %s" % (out, num, p["n"], ", ".join(p["files"])))
    if not parts:
        index.append("_No part: the diff has no file to read._")
    (out / "index.md").write_text("\n".join(index) + "\n", encoding="utf-8")
    (out / "parts.json").write_text(json.dumps(meta), encoding="utf-8")
    (out / "SKIPPED.txt").write_text("".join("%s\t%d lines\n" % s for s in skipped), encoding="utf-8")
    print(" ".join(receipts))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
