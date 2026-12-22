#!/usr/bin/env python3
"""Tests of agents/approve-gate/approve_gate.py: classes A/B/C, allowlist validation, git modes, limits, secrets, coverage,
the advice comment (sanitizing, opinion limits, size). gh is replaced by fixtures; git runs on a temporary repository."""
import argparse, json, os, subprocess, sys, tempfile, unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "approve-gate"))
import approve_gate as g  # noqa: E402


def sh(cwd, *cmd):
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})


def rev(cwd, ref):
    return subprocess.run(["git", "rev-parse", ref], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()


class Fake:
    """gh stub: files of the PR, allowlist text (None = 404), errors."""
    files, allowlist, fail_files, fail_allow = [], None, False, False
    exclude, fail_exclude, requested = None, False, []
    rules = []
    commits = []
    outdated = ()
    reviews, runs, status, threads, pr_head, posts, events = [], [], {"state": "success", "statuses": []}, [], "", [], []

    @classmethod
    def gh(cls, *args, check=True):
        a = " ".join(args)
        if "/pulls/" in a and "/files" in a:
            if cls.fail_files:
                raise RuntimeError("boom")
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(f) for f in cls.files), "")
        if "contents/.github/factory-exclude" in a:
            cls.requested.append(a)
            if cls.fail_exclude:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 500")
            if cls.exclude is None:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 404 Not Found")
            return subprocess.CompletedProcess(args, 0, cls.exclude, "")
        if "contents/.github/factory-allowlist" in a:
            cls.requested.append(a)
            if cls.fail_allow:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 500")
            if cls.allowlist is None:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 404 Not Found")
            return subprocess.CompletedProcess(args, 0, cls.allowlist, "")
        if a.endswith("/commits/main --jq .sha"):
            return subprocess.CompletedProcess(args, 0, "c" * 40 + "\n", "")
        if "/pulls/1/commits" in a:
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(c) for c in cls.commits), "")
        if "/issues/1/events" in a:
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(e) for e in cls.events), "")
        if "/pulls/1/reviews" in a and "POST" in a:
            cls.posts.append(a)
            return subprocess.CompletedProcess(args, 0, "{}", "")
        if "/pulls/1/reviews" in a:
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(r) for r in cls.reviews), "")
        if "/check-runs" in a:
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(r) for r in cls.runs), "")
        if "/status" in a:
            return subprocess.CompletedProcess(args, 0, json.dumps(cls.status), "")
        if "api graphql" in a:
            nodes = [{"isResolved": x, "isOutdated": i in cls.outdated} for i, x in enumerate(cls.threads)]
            return subprocess.CompletedProcess(args, 0, json.dumps({"data": {"repository": {"pullRequest": {"reviewThreads": {
                "pageInfo": {"hasNextPage": False}, "nodes": nodes}}}}}), "")
        if "/rules/branches/" in a:
            if cls.rules is None:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 403")
            return subprocess.CompletedProcess(args, 0, json.dumps(cls.rules), "")
        if a.endswith("/pulls/1 --jq .base.ref"):
            return subprocess.CompletedProcess(args, 0, "main\n", "")
        if a.endswith("/pulls/1 --jq .head.sha"):
            return subprocess.CompletedProcess(args, 0, cls.pr_head + "\n", "")
        raise AssertionError(a)


g.gh = Fake.gh


def f(name, add=3, dele=0, prev=None):
    d = {"filename": name, "status": "modified", "additions": add, "deletions": dele}
    if prev:
        d["previous_filename"] = prev
    return d


class Repo:
    def __init__(self, extra=()):
        self.d = tempfile.mkdtemp()
        sh(self.d, "git", "init", "-q", "-b", "main")
        os.makedirs(os.path.join(self.d, "docs/archive"))
        open(os.path.join(self.d, "docs/archive/a.md"), "w").write("one\n")
        for n in extra:
            os.makedirs(os.path.dirname(os.path.join(self.d, n)) or self.d, exist_ok=True)
            open(os.path.join(self.d, n), "w").write("base\n")
        sh(self.d, "git", "add", "-A"); sh(self.d, "git", "commit", "-qm", "base")
        self.base = rev(self.d, "HEAD")
        sh(self.d, "git", "checkout", "-qb", "pr")

    def commit(self, fn):
        fn(self.d); sh(self.d, "git", "add", "-A"); sh(self.d, "git", "commit", "-qm", "pr")
        self.head = rev(self.d, "HEAD")
        return self


def args(repo, review=None, preview=False, diff_text="+ok\n"):
    tmp = tempfile.mkdtemp()
    rj = os.path.join(tmp, "review.json"); json.dump(review or {}, open(rj, "w"))
    df = os.path.join(tmp, "pr.diff"); open(df, "w").write(diff_text)
    return argparse.Namespace(repo="o/r", pr="1", base_sha=repo.base, head_sha=getattr(repo, "head", repo.base), clone=repo.d,
                              diff=df, review_json=rj, out="", preview=preview)


