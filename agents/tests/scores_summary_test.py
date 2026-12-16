#!/usr/bin/env python3
"""Test of agents/learner/scores_summary.py: medians per pipeline/type without tool_calls=0, 3 worst runs, shares of no_transcript /
no_activity / score_error, no transcript content or note in the output, empty without scores or without the bucket key."""
import datetime as dt
import importlib.util
import io
import json
import os
import sys
import unittest

d = os.path.join(os.path.dirname(__file__), "..", "learner")
sys.path.insert(0, d)
spec = importlib.util.spec_from_file_location("scores_summary", os.path.join(d, "scores_summary.py"))
M = importlib.util.module_from_spec(spec)
spec.loader.exec_module(M)
NOW = dt.datetime(2026, 12, 15, 7, 0, tzinfo=dt.timezone.utc)


def o(run, status="scored", score=None, pipe="issue-agent", typ="implement", calls=5, **kw):
    r = {"run": run, "status": status, "pipeline": pipe, "type": typ, "tool_calls": calls, "scored_at": "2026-12-15T05:00:00Z", "note": "SECRET-NOTE"}
    if score is not None:
        r["score"] = score
    r.update(kw)
    return r


class T(unittest.TestCase):
    def test_render(self):
        objs = [o("a", score=90), o("b", score=70), o("c", score=20, flags=["claims_unrun_tests"]), o("d", score=100, calls=0),
                o("e", "no_transcript"), o("f", "no_activity", calls=0), o("g", "score_error"),
                o("h", score=60, pipe="pr-comment-agent", typ="fix"), o("i", score=50, pipe="pr-comment-agent", typ="fix"), o("j", score=95)]
        t = M.render(objs, NOW, "https://x.grafana.net", "ai-factory")
        self.assertIn("| issue-agent | implement | 4 | 80 |", t)  # a, b, c, j: median of 90, 70, 20, 95; d (tool_calls=0) left out
        self.assertIn("| pr-comment-agent | fix | 2 | 55 |", t)
        self.assertIn("z 10, z tego bez wywołań narzędzi (tool_calls=0, pominięte w medianach): 1", t)
        self.assertIn("no_transcript 1 (10%), no_activity 1 (10%), score_error 1 (10%)", t)
        w = t.split("Najgorsze runy:")[1].split("\n\n")[0]
        self.assertEqual([l.split("`")[1] for l in w.strip().splitlines()], ["c", "i", "h"])
        self.assertIn("flagi: claims_unrun_tests", w)
        self.assertIn("grafana.net/explore", w)
        self.assertNotIn("SECRET-NOTE", t)

    def test_empty_and_unconfigured(self):
        self.assertEqual(M.render([], NOW), "")
        buf = io.StringIO()
        self.assertEqual(M.main({}, NOW, buf), 0)
        self.assertEqual(buf.getvalue(), "")

    def test_load_window(self):
        class L:
            def list_keys(self, p): return ["scores/2026/12/15/x.json", "scores/2026/12/14/y.json"] if p.endswith("/15/") else (["scores/2026/12/14/z.json"] if p.endswith("/14/") else [])
            def get_json(self, k):
                return {"x": o("x", score=1), "y": o("y", score=2, scored_at="2026-12-14T05:00:00Z"), "z": o("z", score=3, scored_at="2026-12-14T08:00:00Z")}[k.split("/")[-1][0]]
        got = M.load(L(), NOW, 24)
        self.assertEqual(sorted(x["run"] for x in got), ["x", "z"])  # y was scored more than 24 h ago

    def test_load_lists_backfill_days(self):
        seen = []

        class L:
            def list_keys(self, p):
                seen.append(p)
                return ["scores/2026/12/11/b.json"] if p.endswith("/11/") else []
            def get_json(self, k): return o("b", score=40, scored_at="2026-12-15T04:00:00Z")  # finished on the 11th, scored on the 15th
        got = M.load(L(), NOW, 24, 96)
        self.assertEqual([x["run"] for x in got], ["b"])
        self.assertIn("scores/2026/12/11/", seen)

    def test_load_fetches_objects_in_parallel(self):
        import time

        class L:
            def list_keys(self, p): return ["scores/2026/12/15/%d.json" % i for i in range(160)] if p.endswith("/15/") else []
            def get_json(self, k):
                time.sleep(0.05)  # 160 sequential GETs would take 8 s (the digest's timeout is 60 s with ~560 objects of 0.3-5 s)
                return o(k, score=50)
        t = time.time()
        self.assertEqual(len(M.load(L(), NOW, 24, 96)), 160)
        self.assertLess(time.time() - t, 3)


if __name__ == "__main__":
    unittest.main()
