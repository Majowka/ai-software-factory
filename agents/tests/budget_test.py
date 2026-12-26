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


class Retry(unittest.TestCase):
    def test_transient_error_is_retried(self):
        calls = []

        def flaky():
            calls.append(1)
            if len(calls) < 3:
                raise OSError("Name or service not known")
            return "ok"
        self.assertEqual(B.retry(flaky, sleep=lambda s: None), "ok")
        self.assertEqual(len(calls), 3)

    def test_gives_up_after_the_last_try(self):
        def bad():
            raise OSError("down")
        with self.assertRaises(OSError):
            B.retry(bad, tries=2, sleep=lambda s: None)

    def test_unreadable_object_after_retries_marks_the_day_incomplete(self):
        class Dns(Log):
            def get_json(self, key):
                raise OSError("Name or service not known")
        B_retry = B.retry
        B.retry = lambda fn, **kw: B_retry(fn, tries=2, sleep=lambda s: None)
        try:
            usd, ok = B.day_usd(Dns({"runs/2026/12/05/a.json": run(1)}), dt.date(2026, 12, 5), "claude-api")
        finally:
            B.retry = B_retry
        self.assertEqual((usd, ok), (0.0, False))


class Ratchet(unittest.TestCase):
    def test_stored_higher_value_wins(self):
        st = {"ai-factory/month": "2026-12", "ai-factory/spent-usd": "24.5"}
        self.assertEqual(B.ratchet(16.3, st, "2026-12"), 24.5)
        self.assertEqual(B.ratchet(30.0, st, "2026-12"), 30.0)

    def test_other_month_or_garbage_is_ignored(self):
        self.assertEqual(B.ratchet(1.0, {"ai-factory/month": "2026-11", "ai-factory/spent-usd": "90"}, "2026-12"), 1.0)
        self.assertEqual(B.ratchet(1.0, {"ai-factory/month": "2026-12", "ai-factory/spent-usd": "x"}, "2026-12"), 1.0)



class Window(unittest.TestCase):
    """BUDGET_PERIOD_START / BUDGET_PERIOD_END: an allowance renewed in the middle of a month (2026-12-26)."""
    def w(self, env, now):
        return B.period_window(env, now)

    def test_not_set_or_garbage_is_the_calendar_month(self):
        n = dt.datetime(2026, 12, 26, 15, tzinfo=dt.timezone.utc)
        self.assertIsNone(self.w({}, n))
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": ""}, n))
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": "not-a-date"}, n))
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": "2026-12-25", "BUDGET_PERIOD_END": "soon"}, n))

    def test_version_a_start_without_end_lasts_to_the_end_of_the_month(self):
        env = {"BUDGET_PERIOD_START": "2026-12-25"}
        s, e = self.w(env, dt.datetime(2026, 12, 26, 15, tzinfo=dt.timezone.utc))
        self.assertEqual((s, e), (dt.date(2026, 12, 25), dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc)))
        # the last second of December still inside, 1 January 00:00:00Z: the calendar month rule again
        self.assertIsNotNone(self.w(env, dt.datetime(2026, 12, 31, 23, 59, 59, tzinfo=dt.timezone.utc)))
        self.assertIsNone(self.w(env, dt.datetime(2027, 1, 1, 0, 0, 0, tzinfo=dt.timezone.utc)))
        self.assertIsNone(self.w(env, dt.datetime(2027, 1, 20, tzinfo=dt.timezone.utc)))

    def test_version_b_end_time(self):
        env = {"BUDGET_PERIOD_START": "2026-12-25", "BUDGET_PERIOD_END": "2026-12-27T18:00:00Z"}
        self.assertEqual(self.w(env, dt.datetime(2026, 12, 27, 17, 59, tzinfo=dt.timezone.utc))[1], dt.datetime(2026, 12, 27, 18, tzinfo=dt.timezone.utc))
        self.assertIsNone(self.w(env, dt.datetime(2026, 12, 27, 18, 0, tzinfo=dt.timezone.utc)))

    def test_not_started_yet(self):
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": "2026-12-28"}, dt.datetime(2026, 12, 26, tzinfo=dt.timezone.utc)))

    def test_window_reaching_into_another_month_is_ignored(self):
        n = dt.datetime(2026, 12, 26, tzinfo=dt.timezone.utc)
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": "2026-12-25", "BUDGET_PERIOD_END": "2027-01-05T00:00:00Z"}, n))
        self.assertIsNone(self.w({"BUDGET_PERIOD_START": "2026-11-20", "BUDGET_PERIOD_END": "2026-12-27T00:00:00Z"}, n))
        self.assertIsNotNone(self.w({"BUDGET_PERIOD_START": "2026-12-25", "BUDGET_PERIOD_END": "2027-01-01T00:00:00Z"}, n))

    def test_spend_counts_only_from_the_start_day(self):
        class Log:
            def list_keys(self, prefix): return [prefix + "a.json"]
            def get_json(self, key): return {"agents": [{"ran": ["claude-api"], "usd": 10.0}]}
        total, days, inc = B.month_spend(Log(), dt.date(2026, 12, 26), {}, since=dt.date(2026, 12, 25))
        self.assertEqual((total, sorted(days)), (20.0, ["2026-12-25", "2026-12-26"]))
        total, days, inc = B.month_spend(Log(), dt.date(2026, 12, 3), {})
        self.assertEqual(len(days), 3)
        # closed days (2+ days back) come from the cache, also with a start day
        cache = {"2026-12-25": 7.0}
        total, days, inc = B.month_spend(Log(), dt.date(2026, 12, 28), cache, since=dt.date(2026, 12, 25))
        self.assertEqual((days["2026-12-25"], total), (7.0, 7.0 + 30.0))

    def test_ratchet_of_a_window_does_not_take_the_month_figure(self):
        st = {"ai-factory/month": "2026-12", "ai-factory/spent-usd": "98.4927"}
        self.assertEqual(B.ratchet(0.01, st, "2026-12", "2026-12-25"), 0.01)
        self.assertEqual(B.ratchet(0.01, st, "2026-12"), 98.4927)
        stw = {"ai-factory/month": "2026-12", "ai-factory/period": "2026-12-25", "ai-factory/spent-usd": "12.5"}
        self.assertEqual(B.ratchet(3.0, stw, "2026-12", "2026-12-25"), 12.5)
        # the window is over: the stored window figure is not a month figure
        self.assertEqual(B.ratchet(99.5, stw, "2026-12"), 99.5)

    def test_used_up_window_blocks_until_its_end(self):
        end = dt.datetime(2026, 12, 27, 18, tzinfo=dt.timezone.utc)
        self.assertEqual(B.decide(30, 30, 80, 0, NOW, end), ("blocked", end))
        self.assertEqual(B.decide(10, 30, 80, 0, NOW, end), ("ok", None))
        self.assertEqual(B.decide(25, 30, 80, 0, NOW, end), ("warn", None))
        # without an end of its own: the first of the next month, as before
        self.assertEqual(B.decide(100, 100, 80, 0, NOW)[1], dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc))