class T(unittest.TestCase):
    def setUp(self):
        Fake.files, Fake.allowlist, Fake.fail_files, Fake.fail_allow = [], "docs/archive/**\n", False, False
        Fake.reviews, Fake.runs, Fake.status, Fake.threads, Fake.pr_head, Fake.posts = [], [], {"state": "success", "statuses": []}, [], "", []
        Fake.events = []; Fake.commits = []

    def test_factory_commit_blocks_approve(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]
        Fake.commits = [{"sha": "a" * 40, "author": "someone", "committer": "klaudiuszai[bot]"}]
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        self.assertFalse(res["approve_ok"]); self.assertIn("factory itself", " ".join(res["reasons"]))
        Fake.commits = [{"sha": "b" * 40, "author": "claude", "committer": "web-flow"}]
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        self.assertTrue(res["approve_ok"], res["reasons"])

    def test_allowlist_read_at_tip_of_base_branch(self):
        seen = []
        orig = g.fetch_allowlist
        g.fetch_allowlist = lambda repo, ref: (seen.append(ref), "docs/archive/**\n")[1]
        try:
            r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]
            g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        finally:
            g.fetch_allowlist = orig
        self.assertEqual(seen, ["c" * 40])  # the tip of main, not the base.sha of the arguments

    def test_mesh_manager_allowlist_is_valid_and_narrow(self):
        text = open(os.path.join(os.path.dirname(__file__), "mm-allowlist.fixture")).read()
        pats, errs = g.parse_allowlist(text)
        self.assertEqual(errs, [])
        for ok in ["backend/app/services/alert_service.py", "backend/tests/unit/services/test_alert_service.py", "frontend/src/pages/A.tsx",
                   "bridge-go/internal/mqtt/x.go", "docs/adr/0001.md"]:
            self.assertTrue(g.on_allowlist(ok, pats), ok)
        for bad in ["backend/pytest.ini", "backend/tests/unit/conftest.py", "backend/alembic/versions/x.py", "backend/requirements.txt",
                    "backend/Dockerfile", "bridge/update-public-key.pub", "bridge/signing.py", "bridge/install.sh", "tools/fleet_cli/x.py",
                    "frontend/package.json", "frontend/vitest.config.ts", "frontend/nginx.conf", "tests/unit/test_ci_workflow_guards.py",
                    "bridge-go/.golangci.yml", "Makefile", ".github/workflows/ci.yml", "frontend/src/setupTests.tsx"]:
            self.assertFalse(g.on_allowlist(bad, pats), bad)

    def pr_of(self, files, extra=()):
        """A repo whose reviewed commit changes exactly what the API list says (renames as delete + add)."""
        r = Repo(extra)
        def fn(d):
            for x in files:
                n = x["filename"]
                os.makedirs(os.path.dirname(os.path.join(d, n)) or d, exist_ok=True)
                open(os.path.join(d, n), "a").write("pr\n" * x.get("additions", 1))
                if x.get("previous_filename"):
                    os.remove(os.path.join(d, x["previous_filename"]))
        Fake.files = files
        return r.commit(fn)

    def edit_archive(self, r=None):
        r = r or Repo()
        return r.commit(lambda d: open(os.path.join(d, "docs/archive/a.md"), "a").write("two\n"))

    # --- classes
    def test_limits_per_repo(self):
        old = os.environ.get("REVIEW_LIMITS")
        try:
            os.environ["REVIEW_LIMITS"] = "Majowka/mesh-manager:2500:40 bad:entry Majowka/x:10:2"
            self.assertEqual(g.limits("majowka/mesh-manager"), (2500, 40))
            self.assertEqual(g.limits("Majowka/other"), (300, 10))
            self.assertEqual(g.limits("Majowka/x"), (300, 10))  # never lower than the fixed limits
        finally:
            if old is None:
                os.environ.pop("REVIEW_LIMITS", None)
            else:
                os.environ["REVIEW_LIMITS"] = old

    def test_b_paths(self):
        for p in [".github/workflows/x.yml", "tekton/a.yaml", "agents/x.sh", "apps/ai-factory/k.yaml", "workers/r/index.ts", "noc/a", "scripts/a.py",
                  "terraform/main.tf", "ans_inventory/hosts", "infragraph/a", "secrets/a", "CLAUDE.md", "docs/sub/CLAUDE.md", "a/AGENTS.md",
                  ".claude/settings.json", "x/.claude/s.json", ".mcp.json", "opencode.json", "docs/runbooks/a.md", "docs/gotchas/k3s.md",
                  "docs/conventions/a.md", "docs/obsidian-wiki/a.md", "todo/a.md", "TODO.md", "README.md", "group_vars/all/vault.yml",
                  "tailscale/acl.hujson", "Tekton/a.yaml", ".factory/factory.yaml", ".Factory/verify.sh", "TOOLS/../x" and "scripts/A.PY"]:
            self.assertIsNotNone(g.b_reason(p), p)
        for p in ["docs/archive/a.md", "src/main.py", "docs/notes/a.md"]:
            self.assertIsNone(g.b_reason(p), p)

    def test_class_a_and_approve_ok(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        self.assertEqual((res["class"], res["approve_ok"]), ("A", True), res["reasons"])

    def test_empty_allowlist_never_a(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]; Fake.allowlist = None
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        self.assertEqual((res["class"], res["approve_ok"]), ("C", False))

    def test_unknown_path_is_c(self):
        r = self.pr_of([f("docs/archive/a.md"), f("src/x.py")])
        self.assertEqual(g.classify(args(r))["class"], "C")

    def test_mixed_b_wins(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md"), f("tekton/x.yaml"), f("src/x.py")]
        res = g.classify(args(r)); self.assertEqual(res["class"], "B"); self.assertFalse(res["approve_ok"])

    def test_rename_from_outside_the_list(self):
        r = self.pr_of([f("docs/archive/b.md", prev="src/secret.py")], extra=["src/secret.py"])
        self.assertEqual(g.classify(args(r))["class"], "C")
        r = self.pr_of([f("docs/archive/b.md", prev="tekton/x.yaml")], extra=["tekton/x.yaml"])
        self.assertEqual(g.classify(args(r))["class"], "B")

    def test_case_sensitive_allowlist(self):
        r = self.pr_of([f("Docs/archive/a.md")])
        self.assertEqual(g.classify(args(r))["class"], "C")

    # --- allowlist validation
    def test_allowlist_validation(self):
        ok, err = g.parse_allowlist("docs/archive/**\n# c\n\ndocs/notes/a.md\n")
        self.assertEqual((ok, err), (["docs/archive/**", "docs/notes/a.md"], []))
        for bad in ["**", "**/*.md", "*.md", "/etc/x", "docs/../tekton/a", ".github/**", "tekton/**", "agents/a.sh", "docs/**",
                    "docs/runbooks/a.md", "CLAUDE.md", "x/AGENTS.md", "docs/*/a.md/.claude/x", "a\\b", ".factory/**"]:
            ok, err = g.parse_allowlist(bad + "\n")
            self.assertEqual(ok, [], bad); self.assertTrue(err, bad)

    def test_invalid_allowlist_entry_gives_no_a(self):
        r = self.edit_archive(); Fake.files = [f("tekton/x.yaml")]; Fake.allowlist = "tekton/**\n"
        res = g.classify(args(r)); self.assertEqual(res["class"], "B"); self.assertTrue(res["allowlist_errors"])

    # --- fail-closed
    def test_api_error(self):
        r = self.edit_archive(); Fake.fail_files = True
        res = g.classify(args(r)); self.assertFalse(res["approve_ok"]); self.assertNotEqual(res["class"], "A")

    def test_allowlist_error(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]; Fake.fail_allow = True
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]})); self.assertFalse(res["approve_ok"]); self.assertNotEqual(res["class"], "A")

    def test_3000_files(self):
        r = self.edit_archive(); Fake.files = [f(f"docs/archive/{i}.md") for i in range(3000)]
        res = g.classify(args(r)); self.assertFalse(res["approve_ok"]); self.assertNotEqual(res["class"], "A")

    # --- git modes
    def commit_kind(self, fn, name):
        r = Repo(); Fake.files = [f(name)]
        r.commit(fn)
        return g.classify(args(r, {"checked": [name]}))

    def test_symlink(self):
        res = self.commit_kind(lambda d: os.symlink("/etc/passwd", os.path.join(d, "docs/archive/l")), "docs/archive/l")
        self.assertFalse(res["approve_ok"]); self.assertIn("symlink", " ".join(res["reasons"]))

    def test_exec_bit(self):
        res = self.commit_kind(lambda d: os.chmod(os.path.join(d, "docs/archive/a.md"), 0o755), "docs/archive/a.md")
        self.assertFalse(res["approve_ok"]); self.assertIn("mode change", " ".join(res["reasons"]))

    def test_submodule(self):
        def fn(d):
            sub = tempfile.mkdtemp(); sh(sub, "git", "init", "-q"); open(os.path.join(sub, "x"), "w").write("x")
            sh(sub, "git", "add", "-A"); sh(sub, "git", "commit", "-qm", "s")
            sh(d, "git", "-c", "protocol.file.allow=always", "submodule", "add", sub, "docs/archive/sm")
        res = self.commit_kind(fn, "docs/archive/sm")
        self.assertFalse(res["approve_ok"]); self.assertIn("submodule", " ".join(res["reasons"]))

    def test_binary(self):
        res = self.commit_kind(lambda d: open(os.path.join(d, "docs/archive/b.bin"), "wb").write(b"\0\1\2\0"), "docs/archive/b.bin")
        self.assertFalse(res["approve_ok"]); self.assertIn("binary", " ".join(res["reasons"]))

    # --- limits, coverage, secrets
    def test_size_limits(self):
        r = self.pr_of([f("docs/archive/a.md", add=301)])
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]})); self.assertFalse(res["approve_ok"])
        r = self.pr_of([f(f"docs/archive/{i}.md", add=1) for i in range(11)])
        res = g.classify(args(r, {"checked": [x["filename"] for x in Fake.files]})); self.assertFalse(res["approve_ok"])
        r = self.pr_of([f(f"docs/archive/{i}.md", add=1) for i in range(10)])
        res = g.classify(args(r, {"checked": [x["filename"] for x in Fake.files]})); self.assertTrue(res["approve_ok"], res["reasons"])

    def test_lines_come_from_the_reviewed_commit(self):
        r = self.pr_of([f("docs/archive/a.md", add=2)])
        Fake.files = [f("docs/archive/a.md", add=1)]  # live API count is lower than the commit
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]})); self.assertEqual(res["lines"], 2)
        r = self.pr_of([f("docs/archive/a.md", add=301)])
        Fake.files = [f("docs/archive/a.md", add=1)]  # API under-reports, git decides
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]})); self.assertFalse(res["approve_ok"])

    def test_git_failure_sets_error(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]
        a = args(r, {"checked": ["docs/archive/a.md"]}); a.head_sha = "0" * 40
        res = g.classify(a); self.assertEqual(res["class"], "B"); self.assertTrue(res.get("error"))

    def test_coverage_required(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md"), f("docs/archive/b.md")]
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]})); self.assertFalse(res["approve_ok"]); self.assertEqual(res["checked"], 1)
        res = g.classify(args(r, {})); self.assertFalse(res["approve_ok"])

    def test_secret_in_diff(self):
        r = self.edit_archive(); Fake.files = [f("docs/archive/a.md")]
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}, diff_text="+key = ghp_" + "a" * 30 + "\n"))
        self.assertFalse(res["approve_ok"]); self.assertIn("secret", " ".join(res["reasons"]))
        # an added line that starts with `++` shows as `+++` in a diff and is still content
        hunk = "diff --git a/docs/archive/a.md b/docs/archive/a.md\n--- a/docs/archive/a.md\n+++ b/docs/archive/a.md\n@@ -1 +1,2 @@\n one\n+++ghp_" + "a" * 30 + "\n"
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}, diff_text=hunk))
        self.assertFalse(res["approve_ok"]); self.assertIn("secret", " ".join(res["reasons"]))
        self.assertEqual(g.added_lines(hunk), ["++ghp_" + "a" * 30])

    def test_api_list_differs_from_the_reviewed_commit(self):
        r = self.pr_of([f("docs/archive/a.md"), f("tekton/x.yaml")])
        Fake.files = [f("docs/archive/a.md")]  # the API list shown at another moment: benign only
        res = g.classify(args(r, {"checked": ["docs/archive/a.md"]}))
        self.assertEqual(res["class"], "B"); self.assertFalse(res["approve_ok"])
        self.assertIn("tekton/x.yaml", [b["path"] for b in res["b_files"]])

    def test_preview_only_class(self):
        Fake.files = [f("tekton/x.yaml")]
        res = g.classify(args(Repo(), preview=True)); self.assertEqual(res["class"], "B")

    # --- sanitize and advice
    def test_sanitize(self):
        t = ("![x](http://evil/a.png) see [doc](http://evil/x) and [ok](https://github.com/o/r/blob/x) <!-- factory:advice --> "
             "ping @kamcio2603 key sk-ant-abcdefghijk1234 ghp_" + "b" * 30 + " <script>x</script> " + "A" * 70 + " ```code```")
        s = g.sanitize(t, "o/r")
        for bad in ("evil", "factory:advice", "ghp_", "sk-ant", "<script", "AAAAAAAAAA", "@kamcio2603", "!["):
            self.assertNotIn(bad, s)
        self.assertIn("https://github.com/o/r/blob/x", s)
        self.assertIn("@​kamcio2603", s)

    def test_sanitize_unclosed_html_comment(self):
        for raw in ("ok <!-- unclosed", "ok <!<!-- nested -->", "a < b and c > d"):
            s = g.sanitize(raw, "o/r")
            self.assertNotIn("<!--", s)
            self.assertNotIn("<", s)
            self.assertNotIn(">", s)

    def test_sanitize_limit_does_not_split_entity(self):
        s = g.sanitize("x " * 149 + "xx<y", "o/r", 300)
        self.assertEqual(s, "x " * 149 + "xx")
        s = g.sanitize("x " * 148 + "x<", "o/r", 300)
        self.assertTrue(s.endswith("&lt;"))
        self.assertEqual(g.sanitize("a < b", "o/r"), "a &lt; b")

    def test_code_text_keeps_angle_brackets(self):
        self.assertEqual(g.code_text("a < b > `c`"), "a < b > ˋcˋ")
        self.assertNotIn("ghp_", g.code_text("ghp_" + "b" * 30))

    def gate(self, **kw):
        base = {"class": "B", "files": ["tekton/a.yaml", "agents/b.sh"], "b_files": [{"path": "tekton/a.yaml", "controls": "pipelines"},
                {"path": "agents/b.sh", "controls": "scripts"}], "lines": 40, "n_files": 2, "checked": 2}
        base.update(kw); return base

    def advice(self, adv, gate=None, findings=None):
        d = tempfile.mkdtemp(); os.makedirs(os.path.join(d, "tekton"))
        open(os.path.join(d, "tekton/a.yaml"), "w").write("a: 1\nb: secretvalue\n")
        return g.build_advice(gate or self.gate(), {"advice": adv}, findings or [], "o/r", d)

    def test_advice_fixed_parts_and_marker(self):
        out = self.advice({"opinion": "raczej tak", "reason": "ok <!-- factory:review -->"})
        self.assertTrue(out.startswith(g.MARKER))
        self.assertEqual(out.count("factory:"), 1)
        self.assertIn("Opinia AI (nie approve, nie zgoda na merge). Powstała z diffu, który mógł być przygotowany pod nią.", out)
        self.assertIn("Brak uwag nie oznacza, że zmiana jest bezpieczna. To nie jest zgoda na merge.", out)
        self.assertIn("Nie liczy się do wymaganego approve.", out)
        self.assertNotIn("Approve", out.replace("approve", "").replace("Opinia AI (nie approve", ""))
        self.assertLess(out.index("Opinia:") if "Opinia:" in out else out.index("**Opinia"), out.index("Brak uwag"))

    def test_opinion_rules(self):
        self.assertIn("**Opinia: raczej tak**", self.advice({"opinion": "raczej tak"}))
        self.assertIn("**Opinia: niepewna** (pokrycie częściowe)", self.advice({"opinion": "raczej tak"}, self.gate(checked=1)))
        self.assertIn("**Opinia: niepewna**", self.advice({"opinion": "raczej tak", "risks": [{"text": "x", "verified": "nie"}]}))
        self.assertIn("**Opinia: raczej tak**", self.advice({"opinion": "raczej tak", "risks": [{"text": "x", "verified": "nie dotyczy"}]}))
        self.assertIn("**Opinia: raczej nie** (zweryfikowany bloker)",
                      self.advice({"opinion": "raczej tak"}, findings=[{"severity": "blocker", "verified": True}]))
        self.assertIn("**Opinia: niepewna**", self.advice({"opinion": "Approve!"}))
        self.assertIn("**Opinia: niepewna**", self.advice({"opinion": "raczej tak"}, self.gate(lines=350)))

    def test_over_500_lines(self):
        out = self.advice({"opinion": "raczej tak", "risks": []}, self.gate(lines=900))
        self.assertIn("zbyt duża, by ją streścić wiarygodnie, przeczytaj diff", out); self.assertIn("Opinia: niepewna", out)

    def test_size_limit_and_citations(self):
        risks = [{"text": "r" * 400, "path": "tekton/a.yaml", "line": 2, "quote": "b: secretvalue"} for _ in range(4)]
        out = self.advice({"opinion": "niepewna", "risks": risks, "questions": ["q" * 300] * 4, "strengths": ["s" * 300] * 4})
        self.assertLessEqual(len(out.encode()), g.ADVICE_MAX_BYTES)
        self.assertIn("Opinia:", out); self.assertIn("Brak uwag", out)
        one = self.advice({"opinion": "niepewna", "risks": [{"text": "x", "path": "tekton/a.yaml", "line": 2, "quote": "b: secretvalue"},
                                                           {"text": "y", "path": "tekton/a.yaml", "line": 2, "quote": "nothing here"}]})
        self.assertIn("`tekton/a.yaml:2`", one); self.assertIn("(niezweryfikowane)", one)

    def test_quote_through_a_symlinked_directory(self):
        d = tempfile.mkdtemp(); out = tempfile.mkdtemp(); open(os.path.join(out, "x.txt"), "w").write("outside the clone\n")
        os.symlink(out, os.path.join(d, "docs"))
        self.assertFalse(g.verify_quote(d, "docs/x.txt", 1, "outside the clone"))

    def test_hostile_path_name_and_malformed_entries(self):
        gate = self.gate()
        gate["b_files"] = [{"path": "tekton/a``@someone``.yaml", "controls": "x"}]
        out = self.advice({"opinion": "niepewna", "risks": [5, ["x"], None, {"text": "ok"}], "questions": [7]}, gate)
        self.assertNotIn("@someone", out.replace("@\u200bsomeone", ""))
        self.assertIn("Opinia:", out); self.assertIn("ok", out)

    def test_secret_quote_not_cited(self):
        d = tempfile.mkdtemp(); open(os.path.join(d, "k.txt"), "w").write("token = ghp_" + "c" * 30 + "\n")
        t = g.item_text({"text": "leak", "path": "k.txt", "line": 1, "quote": "token = ghp_" + "c" * 30}, d, "o/r")
        self.assertNotIn("ghp_", t)

    # --- N1: approval carried over to an unchanged change
    BOT = "klaudiuszai[bot]"

    def approval(self, ids, commit, state="APPROVED", **kw):
        return {"id": 7, "state": state, "commit_id": commit, "login": self.BOT, "type": "Bot",
                "body": f"<!-- factory:review -->\nok\n\n<!-- factory:approved-patch-id:{ids} -->\n", **kw}

    def carried(self, mutate=None, edit=None):
        """An approved PR (head1, approval dismissed by GitHub), then the base moves and the branch merges it (head2)."""
        Fake.allowlist, Fake.fail_files, Fake.status = "docs/archive/**\n", False, {"state": "success", "statuses": []}
        r = self.edit_archive()
        head1 = r.head
        ids = g.change_ids(r.d, r.base, head1)[0]
        sh(r.d, "git", "checkout", "-q", "main")
        os.makedirs(os.path.join(r.d, "src"), exist_ok=True)
        open(os.path.join(r.d, "src/x.py"), "w").write("x\n")
        sh(r.d, "git", "add", "-A"); sh(r.d, "git", "commit", "-qm", "base moves")
        base2 = rev(r.d, "HEAD")
        sh(r.d, "git", "checkout", "-q", "pr"); sh(r.d, "git", "merge", "-q", "--no-edit", "main")
        if mutate:
            mutate(r.d); sh(r.d, "git", "add", "-A"); sh(r.d, "git", "commit", "-qm", "more")
        head2 = rev(r.d, "HEAD")
        Fake.files = [f("docs/archive/a.md")]
        Fake.reviews = [self.approval(ids, head1, "DISMISSED")]
        Fake.events = [{"id": 7, "msg": None}]
        Fake.pr_head, Fake.threads = head2, [True]
        Fake.runs = [{"name": "ci", "status": "completed", "conclusion": "success", "started_at": "1"}]
        a = args(r); a.base_sha, a.head_sha, a.post = base2, head2, False
        return a

    def refused(self, a, why=None):
        res = g.carry(a)
        self.assertFalse(res["carry"], res)
        if why:
            self.assertIn(why, " ".join(res["reasons"]))

    def test_carry_unchanged_change(self):
        a = self.carried(); res = g.carry(a)
        self.assertTrue(res["carry"], res["reasons"])
        self.assertEqual(Fake.posts, [])
        a = self.carried(); Fake.reviews[0]["state"] = "APPROVED"; Fake.events = []  # dismiss_stale_reviews off
        self.assertTrue(g.carry(a)["carry"])

    def test_carry_posts_approval_with_marker(self):
        a = self.carried(); a.post = True; res = g.carry(a)
        self.assertTrue(res["carry"], res["reasons"])
        self.assertEqual(len(Fake.posts), 1)
        self.assertIn("event=APPROVE", Fake.posts[0]); self.assertIn("factory:approved-patch-id:" + res["patch_id"] + " -->", Fake.posts[0])
        self.assertIn("factory:review -->", Fake.posts[0]); self.assertIn(f"commit_id={a.head_sha}", Fake.posts[0])
        # the posted body is itself carryable: its last line is the marker
        body = Fake.posts[0].split("body=", 1)[1]
        self.assertEqual(g.approved_ids({"body": body}), tuple(res["patch_id"].split()))

    def test_carry_refused_change(self):
        self.refused(self.carried(lambda d: open(os.path.join(d, "docs/archive/a.md"), "a").write("new line\n")), "differs")
        # whitespace only: git patch-id alone would call this identical
        self.refused(self.carried(lambda d: open(os.path.join(d, "docs/archive/a.md"), "w").write("one\ntwo \n")), "differs")

    def test_carry_refused_review_state(self):
        a = self.carried(); Fake.reviews[0]["body"] = "<!-- factory:review -->\nno approval here"; self.refused(a, "not an approval")
        a = self.carried(); Fake.reviews.append({"id": 9, "state": "COMMENTED", "commit_id": "x", "login": self.BOT, "type": "Bot",
                                                 "body": "<!-- factory:review -->\nlater"}); self.refused(a, "not an approval")
        a = self.carried(); Fake.reviews[0]["commit_id"] = a.head_sha; self.refused(a, "already")
        a = self.carried(); Fake.reviews = []; self.refused(a, "no earlier")
        # not the factory's App, not an approval state, marker not on the last line (quoted text)
        a = self.carried(); Fake.reviews[0]["login"] = "github-actions[bot]"; self.refused(a, "no earlier")
        a = self.carried(); Fake.reviews[0]["state"] = "COMMENTED"; self.refused(a, "not an approval")
        a = self.carried(); Fake.reviews[0]["state"] = "CHANGES_REQUESTED"; self.refused(a, "not an approval")
        a = self.carried(); Fake.reviews[0]["body"] += "footer line\n"; self.refused(a, "not an approval")
        # dismissed by a person (message given) or the dismissal cannot be read
        a = self.carried(); Fake.events = [{"id": 7, "msg": "I do not agree"}]; self.refused(a, "person")
        a = self.carried(); Fake.events = []; self.refused(a, "person")
        a = self.carried(); Fake.reviews.append({"id": 11, "state": "CHANGES_REQUESTED", "commit_id": "x", "login": "kamil", "type": "User", "body": ""})
        self.refused(a, "requested changes")

    def test_carry_refused_conditions(self):
        a = self.carried(); Fake.pr_head = "0" * 40; self.refused(a, "moved")
        a = self.carried(); Fake.runs[0]["conclusion"] = "failure"; self.refused(a, "checks")
        a = self.carried(); Fake.runs[0]["status"] = "in_progress"; self.refused(a, "checks")
        a = self.carried(); Fake.runs = []; self.refused(a, "checks")  # nothing registered yet
        a = self.carried(); Fake.runs = []; Fake.status = {"state": "pending", "statuses": []}; self.refused(a, "checks")
        a = self.carried(); Fake.status = {"state": "failure", "statuses": [{}]}; self.refused(a, "checks")
        a = self.carried(); Fake.status = {"state": "pending", "statuses": [{}]}; self.refused(a, "checks")
        a = self.carried(); Fake.threads = [True, False]; self.refused(a, "threads")
        a = self.carried(); Fake.allowlist = None; self.refused(a, "gate")
        a = self.carried(); Fake.files = [f("tekton/x.yaml")]; self.refused(a, "gate")
        a = self.carried(); Fake.fail_files = True; self.refused(a, "could not be decided")

    def test_carry_statuses_only_is_no_ci(self):
        a = self.carried(); Fake.runs = []; Fake.status = {"state": "success", "statuses": [{}]}
        self.refused(a, "checks")

    def test_carry_neutral_only_is_no_ci(self):
        a = self.carried(); Fake.runs[0]["conclusion"] = "neutral"; self.refused(a, "no check has succeeded")

    def test_carry_post_refused(self):
        a = self.carried(); a.post = True
        orig = Fake.gh
        def deny(*args, check=True):
            if "POST" in " ".join(args):
                return subprocess.CompletedProcess(args, 1, "", "HTTP 422")
            return orig(*args, check=check)
        g.gh = deny
        try:
            self.refused(a, "refused")
        finally:
            g.gh = Fake.gh

    def test_change_ids_ignore_base_movement(self):
        r = self.edit_archive(); a = self.carried()
        self.assertEqual(g.change_ids(r.d, r.base, r.head)[0], g.change_ids(a.clone, a.base_sha, a.head_sha)[0])


