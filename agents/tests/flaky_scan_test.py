#!/usr/bin/env python3
"""Tests of agents/standing/flaky_scan.py against a GitHub stub: which runs count (attempt, fork, workflow list, actor), what is
an event (failed job on a test step that passed in the next attempt), the names of failing tests, the threshold, the dedup and
quiet periods, limits, the levels (observe writes nothing) and that nothing of a log reaches an issue."""
import datetime, io, json, os, sys, unittest, urllib.error
from contextlib import redirect_stdout

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "standing"))
import flaky_scan as fs  # noqa: E402

REPO = "o/r"
CFG = dict(fs.DEFAULTS)
BOT = "klaudiuszai[bot]"


def iso(days_ago=0):
    return (fs.now() - datetime.timedelta(days=days_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


def run(i, attempt=2, name="CI Backend", head=REPO, event="push", actor=("dev", "User"), sha=None):
    return {"id": i, "run_attempt": attempt, "name": name, "event": event, "head_sha": sha or f"{i:040x}",
            "head_repository": {"full_name": head}, "actor": {"login": actor[0], "type": actor[1]},
            "html_url": f"https://github.com/{REPO}/actions/runs/{i}", "updated_at": iso(1)}


def job(jid, name, conclusion, steps=()):
    return {"id": jid, "name": name, "conclusion": conclusion,
            "steps": [{"name": s, "conclusion": c} for s, c in steps]}


class Stub:
    """GitHub stub: runs, jobs per (run, attempt), logs per job id, issues; records every write."""

    def __init__(self):
        self.runs, self.jobs, self.logs, self.issues, self.writes = [], {}, {}, [], []

    def json(self, method, path, params=None, body=None):
        if method != "GET":
            self.writes.append((method, path, body))
            return (201 if path.endswith("/issues") else 422), {}
        if path.endswith("/actions/runs"):
            page = params.get("page", 1)
            return 200, {"workflow_runs": self.runs[(page - 1) * 100: page * 100]}
        if "/attempts/" in path:
            rid, att = path.split("/runs/")[1].split("/attempts/")
            return 200, {"jobs": self.jobs[(int(rid), int(att.split("/")[0]))]}
        if path.endswith("/issues"):
            page = params.get("page", 1)
            return 200, self.issues[(page - 1) * 100: page * 100]
        return 404, None

    def text(self, path):
        return 200, self.logs.get(int(path.split("/jobs/")[1].split("/")[0]), "")


PYTEST_LOG = "2026-11-30T10:00:00.1Z collected 3 items\n2026-11-30T10:00:01.2Z FAILED tests/test_mqtt.py::test_reconnect - assert 0\n"


def flaky_run(st, i, test_log=PYTEST_LOG, step="Run backend tests", **kw):
    st.runs.append(run(i, **kw))
    st.jobs[(i, 1)] = [job(i * 10, "unit", "failure", [("Set up job", "success"), (step, "failure")])]
    st.jobs[(i, 2)] = [job(i * 10 + 1, "unit", "success", [(step, "success")])]
    st.logs[i * 10] = test_log


def scan(st, mode="observe", rcfg=None):
    out = []
    stats = {k: 0 for k in ("candidate_runs", "untrusted", "events", "findings", "no_test_name", "not_test_step",
                            "decision_create", "decision_skip", "created", "errors")}
    rc = {"workflows": ["CI Backend"], **(rcfg or {})}
    fs.scan_repo(st, REPO, rc, mode, BOT, stats, out.append)
    return stats, out


class Names(unittest.TestCase):
    def test_pytest_go_vitest(self):
        log = ("\x1b[31mFAILED tests/a.py::test_x - boom\x1b[0m\n--- FAIL: TestRoute (0.01s)\n FAIL  src/a.test.ts > renders 12ms\n"
               "ok  pkg 0.1s\n")
        self.assertEqual(fs.failed_tests(log), ["tests/a.py::test_x", "TestRoute", "src/a.test.ts > renders"])

    def test_no_names(self):
        self.assertEqual(fs.failed_tests("build failed\nnetwork unreachable\n"), [])

    def test_sanitized(self):
        self.assertEqual(fs.failed_tests("FAILED t.py::a<script>@kamcio2603`x`"), ["t.py::ascript>kamcio2603x"])

    def test_existing_fetches_open_without_since_and_closed_with_since(self):
        seen_params = []

        class QueryStub(Stub):
            def json(self, method, path, params=None, body=None):
                if method == "GET" and path.endswith("/issues"):
                    seen_params.append(dict(params or {}))
                return super().json(method, path, params, body)

        st = QueryStub()
        st.issues = [{"number": 11, "state": "open", "created_at": iso(90), "closed_at": None,
                      "body": f'<!-- ai-factory:standing {{"agent":"{fs.AGENT}","key":"k1"}} -->'}]
        got = fs.existing(st, REPO, BOT, 30)
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0]["number"], 11)
        open_q = [p for p in seen_params if p.get("state") == "open"]
        closed_q = [p for p in seen_params if p.get("state") == "closed"]
        self.assertEqual(len(open_q), 1)
        self.assertNotIn("since", open_q[0])
        self.assertEqual(len(closed_q), 1)
        self.assertIn("since", closed_q[0])


