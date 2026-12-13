"""Regression tests for repository allowlists in the PR review prepare step."""

import os
import pathlib
import re
import subprocess
import unittest

import yaml


ROOT = pathlib.Path(__file__).resolve().parents[2]
PIPELINE = ROOT / "tekton" / "pipeline-pr-review-agent.yaml"


class ReviewRepoListsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        pipeline = yaml.safe_load(PIPELINE.read_text(encoding="utf-8"))
        prepare = next(task for task in pipeline["spec"]["tasks"] if task["name"] == "prepare")
        script = prepare["taskSpec"]["steps"][0]["script"]
        match = re.search(r"^repo_in_list\(\) \{.*\}$", script, re.MULTILINE)
        if not match:
            raise AssertionError("repo_in_list function missing from prepare step")
        cls.function = match.group()
        cls.script = script

    def contains(self, repos, repo):
        result = subprocess.run(
            [
                os.environ.get("BASH_EXECUTABLE", "bash"),
                "-c",
                "set -euo pipefail\n" + self.function + '\nREPO_FULL_NAME="$2"\nrepo_in_list "$1"',
                "bash",
                repos,
                repo,
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertIn(result.returncode, (0, 1), result.stderr)
        return result.returncode == 0

    def test_all_repo_lists_use_same_matcher(self):
        for variable in ("AUTO_REPOS", "CARRY_APPROVE", "CARRY_ADVICE", "ADVICE_REPOS"):
            with self.subTest(variable=variable):
                self.assertIn(f'repo_in_list "${variable}"', self.script)

    def test_multiple_repositories_and_separators(self):
        repos = "Majowka/infra,Majowka/gitops Majowka/ai-software-factory, Majowka/mesh-manager"
        for repo in (
            "Majowka/infra",
            "Majowka/gitops",
            "Majowka/ai-software-factory",
            "Majowka/mesh-manager",
        ):
            with self.subTest(repo=repo):
                self.assertTrue(self.contains(repos, repo))
        self.assertTrue(self.contains("Majowka/infra,  Majowka/gitops", "Majowka/gitops"))
        self.assertTrue(self.contains("Majowka/infra\tMajowka/gitops", "Majowka/gitops"))

    def test_early_match_in_long_list_under_pipefail(self):
        repos = "Majowka/gitops," + ",".join(f"Owner{i}/repo-{i}" for i in range(500))
        self.assertTrue(self.contains(repos, "Majowka/gitops"))

    def test_exact_literal_case_insensitive_match(self):
        self.assertTrue(self.contains("majowka/GitOps,Other/repo", "Majowka/gitops"))
        for repos, repo in (
            ("Majowka/gitops-extra,Other/repo", "Majowka/gitops"),
            ("Other/Majowka/gitops,Other/repo", "Majowka/gitops"),
            ("Majowka/*,Other/repo", "Majowka/gitops"),
            ("Majowka/gitops,Other/repo", "Other/missing"),
            ("", "Majowka/gitops"),
        ):
            with self.subTest(repos=repos, repo=repo):
                self.assertFalse(self.contains(repos, repo))


if __name__ == "__main__":
    unittest.main()