class GateReasons(unittest.TestCase):
    """The diff gate (D1) shares the classes of approve_gate.py: decide_class is what classify uses, gate_paths feeds
    factory_gate_reasons (classB). Golden: classify keeps its answers for the same paths."""
    PATTERNS = ["docs/archive/**"]

    def test_decide_class_golden(self):
        cases = [(["scripts/x.sh"], "B"), (["src/a.py", "deploy/x.yaml"], "B"), (["CLAUDE.md"], "B"), (["src/CLAUDE.md"], "B"),
                 (["README.md"], "B"), ([".github/factory-allowlist"], "B"), (["docs/archive/a.md"], "A"),
                 (["docs/archive/a.md", "src/a.py"], "C"), (["src/a.py"], "C"), (["tekton/x.yaml", "docs/archive/a.md"], "B")]
        for names, want in cases:
            self.assertEqual(g.decide_class(names, self.PATTERNS), want, names)
        self.assertEqual(g.decide_class([], self.PATTERNS, False), "C")
        self.assertEqual(g.decide_class(["docs/archive/a.md"], []), "C")  # no allowlist: not class A

    def test_default_allow_mode(self):
        d = lambda names, ex=(): g.decide_class(names, [], True, True, ex)
        self.assertEqual(d(["src/a.py", "docs/x.md"]), "A")
        self.assertEqual(d(["src/a.py", "scripts/x.sh"]), "B")  # protected paths stay class B
        self.assertEqual(d(["src/a.py", "secret/x.txt"], ["secret/**"]), "C")  # exclusion
        self.assertEqual(g.decide_class([], [], False, True, []), "C")
        self.assertEqual(g.parse_excludes("# c\n\nsecret/**\n/abs\n../x\n*.key\n"), ["secret/**", "*.key"])
        os.environ["REVIEW_DEFAULT_ALLOW_REPOS"] = "O/Infra other/x"
        try:
            self.assertTrue(g.default_allow("o/infra")); self.assertFalse(g.default_allow("o/in"))
        finally:
            del os.environ["REVIEW_DEFAULT_ALLOW_REPOS"]
        self.assertFalse(g.default_allow("o/infra"))

    def test_default_allow_through_classify(self):
        os.environ["REVIEW_DEFAULT_ALLOW_REPOS"] = "o/r"
        a = argparse.Namespace(repo="o/r", pr="1", base_sha="a" * 40, head_sha="", clone="", diff="", review_json="", out="", preview=True)
        try:
            Fake.fail_allow, Fake.fail_files = True, False  # the allowlist is not read at all in this mode
            Fake.requested = []; Fake.exclude, Fake.fail_exclude = None, False
            Fake.files = [f("src/a.py")]
            self.assertEqual(g.classify(a)["class"], "A")
            self.assertTrue(all("factory-exclude" in r and "ref=" + "c" * 40 in r for r in Fake.requested) and Fake.requested)
            Fake.exclude = "src/**\n"
            self.assertEqual(g.classify(a)["class"], "C")
            Fake.files = [f("src/a\nb.py")]  # a newline in the name does not slip past an exclusion
            self.assertEqual(g.classify(a)["class"], "C")
            Fake.exclude, Fake.fail_exclude = None, True
            Fake.files = [f("src/a.py")]
            self.assertEqual(g.classify(a)["class"], "B")  # unreadable exclusions: fail-closed
            Fake.fail_exclude = False; Fake.fail_allow = False; Fake.allowlist = "docs/archive/**\n"
            Fake.files = [f("scripts/x.sh")]
            self.assertEqual(g.classify(a)["class"], "B")
        finally:
            del os.environ["REVIEW_DEFAULT_ALLOW_REPOS"]
            Fake.allowlist, Fake.exclude, Fake.fail_exclude, Fake.fail_allow = None, None, False, False
        Fake.requested = []; Fake.fail_allow = False; Fake.files = [f("docs/archive/a.md")]; Fake.allowlist = "docs/archive/**\n"
        self.assertEqual(g.classify(a)["class"], "A")  # allowlist mode: factory-exclude is never requested
        self.assertFalse(any("factory-exclude" in r for r in Fake.requested))
        Fake.allowlist = None

    def test_classify_matches_decide_class(self):
        Fake.allowlist, Fake.fail_allow, Fake.fail_files = "docs/archive/**\n", False, False
        for files, want in [([f("scripts/x.sh")], "B"), ([f("docs/archive/a.md")], "A"), ([f("src/a.py")], "C"),
                            ([f("docs/archive/new.md", prev="agents/old.py")], "B")]:
            Fake.files = files
            a = argparse.Namespace(repo="o/r", pr="1", base_sha="a" * 40, head_sha="", clone="", diff="", review_json="", out="", preview=True)
            self.assertEqual(g.classify(a)["class"], want, files)

    def test_gate_paths_each_class(self):
        text = lambda: "docs/archive/**\n"
        self.assertEqual(g.gate_paths(["src/a.py", "tekton/p.yaml"], text), {"class": "B", "error": None})
        self.assertEqual(g.gate_paths(["docs/archive/a.md"], text), {"class": "A", "error": None})
        self.assertEqual(g.gate_paths(["src/a.py"], text), {"class": "C", "error": None})
        self.assertEqual(g.gate_paths([], text)["class"], "C")

    def test_gate_paths_rename_both_sides_and_allowlist(self):
        # a rename out of a protected path arrives as two paths: the protected side makes it B even into the allowlist
        text = lambda: "docs/archive/**\n"
        self.assertEqual(g.gate_paths(["docs/archive/new.md", "agents/old.py"], text)["class"], "B")
        # an allowlist line that covers a protected path is dropped, so it never lifts class B
        evil = lambda: "agents/**\nscripts/run.sh\ndocs/archive/**\n"
        self.assertEqual(g.gate_paths(["agents/a.py"], evil)["class"], "B")
        self.assertEqual(g.gate_paths(["scripts/run.sh"], evil)["class"], "B")

    def test_gate_paths_allowlist_unreadable_is_B(self):
        def boom():
            raise RuntimeError("allowlist unreadable: HTTP 500")
        r = g.gate_paths(["docs/archive/a.md"], boom)
        self.assertEqual(r["class"], "B"); self.assertIn("unreadable", r["error"])

    def test_gate_paths_default_allow_and_exclude(self):
        os.environ["REVIEW_DEFAULT_ALLOW_REPOS"] = "o/r"
        def no_allowlist():
            raise AssertionError("the allowlist is not read for a default-allow repository")
        ex = lambda: "src/**\n"
        try:
            self.assertEqual(g.gate_paths(["src/a.py", "docs/x.md"], no_allowlist, repo="o/r", fetch_exclude=lambda: ""),
                             {"class": "A", "error": None})
            self.assertEqual(g.gate_paths(["src/a.py"], no_allowlist, repo="o/r", fetch_exclude=ex)["class"], "C")
            self.assertEqual(g.gate_paths(["scripts/x.sh", "docs/x.md"], no_allowlist, repo="o/r", fetch_exclude=ex)["class"], "B")
            self.assertEqual(g.gate_paths([], no_allowlist, repo="o/r", fetch_exclude=ex)["class"], "C")
            def boom():
                raise RuntimeError("exclusions unreadable: HTTP 500")
            r = g.gate_paths(["docs/x.md"], no_allowlist, repo="o/r", fetch_exclude=boom)
            self.assertEqual(r["class"], "B"); self.assertIn("unreadable", r["error"])
            # a default-allow repository without a reader for the exclusions fails closed
            self.assertEqual(g.gate_paths(["docs/x.md"], no_allowlist, repo="o/r")["class"], "B")
            # another repository keeps the allowlist rules
            self.assertEqual(g.gate_paths(["docs/archive/a.md"], lambda: "docs/archive/**\n", repo="o/other")["class"], "A")
        finally:
            del os.environ["REVIEW_DEFAULT_ALLOW_REPOS"]

    def test_gate_paths_normalizes_paths(self):
        text = lambda: "docs/archive/**\n"
        self.assertEqual(g.gate_paths(["./docs/archive/a.md"], text), {"class": "A", "error": None})
        self.assertEqual(g.gate_paths(["  docs/archive/a.md\t"], text)["class"], "A")
        self.assertEqual(g.gate_paths(["././scripts/run.sh"], text)["class"], "B")
        # a leading ./ must not hide a protected path from b_reason()
        self.assertEqual(g.gate_paths(["./.github/workflows/ci.yml", "docs/archive/a.md"], text)["class"], "B")
        # blank lines are dropped
        self.assertEqual(g.gate_paths(["  \t", "docs/archive/a.md"], text)["class"], "A")

    def test_paths_command_default_allow_reads_excludes(self):
        import io, contextlib
        seen = []
        orig_gh, orig_in = g.gh, sys.stdin
        os.environ["REVIEW_DEFAULT_ALLOW_REPOS"] = "o/r"
        def gh(*a, check=True):
            seen.append(" ".join(a)); return Fake.gh(*a, check=check)
        g.gh = gh
        Fake.allowlist, Fake.fail_allow = "docs/archive/**\n", True  # would be class B if the allowlist were read
        Fake.exclude, Fake.fail_exclude = "src/**\n", False
        Fake.requested = []
        try:
            def run(names):
                sys.stdin = io.StringIO(names); out = io.StringIO()
                sys.argv = ["approve_gate.py", "paths", "--repo", "o/r", "--base-ref", "main"]
                with contextlib.redirect_stdout(out):
                    self.assertEqual(g.main(), 0)
                return json.loads(out.getvalue())
            self.assertEqual(run("docs/a.md\n")["class"], "A")
            self.assertEqual(run("./src/a.py\n")["class"], "C")
            self.assertTrue(any("contents/.github/factory-exclude" in x and "ref=main" in x for x in seen))
            self.assertFalse(any("factory-allowlist" in x for x in seen))
        finally:
            g.gh, sys.stdin = orig_gh, orig_in
            del os.environ["REVIEW_DEFAULT_ALLOW_REPOS"]
            Fake.allowlist, Fake.fail_allow, Fake.exclude, Fake.fail_exclude = None, False, None, False
            Fake.requested = []

    def test_paths_command_reads_allowlist_of_the_base_ref(self):
        import io, contextlib
        seen = []
        orig_gh, orig_in = g.gh, sys.stdin
        def gh(*a, check=True):
            seen.append(" ".join(a)); return Fake.gh(*a, check=check)
        g.gh = gh; Fake.allowlist, Fake.fail_allow = "docs/archive/**\n", False
        try:
            for names, want in [("docs/archive/a.md\n", "A"), ("src/a.py\ndeploy/x\n", "B")]:
                sys.stdin = io.StringIO(names); out = io.StringIO()
                sys.argv = ["approve_gate.py", "paths", "--repo", "o/r", "--base-ref", "release/1.0"]
                with contextlib.redirect_stdout(out):
                    self.assertEqual(g.main(), 0)
                self.assertEqual(json.loads(out.getvalue())["class"], want)
            self.assertTrue(any("ref=release/1.0" in x for x in seen))
            sys.stdin = io.StringIO("x\n"); sys.argv = ["approve_gate.py", "paths", "--repo", "o/r", "--base-ref", "a;rm b"]
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(g.main(), 2)
        finally:
            g.gh, sys.stdin = orig_gh, orig_in



