#!/usr/bin/env python3
"""engine_pace: one rule for "is this engine spending its limit faster than the window allows" (plan R step 2).

score(used_pct, window_start, window_end, now, ok_burn, zero_burn) -> 0..1
  elapsed = share of the window that has passed; burn = used share / elapsed share.
  burn <= ok_burn: 1 (room); burn >= zero_burn: 0 (over the pace); linear in between.
  The first START_FRAC of a window has no meaningful burn: there the absolute rule applies
  (more than START_USED_PCT used in it = 0, else 1), so a reset does not start a stampede or a false alarm.
Engines: go (OpenCode Go usage JSON: weekly and monthly windows, the score is the minimum), api (claude-api credit:
  today's spend against the credit left spread over the days to the end of the cycle).
Fails open: unreadable input -> 1 (the caller logs that). Pure functions, no I/O except the CLI.
"""
import argparse
import calendar
import math
import datetime as dt
import json
import sys

START_FRAC = 0.05
START_USED_PCT = 10.0
GO_OK, GO_ZERO = 1.0, 1.5
API_OK, API_ZERO = 1.0, 2.0


def score(used_pct, start, end, now, ok_burn=GO_OK, zero_burn=GO_ZERO):
    length = end - start
    if length <= 0 or now < start or now > end:
        return 1.0
    elapsed = (now - start) / length
    used = max(0.0, float(used_pct)) / 100.0
    if elapsed < START_FRAC:
        return 0.0 if used * 100.0 > START_USED_PCT else 1.0
    burn = used / elapsed
    if burn <= ok_burn:
        return 1.0
    if burn >= zero_burn:
        return 0.0
    return (zero_burn - burn) / (zero_burn - ok_burn)


def parse_ts(text):
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def month_before(ts):
    d = dt.datetime.fromtimestamp(ts, dt.timezone.utc)
    y, m = (d.year, d.month - 1) if d.month > 1 else (d.year - 1, 12)
    day = min(d.day, calendar.monthrange(y, m)[1])
    return d.replace(year=y, month=m, day=day).timestamp()


def go_score(usage, now, skipped=None):
    """usage: the 'usage' object of the Go endpoint. Weekly: 7 days back from resetsAt; monthly: one calendar month back."""
    best = 1.0
    for name, w in (usage or {}).items():
        try:
            end = parse_ts(w["resetsAt"])
            pct = float(w["percent"])
            if not math.isfinite(pct):
                raise ValueError("percent is not finite")
        except Exception as e:
            if skipped is not None and name in ("weekly", "monthly"):
                skipped.append("%s: %s" % (name, e))
            continue
        if name == "weekly":
            start = end - 7 * 86400
        elif name == "monthly":
            start = month_before(end)
        else:
            continue  # the rolling window is a hard limit (the gate), not a pace
        best = min(best, score(pct, start, end, now, GO_OK, GO_ZERO))
    return best


def api_score(limit_usd, spent_usd, today_usd, end_date, now):
    """Credit left at the start of today / days to the end (today included) = the pace of one day; the same function."""
    try:
        today = dt.datetime.fromtimestamp(now, dt.timezone.utc).date()
        left = (dt.date.fromisoformat(end_date) - today).days + 1
        rem = float(limit_usd) * 0.98 - (float(spent_usd) - float(today_usd))
        if not all(math.isfinite(float(v)) for v in (limit_usd, spent_usd, today_usd)):
            return 1.0
    except Exception:
        return 1.0
    if left < 1 or float(limit_usd) <= 0 or rem <= 0:
        return 0.0
    burn = float(today_usd) / (rem / left)
    if burn <= API_OK:
        return 1.0
    if burn >= API_ZERO:
        return 0.0
    return (API_ZERO - burn) / (API_ZERO - API_OK)


def main(argv=None):
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("go")
    g.add_argument("usage_json")
    a = sub.add_parser("api")
    a.add_argument("--limit", required=True)
    a.add_argument("--spent", required=True)
    a.add_argument("--today", required=True)
    a.add_argument("--end", required=True)
    for s in (g, a):
        s.add_argument("--now", type=float, default=None)
    args = p.parse_args(argv)
    now = args.now if args.now is not None else dt.datetime.now(dt.timezone.utc).timestamp()
    try:
        if args.cmd == "go":
            with open(args.usage_json) as f:
                skipped = []
                v = go_score(json.load(f).get("usage"), now, skipped)
            for m in skipped:  # a window that could not be read does not count, but it is said
                print("engine_pace: unreadable window skipped (%s)" % m, file=sys.stderr)
        else:
            v = api_score(args.limit, args.spent, args.today, args.end, now)
    except Exception as e:  # fail open, say so on stderr
        print("engine_pace: unreadable input, score 1: %s" % e, file=sys.stderr)
        v = 1.0
    print("%.4f" % v)


if __name__ == "__main__":
    main()
