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
    reviews, runs, status, threads, pr_head, posts = [], [], {"state": "success", "statuses": []}, [], "", []

    @classmethod
    def gh(cls, *args, check=True):
        a = " ".join(args)
        if "/pulls/" in a and "/files" in a:
            if cls.fail_files:
                raise RuntimeError("boom")
            return subprocess.CompletedProcess(args, 0, "\n".join(json.dumps(f) for f in cls.files), "")
        if "contents/.github/factory-allowlist" in a:
            if cls.fail_allow:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 500")
            if cls.allowlist is None:
                return subprocess.CompletedProcess(args, 1, "", "HTTP 404 Not Found")
            return subprocess.CompletedProcess(args, 0, cls.allowlist, "")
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
            nodes = [{"isResolved": x} for x in cls.threads]
            return subprocess.CompletedProcess(args, 0, json.dumps({"data": {"repository": {"pullRequest": {"reviewThreads": {
                "pageInfo": {"hasNextPage": False}, "nodes": nodes}}}}}), "")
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
    def test_b_paths(self):
        for p in [".github/workflows/x.yml", "tekton/a.yaml", "agents/x.sh", "apps/ai-factory/k.yaml", "workers/r/index.ts", "noc/a", "scripts/a.py",
                  "terraform/main.tf", "ans_inventory/hosts", "infragraph/a", "secrets/a", "CLAUDE.md", "docs/sub/CLAUDE.md", "a/AGENTS.md",
                  ".claude/settings.json", "x/.claude/s.json", ".mcp.json", "opencode.json", "docs/runbooks/a.md", "docs/gotchas/k3s.md",
                  "docs/conventions/a.md", "docs/obsidian-wiki/a.md", "todo/a.md", "TODO.md", "README.md", "group_vars/all/vault.yml",
                  "tailscale/acl.hujson", "Tekton/a.yaml", "TOOLS/../x" and "scripts/A.PY"]:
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
                    "docs/runbooks/a.md", "CLAUDE.md", "x/AGENTS.md", "docs/*/a.md/.claude/x", "a\\b"]:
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
    def carried(self, mutate=None):
        """An approved PR (head1), then the base moves and the branch merges it (head2): the same change on a new head."""
        r = self.edit_archive()
        head1 = r.head
        pid = g.patch_id(r.d, r.base, head1)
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
        Fake.reviews = [{"id": 7, "state": "DISMISSED", "commit_id": head1,
                         "body": f"<!-- factory:review -->\nok\n<!-- factory:approved-patch-id:{pid} -->\n"}]
        Fake.pr_head, Fake.threads = head2, [True]
        Fake.runs = [{"name": "ci", "status": "completed", "conclusion": "success", "started_at": "1"}]
        a = args(r); a.base_sha, a.head_sha, a.post = base2, head2, False
        return a

    def test_carry_unchanged_change(self):
        a = self.carried(); res = g.carry(a)
        self.assertTrue(res["carry"], res["reasons"])
        self.assertEqual(Fake.posts, [])

    def test_carry_posts_approval_with_marker(self):
        a = self.carried(); a.post = True; res = g.carry(a)
        self.assertTrue(res["carry"], res["reasons"])
        self.assertEqual(len(Fake.posts), 1)
        self.assertIn("event=APPROVE", Fake.posts[0]); self.assertIn("factory:approved-patch-id:" + res["patch_id"], Fake.posts[0])
        self.assertIn("factory:review -->", Fake.posts[0]); self.assertIn(f"commit_id={a.head_sha}", Fake.posts[0])

    def test_carry_refused(self):
        a = self.carried(lambda d: open(os.path.join(d, "docs/archive/a.md"), "a").write("new line\n"))
        self.assertFalse(g.carry(a)["carry"])  # content changed: patch-id differs
        a = self.carried(); Fake.reviews[0]["body"] = "<!-- factory:review -->\nno approval here"
        self.assertFalse(g.carry(a)["carry"])  # the last review was not an approval
        a = self.carried(); Fake.reviews.append({"id": 9, "state": "COMMENTED", "commit_id": "x", "body": "<!-- factory:review -->\nlater"})
        self.assertFalse(g.carry(a)["carry"])  # a later review of the factory ends the chain
        a = self.carried(); Fake.reviews[0]["commit_id"] = a.head_sha
        self.assertFalse(g.carry(a)["carry"])  # approval already for this commit (a human may have dismissed it)
        a = self.carried(); Fake.reviews = []
        self.assertFalse(g.carry(a)["carry"])
        a = self.carried(); Fake.pr_head = "0" * 40
        self.assertFalse(g.carry(a)["carry"])  # head moved
        a = self.carried(); Fake.runs[0]["conclusion"] = "failure"
        self.assertFalse(g.carry(a)["carry"])  # red check
        a = self.carried(); Fake.runs[0]["status"] = "in_progress"
        self.assertFalse(g.carry(a)["carry"])  # running check
        a = self.carried(); Fake.status = {"state": "failure", "statuses": [{}]}
        self.assertFalse(g.carry(a)["carry"])
        a = self.carried(); Fake.threads = [True, False]
        self.assertFalse(g.carry(a)["carry"])  # open thread
        a = self.carried(); Fake.allowlist = None
        self.assertFalse(g.carry(a)["carry"])  # no longer class A
        a = self.carried(); Fake.files = [f("tekton/x.yaml")]
        self.assertFalse(g.carry(a)["carry"])
        a = self.carried(); Fake.fail_files = True
        self.assertFalse(g.carry(a)["carry"])  # fail-closed on an API error

    def test_patch_id_ignores_base_movement(self):
        r = self.edit_archive(); a = self.carried()
        self.assertEqual(g.patch_id(r.d, r.base, r.head), g.patch_id(a.clone, a.base_sha, a.head_sha))


if __name__ == "__main__":
    unittest.main(verbosity=1)
