#!/usr/bin/env python3
"""Scores section of the Daily Digest (scorers-design-v2): reads the score objects of the last 24 h (bucket factory-scores) and prints a
Markdown section: median judge score per pipeline and type, the 3 worst runs (run name and a Grafana link, never any transcript content or
`note`), the share of no_transcript / no_activity / score_error, and the number of runs with tool_calls=0 (left out of the medians).
Prints nothing (rc 0) when the bucket is not configured or has no scores: the digest then has no section. Called by mirror_digest
(agents/reconcile/mirror.sh) in the reconcile container, which gets the scores key from the Secret factory-scores.
Environment: SCORES_URL, SCORES_ACCESS_KEY_ID, SCORES_SECRET_ACCESS_KEY, RUN_LOG_REGION (auto), SUMMARY_HOURS (24), WINDOW_HOURS (96, the scorer's backfill window: the day prefixes to list), FACTORY_LOGS_URL (optional),
FACTORY_NAMESPACE (ai-factory, for the log link)."""
import concurrent.futures
import datetime as dt
import json
import os
import statistics
import sys
import urllib.error
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from learner import RunLog, safe  # noqa: E402

BAD = ("no_transcript", "no_activity", "score_error")


def load(log, now, hours, scan_hours=96):
    """Score objects written in the last `hours` by scored_at. The keys are by the day of `finished`, and the scorer backfills runs up to
    WINDOW_HOURS (96) old, so the day prefixes of scan_hours are listed, not only those of `hours`."""
    lo, out, keys = now - dt.timedelta(hours=hours), [], []
    for i in range(max(hours, scan_hours) // 24 + 2):
        d = (now - dt.timedelta(days=i)).date()
        keys += log.list_keys(f"scores/{d:%Y}/{d:%m}/{d:%d}/")

    def get(k):
        try:
            return log.get_json(k)
        except (urllib.error.URLError, ValueError, OSError):
            return None

    # One GET per object is 0.3-5 s: sequentially 557 objects took over 3 minutes and the digest's `timeout 60` killed the script
    # (2026-12-15), so the objects are fetched in parallel (about 10 s).
    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
        objs = list(ex.map(get, keys))
    for o in objs:
        if not isinstance(o, dict):
            continue
        try:
            at = dt.datetime.fromisoformat(str(o.get("scored_at")).replace("Z", "+00:00"))
        except ValueError:
            continue
        if at.tzinfo is None:
            at = at.replace(tzinfo=dt.timezone.utc)
        if lo <= at <= now:
            out.append(o)
    return out


def logs_link(base, ns, run, now):
    """Grafana Explore on the pod logs of the run (same shape as run-status), the last 3 days; empty without a base URL."""
    if not base:
        return ""
    panes = {"a": {"datasource": "grafanacloud-logs", "queries": [{"refId": "A", "expr": '{namespace="%s", pod=~"%s-.+-pod"}' % (ns, run),
              "queryType": "range", "datasource": {"type": "loki", "uid": "grafanacloud-logs"}}],
              "range": {"from": str(int((now.timestamp() - 3 * 86400) * 1000)), "to": str(int(now.timestamp() * 1000))}}}
    return " ([logi](%s/explore?schemaVersion=1&orgId=1&panes=%s))" % (base.rstrip("/"), urllib.parse.quote(json.dumps(panes, separators=(",", ":")), safe=""))


def render(objs, now, base="", ns="ai-factory", hours=24):
    if not objs:
        return ""
    n = len(objs)
    st = {}
    for o in objs:
        st[o.get("status")] = st.get(o.get("status"), 0) + 1
    scored = [o for o in objs if o.get("status") == "scored" and isinstance(o.get("score"), int)]
    zero = [o for o in scored if o.get("tool_calls") == 0]
    judged = [o for o in scored if o.get("tool_calls") != 0]
    lines = [f"### Oceny runów (ostatnie {hours} h)", "", f"Ocenione runy: {len(scored)} z {n}, z tego bez wywołań narzędzi (tool_calls=0, pominięte w medianach): {len(zero)}.", ""]
    groups = {}
    for o in judged:
        groups.setdefault((safe(o.get("pipeline")) or "?", safe(o.get("type")) or "?"), []).append(o["score"])
    if groups:
        lines += ["| pipeline | typ | runów | mediana oceny |", "|---|---|---|---|"]
        for (p, t), v in sorted(groups.items()):
            lines.append(f"| {p} | {t} | {len(v)} | {statistics.median(v):g} |")
        lines.append("")
    else:
        lines += ["_Brak ocenionych runów z wywołaniami narzędzi._", ""]
    worst = sorted(judged, key=lambda o: (o["score"], str(o.get("run"))))[:3]
    if worst:
        lines.append("Najgorsze runy:")
        for o in worst:
            run = safe(o.get("run")) or "?"
            flags = ",".join(safe(f) for f in o.get("flags") or [] if isinstance(f, str))
            lines.append(f"- `{run}` ({safe(o.get('pipeline')) or '?'}/{safe(o.get('type')) or '?'}): {o['score']}"
                         + (f", flagi: {flags}" if flags else "") + logs_link(base, ns, run, now))
        lines.append("")
    bad = ", ".join(f"{k} {st.get(k, 0)} ({round(100 * st.get(k, 0) / n)}%)" for k in BAD)
    lines.append(f"Bez oceny sędziego: {bad}.")
    return "\n".join(lines) + "\n"


def main(env=os.environ, now=None, out=sys.stdout):
    if not all(env.get(k) for k in ("SCORES_URL", "SCORES_ACCESS_KEY_ID", "SCORES_SECRET_ACCESS_KEY")):
        return 0
    now = now or dt.datetime.now(dt.timezone.utc)
    hours = int(env.get("SUMMARY_HOURS", 24))
    log = RunLog(env["SCORES_URL"], env["SCORES_ACCESS_KEY_ID"], env["SCORES_SECRET_ACCESS_KEY"], env.get("RUN_LOG_REGION", "auto"))
    try:
        objs = load(log, now, hours, int(env.get("WINDOW_HOURS", 96)))
    except (urllib.error.URLError, OSError, ValueError) as ex:
        print(f"scores-summary: bucket not readable: {type(ex).__name__}", file=sys.stderr)
        return 1
    out.write(render(objs, now, env.get("FACTORY_LOGS_URL", ""), env.get("FACTORY_NAMESPACE", "ai-factory"), hours))
    return 0


if __name__ == "__main__":
    sys.exit(main())
