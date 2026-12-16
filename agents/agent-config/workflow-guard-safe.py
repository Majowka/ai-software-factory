#!/usr/bin/env python3
"""Fast path of deny-workflow-edit.sh (Bash): exit 0 when the command, read as shell with shlex, only READS and writes plain notes, so the regex scan
that follows (which judges the text, and refused heredocs and read-only commands that merely name .github/workflows) is not needed. Exit 1 = unsure,
the full scan decides. Safe means: every simple command is on a read-only list (grep, cat, head, git diff/status/log/show, find without -exec, awk and sed without
a write, ...) or writes a note (cat/echo/printf redirected to a .md/.txt/.json/.jsonl file whose path does not name workflows), or is cd/mkdir to a path that does not
name workflows; no command substitution, process substitution or glob in a cd/mkdir path; heredoc bodies are data only when their delimiter is quoted (an unquoted body
with $( or a backtick is not). Fail closed: any error or doubt exits 1."""
import sys, re, shlex, ast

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
    """Heredoc operators of one line that are outside quotes, and the line with every < inside quotes masked as \\x01; state = [quote char or ""] carries a quote
    that spans lines. A << inside quotes is data (a conflict-marker pattern), not a heredoc: the shell starts none there, so the next lines stay commands for the checks,
    and the mask keeps shlex from handing the quoted word to the redirect handling as if it were an operator."""
    res, q, k, masked = [], state[0], 0, list(line)
    while k < len(line):
        ch = line[k]
        if ch == "\\" and q != "'":
            k += 2; continue
        if q:
            if ch == q: q = ""
            elif ch == "<": masked[k] = "\x01"
            k += 1; continue
        if ch in "'\"":
            q = ch; k += 1; continue
        if line.startswith("<<", k) and not line.startswith("<<<", k) and not (k > 0 and line[k - 1] == "<"):
            m = re.compile(r"<<(-?)\s*([\"']?)([A-Za-z_][A-Za-z0-9_]*)\2").match(line, k)
            if m: res.append(m); k = m.end(); continue
        k += 1
    state[0] = q
    return res, "".join(masked)


def split_heredocs(cmd, bodies=None):
    lines, out, i, state = cmd.split("\n"), [], 0, [""]
    while i < len(lines):
        line = lines[i]; i += 1
        found, masked = unquoted_heredocs(line, state)
        out.append(masked)
        for m in found:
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
            if bodies is not None: bodies.append(("\n".join(body), quoted))
    if state[0]:
        raise ValueError("unclosed quote")
    return "\n".join(out)


PY_BAD_NAMES = {"eval", "exec", "compile", "getattr", "setattr", "delattr", "globals", "locals", "vars", "input", "breakpoint", "memoryview", "type", "object", "dir"}
# attributes of the imported modules are an allowlist: json.codecs, re.enum, textwrap.re ... are real modules that can open files
PY_MOD_ATTRS = {"sys": {"argv", "stdin", "stdout", "stderr", "exit"}, "json": {"load", "loads", "dump", "dumps", "JSONDecodeError"},
                "re": {"compile", "match", "search", "sub", "subn", "findall", "finditer", "split", "escape", "fullmatch", "I", "IGNORECASE", "M", "MULTILINE", "S", "DOTALL", "error"},
                "datetime": {"datetime", "date", "timezone", "timedelta"}, "textwrap": {"dedent", "indent", "fill", "wrap", "shorten"},
                "collections": {"Counter", "defaultdict", "OrderedDict"}, "itertools": {"chain", "groupby", "islice", "zip_longest"}, "math": {"ceil", "floor", "sqrt"}}
PY_FROM = {("json", "load"), ("json", "loads"), ("json", "dump"), ("json", "dumps")}
OUT_ABS = re.compile(r"^/workspace/out/[A-Za-z0-9_][A-Za-z0-9_.-]*\.(md|txt|jsonl?)$")
OUT_BARE = re.compile(r"^\.?[A-Za-z0-9_][A-Za-z0-9_.-]*\.(md|txt|jsonl?)$")


