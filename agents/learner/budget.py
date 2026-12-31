#!/usr/bin/env python3
"""claude-api-budget: monthly spend limit of the claude-api engine (Kamil, 2026-12-13: 100 USD per calendar month).

Every few minutes: sums `usd` of the agent tasks that ran on claude-api in the run log (R2, read-only key) over the current UTC
calendar month, keeps the figure in Lease `claude-api-spend` (annotations, read by the daily report) and
  - at BUDGET_WARN_PCT (80) of the limit marks the Lease (warn) and says so in the job log and the daily report,
  - at 100 % reports the engine as used up until the first day of the next month 00:00 UTC, the way every agent reports a used-up limit:
    annotation `ai-factory/quota-claude-api` = "<until epoch> <reason>" on the run-note Lease `run-note-claude-api-budget`. The reconcile
    container of run-dispatcher turns it into Lease `llm-block-claude-api` within a minute (the lease guard lets only run-dispatcher write
    llm-block-*; reconcile cuts a report to 8 days ahead, so the job repeats it every tick while the limit is used up). The router, the
    fallbacks and the review gate then use the other engines by themselves. A block already written cannot be shortened by this job: after a
    raise of BUDGET_USD wait for the job's line "report ... cleared" (or remove annotation ai-factory/quota-claude-api of Lease
    run-note-claude-api-budget yourself), THEN delete Lease llm-block-claude-api: in the other order reconcile writes the block again.
    With DRY_RUN=true the job does not clear the report.
Days before yesterday are cached in the Lease (a closed day does not change), so a tick reads only today and yesterday.
The run log lags a run by up to ~15 min (run-pruner), so the limit can be overshot by the runs that were in flight: BUDGET_MARGIN_USD
(default 0) lowers the trigger. Environment: RUN_LOG_URL, RUN_LOG_ACCESS_KEY_ID, RUN_LOG_SECRET_ACCESS_KEY, RUN_LOG_REGION, NAMESPACE,
BUDGET_USD (100), BUDGET_WARN_PCT (80), BUDGET_MARGIN_USD (0), BUDGET_ENGINE (claude-api), DRY_RUN (true: print only).

Budget window (optional, a decision of the owner, e.g. when the provider side renewed the allowance in the middle of a month): BUDGET_PERIOD_START
(YYYY-MM-DD, UTC) and BUDGET_PERIOD_END (ISO time, optional). While now is inside the window the spend counts only from the start day (not from the
1st), the ratchet has its own key (the figure of the calendar month does not carry over), BUDGET_USD is the limit of the window, and a used-up
window reports the engine used up until BUDGET_PERIOD_END. Without an end the window stops with the month of its start. Outside the window (not
started, or after the end; at 00:00 UTC on the 1st at the latest) the calendar month rule above applies again: the spend of the whole month, including what was
spent before the window, counts once more, so a window that ends early in the month hands the engine back to the (probably used up) month budget.
A window must lie inside one month (a longer one is ignored with a warning); changing START in the middle of a window restarts its count. Without the two variables nothing changes. Rollback: remove them.

Billing cycle (optional): BUDGET_CYCLE_DAY (1-31, UTC) = the day of the month the plan's API credit renews (a Claude Max plan includes API credit per
billing cycle; it expires with the cycle, nothing carries over). The budget then is the spend since the latest such day (a day beyond the end of a short month
is the last day of it: 31 -> 28/29/30), BUDGET_USD is the limit of the cycle and a used-up cycle reports the engine used up until the start of the next one.
A cycle may reach into the next month (and year). Without BUDGET_CYCLE_DAY the calendar month rule applies; BUDGET_PERIOD_START/END, when set and
inside its window, win over the cycle. Rollback: remove BUDGET_CYCLE_DAY.
"""
import concurrent.futures
import datetime as dt
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import learner  # noqa: E402  (RunLog: S3 SigV4 GET and listing)

SPEND_LEASE = "claude-api-spend"


WORK_TASKS = ("plan", "implement", "fix")


