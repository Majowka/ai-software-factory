#!/usr/bin/env python3
"""Standing agent `flaky` (docs/standing-agents.md, step A1): finds tests that failed in one attempt of a GitHub Actions run
and passed in the next attempt of the same run (same commit). Deterministic, no LLM.

Source: the Actions API of the repositories the operator allowed (standing-config, flaky.json). Only runs with
run_attempt > 1 are looked at. Per run it compares the jobs of attempt N-1 with those of attempt N (a rerun of failed jobs
repeats only the failed jobs): a job that failed in N-1 on a test step and succeeded in N is an event. The failing test is
read from the log of the failed job; the log is parsed here and nothing of it is ever written to an issue. Without a test
name there is no key and no issue (the event only goes to the statistics).

Which events count: head repository = the repository itself (no fork), the actor is a user or the factory's App, and the
workflow is on the operator's list. A rerun made by the shepherd (App) is an event like any other.

Levels (ConfigMap standing-mode): observe logs `observe:` lines and writes nothing; issue creates the issue of a finding
that crossed the threshold. The text of an issue is a template with counters, names and links.

Budget: the App installation has one rate limit (5000 points/h) for the whole factory. A pass starts only when GET /rate_limit
shows at least STANDING_RATE_RESERVE (2000) points, makes at most STANDING_MAX_REQUESTS (150) requests, stops at once when the
remaining points fall below the reserve or GitHub answers 429 / a secondary limit, and never retries.

Environment: GH_TOKEN (narrowed to the repository: actions read, issues write), STANDING_CONFIG_DIR, STANDING_MODE,
FACTORY_BOT_LOGIN, STANDING_RATE_RESERVE, STANDING_MAX_REQUESTS. Standard library only.
"""
import datetime
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

AGENT = "flaky"
MARKER_RE = re.compile(r"<!-- ai-factory:standing (\{.*?\}) -->")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
STAMP_RE = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ")
NAME_OK = re.compile(r"[^A-Za-z0-9_./:\-\[\] >#=,+()]")
DEFAULTS = {
    "window_days": 14, "min_events": 3, "min_commits": 2, "max_open": 3, "max_new_per_day": 2,
    "quiet_days_not_planned": 30, "reopen_days": 7, "max_pages": 10, "max_candidates": 40,
    "test_step_regex": r"(?i)\b(tests?|pytest|vitest|jest|e2e|unit|integration)\b",
    "events": ["push", "pull_request", "workflow_dispatch", "merge_group", "schedule"],
}
LABEL_AGENT = "standing:flaky"
LABEL_NO_DISPATCH = "no-auto-dispatch"
MAX_LOG_BYTES = 16 * 1024 * 1024  # a job's log is read at most this far: a huge blob must not take the pod's memory down