def py_ok(code, cd_out):
    """Python that only parses/writes notes: imports from a short list, every open() has a literal path (writes only to /workspace/out/<name>, or a bare name after
    cd /workspace/out), no eval/exec/getattr/dunder names, so the script cannot write .github/workflows however its text reads. Fail closed on any doubt."""
    tree = ast.parse(code)
    called = {id(n.func) for n in ast.walk(tree) if isinstance(n, ast.Call)}
    bases = {id(n.value) for n in ast.walk(tree) if isinstance(n, ast.Attribute)}
    for n in ast.walk(tree):
        if isinstance(n, ast.Import):
            if any(a.name not in PY_MOD_ATTRS or a.asname for a in n.names): return False
        elif isinstance(n, ast.ImportFrom):
            if n.level or any((n.module, a.name) not in PY_FROM or a.asname for a in n.names): return False
        elif isinstance(n, ast.Name):
            if n.id in PY_BAD_NAMES or n.id.startswith("__"): return False
            if n.id == "open" and id(n) not in called: return False
            if n.id in PY_MOD_ATTRS and id(n) not in bases: return False  # a module used as a value (x = json) escapes the attribute allowlist
        elif isinstance(n, ast.Attribute):
            if n.attr.startswith("__") or n.attr in ("modules", "_getframe", "system", "popen"): return False
            if isinstance(n.value, ast.Name) and n.value.id in PY_MOD_ATTRS and n.attr not in PY_MOD_ATTRS[n.value.id]: return False
        elif isinstance(n, ast.Call) and isinstance(n.func, ast.Name) and n.func.id == "open":
            if not n.args or not isinstance(n.args[0], ast.Constant) or not isinstance(n.args[0].value, str): return False
            path = n.args[0].value
            mode = n.args[1] if len(n.args) > 1 else next((k.value for k in n.keywords if k.arg == "mode"), None)
            if any(k.arg == "opener" for k in n.keywords): return False
            if mode is None: continue
            if not isinstance(mode, ast.Constant) or not isinstance(mode.value, str): return False
            if any(ch in mode.value for ch in "wax+"):
                if ".." in path or "workflows" in path: return False
                if not (OUT_ABS.match(path) or (cd_out and OUT_BARE.match(path))): return False
    return True


def sed_ok(c):
    """sed -i [-E] [-e] 's/pat/repl/[g]' note...: one plain substitution (any text, no unescaped delimiter, no e/w/r flags), every file a note under /workspace/out
    or a plain .md/.txt/.json note that does not name workflows."""
    a = c[1:]
    if not a or not re.fullmatch(r"-i|-iE|-Ei|-i[.]bak", a[0]): return False
    a = a[1:]
    if a[:1] in (["-E"], ["-r"]): a = a[1:]
    if a[:1] == ["-e"]: a = a[1:]
    if len(a) < 2 or "\n" in a[0]: return False
    sc, files = a[0], a[1:]
    esc = r"(?:[^/\\\n]|\\[^A-Za-z0-9\n])*"  # escapes only of punctuation (no \0NN, \xHH, \n): sed and the shell read those as other characters
    m = re.fullmatch("s/(" + esc + ")/(" + esc + ")/([gI]*)", sc)
    if not m: return False
    return all((OUT_ABS.match(f) or NOTE.match(f)) and not f.startswith("-") and ".." not in f and "workflows" not in f for f in files)


def safe_cmd(c, redirs, hd=None, cd_out=False):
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
        # the check of a JSON note: python3 [-I] -c "import json;json.load(open('review.json'))"; or a script that py_ok() proves writes only notes
        args = c[1:]
        if args[:1] == ["-I"]: args = args[1:]
        m = re.fullmatch(r"import json;json\.load\(open\(['\"]([A-Za-z0-9_./-]+\.json)['\"]\)\)", args[1]) if len(args) == 2 and args[0] == "-c" else None
        if m: return ".." not in m.group(1) and "workflows" not in m.group(1)
        try:
            if len(args) == 2 and args[0] == "-c": return py_ok(args[1], cd_out)
            if args in ([], ["-"]) and hd and hd[1]: return py_ok(hd[0], cd_out)
        except SyntaxError:
            return False
        return False
    if name == "sed" and c[1:2] and c[1].startswith("-i"):
        return sed_ok(c)
    if name in ("awk", "gawk", "mawk", "nawk", "sed", "rg", "xargs", "env", "timeout", "nohup", "time"):
        return False  # programs, multiple scripts and options that run commands: the full scan decides (reviews of asf#552)
    if name == "command":
        return len(c) > 2 and c[1] == "-v"
    if name == "sort": return not any(t.startswith("--") or re.fullmatch(r"-[a-zA-Z]*o\S*", t) for t in c[1:])
    if name == "file": return "-C" not in c and "--compile" not in c
    if name == "uniq": return len([t for t in c[1:] if not t.startswith("-")]) <= 1
    if name == "rg": return not any(t.startswith("--pre") for t in c)
    if name == "tee": return False
    if name == "date": return not any(t in ("-s", "--set") or t.startswith(("--set=", "-s")) for t in c[1:])
    return name in RO