def engine_usd(entry, engine="claude-api", tasks=None):
    """Cost of one run log entry that belongs to the engine: the usd of every agent task that ran on it (a task that fell back
    across engines counts whole: the run log has one usd per task, so this errs to the safe side). tasks: only agent tasks of these
    names (the work lane of claude-api counts plan, implement and fix: WORK_TASKS)."""
    total = 0.0
    for a in entry.get("agents") or []:
        if not isinstance(a, dict):
            continue
        if tasks is not None and str(a.get("task", "")).lower().replace("_", "-") not in tasks:
            continue
        ran = [str(r) for r in (a.get("ran") or [])]
        if any(r.split(" ")[0] == engine and "(" not in r for r in ran):
            u = a.get("usd")
            if isinstance(u, (int, float)) and not isinstance(u, bool) and u > 0:
                total += float(u)
    return total


def retry(fn, tries=4, base=1.0, sleep=time.sleep):
    """fn() with up to `tries` attempts and a growing pause: R2 reads failed with transient DNS errors (2026-12-14, 75 objects of one day)."""
    for i in range(tries):
        try:
            return fn()
        except (urllib.error.URLError, OSError) as ex:
            # permanent errors (403/404/other 4xx) would only burn time: HTTPError is a URLError, so it is told apart here
            code = getattr(ex, "code", None)
            if isinstance(ex, urllib.error.HTTPError) and code not in (408, 429) and not (code and code >= 500):
                raise
            if i == tries - 1:
                raise
            print(f"retry {i + 1}/{tries - 1}: {ex}", file=sys.stderr)
            sleep(base * (2 ** i))


def ratchet(spent, state, month, period=""):
    """The month's spend only grows: a tick that could not read some objects must not lower what an earlier tick saw.
    Intended side effect: a legitimately lower figure (a removed or corrected run object) is not taken until the month changes.
    A stored value from another month, or from another budget window (`period`, "" = the calendar month), is ignored."""
    try:
        if state.get("ai-factory/month") == month and state.get("ai-factory/period", "") == period:
            return max(spent, float(state.get("ai-factory/spent-usd", 0)))
    except ValueError:
        pass
    return spent


def day_usd(log, day, engine, workers=16, work_out=None):
    """(usd, complete). complete is False when an object could not be read: the day is then not cached and is read again next tick.
    Objects are read in parallel: the first tick of a month reads a few thousand (sequentially it ran past the job's deadline, 2026-12-14)."""
    keys = retry(lambda: log.list_keys(f"runs/{day:%Y}/{day:%m}/{day:%d}/"))

    def one(key):
        try:
            e = retry(lambda: log.get_json(key))
        except (urllib.error.URLError, ValueError, OSError) as ex:
            print(f"skipped {key}: {ex}", file=sys.stderr)
            return None
        if not isinstance(e, dict):
            return 0.0, 0.0
        return engine_usd(e, engine), (engine_usd(e, engine, WORK_TASKS) if work_out is not None else 0.0)

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        parts = list(pool.map(one, keys))
    if work_out is not None:
        work_out.append(round(sum(p[1] for p in parts if p is not None), 4))
    return round(sum(p[0] for p in parts if p is not None), 4), all(p is not None for p in parts)


def month_spend(log, today, cache, engine="claude-api", since=None, work=None):
    """(total, per-day dict, days with an unreadable object). cache: {'YYYY-MM-DD': usd} of closed days; today and yesterday are
    always read again, and so is a day that was incomplete (it never enters the cache). since: first day that counts (a budget
    window inside the month); earlier days of the month are neither read nor summed."""
    days, total, incomplete = {}, 0.0, []
    d = since if since is not None else today.replace(day=1)
    while d <= today:
        k = d.isoformat()
        if (today - d).days >= 2 and k in cache:
            days[k] = cache[k]
        else:
            wo = [] if work is not None and d >= today - dt.timedelta(days=1) else None
            days[k], ok = day_usd(log, d, engine, work_out=wo)
            if wo:
                work[k] = wo[0]
            if not ok:
                incomplete.append(k)
        total += days[k]
        d += dt.timedelta(days=1)
    return round(total, 4), days, incomplete