class ExemptAndPinTest(unittest.TestCase):
    FACTORY = "Majowka/ai-software-factory"
    OLD, NEW = "a" * 40, "b" * 40

    def test_exempt_paths_only_in_factory_repo(self):
        self.assertIsNone(g.b_reason("agents/skills/x/SKILL.md", self.FACTORY))
        self.assertIsNotNone(g.b_reason("agents/tests/scope-guard-test.sh", self.FACTORY))
        self.assertIsNotNone(g.b_reason("agents/skills/code-review/SKILL.md", self.FACTORY))
        self.assertIsNotNone(g.b_reason("agents/skills/x/SKILL.md", "Majowka/mesh-manager"))
        self.assertIsNotNone(g.b_reason("agents/skills/x/SKILL.md"))  # publish gate: no repo, no exemption
        self.assertEqual(g.decide_class(["agents/skills/x/SKILL.md"], [], True, False, (), self.FACTORY), "A")

    def test_gate_and_tekton_stay_protected(self):
        for path in ["agents/approve-gate/approve_gate.py", "agents/tests/approve_gate_test.py", "agents/Dockerfile",
                     "tekton/x.yaml", "agents/agent-config/routing.env", "agents/agent-config/agent-run.sh",
                     "agents/reconcile/reconcile.sh",
                     "agents/skills/../approve-gate/approve_gate.py"]:
            self.assertEqual(g.decide_class([path], [], True, False, (), self.FACTORY), "B", path)
        self.assertEqual(g.decide_class(["agents/skills/a.md", "tekton/x.yaml"], [], True, False, (), self.FACTORY), "B")

    def fake_gh(self, statuses):
        def f(*args, check=True):
            a = " ".join(args)
            out = statuses["default"] if a.endswith(".default_branch") else statuses["compare"].pop(0)
            return subprocess.CompletedProcess(args, 0, out + "\n", "")
        return f

    def pin_diff(self, old=None, new=None, path="agents"):
        old, new = old or self.OLD, new or self.NEW
        u = "  - https://github.com/Majowka/ai-software-factory//%s?ref=%s"
        return f"--- a/x\n+++ b/x\n@@\n-{u % (path, old)}\n+{u % (path, new)}\n"

    def test_pin_ok(self):
        ok, why = g.pin_change_ok("Majowka/gitops", [g.PIN_REPOS["majowka/gitops"][0]], self.pin_diff(),
                                  self.fake_gh({"default": "master", "compare": ["ahead", "ahead"]}))
        self.assertTrue(ok, why)

    def test_pin_newtag_swap(self):
        f = g.PIN_REPOS["majowka/gitops"][0]
        ok_gh = lambda *extra: self.fake_gh({"default": "master", "compare": ["ahead", "ahead"] * 2 + list(extra)})
        entry = "   - name: ghcr.io/majowka/factory-agent\n"
        tag = lambda ind="    ", o=None, n=None: f"-{ind}newTag: {o or self.OLD}\n+{ind}newTag: {n or self.NEW}\n"
        d = self.pin_diff() + "@@\n" + entry + tag()
        ok, why = g.pin_change_ok("Majowka/gitops", [f], d, ok_gh())
        self.assertTrue(ok, why)
        # only a 40-hex tag swap that is ahead of the old one: not a name change, not the reviewer digest, not a downgrade
        for bad in (entry + f"-    newTag: {self.OLD}\n+    newTag: latest\n",
                    entry + f"-    digest: sha256:{'a' * 64}\n+    digest: sha256:{'b' * 64}\n",
                    # the tag moved to another entry (the reviewer's) or re-indented: the agent would fall back to :latest
                    "   - name: factory-agent-reviewer\n" + tag(),
                    entry + tag("      "),
                    # removed under the agent entry, added under another entry (the agent loses its pin)
                    entry + f"-    newTag: {self.OLD}\n   - name: factory-agent-reviewer\n+    newTag: {self.NEW}\n",
                    entry + f"-    newTag: {self.OLD}\n+      newTag: {self.NEW}\n",
                    tag()):  # no entry line before it
            self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], self.pin_diff() + "@@\n" + bad, ok_gh())[0], bad)
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], d, self.fake_gh({"default": "master", "compare": ["ahead", "ahead", "behind"]}))[0])

    def test_pin_rejects(self):
        f = g.PIN_REPOS["majowka/gitops"][0]
        gh_ok = lambda: self.fake_gh({"default": "master", "compare": ["ahead", "ahead"]})
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f, "other.yaml"], self.pin_diff(), gh_ok())[0])
        self.assertFalse(g.pin_change_ok("Majowka/mesh-manager", [f], self.pin_diff(), gh_ok())[0])
        bad = self.pin_diff().replace("Majowka/ai-software-factory", "evil/x")
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], bad, gh_ok())[0])
        extra = self.pin_diff() + "+  - evil.yaml\n"
        sep = self.pin_diff() + "----\n++++\n"  # a removed and an added YAML separator hidden next to the swap
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], sep, gh_ok())[0])
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], extra, gh_ok())[0])
        # new commit not ahead of old (downgrade) or not on the default branch (unmerged branch)
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], self.pin_diff(), self.fake_gh({"default": "master", "compare": ["behind"]}))[0])
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], self.pin_diff(), self.fake_gh({"default": "master", "compare": ["ahead", "diverged"]}))[0])
        # path change inside the same ref swap is not allowed
        two = self.pin_diff().replace("//agents?", "//agents?", 1)
        mism = two.replace("+  - https://github.com/Majowka/ai-software-factory//agents", "+  - https://github.com/Majowka/ai-software-factory//tekton")
        self.assertFalse(g.pin_change_ok("Majowka/gitops", [f], mism, gh_ok())[0])

