#!/usr/bin/env python3
"""Test of agents/learner/budget.py: which usd counts for claude-api, the month sum with the closed-day cache, and the
decisions (warn at 80 %, block at 100 % until the first of the next month, never shorten a foreign block, lift an own one)."""
import datetime as dt
import importlib.util
import os
import unittest

spec = importlib.util.spec_from_file_location("budget", os.path.join(os.path.dirname(__file__), "..", "learner", "budget.py"))
B = importlib.util.module_from_spec(spec)
spec.loader.exec_module(B)
NOW = dt.datetime(2026, 12, 13, 21, 0, tzinfo=dt.timezone.utc)


class Usd(unittest.TestCase):
    def test_only_claude_api_tasks_count(self):
        e = {"agents": [{"task": "plan", "ran": ["claude-api sonnet"], "usd": 0.4},
                        {"task": "implement", "ran": ["opencode opencode-go/x"], "usd": 0.2},
                        {"task": "review", "ran": ["claude-api (usage threshold)"], "usd": 9},
                        {"task": "fix", "ran": ["claude sonnet"], "usd": 1},
                        {"task": "x", "ran": ["claude-api haiku"]}, "junk", {"ran": ["claude-api haiku"], "usd": -3}]}
        self.assertAlmostEqual(B.engine_usd(e), 0.4)

    def test_empty(self):
        self.assertEqual(B.engine_usd({}), 0.0)


class Log:
    def __init__(self, data):
        self.data, self.listed = data, []

    def list_keys(self, prefix):
        self.listed.append(prefix)
        return [k for k in self.data if k.startswith(prefix)]

    def get_json(self, key):
        return self.data[key]


def run(usd):
    return {"agents": [{"ran": ["claude-api sonnet"], "usd": usd}]}


class Month(unittest.TestCase):
    def test_sum_and_cache(self):
        log = Log({"runs/2026/12/01/a.json": run(1.5), "runs/2026/12/12/b.json": run(2), "runs/2026/12/13/c.json": run(0.5),
                   "runs/2026/11/30/z.json": run(50)})
        total, days, inc = B.month_spend(log, dt.date(2026, 12, 13), {"2026-12-01": 1.5})
        self.assertAlmostEqual(total, 4.0)
        self.assertNotIn("runs/2026/12/01/", log.listed)  # closed day from the cache
        self.assertIn("runs/2026/12/12/", log.listed)      # yesterday is read again
        self.assertEqual(len(days), 13)
        self.assertEqual(inc, [])

    def test_unreadable_object_keeps_the_day_out_of_the_cache(self):
        class Bad(Log):
            def get_json(self, key):
                if key.endswith("bad.json"):
                    raise ValueError("boom")
                return super().get_json(key)
        log = Bad({"runs/2026/12/05/ok.json": run(1), "runs/2026/12/05/bad.json": run(7)})
        total, days, inc = B.month_spend(log, dt.date(2026, 12, 13), {})
        self.assertEqual((total, inc), (1.0, ["2026-12-05"]))


class Decide(unittest.TestCase):
    def test_ok_warn_block(self):
        self.assertEqual(B.decide(10, 100, 80, 0, None, NOW), ("ok", None))
        self.assertEqual(B.decide(80, 100, 80, 0, None, NOW), ("warn", None))
        st, act = B.decide(100, 100, 80, 0, None, NOW)
        self.assertEqual((st, act[0], act[1]), ("blocked", "block", dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc)))

    def test_margin_triggers_earlier(self):
        self.assertEqual(B.decide(97, 100, 80, 5, None, NOW)[0], "blocked")

    def test_block_not_repeated_or_shortened(self):
        jan = dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc).timestamp()
        self.assertEqual(B.decide(120, 100, 80, 0, {"until": jan, "set_by": B.SET_BY}, NOW), ("blocked", None))
        self.assertEqual(B.decide(120, 100, 80, 0, {"until": jan + 5, "set_by": "reconcile"}, NOW), ("blocked", None))

    def test_own_block_lifted_when_limit_raised(self):
        jan = dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc).timestamp()
        self.assertEqual(B.decide(120, 200, 80, 0, {"until": jan, "set_by": B.SET_BY}, NOW), ("ok", ("unblock",)))
        self.assertEqual(B.decide(120, 200, 80, 0, {"until": jan, "set_by": "reconcile"}, NOW), ("ok", None))

    def test_december_rolls_to_january(self):
        self.assertEqual(B.next_month_start(NOW).isoformat(), "2027-01-01T00:00:00+00:00")
        self.assertEqual(B.next_month_start(dt.datetime(2026, 5, 31, tzinfo=dt.timezone.utc)).month, 6)


class Report(unittest.TestCase):
    def test_daily_section(self):
        lspec = importlib.util.spec_from_file_location("learner", os.path.join(os.path.dirname(__file__), "..", "learner", "learner.py"))
        L = importlib.util.module_from_spec(lspec)
        lspec.loader.exec_module(L)
        ann = {"ai-factory/spent-usd": "82.5000", "ai-factory/limit-usd": "100.00", "ai-factory/pct": "82.5",
               "ai-factory/state": "warn", "ai-factory/month": "2026-12", "ai-factory/updated": "2026-12-20T10:00:00Z"}
        out = L.render_budget(ann)
        self.assertIn("82.50 USD z 100 USD (82.5%)", out)
        self.assertIn("OSTRZEŻENIE", out)
        self.assertEqual(L.render_budget({}), "")


if __name__ == "__main__":
    unittest.main()
