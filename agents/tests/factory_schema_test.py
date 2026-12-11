"""JSON Schema of .factory/factory.yaml (agents/factory-config/factory.schema.json): the file of this repository fits it,
invalid files are rejected, and the loader reports schema errors without changing its result."""
import json
import os
import sys
import unittest

try:
    import jsonschema  # noqa: F401
except ImportError:
    jsonschema = None

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "agents", "factory-config"))
import factory_config as fc  # noqa: E402


def errs(text):
    return fc.schema_errors(fc.parse_yaml(text))


@unittest.skipIf(jsonschema is None, "jsonschema not installed (CI installs it and checks)")
class FactorySchemaTest(unittest.TestCase):
    def test_schema_is_valid_schema(self):
        with open(fc.SCHEMA_FILES[0], encoding="utf-8") as f:
            jsonschema.Draft202012Validator.check_schema(json.load(f))

    def test_own_factory_yaml_fits(self):
        with open(os.path.join(ROOT, ".factory", "factory.yaml"), encoding="utf-8") as f:
            self.assertEqual(errs(f.read()), [])

    def test_docs_example_sections_fit(self):
        text = "version: 1\nverify: {script: .factory/verify.sh, env: {REPO_SHARDS: '4'}, services: [postgres]}\n" \
               "ci: {known_failures: [{pattern: 'x.*', reason: r}], wait_seconds: 0}\nprotected_paths: [deploy/]\n" \
               "auto_merge: false\nreview: {blocking: [blocker, major], advice: true}\n" \
               "engines: {default: opencode, tasks: {plan: claude}, models: {claude: {default: sonnet, plan: opus}}}\n" \
               "triage: {split_size: L}\nskills: {packs: [python]}\nissues: {auto_run_new: true}\n" \
               "requirements: {enabled: true, max_open: 2}\nbudgets: {opus_plans_per_task: 1}\n"
        self.assertEqual(errs(text), [])

    def test_negative_cases_are_rejected(self):
        bad = {
            "unknown top-level key": "version: 1\nbogus: 1\n",
            "operator-only key": "version: 1\napprove: true\n",
            "bad engine": "version: 1\nengines: {default: gpt}\n",
            "bad task": "version: 1\nengines: {tasks: {nope: claude}}\n",
            "bad split_size": "version: 1\ntriage: {split_size: XL}\n",
            "string for int": "version: 1\nverify: {max_fix_attempts: x}\n",
            "script and command": "version: 1\nverify: {script: .factory/a.sh, command: make}\n",
            "script outside .factory": "version: 1\nverify: {script: scripts/a.sh}\n",
            "bad env name": "version: 1\nverify: {env: {PATH: x}}\n",
            "bad severity": "version: 1\nreview: {blocking: [critical]}\n",
            "known_failures without reason": "version: 1\nci: {known_failures: [{pattern: x}]}\n",
            "unknown key in section": "version: 1\nreview: {bogus: 1}\n",
        }
        for name, text in bad.items():
            with self.subTest(name):
                self.assertTrue(errs(text), name)

    def test_missing_or_wrong_version_is_rejected(self):
        self.assertTrue(fc.schema_errors({}))
        self.assertTrue(fc.schema_errors({"version": 2}))

    def test_broken_schema_gives_none_not_exception(self):
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            f.write('{"type": 12}')
        old = fc.SCHEMA_FILES
        fc.SCHEMA_FILES = (f.name,)
        try:
            self.assertIsNone(fc.schema_errors({"version": 1}))
        finally:
            fc.SCHEMA_FILES = old
            os.unlink(f.name)

    def test_validate_schema_strict_exit_codes(self):
        import tempfile
        for text, want_plain, want_strict in (("version: 1\ntriage: {split_size: L}\n", 0, 0),
                                              ("version: 1\nbogus: 1\n", 0, 1)):
            with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
                f.write(text)
            try:
                self.assertEqual(fc.main(["validate", f.name, "--operator", "/nonexistent"]), want_plain)
                self.assertEqual(fc.main(["validate", f.name, "--operator", "/nonexistent", "--schema-strict"]), want_strict)
            finally:
                os.unlink(f.name)


if __name__ == "__main__":
    unittest.main()