def next_month_start(now):
    y, m = (now.year + 1, 1) if now.month == 12 else (now.year, now.month + 1)
    return dt.datetime(y, m, 1, tzinfo=dt.timezone.utc)


def iso(ts):
    return ts.strftime("%Y-%m-%dT%H:%M:%SZ")


def period_window(env, now):
    """The budget window of BUDGET_PERIOD_START / BUDGET_PERIOD_END that contains `now`: (start date, end datetime or None), else None
    (not set, unreadable, not started yet, or already over: the calendar month rule applies). The start is held inside the current month:
    the day cache and the monthly report work per month."""
    s, e = env.get("BUDGET_PERIOD_START", "").strip(), env.get("BUDGET_PERIOD_END", "").strip()
    if not s:
        return None
    try:
        start = dt.date.fromisoformat(s)
        end = dt.datetime.fromisoformat(e.replace("Z", "+00:00")) if e else None
    except ValueError:
        print(f"WARNING: BUDGET_PERIOD_START/END unreadable ({s!r}, {e!r}): the calendar month rule applies", file=sys.stderr)
        return None
    if end is not None and end.tzinfo is None:
        end = end.replace(tzinfo=dt.timezone.utc)
    # Without an end the window stops with the month of its start: on the 1st at 00:00 UTC the calendar month rule applies again
    # (the limit of the new month, nothing carried over from the window)
    end = end or next_month_start(dt.datetime(start.year, start.month, 1, tzinfo=dt.timezone.utc))
    # A window lives inside one month: the day cache, the ratchet and the report work per month. One that reaches into the next month (or starts
    # in an earlier one) would lose the spend of the earlier days at the month change and could leave the engine open: the calendar month rule applies
    if end > next_month_start(dt.datetime(start.year, start.month, 1, tzinfo=dt.timezone.utc)):
        print(f"WARNING: the budget window {s!r}..{e!r} reaches into another month: the calendar month rule applies", file=sys.stderr)
        return None
    if start > now.date() or now >= end:
        return None
    return max(start, now.date().replace(day=1)), end


def cycle_start(day, y, m):
    """The date of cycle day `day` in month y-m (a day beyond the end of a short month is its last day)."""
    last = (dt.date(y + (m == 12), m % 12 + 1, 1) - dt.timedelta(days=1)).day
    return dt.date(y, m, min(day, last))


def cycle_window(env, now):
    """The billing cycle of BUDGET_CYCLE_DAY that contains `now`: (start date, end datetime 00:00 UTC of the next start), else None
    (not set or unreadable: the calendar month rule applies)."""
    raw = env.get("BUDGET_CYCLE_DAY", "").strip()
    if not raw:
        return None
    try:
        day = int(raw)
        if not 1 <= day <= 31:
            raise ValueError(raw)
    except ValueError:
        print(f"WARNING: BUDGET_CYCLE_DAY unreadable ({raw!r}, expected 1-31): the calendar month rule applies", file=sys.stderr)
        return None
    today = now.date()
    start = cycle_start(day, today.year, today.month)
    if start > today:
        start = cycle_start(day, today.year - (today.month == 1), (today.month - 2) % 12 + 1)
    nxt = cycle_start(day, start.year + (start.month == 12), start.month % 12 + 1)
    return start, dt.datetime(nxt.year, nxt.month, nxt.day, tzinfo=dt.timezone.utc)


def decide(spent, limit, warn_pct, margin, now, until=None):
    """-> (state, until). state: ok|warn|blocked; until: datetime the engine is reported used up until (`until`, a window's end,
    else the first of the next month) or None."""
    pct = 100.0 * spent / limit if limit > 0 else 100.0
    if spent >= limit - margin:
        return "blocked", until or next_month_start(now)
    return ("warn" if pct >= warn_pct else "ok"), None


K8S_ATTEMPTS, K8S_PAUSE = 2, 5.0


