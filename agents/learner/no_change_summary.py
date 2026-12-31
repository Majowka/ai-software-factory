#!/usr/bin/env python3
"""No-change section of the Daily Digest: the runs of the last 24 h that ended without a change (nothing pushed, no pull request), counted
by the closed class no_change_class of the run log (agents/agent-config/run-log.sh). Table: class x pipeline/mode. A run of an agent
pipeline that pushed nothing and has no class is counted as "bez klasy" (a gap of the classification: a bug of the factory to fix).
Only closed values from the log reach the output (safe()), never a comment or a transcript.
Adds how many runs published with self-review remarks still open (field review_open).
Prints nothing (rc 0) without a configured bucket or without such runs. Called by mirror_digest (agents/reconcile/mirror.sh).
Environment: RUN_LOG_URL, RUN_LOG_ACCESS_KEY_ID, RUN_LOG_SECRET_ACCESS_KEY, RUN_LOG_REGION (auto), SUMMARY_HOURS (24)."""
import concurrent.futures
import datetime as dt
import json
import os
import sys
import urllib.error

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from learner import RunLog, safe  # noqa: E402

# Pipelines whose job is a change; reviews, triage and requirements never push, so they are not "no change" runs
AGENTS = ("issue-agent", "issue-comment-agent", "pr-comment-agent")


def load(log, now, hours):
    lo, keys = now - dt.timedelta(hours=hours), []
    for i in range(hours // 24 + 2):
        d = (now - dt.timedelta(days=i)).date()
        keys += log.list_keys(f"runs/{d:%Y}/{d:%m}/{d:%d}/")

    def get(k):
        try:
            return log.get_json(k)
        except (urllib.error.URLError, ValueError, OSError):
            return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
        objs = list(ex.map(get, keys))
    out = []
    for o in objs:
        if not isinstance(o, dict):
            continue
        try:
            at = dt.datetime.fromisoformat(str(o.get("finished")).replace("Z", "+00:00"))
        except ValueError:
            continue
        if at.tzinfo is None:
            at = at.replace(tzinfo=dt.timezone.utc)
        if lo <= at <= now:
            out.append(o)
    return out


def no_change(o):
    """(class, pipeline/mode) of a run that ended without a change, else None. Failed runs count only with a class (a failure
    without one is a failure, not a no-change)."""
    if o.get("pipeline") not in AGENTS or o.get("pushed") or o.get("pr_url"):
        return None
    cls, res = o.get("no_change_class"), o.get("result")
    if cls:
        return safe(cls), f"{safe(o.get('pipeline'))}/{safe(o.get('mode')) if o.get('mode') else '-'}"
    if res == "succeeded":
        return "bez klasy", f"{safe(o.get('pipeline'))}/{safe(o.get('mode')) if o.get('mode') else '-'}"
    return None


def review_open(objs, hours=24):
    """Line about the runs that pushed or opened a pull request while the last self-review still asked for changes."""
    done = [o for o in objs if o.get("pipeline") in AGENTS and o.get("vt") and (o.get("pushed") or o.get("pr_url"))]
    n = sum(1 for o in done if o.get("review_open") is True)
    if not done:
        return ""
    return (f"### Uwagi self-review (ostatnie {hours} h)\n\nOpublikowane z otwartymi uwagami: {n} z {len(done)} runów, "
            f"które coś wypchnęły po weryfikacji ({round(100 * n / len(done))}%).\n")


def render(objs, hours=24):
    rows = [r for r in (no_change(o) for o in objs) if r]
    if not rows:
        return ""
    total = len(rows)
    by_cls, by_pm = {}, {}
    for c, pm in rows:
        by_cls[c] = by_cls.get(c, 0) + 1
        by_pm.setdefault(pm, {})
        by_pm[pm][c] = by_pm[pm].get(c, 0) + 1
    lines = [f"### Runy bez zmian (ostatnie {hours} h)", "", f"Runy agentów, które nic nie wypchnęły i nie otworzyły PR-a: {total}.", "",
             "| klasa | runów | udział |", "|---|---|---|"]
    for c, n in sorted(by_cls.items(), key=lambda kv: (-kv[1], kv[0])):
        lines.append(f"| {c} | {n} | {round(100 * n / total)}% |")
    lines += ["", "| pipeline/tryb | " + " | ".join(sorted(by_cls)) + " |", "|---|" + "---|" * len(by_cls)]
    for pm in sorted(by_pm):
        lines.append(f"| {pm} | " + " | ".join(str(by_pm[pm].get(c, 0)) for c in sorted(by_cls)) + " |")
    if "bez klasy" in by_cls:
        lines += ["", f"Uwaga: {by_cls['bez klasy']} runów bez klasy to luka klasyfikacji (błąd fabryki), nie przyczyna."]
    return "\n".join(lines) + "\n"


def main(env=os.environ, now=None, out=sys.stdout):
    if not all(env.get(k) for k in ("RUN_LOG_URL", "RUN_LOG_ACCESS_KEY_ID", "RUN_LOG_SECRET_ACCESS_KEY")):
        return 0
    now = now or dt.datetime.now(dt.timezone.utc)
    hours = int(env.get("SUMMARY_HOURS", 24))
    log = RunLog(env["RUN_LOG_URL"], env["RUN_LOG_ACCESS_KEY_ID"], env["RUN_LOG_SECRET_ACCESS_KEY"], env.get("RUN_LOG_REGION", "auto"))
    try:
        objs = load(log, now, hours)
    except (urllib.error.URLError, OSError, ValueError) as ex:
        print(f"no-change-summary: bucket not readable: {type(ex).__name__}", file=sys.stderr)
        return 1
    out.write("\n".join(s for s in (render(objs, hours), review_open(objs, hours)) if s))
    return 0


if __name__ == "__main__":
    sys.exit(main())
