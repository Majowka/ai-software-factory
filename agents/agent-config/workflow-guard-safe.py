#!/usr/bin/env python3
"""Fast path of deny-workflow-edit.sh (Bash): exit 0 when the command, read as shell with shlex, only READS and writes plain notes, so the regex scan
that follows (which judges the text, and refused heredocs and read-only commands that merely name .github/workflows) is not needed. Exit 1 = unsure,
the full scan decides. Safe means: every simple command is on a read-only list (grep, cat, head, git diff/status/log/show, find without -exec, awk and sed without
a write, ...) or writes a note (cat/echo/printf redirected to a .md/.txt/.json/.jsonl file whose path does not name workflows), or is cd/mkdir to a path that does not
name workflows; no command substitution, process substitution or glob in a cd/mkdir path; heredoc bodies are data only when their delimiter is quoted (an unquoted body
with $( or a backtick is not). Fail closed: any error or doubt exits 1."""
import sys, re, shlex

RO = {"cat", "grep", "egrep", "fgrep", "rg", "ls", "wc", "head", "tail", "cut", "sort", "uniq", "tr", "true", "false", "pwd", "diff", "cmp", "stat", "file",
      "basename", "dirname", "realpath", "nl", "tac", "jq", "echo", "printf", "test", "[", "cd", "mkdir", "which", "command", "du"}
GIT_RO = {"diff", "status", "log", "show", "ls-files", "rev-parse", "blame", "grep", "ls-tree", "merge-base", "cat-file", "diff-tree", "rev-list", "shortlog", "describe"}
GIT_LONG = {"--", "--stat", "--name-only", "--name-status", "--oneline", "--no-color", "--color", "--shortstat", "--numstat", "--cached", "--staged", "--quiet", "--short",
        "--porcelain", "--no-pager", "--all", "--graph", "--decorate", "--no-decorate", "--abbrev-commit", "--summary", "--check", "--exit-code", "--no-renames", "--first-parent",
        "--merges", "--no-merges", "--reverse", "--follow", "--full-index", "--binary", "--word-diff", "--patch", "--no-patch", "--raw", "--branch", "--untracked-files", "--ignored",
        "--others", "--cached", "--deleted", "--modified", "--files-with-matches", "--count", "--line-number", "--ignore-case", "--fixed-strings", "--extended-regexp", "--max-count",
        "--is-inside-work-tree", "--show-toplevel", "--abbrev-ref", "--verify", "--git-dir", "--short", "--long", "--tags", "--always", "--dirty"}
NOTE = re.compile(r"^[^$`*?\[\]{}~]*\.(md|txt|jsonl?)$")
OPS = re.compile(r"^[;&|()]+$")


def unquoted_heredocs(line, state):
    """Heredoc operators of one line that are outside quotes; state = [quote char or ""] carries a quote that spans lines. A << inside quotes fails closed
    (the shell would not start a heredoc there, so a following line that looks like a body would hide a command from this parser)."""
    res, q, k = [], state[0], 0
    while k < len(line):
        ch = line[k]
        if ch == "\\" and q != "'":
            k += 2; continue
        if q:
            if ch == q: q = ""
            elif line.startswith("<<", k): raise ValueError("<< inside quotes")
            k += 1; continue
        if ch in "'\"":
            q = ch; k += 1; continue
        if line.startswith("<<", k) and not line.startswith("<<<", k) and not (k > 0 and line[k - 1] == "<"):
            m = re.compile(r"<<(-?)\s*([\"']?)([A-Za-z_][A-Za-z0-9_]*)\2").match(line, k)
            if m: res.append(m); k = m.end(); continue
        k += 1
    state[0] = q
    return res


def split_heredocs(cmd):
    lines, out, i, state = cmd.split("\n"), [], 0, [""]
    while i < len(lines):
        line = lines[i]; out.append(line); i += 1
        for m in unquoted_heredocs(line, state):
            quoted = bool(m.group(2)); body = []
            while i < len(lines):
                l = lines[i]; i += 1
                if (l.lstrip("\t") if m.group(1) else l).strip() == m.group(3):
                    break
                body.append(l)
            else:
                raise ValueError("unclosed heredoc")
            if not quoted and re.search(r"\$\(|`", "\n".join(body)):
                raise ValueError("substitution in heredoc")
    if state[0]:
        raise ValueError("unclosed quote")
    return "\n".join(out)