# ---- Kubernetes (service account of the job) -----------------------------------------------------------------------------
def k8s(method, path, body=None, ct="application/json"):
    sa = "/var/run/secrets/kubernetes.io/serviceaccount"
    req = urllib.request.Request("https://kubernetes.default.svc" + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + open(f"{sa}/token").read(), "Content-Type": ct})
    for attempt in range(K8S_ATTEMPTS):
        try:
            with urllib.request.urlopen(req, timeout=30, context=ssl.create_default_context(cafile=f"{sa}/ca.crt")) as r:
                return json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as ex:
            if ex.code == 404:
                return None
            raise
        except (urllib.error.URLError, OSError):  # a timeout of the API server (job failed 2026-12-25 22:40Z): once more, then the job fails
            if attempt + 1 >= K8S_ATTEMPTS or method == "POST":  # a POST is not repeated: the first may have been created (409 on the second)
                raise
            time.sleep(K8S_PAUSE)


def lease_path(ns, name=None):
    base = f"/apis/coordination.k8s.io/v1/namespaces/{ns}/leases"
    return f"{base}/{name}" if name else base


NOTE_LEASE = "run-note-claude-api-budget"


def write_note(ns, engine, until_ts, reason):
    """Run-note Lease like agents' run-note.sh: reconcile's quota_tick writes llm-block-<engine> from it."""
    ann = {f"ai-factory/quota-{engine}": f"{int(until_ts.timestamp())} {reason}", "ai-factory/updated": iso(dt.datetime.now(dt.timezone.utc))}
    if k8s("GET", lease_path(ns, NOTE_LEASE)) is None:
        k8s("POST", lease_path(ns), {"apiVersion": "coordination.k8s.io/v1", "kind": "Lease", "spec": {},
                                     "metadata": {"name": NOTE_LEASE, "labels": {"ai-factory/run-note": "true"},
                                                  "annotations": {**ann, "ai-factory/pod": "claude-api-budget"}}})
    else:
        k8s("PATCH", lease_path(ns, NOTE_LEASE), {"metadata": {"annotations": ann}}, "application/merge-patch+json")


def clear_note(ns, engine):
    """The limit is not used up (it was raised): drop the report, or reconcile would write the block again from the old one. True when cleared."""
    l = k8s("GET", lease_path(ns, NOTE_LEASE))
    if l is None or f"ai-factory/quota-{engine}" not in ((l.get("metadata") or {}).get("annotations") or {}):
        return False
    k8s("PATCH", lease_path(ns, NOTE_LEASE), {"metadata": {"annotations": {f"ai-factory/quota-{engine}": None}}}, "application/merge-patch+json")
    return True


def read_state(ns):
    l = k8s("GET", lease_path(ns, SPEND_LEASE))
    return ((l or {}).get("metadata") or {}).get("annotations") or {}


def write_state(ns, ann):
    body = {"metadata": {"labels": {"ai-factory/llm-spend": "claude-api"}, "annotations": ann}}
    if k8s("GET", lease_path(ns, SPEND_LEASE)) is None:
        k8s("POST", lease_path(ns), {"apiVersion": "coordination.k8s.io/v1", "kind": "Lease", "spec": {},
                                     "metadata": {"name": SPEND_LEASE, **body["metadata"]}})
    k8s("PATCH", lease_path(ns, SPEND_LEASE), body, "application/merge-patch+json")


