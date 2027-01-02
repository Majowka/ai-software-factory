#!/usr/bin/env python3
"""PreToolUse guard for Bash (called by deny-source-print.sh for what that hook does not catch). Reads the hook JSON on stdin.
Quote-aware: the command is split into simple commands (; && || | newline, ( ), loops) with shlex, heredoc bodies are taken out first.
Refuses (JSON deny with a reason, the command does not run):
  (a) printing a file through bash: sed -n / --quiet, cat, head, tail, nl, tac, less, more, bat with a file operand or `< file`, in ANY position of a
      compound command, also with a variable operand ($f); logs and scratch files (.log .out .txt .csv .tsv, /tmp, /var/log) stay allowed;
  (b) rewriting a git-tracked file of the repository through the shell instead of the Edit tool (which carries the LSP gate): sed -i / perl -i,
      tee, > and >> redirects, cp / mv / install onto it, and python / node / ruby / perl scripts (heredoc, -c, -e) that write to it.
New files (not tracked) are not guarded. At most BG_MAX refusals per session, then the command goes through. Fail-open on any error."""
import sys, json, os, re, shlex, subprocess

BG_MAX = 6
PATHLIKE = re.compile(r'[\w@./+-]+\.(?:go|py|pyi|ts|tsx|js|jsx|mjs|cjs|sh|rs|java|kt|sql|css|html|json|ya?ml|toml|md|xml|lock|mod|sum)\b')
LOGLIKE = re.compile(r'(\.(log|out|txt|csv|tsv|err|tmp|diff|patch)$)|^/(tmp|var/log|proc|dev)(/|$)')
PRINTERS = {"cat", "head", "tail", "nl", "tac", "less", "more", "bat", "batcat"}
OPTARG = {"head": {"-n", "-c", "--lines", "--bytes"}, "tail": {"-n", "-c", "--lines", "--bytes", "-s", "--sleep-interval"},
          "nl": {"-b", "-n", "-w", "-s", "-v", "-i", "-l", "-h", "-f", "-d"}, "cat": set(), "tac": {"-s"}, "less": {"-p", "-b", "-h", "-j", "-x"},
          "more": {"-n", "-p"}, "bat": {"-l", "-r", "-H", "-L", "-m", "--language", "--line-range"}, "batcat": {"-l", "-r", "-H", "-L", "-m"}}
WRITE_IND = re.compile(r'write_text|write_bytes|\.write\(|open\([^)]*,\s*["\'][wax+]|writeFileSync|appendFileSync|File\.write|shutil\.(copy|move)|os\.(rename|replace)|\.rename\(|fs\.write|\bsed\b[^\n]*\s-[A-Za-z]*i|print\([^)]*file\s*=')
INTERP = re.compile(r'(^|[;&|(]\s*|\bdo\s+|\bthen\s+)(env\s+(\S+=\S+\s+)*)?(uv\s+run\s+)?(python[0-9.]*|node|ruby|perl)\b')
SHELL = re.compile(r'(^|[;&|(]\s*)((sudo|env|exec|xargs|command|nohup|time)\s+)*(/\S*/)?(bash|sh|zsh|dash)(\s|$)')
OPS = {";", "&&", "||", "|", "&", "(", ")", "|&", ";;"}
PREFIX = {"do", "then", "else", "elif", "{", "}", "!", "time", "if", "while", "until", "nohup", "exec", "command", "sudo"}