def safe_cmd(c, redirs):
    name = c[0].rsplit("/", 1)[-1]
    if any(re.match(r"--(compress-program|pre|pre-glob|to-command|exec|pager|editor|ext-diff|textconv|open-files-in-pager|upload-pack|receive-pack)", t) for t in c[1:]):
        return False
    if name in ("cd", "mkdir"):
        return all(not re.search(r"workflows|[*?\[\]{}~$`]", t) for t in c[1:]) 
    if name == "git":
        sub = [t for t in c[1:] if not t.startswith("-")][:1]
        if not sub or sub[0] not in GIT_RO: return False
        # long options are an allowlist (git accepts abbreviations such as --out=file, so a denylist of spellings is not enough); short options only without O, -c, -C
        if any(t.startswith("--") and t not in GIT_LONG and not t.startswith(("--stat=", "--unified=", "--pretty=", "--format=", "--since=", "--until=", "--author=", "--grep=", "-n=")) for t in c[1:]):
            return False
        return not any(re.fullmatch(r"-[A-Za-z]*[OcC]\S*", t) for t in c[1:])
    if name == "find":
        return not any(t in ("-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls") for t in c)
    if name in ("python", "python3"):
        # exactly the check of a JSON note: python3 [-I] -c "import json;json.load(open('review.json'))"
        args = c[1:]
        if args[:1] == ["-I"]: args = args[1:]
        m = re.fullmatch(r"import json;json\.load\(open\(['\"]([A-Za-z0-9_./-]+\.json)['\"]\)\)", args[1]) if len(args) == 2 and args[0] == "-c" else None
        return bool(m) and ".." not in m.group(1) and "workflows" not in m.group(1)
    if name == "sed" and len(c) == 4 and c[1] == "-i":
        # in-place edit of a JSON/Markdown note with one plain substitution (no e/w/r flags, no ; or newline in the script)
        return bool(re.fullmatch(r"s/[A-Za-z0-9 _.,:\"{}\[\]-]*/[A-Za-z0-9 _.,:\"{}\[\]-]*/g?", c[2])) and bool(NOTE.match(c[3])) and not c[3].startswith("-") and ".." not in c[3] and "workflows" not in c[3]
    if name in ("awk", "gawk", "mawk", "nawk", "sed", "rg", "xargs", "env", "timeout", "nohup", "time"):
        return False  # programs, multiple scripts and options that run commands: the full scan decides (reviews of asf#552)
    if name == "command":
        return len(c) > 2 and c[1] == "-v"
    if name == "sort": return not any(t.startswith("--") or re.fullmatch(r"-[a-zA-Z]*o\S*", t) for t in c[1:])
    if name == "file": return "-C" not in c and "--compile" not in c
    if name == "uniq": return len([t for t in c[1:] if not t.startswith("-")]) <= 1
    if name == "rg": return not any(t.startswith("--pre") for t in c)
    if name == "tee": return False
    return name in RO


def main():
    cmd = sys.stdin.read()
    body = split_heredocs(cmd)
    # shlex and the shell differ on # (comment only at a word start), on backslash-newline and on brace groups: any of them goes to the full scan
    if re.search(r"\$\(|`|<\(|>\(|#|\\\n", body):
        return 1
    s = body.replace("\n", " ; ")
    lex = shlex.shlex(s, posix=True, punctuation_chars=True); lex.whitespace_split = True; lex.commenters = ""
    toks = list(lex)
    cur, simple = [], []
    for t in toks + [";"]:
        if OPS.match(t):
            if cur: simple.append(cur)
            cur = []
        else:
            cur.append(t)
    if not simple: return 1
    for c in simple:
        words, redirs, i = [], [], 0
        while i < len(c):
            t = c[i]
            if re.fullmatch(r"\d*(>>?|>\||&>>?)", t) and i + 1 < len(c):
                redirs.append((t, c[i + 1])); i += 2; continue
            if t in (">&", "<&") and i + 1 < len(c):
                if re.fullmatch(r"\d+-?|-", c[i + 1]):
                    i += 2; continue
                if t == ">&":
                    redirs.append((t, c[i + 1])); i += 2; continue
                return 1
            if re.fullmatch(r"\d*>&\d+-?", t):
                i += 1; continue
            if t in ("<", "<<<") and i + 1 < len(c):
                i += 2; continue
            if t.startswith("<<"):
                i += 1 if len(t) > 2 else 2; continue
            words.append(t); i += 1
        while words and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", words[0]):
            return 1
        if not words:
            if redirs: return 1
            continue
        for op, target in redirs:
            if target == "/dev/null" and not op.startswith("&"):
                continue
            if words[0] in ("echo", "printf") and any("workflows" in x for x in words):
                return 1  # inline text naming workflows: a later call could run the note, the full scan decides (as before)
            if words[0] in ("cat", "echo", "printf") and NOTE.match(target) and ".." not in target and "workflows" not in target:
                continue
            return 1
        if not safe_cmd(words, redirs):
            return 1
    return 0


try:
    sys.exit(main())
except Exception:
    sys.exit(1)
