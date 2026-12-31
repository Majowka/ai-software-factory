#!/usr/bin/env python3
"""Test of agents/learner/no_change_summary.py: counts of runs without a change by no_change_class, the gap "bez klasy", no free text,
no runs that pushed, no reviews, empty without runs or without the bucket key."""
import datetime as dt
import importlib.util
import io
import os
import sys
import unittest

d = os.path.join(os.path.dirname(__file__), "..", "learner")
sys.path.insert(0, d)
spec = importlib.util.spec_from_file_location("no_change_summary", os.path.join(d, "no_change_summary.py"))
M = importlib.util.module_from_spec(spec)
spec.loader.exec_module(M)
NOW = dt.datetime(2026, 12, 31, 7, 0, tzinfo=dt.timezone.utc)


def r(cls=None, pipe="pr-comment-agent", mode="ci-fix", result="succeeded", **kw):
    o = {"run": "x", "pipeline": pipe, "mode": mode, "result": result, "finished": "2026-12-31T05:00:00Z"}
    if cls:
        o["no_change_class"] = cls
    o.update(kw)
    return o


class T(unittest.TestCase):
    def test_render(self):
        objs = [r("infra-rerun"), r("infra-rerun"), r("env"), r("agent-no-diff", pipe="issue-agent", mode="implement", result="failed"),
                r(), r(pushed="abc1234"), r("code", pr_url="https://x/1"), r(pipe="pr-review-agent", mode="review"),
                r(result="failed"), r("Bad @ai text")]
        t = M.render(objs)
        self.assertIn("nic nie wypchnęły i nie otworzyły PR-a: 6.", t)
        self.assertIn("| infra-rerun | 2 | 33% |", t)
        self.assertIn("| bez klasy | 1 | 17% |", t)
        self.assertIn("| agent-no-diff | 1 | 17% |", t)
        self.assertIn("| pr-comment-agent/ci-fix |", t)
        self.assertIn("| issue-agent/implement |", t)
        self.assertIn("luka klasyfikacji", t)
        self.assertNotIn("@ai", t)
        self.assertNotIn("pr-review-agent", t)

    def test_empty_and_unconfigured(self):
        self.assertEqual(M.render([]), "")
        self.assertEqual(M.render([r(pushed="a")]), "")
        buf = io.StringIO()
        self.assertEqual(M.main({}, NOW, buf), 0)
        self.assertEqual(buf.getvalue(), "")

    def test_review_open(self):
        done = {"pushed": "a", "vt": "b=1"}
        t = M.review_open([r(review_open=True, **done), r(**done), r(vt="b=1"), r(pushed="a")])
        self.assertIn("z otwartymi uwagami: 1 z 2 runów", t)
        self.assertEqual(M.review_open([r("env")]), "")

    def test_no_gap_note_without_gap(self):
        self.assertNotIn("luka", M.render([r("env")]))

    def test_load_window(self):
        class L:
            def list_keys(self, p): return ["runs/2026/12/31/a.json", "runs/2026/12/31/b.json"] if p.endswith("/31/") else []
            def get_json(self, k):
                return r("env") if k.endswith("a.json") else r("env", finished="2026-12-30T05:00:00Z")
        self.assertEqual(len(M.load(L(), NOW, 24)), 1)  # b finished more than 24 h ago


if __name__ == "__main__":
    unittest.main()