def split_heredocs(cmd):
    lines, out, docs, i = cmd.split("\n"), [], [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        for m in re.finditer(r'(?<!<)<<(-?)\s*(["\']?)([A-Za-z_][A-Za-z0-9_]*)\2', line):
            body = []
            while i < len(lines):
                l = lines[i]
                i += 1
                if (l.lstrip("\t") if m.group(1) else l).strip() == m.group(3):
                    break
                body.append(l)
            docs.append((line, "\n".join(body)))
    return "\n".join(out), docs


def newlines_to_semicolons(s):
    res, q, esc = [], "", False
    for ch in s:
        if esc:
            res.append(ch); esc = False; continue
        if ch == "\\" and q != "'":
            res.append(ch); esc = True; continue
        if q:
            if ch == q: q = ""
            res.append(ch); continue
        if ch in "'\"":
            q = ch
        if ch == "\n":
            res.append(" ; "); continue
        res.append(ch)
    return "".join(res)


def commands(cmd):
    """-> list of (tokens, preceded_by_pipe, redirects_out, redirects_in)"""
    lex = shlex.shlex(newlines_to_semicolons(cmd), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    toks = list(lex)
    res, cur, pipe, prev_op = [], [], False, ""
    def flush():
        nonlocal cur, pipe
        if cur:
            res.append((cur, pipe)); cur = []
    for t in toks:
        if t in OPS or re.fullmatch(r"[;&|()]+", t):
            flush(); pipe = t in ("|", "|&"); continue
        cur.append(t)
    flush()
    out = []
    for cur, pipe in res:
        c, ro, ri, re2, i = [], [], [], [], 0
        while i < len(cur):
            t = cur[i]
            if re.fullmatch(r"\d*>>?|>\||&>>?", t) and i + 1 < len(cur):
                if not t.startswith("2") and t in (">", ">>", ">|") and c and c[-1] == "2":
                    c.pop()
                    fd2 = True
                else:
                    fd2 = t.startswith("2")
                # only a redirect of fd 2 to /dev/null is ignored; any other target is a write
                if fd2:
                    if cur[i + 1] != "/dev/null":
                        re2.append(cur[i + 1])
                else:
                    ro.append(cur[i + 1])
                i += 2; continue
            if re.fullmatch(r"\d*>&|<&", t):
                if c and re.fullmatch(r"[0-9]", c[-1]) and not (len(c) > 1 and c[-2] in OPTARG.get(c[0], ())):
                    c.pop()
                i += 2; continue
            if t == "<" and i + 1 < len(cur):
                ri.append(cur[i + 1]); i += 2; continue
            if t in ("<<<", "<<") or t.startswith("<<"):
                i += 2 if t in ("<<<", "<<") else 1; continue
            c.append(t); i += 1
        while c and (c[0] in PREFIX or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", c[0])):
            c = c[1:]
        if c and c[0] in ("timeout",) and len(c) > 1:
            c = c[2:]
        if c and c[0] == "env":
            c = [x for x in c[1:] if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", x)]
        if c or ro or ri or re2:
            out.append((c, pipe, ro, ri, re2))
    return out


def operands(name, toks):
    ops, skip, use_e = [], False, False
    rest = toks[1:]
    for i, t in enumerate(rest):
        if skip:
            skip = False; continue
        if t == "--":
            ops += rest[i + 1:]; break
        if t.startswith("-") and t != "-":
            if name == "sed" and t in ("-e", "-f", "--expression", "--file"):
                use_e = True; skip = True
            elif t in OPTARG.get(name, ()):
                skip = True
            continue
        ops.append(t)
    if name == "sed" and not use_e and ops:
        ops = ops[1:]
    return ops


def sed_flags(toks):
    quiet = inplace = False
    for t in toks[1:]:
        if t in ("--quiet", "--silent"): quiet = True
        elif t in ("--in-place",) or t.startswith("--in-place="): inplace = True
        elif re.fullmatch(r"-[A-Za-z]+", t):
            if "n" in t: quiet = True
            if "i" in t: inplace = True
        elif re.fullmatch(r"-i\S*", t): inplace = True
    return quiet, inplace


def tracked(path, cwd):
    if not path or path.startswith("$") or "$(" in path or "`" in path:
        return False
    p = path if os.path.isabs(path) else os.path.join(cwd, path)
    if not os.path.isfile(p):
        return False
    try:
        return subprocess.run(["git", "-c", "core.fsmonitor=false", "-C", os.path.dirname(p) or ".", "ls-files", "--error-unmatch", "--", os.path.basename(p)],
                              capture_output=True, timeout=5).returncode == 0
    except Exception:
        return False


def printable(f, cwd):
    """Notes outside the repository (a file directly in /workspace: review-context.md, start-sha) and the .git directory are not source code
    (2026-12-08: 5 false refusals). Only code that the language servers serve is guarded (go, py, ts, tsx, js): config, yaml, shell, markdown and
    diffs have no LSP and Read costs the same as sed -n (2026-12-09: 28 of 79 refused `sed -n` were yaml/sh/diff/stdin)."""
    if re.fullmatch(r"/workspace/[^/]+", f) or re.search(r"(^|/)\.git/", f):
        return False
    return "$" in f or bool(re.search(r"\.(go|py|pyi|ts|tsx|js|jsx|mjs|cjs)$", f))


def analyse(cmd, cwd, depth=0):
    """-> (kind, subject) of the first violation or None"""
    body_cmd, docs = split_heredocs(cmd)
    shell_bodies = []
    for line, body in docs:
        if SHELL.search(line):
            shell_bodies.append(body)
        elif INTERP.search(line) and WRITE_IND.search(body):
            for m in PATHLIKE.finditer(body):
                if tracked(m.group(0), cwd):
                    return ("write", m.group(0))
    for line, body in docs:
        pass
    for tokens, pipe, ro, ri, re2 in commands(body_cmd):
        name = os.path.basename(tokens[0]) if tokens else ""
        files_written = list(ro) + list(re2)
        if name == "sed" and tokens:
            quiet, inplace = sed_flags(tokens)
            ops = operands("sed", tokens)
            if inplace:
                files_written += ops
            elif quiet and not ro:
                for f in ops + ri:
                    if f != "-" and not LOGLIKE.search(f) and printable(f, cwd):
                        return ("print", f)
        elif name in PRINTERS and not ro:
            for f in operands(name, tokens) + ri:
                if f != "-" and not LOGLIKE.search(f) and printable(f, cwd):
                    return ("print", f)
        elif name == "tee":
            files_written += operands("tee", tokens)
        elif name in ("cp", "mv", "install", "rsync") and len(tokens) > 2:
            files_written.append(operands(name, tokens)[-1] if operands(name, tokens) else "")
        elif name == "perl" and any(re.fullmatch(r"-[A-Za-z]*i\S*", t) for t in tokens[1:]):
            files_written += [t for t in tokens[1:] if PATHLIKE.fullmatch(t)]
        elif re.fullmatch(r"python[0-9.]*|node|ruby|perl", name):
            script = " ".join(t for i, t in enumerate(tokens) if i and tokens[i - 1] in ("-c", "-e"))
            if script and WRITE_IND.search(script):
                for m in PATHLIKE.finditer(script):
                    if tracked(m.group(0), cwd):
                        return ("write", m.group(0))
        for f in files_written:
            if f and tracked(f, cwd):
                return ("write", f)
    if depth < 2:
        for b in shell_bodies:
            r = analyse(b, cwd, depth + 1)
            if r:
                return r
    return None


def main():
    data = json.load(sys.stdin)
    cmd = (data.get("tool_input") or {}).get("command") or ""
    if not cmd:
        return
    cwd = data.get("cwd") or os.getcwd()
    sid = data.get("session_id") or ""
    r = analyse(cmd, cwd)
    if not r:
        return
    # a shell rewrite only dodges the LSP gate of Edit: once the session has called LSP there is nothing left to dodge (2026-12-09: 64 refusals,
    # 41 of them in implement after the LSP call, sed -i line deletes)
    if r[0] == "write" and re.fullmatch(r"[A-Za-z0-9._-]{1,80}", sid) and os.path.exists(os.path.join(os.environ.get("FACTORY_LSP_GATE_DIR", "/tmp/factory-lsp-gate"), sid, "lsp")):
        return
    if re.fullmatch(r"[A-Za-z0-9._-]{1,80}", sid):
        d = os.path.join(os.environ.get("FACTORY_LSP_GATE_DIR", "/tmp/factory-lsp-gate"), sid)
        try:
            os.makedirs(d, exist_ok=True)
            f = os.path.join(d, "bash-guard-denied")
            n = int(open(f).read().strip() or 0) if os.path.exists(f) else 0
            if n >= BG_MAX:
                return
            open(f, "w").write(str(n + 1))
        except Exception:
            pass
    kind, subj = r
    lsp_off = bool(os.environ.get("FACTORY_LSP_OFF"))  # label lsp:off: the run has no LSP tool, so the messages do not mention it
    if kind == "print":
        why = ("Printing " + os.path.basename(subj) + " through bash is not allowed here. Nothing in this command ran. Read the file with the Read tool "
               "(offset and limit)" + ("" if lsp_off else " or ask the LSP tool") + ", then run the command again WITHOUT that part (the rest of it is fine). Do not retry it unchanged.")
    else:
        why = ("Changing " + os.path.basename(subj) + " through the shell is not allowed here: it is a tracked source file and nothing was changed. "
               "Change existing files with the Edit tool" + ("" if lsp_off else " (for Go, Python and TypeScript the factory requires one LSP call before the first edit)") + ", "
               "not with sed -i, tee, redirects, cp/mv or a python/node script. New files may be created with a heredoc or the Write tool.")
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": why}}))


try:
    main()
except Exception:
    pass