class PermanentError(unittest.TestCase):
    def test_http_403_is_not_retried_but_503_is(self):
        import urllib.error
        n = []
        def f(code):
            def g():
                n.append(code)
                raise urllib.error.HTTPError("u", code, "m", {}, None)
            return g
        with self.assertRaises(urllib.error.HTTPError):
            B.retry(f(403), tries=4, sleep=lambda s: None)
        self.assertEqual(len(n), 1)
        n.clear()
        with self.assertRaises(urllib.error.HTTPError):
            B.retry(f(503), tries=3, sleep=lambda s: None)
        self.assertEqual(len(n), 3)


class Parallel(unittest.TestCase):
    def test_many_objects_summed_in_parallel(self):
        data = {f"runs/2026/12/05/{i}.json": run(0.01) for i in range(500)}
        usd, ok = B.day_usd(Log(data), dt.date(2026, 12, 5), "claude-api")
        self.assertEqual((usd, ok), (5.0, True))


class Decide(unittest.TestCase):
    def test_ok_warn_block(self):
        self.assertEqual(B.decide(10, 100, 80, 0, NOW), ("ok", None))
        self.assertEqual(B.decide(80, 100, 80, 0, NOW), ("warn", None))
        self.assertEqual(B.decide(100, 100, 80, 0, NOW), ("blocked", dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc)))

    def test_margin_triggers_earlier(self):
        self.assertEqual(B.decide(97, 100, 80, 5, NOW)[0], "blocked")

    def test_december_rolls_to_january(self):
        self.assertEqual(B.next_month_start(NOW).isoformat(), "2027-01-01T00:00:00+00:00")
        self.assertEqual(B.next_month_start(dt.datetime(2026, 5, 31, tzinfo=dt.timezone.utc)).month, 6)

    def setUp(self):
        self._k8s = B.k8s

    def tearDown(self):
        B.k8s = self._k8s

    def test_note_format_is_what_reconcile_reads(self):
        calls = []
        B.k8s = lambda m, p, body=None, ct=None: calls.append((m, p, body)) or None
        B.write_note("agents", "claude-api", dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc), "used up")
        _, _, body = calls[-1]
        self.assertEqual(body["metadata"]["name"], "run-note-claude-api-budget")
        self.assertEqual(body["metadata"]["labels"], {"ai-factory/run-note": "true"})
        self.assertEqual(body["metadata"]["annotations"]["ai-factory/quota-claude-api"], "1798761600 used up")

    def test_existing_note_is_patched(self):
        calls = []
        B.k8s = lambda m, p, body=None, ct=None: calls.append((m, body)) or ({"metadata": {}} if m == "GET" else {})
        B.write_note("agents", "claude-api", dt.datetime(2027, 1, 1, tzinfo=dt.timezone.utc), "x")
        self.assertEqual(calls[-1][0], "PATCH")

    def test_note_is_cleared_when_the_limit_is_not_used_up(self):
        calls = []
        lease = {"metadata": {"annotations": {"ai-factory/quota-claude-api": "1798761600 x"}}}
        B.k8s = lambda m, p, body=None, ct=None: calls.append((m, body)) or (lease if m == "GET" else {})
        self.assertTrue(B.clear_note("agents", "claude-api"))
        self.assertEqual(calls[-1], ("PATCH", {"metadata": {"annotations": {"ai-factory/quota-claude-api": None}}}))
        calls.clear()
        B.k8s = lambda m, p, body=None, ct=None: calls.append(m) or None  # no note lease: nothing to clear
        self.assertFalse(B.clear_note("agents", "claude-api"))
        self.assertEqual(calls, ["GET"])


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
        w = dict(ann, **{"ai-factory/period": "2026-12-25", "ai-factory/state": "blocked"})
        out = L.render_budget(w)
        self.assertIn("Okno od 2026-12-25", out)
        self.assertIn("do końca okna", out)
        self.assertNotIn("1. dnia następnego miesiąca", out)
        self.assertIn("1. dnia następnego miesiąca", L.render_budget(dict(ann, **{"ai-factory/state": "blocked"})))


if __name__ == "__main__":
    unittest.main()