def run(name, concl="success", app=15368, slug="github-actions", t="1", status="completed"):
    return {"name": name, "status": status, "conclusion": concl, "started_at": t, "app": {"id": app, "slug": slug}}


class ThreadsCommandTest(unittest.TestCase):
    """`threads` (the recheck after a wait): outdated threads do not count, a person's changes-requested review does."""
    def setUp(self):
        self.orig = g.gh; g.gh = Fake.gh
        Fake.reviews, Fake.threads, Fake.outdated = [], [], ()

    def tearDown(self):
        g.gh = self.orig; Fake.reviews, Fake.threads, Fake.outdated = [], [], ()

    def rc(self):
        sys.argv = ["approve_gate.py", "threads", "--repo", "o/r", "--pr", "1"]
        return g.main()

    def test_threads(self):
        self.assertEqual(self.rc(), 0)
        Fake.threads = [True, False]; self.assertEqual(self.rc(), 1)
        Fake.outdated = (1,); self.assertEqual(self.rc(), 0)  # the only open thread is outdated
        Fake.threads = [False]; Fake.outdated = (); self.assertEqual(self.rc(), 1)

    def test_body_only_changes_requested(self):
        Fake.reviews = [{"id": 5, "state": "CHANGES_REQUESTED", "commit_id": "a", "body": "x", "login": "kamcio2603", "type": "User"}]
        self.assertEqual(self.rc(), 1)
        Fake.reviews.append({"id": 6, "state": "APPROVED", "commit_id": "a", "body": "x", "login": "kamcio2603", "type": "User"})
        self.assertEqual(self.rc(), 0)  # the latest state of that person wins