def subst_safe(body, depth):
    """Replace each $(inner) whose inner is itself safe (checked recursively, no quotes, parens or backslashes in it) by the inert word $SUBST: a path made of it
    never matches a note or cd/mkdir target, so it can only stand as plain data. Anything else keeps the $( and the caller fails closed."""
    out = ""
    while True:
        k = body.find("$(")
        if k < 0: return out + body
        e = body.find(")", k + 2)
        inner = body[k + 2:e] if e > 0 else ""
        if depth > 2 or e < 0 or re.search(r"[()'\"\\`$<>;&|\n#]", inner) or not inner.strip() or not check(inner, depth + 1): return None
        out += body[:k] + "$SUBST"; body = body[e + 1:]


def substs_quoted(body):
    """Every $SUBST must sit inside double quotes: unquoted its output is split into words, so a safe command could print an option (-exec) or a second command's arguments."""
    q, k = "", 0
    while k < len(body):
        ch = body[k]
        if ch == "\\" and q != "'": k += 2; continue
        if q:
            if body.startswith("$SUBST", k) and q != '"': return False
            if ch == q: q = ""
        elif ch in "'\"": q = ch
        elif body.startswith("$SUBST", k): return False
        k += 1
    return True


def check(cmd, depth=0):
    bodies = []
    body = split_heredocs(cmd, bodies)
    if "$(" in body:
        body = subst_safe(body, depth)
        if body is None or not substs_quoted(body): return False
    # shlex and the shell differ on # (comment only at a word start), on backslash-newline and on brace groups: any of them goes to the full scan
    if re.search(r"\$\(|`|<\(|>\(|#|\\\n", body):
        return False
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
    if not simple: return False
    cd_out, hd_used = False, 0
    for c in simple:
        words, redirs, i, hd = [], [], 0, None
        while i < len(c):
            t = c[i]
            if re.fullmatch(r"\d*(>>?|>\||&>>?)", t) and i + 1 < len(c):
                redirs.append((t, c[i + 1])); i += 2; continue
            if t in (">&", "<&") and i + 1 < len(c):
                if re.fullmatch(r"\d+-?|-", c[i + 1]):
                    i += 2; continue
                if t == ">&":
                    redirs.append((t, c[i + 1])); i += 2; continue
                return False
            if re.fullmatch(r"\d*>&\d+-?", t):
                i += 1; continue
            if t in ("<", "<<<") and i + 1 < len(c):
                i += 2; continue
            if t.startswith("<<"):
                if hd_used < len(bodies): hd = bodies[hd_used]
                hd_used += 1
                i += 1 if len(t) > 2 else 2; continue
            words.append(t); i += 1
        # the mask only kept quoted < from being read as an operator above; the checks below (python -c code, sed scripts, paths) see the real text
        words = [w.replace("\x01", "<") for w in words]; redirs = [(o, t.replace("\x01", "<")) for o, t in redirs]
        if words and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", words[0]):
            return False
        if not words:
            if redirs: return False
            continue
        for op, target in redirs:
            if target == "/dev/null" and not op.startswith("&"):
                continue
            if words[0] in ("echo", "printf") and any("workflows" in x for x in words):
                return False  # inline text naming workflows: a later call could run the note, the full scan decides (as before)
            if words[0] in ("cat", "echo", "printf", "python", "python3") and NOTE.match(target) and ".." not in target and "workflows" not in target:
                continue
            return False
        if "$SUBST" in words[0] or any(t.startswith(("-", "$SUBST")) and "$SUBST" in t for t in words[1:]): return False  # the output must not start a word (an option)
        if not safe_cmd(words, redirs, hd, cd_out):
            return False
        if words[0] == "cd": cd_out = words == ["cd", "/workspace/out"]  # any other cd leaves /workspace/out
    return True


def main():
    return 0 if check(sys.stdin.read()) else 1


try:
    sys.exit(main())
except Exception:
    sys.exit(1)