class Events(unittest.TestCase):
    def test_threshold_needs_events_and_commits(self):
        st = Stub()
        flaky_run(st, 1); flaky_run(st, 2, sha="b" * 40)
        stats, out = scan(st)
        self.assertEqual((stats["events"], stats["findings"]), (2, 0))          # 2 events < 3
        flaky_run(st, 3, sha="b" * 40)                                           # 3 events, only 2 commits
        stats, _ = scan(st)
        self.assertEqual((stats["events"], stats["findings"]), (3, 1))
        st2 = Stub()
        for i in (1, 2, 3):
            flaky_run(st2, i, sha="a" * 40)                                      # 3 events, 1 commit
        self.assertEqual(scan(st2)[0]["findings"], 0)

    def test_untrusted_runs_do_not_count(self):
        st = Stub()
        flaky_run(st, 1, head="evil/fork"); flaky_run(st, 2, actor=("bot-x", "Bot")); flaky_run(st, 3, event="pull_request_target")
        flaky_run(st, 4, name="Release"); flaky_run(st, 5, actor=(BOT, "Bot"))
        stats, _ = scan(st)
        self.assertEqual((stats["untrusted"], stats["events"]), (3, 1))          # the App's rerun counts, Release is not listed

    def test_attempt_one_and_setup_failures_do_not_count(self):
        st = Stub()
        st.runs.append(run(1, attempt=1))
        flaky_run(st, 2, step="Set up Python")                                   # failed on a setup step: not a test
        flaky_run(st, 3, test_log="network unreachable\n")                       # no test name: statistics only
        stats, _ = scan(st)
        self.assertEqual((stats["events"], stats["not_test_step"], stats["no_test_name"]), (0, 1, 1))

    def test_job_that_failed_again_is_not_an_event(self):
        st = Stub()
        flaky_run(st, 1)
        st.jobs[(1, 2)] = [job(11, "unit", "failure", [("Run backend tests", "failure")])]
        self.assertEqual(scan(st)[0]["events"], 0)


class Dedup(unittest.TestCase):
    def setUp(self):
        self.f = {"key": "k1"}

    def issue(self, state="open", reason=None, closed_days=None):
        return {"key": "k1", "state": state, "reason": reason, "created": iso(40),
                "closed": iso(closed_days) if closed_days is not None else None}

    def test_rules(self):
        d = lambda issues, at=None: fs.decide(self.f, issues, CFG, at)  # noqa: E731
        self.assertEqual(d([]), "create")
        self.assertEqual(d([self.issue()]), "skip:open")
        self.assertEqual(d([self.issue("closed", "not_planned", 10)]), "skip:quiet-not-planned")
        self.assertEqual(d([self.issue("closed", "not_planned", 31)]), "create")
        self.assertEqual(d([self.issue("closed", "completed", 3)]), "skip:recent-completed")
        self.assertEqual(d([self.issue("closed", "completed", 8)]), "create")

    def test_marker_route_without_label_and_pagination(self):
        st = Stub()
        body = fs.render(REPO, {"key": "k1", "events": [{"sha": "a" * 40, "run_id": 1, "run_url": "u", "at": iso(1)}] * 3,
                                "commits": 2, "workflow": "w", "job": "j", "test": "t"})
        mk = lambda n, b: {"number": n, "state": "open", "created_at": iso(1), "body": b}  # noqa: E731
        st.issues = [mk(i, "no marker") for i in range(1, 101)] + [mk(101, body), {**mk(102, body), "pull_request": {}}]
        found = fs.existing(st, REPO, BOT, 30)
        self.assertEqual([(i["key"], i["number"]) for i in found], [("k1", 101)])   # page 2 read, the PR ignored