class ChecksTest(unittest.TestCase):
    """checks_verdict: told apart by (app, name); required contexts; zero / neutral checks; branch rules."""
    def setUp(self):
        Fake.runs, Fake.status, Fake.rules = [], {"state": "success", "statuses": []}, []
        os.environ.pop("REVIEW_REQUIRED_CHECKS", None)

    def tearDown(self):
        os.environ.pop("REVIEW_REQUIRED_CHECKS", None)

    def verdict(self):
        return g.checks_verdict("o/r", "a" * 40, "main")

    def test_no_checks_or_neutral_only(self):
        self.assertFalse(self.verdict()[0])
        Fake.runs = [run("CodeRabbit", "neutral"), run("x", "skipped")]
        self.assertFalse(self.verdict()[0])
        Fake.runs.append(run("tests"))
        self.assertTrue(self.verdict()[0])

    def test_statuses_are_no_evidence(self):
        Fake.status = {"state": "success", "statuses": [{"context": "kustomize"}]}
        self.assertFalse(self.verdict()[0])

    def test_failing_other_app_with_same_name_blocks(self):
        Fake.runs = [run("tests"), run("tests", "failure", app=7, slug="evil", t="2")]
        self.assertFalse(self.verdict()[0])

    def test_green_other_app_does_not_replace_red_actions_run(self):
        # same name, other app is newer and green: the latest per (app, name) of Actions is still red
        Fake.runs = [run("tests", "failure", t="1"), run("tests", "success", app=7, slug="evil", t="2")]
        self.assertFalse(self.verdict()[0])

    def test_required_needs_actions_app(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:tests p/q:other"
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests", "integration_id": 15368}]}}]
        Fake.runs = [run("tests", app=7, slug="evil")]
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertIn("tests", why)
        Fake.runs = [run("tests")]
        self.assertTrue(self.verdict()[0])

    def test_required_present_unfinished_third_party_check_does_not_block(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:tests"
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests", "integration_id": 15368}]}}]
        pending = run("CodeRabbit", "neutral", app=9, slug="coderabbit")
        pending["status"], pending["conclusion"] = "in_progress", None
        Fake.runs = [run("tests"), pending]
        self.assertTrue(self.verdict()[0])
        Fake.runs = [run("tests"), run("CodeRabbit", "failure", app=9, slug="coderabbit")]
        self.assertFalse(self.verdict()[0])  # a finished failing check still blocks
        Fake.runs = [pending]  # the required one has not succeeded
        self.assertFalse(self.verdict()[0])

    def test_strict_unfinished_third_party_check_blocks(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:tests"
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests", "integration_id": 15368}]}}]
        pending = run("CodeRabbit", "neutral", app=9, slug="coderabbit")
        pending["status"], pending["conclusion"] = "in_progress", None
        Fake.runs = [run("tests"), pending]
        self.assertFalse(g.checks_verdict("o/r", "a" * 40, "main", strict=True)[0])  # carry-over keeps the full rule
        self.assertTrue(self.verdict()[0])

    def test_unfinished_actions_run_says_still_running(self):
        pending = run("kustomize"); pending["status"], pending["conclusion"] = "in_progress", None
        Fake.runs = [pending]
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertIn("still running", why)  # review-publish.sh waits on this word
        Fake.runs = [run("kustomize", "failure")]
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertNotIn("still running", why)  # a finished red check ends the wait

    def test_red_wins_over_running_in_any_order(self):
        pending = run("kustomize"); pending["status"], pending["conclusion"] = "in_progress", None
        for runs in ([pending, run("tests", "failure")], [run("tests", "failure"), pending]):
            Fake.runs = runs
            ok, why = self.verdict()
            self.assertFalse(ok); self.assertNotIn("still running", why)

    def test_failed_status_wins_over_running_check(self):
        pending = run("kustomize"); pending["status"], pending["conclusion"] = "in_progress", None
        Fake.runs = [pending]
        Fake.status = {"state": "failure", "statuses": [{"context": "x"}]}
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertNotIn("still running", why)

    def test_check_named_still_running_is_not_pending(self):
        Fake.runs = [run("still running", "failure")]
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertFalse(why.startswith("check ") and why.endswith(" is still running"))

    def test_unfinished_non_required_actions_run_blocks(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:tests"
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests", "integration_id": 15368}]}}]
        lint = run("lint")
        lint["status"], lint["conclusion"] = "in_progress", None
        Fake.runs = [run("tests"), lint]
        self.assertFalse(self.verdict()[0])

    def test_no_required_unfinished_check_blocks(self):
        pending = run("CodeRabbit", "neutral", app=9, slug="coderabbit")
        pending["status"], pending["conclusion"] = "in_progress", None
        Fake.runs = [run("tests"), pending]
        self.assertFalse(self.verdict()[0])

    def test_required_context_with_spaces_and_emoji(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:CI%20/%20Backend o/r:\U0001F4CA%20Quality%20Gates"
        self.assertEqual(g.required_checks("o/r"), ["CI / Backend", "\U0001F4CA Quality Gates"])
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [
            {"context": "CI / Backend", "integration_id": 15368}, {"context": "\U0001F4CA Quality Gates", "integration_id": 15368}]}}]
        Fake.runs = [run("CI / Backend")]
        self.assertIn("Quality Gates", self.verdict()[1])
        Fake.runs.append(run("\U0001F4CA Quality Gates"))
        self.assertTrue(self.verdict()[0])

    def test_required_ruleset_mismatch_or_unreadable(self):
        os.environ["REVIEW_REQUIRED_CHECKS"] = "o/r:tests"
        Fake.runs = [run("tests")]
        Fake.rules = []
        self.assertIn("do not require", self.verdict()[1])
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests"}]}}]
        self.assertIn("do not require", self.verdict()[1])  # no integration_id: any app could satisfy the rule
        Fake.rules = None
        self.assertIn("could not be read", self.verdict()[1])
        Fake.rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "tests", "integration_id": 15368}]}}]
        self.assertTrue(self.verdict()[0])

    def test_pending_combined_status_blocks(self):
        Fake.runs = [run("tests")]
        Fake.status = {"state": "pending", "statuses": [{}]}
        ok, why = self.verdict()
        self.assertFalse(ok); self.assertEqual(why, "the combined commit status is " + g.PENDING_WORD)


if __name__ == "__main__":
    unittest.main(verbosity=1)