def main(env=os.environ, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    engine = env.get("BUDGET_ENGINE", "claude-api")
    limit = float(env.get("BUDGET_USD", "100"))
    warn_pct = float(env.get("BUDGET_WARN_PCT", "80"))
    margin = float(env.get("BUDGET_MARGIN_USD", "0"))
    dry = env.get("DRY_RUN", "true") == "true"
    ns = env.get("NAMESPACE", "ai-factory")
    log = learner.RunLog(env["RUN_LOG_URL"], env["RUN_LOG_ACCESS_KEY_ID"], env["RUN_LOG_SECRET_ACCESS_KEY"], env.get("RUN_LOG_REGION", "auto"))
    month = f"{now:%Y-%m}"
    state = {} if dry and not os.path.exists("/var/run/secrets/kubernetes.io/serviceaccount/token") else read_state(ns)
    win = period_window(env, now)
    cyc = None if win else cycle_window(env, now)
    since, wend = win or cyc or (None, None)
    period = f"{since.isoformat()}" if since else ""
    if cyc:
        month = f"cycle-{period}"  # a cycle reaches over a month change: its own key for the ratchet
    lo = since or now.date().replace(day=1)
    cache = {}
    for k, v in state.items():
        if k.startswith("ai-factory/day-"):
            try:
                if dt.date.fromisoformat(k[len("ai-factory/day-"):]) >= lo:
                    cache[k[len("ai-factory/day-"):]] = float(v)
            except ValueError:
                pass
    work = {}
    spent, days, incomplete = month_spend(log, now.date(), cache, engine, since, work)
    spent = ratchet(spent, state, month, period)
    pct = round(100.0 * spent / limit, 1) if limit > 0 else 100.0
    st, until = decide(spent, limit, warn_pct, margin, now, wend)
    print(f"{engine} {month}{' from ' + period if period else ''}: spent {spent:.2f} USD of {limit:.0f} ({pct}%): {st}" + (f", reported used up until {iso(until)}" if until else ""))
    if incomplete:
        print(f"WARNING: run log objects of {', '.join(incomplete)} could not be read: the spend may be undercounted", file=sys.stderr)
    if st != "ok":
        print(f"{'BLOCKED' if st == 'blocked' else 'WARNING'}: {engine} month spend {pct}% of the limit", file=sys.stderr)
    if dry:
        print("DRY_RUN: nothing written", file=sys.stderr)
        return 0
    ann = {"ai-factory/month": month, "ai-factory/period": period, "ai-factory/spent-usd": f"{spent:.4f}", "ai-factory/limit-usd": f"{limit:.2f}",
           "ai-factory/pct": str(pct), "ai-factory/state": st, "ai-factory/updated": iso(now)}
    ann["ai-factory/incomplete-days"] = ",".join(incomplete)
    for k, v in days.items():
        if k not in incomplete:  # an incomplete day is not cached
            ann[f"ai-factory/day-{k}"] = f"{v:.4f}"
    for k, v in work.items():  # plan / implement / fix spend of today and yesterday (the dispatcher's work lane ceiling, routing.env CLAUDE_API_WORK_DAY_USD)
        # an incomplete day removes the counter (the dispatcher reads a missing one as unreadable and shuts the lane); the next complete tick writes it again
        ann[f"ai-factory/work-day-{k}"] = None if k in incomplete else f"{v:.4f}"
    for k in state:  # older work days are dropped
        if k.startswith("ai-factory/work-day-") and k[len("ai-factory/work-day-"):] not in work:
            ann[k] = None
    for k in state:  # days before the month / window / cycle are dropped
        if k.startswith("ai-factory/day-"):
            try:
                if dt.date.fromisoformat(k[len("ai-factory/day-"):]) < min(lo, now.date().replace(day=1)):
                    ann[k] = None  # (days of the month before a window stay: the calendar month rule needs them once the window is over)
            except ValueError:
                ann[k] = None
    write_state(ns, ann)
    if until:
        write_note(ns, engine, until, f"budget {limit:.0f} USD used up ({spent:.2f} USD in {(('cycle from ' if cyc else 'window from ') + period) if period else month})")
        print(f"{engine} reported used up until {iso(until)} (reconcile writes llm-block-{engine})")
    elif clear_note(ns, engine):
        print(f"{engine} report of a used-up limit cleared (spend below the limit); now delete Lease llm-block-{engine} by hand if it is still there (not before: reconcile would rebuild it from the report)")
    return 1 if incomplete else 0  # a failed job is visible; the state and a block above are written anyway


if __name__ == "__main__":
    sys.exit(main())