class Levels(unittest.TestCase):
    def setUp(self):
        self.st = Stub()
        for i in (1, 2, 3):
            flaky_run(self.st, i, sha=f"{i}" * 40)

    def test_observe_writes_nothing(self):
        stats, out = scan(self.st, "observe")
        self.assertEqual(self.st.writes, [])
        self.assertTrue(any("observe: flaky: would create an issue" in l for l in out))
        self.assertEqual(stats["decision_create"], 1)

    def test_issue_creates_with_labels_and_no_log_content(self):
        stats, _ = scan(self.st, "issue")
        issue = [w for w in self.st.writes if w[1].endswith("/issues")][0][2]
        self.assertEqual(issue["labels"], ["standing:flaky", "no-auto-dispatch"])
        self.assertIn('"agent":"flaky"', issue["body"])
        self.assertNotIn("assert 0", issue["body"])                              # nothing of the log
        self.assertNotIn("collected 3 items", issue["body"])
        self.assertNotIn("test_reconnect", issue["title"])                       # test names never in the title
        self.assertEqual(stats["created"], 1)

    def test_limits(self):
        for i in (10, 11, 12):                                                   # a second finding (another job name)
            self.st.runs.append(run(i, sha=f"{i}" * 20))
            self.st.jobs[(i, 1)] = [job(i * 10, "integration", "failure", [("Integration tests", "failure")])]
            self.st.jobs[(i, 2)] = [job(i * 10 + 1, "integration", "success")]
            self.st.logs[i * 10] = "FAILED tests/test_db.py::test_pool - x\n"
        out = []
        stats = {k: 0 for k in ("candidate_runs", "untrusted", "events", "findings", "no_test_name", "not_test_step",
                                "decision_create", "decision_skip", "created", "errors")}
        fs.scan_repo(self.st, REPO, {"workflows": ["CI Backend"], "max_new_per_day": 1}, "issue", BOT, stats, out.append)
        self.assertEqual((stats["findings"], stats["created"], stats["decision_skip"]), (2, 1, 1))


class FakeResp:
    def __init__(self, code, body, headers):
        self.status, self._b, self.headers = code, body, headers

    def read(self):
        return self._b