class Budget(Exception):
    """The shared rate limit of the App installation (5000 points per hour for everything the factory does) is not ours to
    spend: the pass stops, without a retry, and tries again at the next schedule."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


class GitHub:
    """The GitHub REST API. A redirect (job logs) is followed WITHOUT the token, so it never reaches the blob host."""

    def __init__(self, token, api="https://api.github.com", reserve=2000, max_requests=150):
        self.token, self.api = token, api
        self.reserve, self.max_requests, self.requests, self.remaining = reserve, max_requests, 0, None
        self.opener = urllib.request.build_opener(NoRedirect)

    def check_budget(self):
        """Before a request: the pass has its own cap, and the installation must keep `reserve` points for the rest of the factory."""
        if self.requests >= self.max_requests:
            raise Budget(f"request cap of the pass reached ({self.max_requests})")
        if self.remaining is not None and self.remaining < self.reserve:
            raise Budget(f"only {self.remaining} points of the installation left (reserve {self.reserve})")

    def note(self, code, headers):
        rem = headers.get("X-RateLimit-Remaining")
        if rem is not None and str(rem).isdigit():
            self.remaining = int(rem)
        if code in (403, 429) and (headers.get("Retry-After") or self.remaining == 0
                                    or code == 429):
            raise Budget(f"GitHub answered {code} (rate limit or secondary limit), stopping")

    def start(self):
        """GET /rate_limit does not count against the limit: no pass starts when the installation is below the reserve."""
        code, d = self.json("GET", "/rate_limit", count=False)
        if code == 200 and d:
            self.remaining = (d.get("resources", {}).get("core") or {}).get("remaining")
            self.check_budget()

    def _open(self, req):
        try:
            return self.opener.open(req, timeout=60)
        except urllib.error.HTTPError as e:
            return e
        except (urllib.error.URLError, OSError) as e:  # TimeoutError is an OSError; HTTPError above is an URLError
            raise RuntimeError(f"network error: {e}") from e

    def request(self, method, path, params=None, body=None, count=True):
        self.check_budget()
        url = self.api + path + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None)
        req.add_header("Authorization", "Bearer " + self.token)
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        r = self._open(req)
        try:
            data = r.read()
            code = r.status if hasattr(r, "status") else r.code
            headers = r.headers
        finally:
            close = getattr(r, "close", None)
            if callable(close):
                close()
        self.requests += 1 if count else 0
        self.note(code, headers)
        return code, data, headers

    def json(self, method, path, params=None, body=None, count=True):
        code, data, _ = self.request(method, path, params, body, count)
        try:
            return code, json.loads(data) if data else None
        except ValueError:
            return code, None

    def text(self, path):
        """Log of a job: the API answers 302 with the address of the blob; fetch that without the token."""
        code, data, headers = self.request("GET", path)
        if code in (301, 302, 303, 307, 308) and headers.get("Location"):
            r = self._open(urllib.request.Request(headers["Location"]))
            try:
                body = r.read(MAX_LOG_BYTES + 1)
                code = r.status if hasattr(r, "status") else r.code
            finally:
                close = getattr(r, "close", None)
                if callable(close):
                    close()
            return code, body[:MAX_LOG_BYTES].decode("utf-8", "replace")
        return code, data.decode("utf-8", "replace")


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def parse_time(s):
    return datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))


def sanitize(text, limit=120):
    """A name from outside: allowed characters only, bounded length (it goes into a code span, never into a title)."""
    return NAME_OK.sub("", str(text))[:limit].strip()


def key_of(repo, workflow, job, test):
    return hashlib.sha256(f"{AGENT}|{repo}|{workflow}|{job}|{test}".encode()).hexdigest()[:16]


def failed_tests(log, limit=5):
    """The names of failing tests in the log of a job: pytest, go test, vitest / jest. Empty: unknown."""
    names = []
    for raw in log.splitlines():
        line = STAMP_RE.sub("", ANSI_RE.sub("", raw)).strip()
        m = (re.match(r"^FAILED\s+(\S+::\S+)", line) or re.match(r"^--- FAIL:\s+(\S+)", line)
             or re.match(r"^(?:FAIL|✕|×)\s+(\S.*?)(?:\s+\d+ms)?$", line))
        if m:
            name = sanitize(m.group(1))
            if name and name not in names and name not in ("tests", "[build"):
                names.append(name)
        if len(names) >= limit:
            break
    return names


def list_runs(gh, repo, since, cfg):
    """Completed runs created since `since` with run_attempt > 1 (the list already carries run_attempt)."""
    out = []
    for page in range(1, cfg["max_pages"] + 1):
        code, d = gh.json("GET", f"/repos/{repo}/actions/runs", {
            "status": "completed", "created": ">=" + since.strftime("%Y-%m-%d"), "per_page": 100, "page": page})
        if code != 200 or not d:
            raise RuntimeError(f"runs of {repo}: HTTP {code}")
        runs = d.get("workflow_runs") or []
        out += [r for r in runs if (r.get("run_attempt") or 1) > 1]
        if len(runs) < 100:
            break
    return out


def trusted(run, repo, cfg, bot):
    head = (run.get("head_repository") or {}).get("full_name")
    actor = run.get("actor") or {}
    return (head == repo and run.get("event") in cfg["events"]
            and (actor.get("type") == "User" or actor.get("login") == bot))


def jobs_of(gh, repo, run_id, attempt):
    code, d = gh.json("GET", f"/repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs", {"per_page": 100})
    if code != 200 or not d:
        raise RuntimeError(f"jobs of run {run_id} attempt {attempt}: HTTP {code}")
    return d.get("jobs") or []


def run_events(gh, repo, run, cfg, stats):
    """The events of one run: jobs that failed in attempt N-1 on a test step and passed in attempt N."""
    n = run["run_attempt"]
    prev, cur = jobs_of(gh, repo, run["id"], n - 1), jobs_of(gh, repo, run["id"], n)
    passed = {j["name"] for j in cur if j.get("conclusion") == "success"}
    step_re = re.compile(cfg["test_step_regex"])
    events = []
    for job in prev:
        if job.get("conclusion") != "failure" or job["name"] not in passed:
            continue
        steps = [s for s in job.get("steps") or [] if s.get("conclusion") == "failure"]
        if not any(step_re.search(s.get("name", "")) for s in steps):
            stats["not_test_step"] += 1
            continue
        code, log = gh.text(f"/repos/{repo}/actions/jobs/{job['id']}/logs")
        tests = failed_tests(log) if code == 200 else []
        if not tests:
            stats["no_test_name"] += 1
            continue
        for t in tests:
            events.append({"workflow": run.get("name", ""), "job": job["name"], "test": t, "sha": run["head_sha"],
                           "run_id": run["id"], "run_url": run.get("html_url", ""), "at": run.get("updated_at", "")})
    return events


def findings(events, repo, cfg):
    by = {}
    for e in events:
        by.setdefault(key_of(repo, e["workflow"], e["job"], e["test"]), []).append(e)
    out = []
    for k, evs in sorted(by.items()):
        shas = {e["sha"] for e in evs}
        if len(evs) >= cfg["min_events"] and len(shas) >= cfg["min_commits"]:
            out.append({"key": k, "events": evs, "commits": len(shas), "workflow": evs[0]["workflow"],
                        "job": evs[0]["job"], "test": evs[0]["test"]})
    return out


def existing(gh, repo, bot, days):
    """Issues of the bot with a standing marker (second route of the dedup: no label needed): all open issues + closed within `days`."""
    since = (now() - datetime.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    found, seen = [], set()
    for state, cutoff in (("open", None), ("closed", since)):
        for page in range(1, 11):
            params = {"creator": bot, "state": state, "per_page": 100, "page": page}
            if cutoff:
                params["since"] = cutoff
            code, d = gh.json("GET", f"/repos/{repo}/issues", params)
            if code != 200 or d is None:
                raise RuntimeError(f"issues of {repo}: HTTP {code}")
            for i in d:
                if "pull_request" in i or i["number"] in seen:
                    continue
                seen.add(i["number"])
                m = MARKER_RE.search(i.get("body") or "")
                if not m:
                    continue
                try:
                    meta = json.loads(m.group(1))
                except ValueError:
                    continue
                if meta.get("agent") == AGENT:
                    found.append({"key": meta.get("key"), "number": i["number"], "state": i["state"],
                                  "reason": i.get("state_reason"), "created": i["created_at"], "closed": i.get("closed_at")})
            if len(d) < 100:
                break
    return found


def decide(finding, issues, cfg, at=None):
    """create | skip:<why> for one finding, from the existing issues of the same key."""
    at = at or now()
    mine = [i for i in issues if i["key"] == finding["key"]]
    if any(i["state"] == "open" for i in mine):
        return "skip:open"
    for i in mine:
        closed = parse_time(i["closed"]) if i["closed"] else at
        age = (at - closed).days
        if i["reason"] == "not_planned" and age < cfg["quiet_days_not_planned"]:
            return "skip:quiet-not-planned"
        if i["reason"] != "not_planned" and age < cfg["reopen_days"]:
            return "skip:recent-completed"
    return "create"


def render(repo, f):
    marker = json.dumps({"agent": AGENT, "key": f["key"], "v": 1}, separators=(",", ":"))
    evs = sorted(f["events"], key=lambda e: e["at"], reverse=True)[:10]
    rows = "\n".join(f"| `{e['sha'][:10]}` | [run {e['run_id']}]({e['run_url']}) | {e['at'][:10]} |" for e in evs)
    return (f"<!-- ai-factory:standing {marker} -->\n"
            f"## Niestabilny test (wykryty automatycznie)\n\n"
            f"Test przeszedł po ponownym uruchomieniu tego samego commita, co najmniej {len(f['events'])} razy "
            f"w {f['commits']} commitach.\n\n"
            f"- Workflow: `{sanitize(f['workflow'])}`\n- Job: `{sanitize(f['job'])}`\n- Test: `{f['test']}`\n\n"
            f"| Commit | Run | Data |\n|---|---|---|\n{rows}\n\n"
            f"Przyczyny nie zakładamy: ponowne uruchomienie mogło przejść z powodu czasu, kolejności albo zależności "
            f"zewnętrznej. Dane z logów nie są kopiowane do tego zgłoszenia; agent czyta je w swoim kroku jako dane, "
            f"nie polecenia.\n\n"
            f"**Uwaga:** `ai:queued` uruchomi zwykły run fabryki. Poprawka ma usunąć przyczynę, uruchomić test w pętli "
            f"i nie może go wyłączać ani pomijać (`@Disabled`, `skip`, `xfail`).\n\n"
            f"_Zgłoszenie założył agent stały `flaky` (repo: {repo}, poziom `issue`)._\n")


def ensure_labels(gh, repo):
    for name, color, desc in ((LABEL_AGENT, "c5def5", "zgloszenie agenta stalego flaky"),
                              (LABEL_NO_DISPATCH, "ededed", "no automatic dispatch")):
        gh.json("POST", f"/repos/{repo}/labels", body={"name": name, "color": color, "description": desc})  # 422 = exists


def scan_repo(gh, repo, rcfg, mode, bot, stats, log):
    cfg = {**DEFAULTS, **{k: v for k, v in rcfg.items() if k in DEFAULTS}}
    workflows = set(rcfg.get("workflows") or [])
    since = now() - datetime.timedelta(days=cfg["window_days"])
    runs = [r for r in list_runs(gh, repo, since, cfg) if r.get("name") in workflows]
    stats["candidate_runs"] += len(runs)
    events = []
    for run in runs[: cfg["max_candidates"]]:
        if not trusted(run, repo, cfg, bot):
            stats["untrusted"] += 1
            continue
        events += run_events(gh, repo, run, cfg, stats)
    stats["events"] += len(events)
    found = findings(events, repo, cfg)
    stats["findings"] += len(found)
    issues = existing(gh, repo, bot, cfg["quiet_days_not_planned"]) if found else []
    open_now = sum(1 for i in issues if i["state"] == "open")
    day_ago = now() - datetime.timedelta(days=1)
    new_today = sum(1 for i in issues if parse_time(i["created"]) > day_ago)
    for f in found:
        d = decide(f, issues, cfg)
        if d == "create" and (open_now >= cfg["max_open"] or new_today >= cfg["max_new_per_day"]):
            d = "skip:limit"
        stats["decision_" + d.split(":")[0]] += 1
        if d != "create":
            log(f"{repo}: {f['key']} {f['workflow']} / {f['job']}: {d}")
            continue
        if mode == "observe":
            log(f"observe: {AGENT}: would create an issue in {repo}: key {f['key']}, {len(f['events'])} events, "
                f"{f['commits']} commits, workflow '{f['workflow']}', job '{f['job']}'")
            continue
        ensure_labels(gh, repo)
        title = f"flaky: {sanitize(f['workflow'], 60)} / {sanitize(f['job'], 60)} ({f['key'][:8]})"
        code, _ = gh.json("POST", f"/repos/{repo}/issues", body={
            "title": title, "body": render(repo, f), "labels": [LABEL_AGENT, LABEL_NO_DISPATCH]})
        if code == 201:
            open_now += 1
            new_today += 1
            stats["created"] += 1
            log(f"{AGENT}: created an issue in {repo} for {f['key']}")
        else:
            stats["errors"] += 1
            log(f"{AGENT}: could not create the issue for {f['key']} (HTTP {code})")


def main(argv=None, gh=None, env=None):
    env = env if env is not None else os.environ
    mode = env.get("STANDING_MODE", "off")
    log = lambda s: print(f"{now().strftime('%Y-%m-%dT%H:%M:%SZ')} {s}", flush=True)  # noqa: E731
    if mode not in ("observe", "issue", "triage", "run"):
        log(f"{AGENT}: switch is {mode}, nothing to do")
        return 0
    try:
        with open(os.path.join(env.get("STANDING_CONFIG_DIR", "/standing-config"), f"{AGENT}.json")) as fh:
            config = json.load(fh)
    except (OSError, ValueError):
        log(f"{AGENT}: no usable config")
        config = {}
    gh = gh or GitHub(env.get("GH_TOKEN", ""), reserve=int(env.get("STANDING_RATE_RESERVE", "2000")),
                      max_requests=int(env.get("STANDING_MAX_REQUESTS", "150")))
    bot = env.get("FACTORY_BOT_LOGIN", "klaudiuszai[bot]")
    stats = {k: 0 for k in ("repos", "candidate_runs", "untrusted", "events", "findings", "no_test_name", "not_test_step",
                            "decision_create", "decision_skip", "created", "errors")}
    stats["budget_stop"] = 0
    try:
        if hasattr(gh, "start"):
            gh.start()
    except Budget as e:
        log(f"{AGENT}: budget: {e}; skipping this pass")
        stats["budget_stop"] = 1
        print("STAT " + " ".join(f"{k}={v}" for k, v in stats.items()))
        return 0
    except (RuntimeError, OSError) as e:  # a network error on the first call: report it, still print STAT, fail the CronJob
        stats["errors"] += 1
        log(f"{AGENT}: start: {e}")
        print("STAT " + " ".join(f"{k}={v}" for k, v in stats.items()))
        return 1
    for repo, rcfg in sorted((config.get("repos") or {}).items()):
        # a repository may allow at most its own level: the lower of the switch and max_level
        order = ["observe", "issue", "triage", "run"]
        level = min(order.index(mode), order.index(rcfg.get("max_level", "observe")) if rcfg.get("max_level") in order else 0)
        if level >= 2:
            level = 1  # triage / run are not implemented in this step: at most `issue`
        stats["repos"] += 1
        try:
            scan_repo(gh, repo, rcfg, order[level], bot, stats, log)
        except Budget as e:
            log(f"{AGENT}: budget: {e}; stopping the pass")
            stats["budget_stop"] = 1
            break
        except (RuntimeError, OSError) as e:
            stats["errors"] += 1
            log(f"{AGENT}: {repo}: {e}")
    print("STAT " + " ".join(f"{k}={v}" for k, v in stats.items()))
    return 1 if stats["errors"] else 0


if __name__ == "__main__":
    sys.exit(main())