class Budgeting(unittest.TestCase):
    def gh(self, responses, **kw):
        g = fs.GitHub("t", **kw)
        it = iter(responses)
        g._open = lambda req: next(it)
        return g

    def test_remaining_below_reserve_stops_the_next_request(self):
        g = self.gh([FakeResp(200, b"{}", {"X-RateLimit-Remaining": "1500"})], reserve=2000)
        g.json("GET", "/a")
        with self.assertRaises(fs.Budget):
            g.json("GET", "/b")

    def test_request_cap(self):
        g = self.gh([FakeResp(200, b"{}", {})] * 3, max_requests=2)
        g.json("GET", "/a"); g.json("GET", "/b")
        with self.assertRaises(fs.Budget):
            g.json("GET", "/c")

    def test_rate_limit_answers_stop_without_retry(self):
        for code, hdr in ((429, {}), (403, {"Retry-After": "60"}), (403, {"X-RateLimit-Remaining": "0"})):
            g = self.gh([FakeResp(code, b"{}", hdr)])
            with self.assertRaises(fs.Budget):
                g.json("GET", "/a")
        g = self.gh([FakeResp(403, b"{}", {"X-RateLimit-Remaining": "4000"})])   # an ordinary 403 is not a limit
        self.assertEqual(g.json("GET", "/a")[0], 403)

    def test_start_does_not_count_and_checks_reserve(self):
        g = self.gh([FakeResp(200, json.dumps({"resources": {"core": {"remaining": 900}}}).encode(), {})], reserve=2000)
        with self.assertRaises(fs.Budget):
            g.start()
        self.assertEqual(g.requests, 0)

    def test_network_errors_become_a_runtime_error(self):
        for exc in (urllib.error.URLError("offline"), TimeoutError("slow")):
            g = fs.GitHub("t")
            g.opener = type("O", (), {"open": lambda self, req, timeout=0, e=exc: (_ for _ in ()).throw(e)})()
            with self.assertRaises(RuntimeError):
                g.request("GET", "/a")

    def test_responses_are_closed(self):
        closed = []

        class Resp(FakeResp):
            def close(self):
                closed.append(True)

        g = self.gh([])
        g._open = lambda req: Resp(200, b"{}", {})
        self.assertEqual(g.json("GET", "/a")[0], 200)
        self.assertEqual(closed, [True])

    def test_the_job_log_is_capped_and_the_redirect_body_is_closed(self):
        closed, asked = [], []
        saved = fs.MAX_LOG_BYTES
        self.addCleanup(lambda: setattr(fs, "MAX_LOG_BYTES", saved))
        fs.MAX_LOG_BYTES = 10

        class Resp(FakeResp):
            def read(self, n=None):
                asked.append(n)
                return b"x" * 500

            def close(self):
                closed.append(True)

        g = self.gh([])
        g.request = lambda *a, **k: (302, b"", {"Location": "https://blob"})
        g._open = lambda req: Resp(200, b"", {})
        code, body = g.text("/jobs/1/logs")
        self.assertEqual((code, len(body), asked, closed), (200, 10, [11], [True]))

    def test_main_skips_the_pass_and_writes_nothing(self):
        import tempfile
        class Low(Stub):
            def start(self):
                raise fs.Budget("only 100 points of the installation left")
        st = Low()
        with tempfile.TemporaryDirectory() as d:
            json.dump({"repos": {REPO: {"workflows": ["CI Backend"]}}}, open(os.path.join(d, "flaky.json"), "w"))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = fs.main(gh=st, env={"STANDING_MODE": "issue", "STANDING_CONFIG_DIR": d})
        self.assertEqual(rc, 0)
        self.assertIn("budget_stop=1", buf.getvalue())
        self.assertEqual(st.writes, [])

    def test_a_network_error_at_start_still_prints_stat(self):
        import tempfile

        class Down(Stub):
            def start(self):
                raise urllib.error.URLError("offline")

        with tempfile.TemporaryDirectory() as d:
            json.dump({"repos": {REPO: {"workflows": ["CI Backend"]}}}, open(os.path.join(d, "flaky.json"), "w"))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = fs.main(gh=Down(), env={"STANDING_MODE": "observe", "STANDING_CONFIG_DIR": d})
        self.assertEqual(rc, 1)
        self.assertIn("errors=1", buf.getvalue())
        self.assertIn("STAT ", buf.getvalue())

    def test_budget_hit_in_the_middle_stops_without_an_error(self):
        import tempfile
        class Mid(Stub):
            def json(self, *a, **k):
                raise fs.Budget("429")
        with tempfile.TemporaryDirectory() as d:
            json.dump({"repos": {REPO: {"workflows": ["CI Backend"]}}}, open(os.path.join(d, "flaky.json"), "w"))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = fs.main(gh=Mid(), env={"STANDING_MODE": "observe", "STANDING_CONFIG_DIR": d})
        self.assertEqual(rc, 0)
        self.assertIn("budget_stop=1", buf.getvalue())


class Main(unittest.TestCase):
    def run_main(self, mode, config, st):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            json.dump(config, open(os.path.join(d, "flaky.json"), "w"))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = fs.main(gh=st, env={"STANDING_MODE": mode, "STANDING_CONFIG_DIR": d})
        return rc, buf.getvalue()

    def test_off_and_max_level(self):
        st = Stub()
        for i in (1, 2, 3):
            flaky_run(st, i, sha=f"{i}" * 40)
        cfg = {"repos": {REPO: {"workflows": ["CI Backend"], "max_level": "observe"}}}
        rc, out = self.run_main("off", cfg, st)
        self.assertIn("nothing to do", out)
        rc, out = self.run_main("issue", cfg, st)                                # the switch says issue, the repo allows observe
        self.assertEqual(st.writes, [])
        self.assertIn("STAT repos=1", out)
        cfg["repos"][REPO]["max_level"] = "issue"
        self.run_main("triage", cfg, st)                                         # not implemented: at most issue
        self.assertEqual(len([w for w in st.writes if w[1].endswith("/issues")]), 1)

    def test_api_error_is_an_error(self):
        st = Stub()
        st.json = lambda *a, **k: (500, None)
        rc, out = self.run_main("observe", {"repos": {REPO: {"workflows": ["CI Backend"]}}}, st)
        self.assertEqual(rc, 1)
        self.assertIn("errors=1", out)


if __name__ == "__main__":
    unittest.main()
