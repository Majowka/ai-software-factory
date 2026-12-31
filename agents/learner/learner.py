#!/usr/bin/env python3
"""run-learner (pillar 5, L1): reads the run log (R2 bucket, read-only key), counts, and posts a weekly report as an issue (MODE=daily: a daily time report, with an optional analysis by a model).

No free text from runs reaches a model or the report (weekly: no LLM; daily: the optional analysis sees only the numeric report): the run log holds enums, numbers and names of repositories, and every string that goes
into the report is checked against an allowlist. Candidates (a failure signature seen in at least MIN_TASKS different tasks)
are listed in the report only; lessons come in a later step. Runs on the artifacts of this job (its issues) are excluded
through a registry (ConfigMap run-learner-registry) that is written BEFORE an issue is created.

Environment: RUN_LOG_URL, RUN_LOG_ACCESS_KEY_ID, RUN_LOG_SECRET_ACCESS_KEY, RUN_LOG_REGION (auto), WINDOW_DAYS (28),
MIN_TASKS (3), MIN_N (10), MODE (weekly|daily|candidates), KNOWN_GATES (candidates: known gate names, comma separated), LLM_ANALYSIS (1: daily analysis by Claude, default 0), LLM_MODEL (claude-sonnet-5-5), LLM_TIMEOUT (240 s), CLAUDE_CODE_OAUTH_TOKEN (for it), REPORT_REPO (owner/name), DRY_RUN (true: print the report only), GH_TOKEN_CMD (prints a token).
"""
import concurrent.futures
import itertools
import time
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import statistics
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

SAFE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9:._/#-]{0,79}$")
GATE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,39}$")
# The closed set of fail.cls of the run log (run-log.sh, v:1). A new class is added to both in one PR; a class this version
# does not know (a newer writer, N / N-1) is counted as "other", never passed on as free text.
FAIL_CLASSES = frozenset(["timeout", "eviction", "oom", "ci", "review-blocker", "budget", "conflict", "hold", "verify", "limit", "infra", "other"])
SIZES = ("s", "m", "l")
SIZE_SRC = ("human", "plan", "triage")
LEARNER_TITLE = "Raport tygodniowy fabryki"
# A labelled issue is skipped by the repository's Auto-Triage (skip_labeled_issues): without a label it got auto-dispatch
# and status:available, an invitation for an AI worker (2026-12-01, infrastructure#2190). Not an ai:* label: it starts nothing.
REPORT_LABEL = "factory-report"


def safe(text):
    """A value from the log as it may appear in the report: allowlisted, else a placeholder."""
    text = "" if text is None else str(text)
    return text if SAFE.match(text) else "?"


# ---- S3 (R2) with AWS Signature V4, GET only -------------------------------------------------------------------------
def _hmac(key, data):
    return hmac.new(key, data.encode(), hashlib.sha256).digest()


def _s3_get_once(base_url, key_id, secret, region, path, query="", now=None):
    """GET <base_url><path>?<query> (path starts with /, query already canonical). Returns bytes; raises on non-200."""
    u = urllib.parse.urlsplit(base_url)
    host, base_path = u.netloc, u.path.rstrip("/")
    full_path = base_path + path
    now = now or dt.datetime.now(dt.timezone.utc)
    amz, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    empty = hashlib.sha256(b"").hexdigest()
    creq = "\n".join(["GET", urllib.parse.quote(full_path, safe="/~"), query, f"host:{host}",
                      f"x-amz-content-sha256:{empty}", f"x-amz-date:{amz}", "",
                      "host;x-amz-content-sha256;x-amz-date", empty])
    scope = f"{day}/{region}/s3/aws4_request"
    sts = "\n".join(["AWS4-HMAC-SHA256", amz, scope, hashlib.sha256(creq.encode()).hexdigest()])
    k = _hmac(("AWS4" + secret).encode(), day)
    for part in (region, "s3", "aws4_request"):
        k = _hmac(k, part)
    sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
    req = urllib.request.Request(
        f"{u.scheme}://{host}{urllib.parse.quote(full_path, safe='/~')}" + (f"?{query}" if query else ""),
        headers={"x-amz-date": amz, "x-amz-content-sha256": empty,
                 "Authorization": f"AWS4-HMAC-SHA256 Credential={key_id}/{scope}, "
                                  f"SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={sig}"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read()


class RunLog:
    def __init__(self, url, key_id, secret, region="auto"):
        self.url, self.key_id, self.secret, self.region = url, key_id, secret, region

    def list_keys(self, prefix):
        keys, token = [], None
        while True:
            q = {"list-type": "2", "prefix": prefix}
            if token:
                q["continuation-token"] = token
            query = "&".join(f"{urllib.parse.quote(k, safe='')}={urllib.parse.quote(v, safe='')}" for k, v in sorted(q.items()))
            root = ET.fromstring(s3_get(self.url, self.key_id, self.secret, self.region, "/", query))
            ns = {"s": root.tag.split("}")[0].strip("{")} if root.tag.startswith("{") else {}
            find = (lambda e, n: e.findall(f"s:{n}", ns)) if ns else (lambda e, n: e.findall(n))
            keys += [find(c, "Key")[0].text for c in find(root, "Contents")]
            trunc = find(root, "IsTruncated")
            nxt = find(root, "NextContinuationToken")
            if trunc and trunc[0].text == "true" and nxt:
                token = nxt[0].text
            else:
                return keys

    def get_json(self, key):
        return json.loads(s3_get(self.url, self.key_id, self.secret, self.region, "/" + key))



def s3_get(*args, attempts=4, pause=5.0, sleep=time.sleep, **kw):
    """_s3_get_once with retries: a pod on a flaky node sometimes loses the route to R2 for seconds ("Network is unreachable", 2026-12-19
    run-scorer/claude-api-budget jobs failed on it, which turned ArgoCD ai-factory Degraded). Network errors and HTTP 429/5xx are retried
    with a growing pause; other HTTP errors (403, 404) are not. The last error is raised."""
    for n in range(attempts):
        try:
            return _s3_get_once(*args, **kw)
        except urllib.error.HTTPError as ex:
            if ex.code != 429 and ex.code < 500 or n == attempts - 1:
                raise
            err = ex
        except (urllib.error.URLError, OSError) as ex:
            if n == attempts - 1:
                raise
            err = ex
        print(f"s3_get: attempt {n + 1}/{attempts} failed ({type(err).__name__}: {err}), retrying", file=sys.stderr)
        sleep(pause * (n + 1))

def load_entries(log, days, today, max_objects=5000, capped=None, workers=16, batch=256):
    """Entries of the last `days` days, newest day first, at most max_objects readable entries. The objects are fetched in parallel batches
    (one GET each, 20000 in daily mode: sequentially the daily job took 13-14 min and hit its 15 min deadline on 2026-12-27); order and the
    cap (counted in readable entries, set only when a further key remains) are as with the sequential loop."""
    def keys():
        for i in range(days):
            d = today - dt.timedelta(days=i)
            yield from log.list_keys(f"runs/{d:%Y}/{d:%m}/{d:%d}/")

    def fetch(key):
        try:
            return log.get_json(key)
        except (urllib.error.URLError, ValueError) as ex:
            print(f"skipped {key}: {ex}", file=sys.stderr)
            return None

    entries, it = [], keys()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        while True:
            chunk = list(itertools.islice(it, batch))
            if not chunk:
                return entries
            for e in pool.map(fetch, chunk):
                if not isinstance(e, dict):
                    continue
                entries.append(e)
            if len(entries) >= max_objects:
                break
    # enough entries: capped only if another readable key could follow (a further key exists)
    extra = entries[max_objects:]
    entries = entries[:max_objects]
    if extra or next(it, None) is not None:
        print(f"run log: the cap of {max_objects} entries is reached, older days are incomplete", file=sys.stderr)
        if capped is not None:
            capped.append(True)
    return entries


# ---- analysis (deterministic) ------------------------------------------------------------------------------------------
def task_keys(entries):
    """Task of a run: the issue, or the PR mapped to its issue through the pr_url of the issue runs (like run_log_usage)."""
    pr_issue = {}
    for e in entries:
        m = re.search(r"/pull/(\d+)$", e.get("pr_url") or "")
        if e.get("kind") == "issue" and m:
            pr_issue[f"{e.get('repo')}#pr{m.group(1)}"] = f"{e.get('repo')}#{e.get('number')}"

    def key(e):
        if e.get("kind") == "issue":
            return f"{e.get('repo')}#{e.get('number')}"
        raw = f"{e.get('repo')}#pr{e.get('number')}"
        return pr_issue.get(raw, raw)
    return key


def excluded(e, registry):
    return any(e.get("repo") == r.get("repo") and e.get("kind") == r.get("kind") and e.get("number") == r.get("number")
               for r in registry)


DG_MODES = ("off", "observe", "enforce")
DG_REASONS = ("factory", "protected", "classB", "count")


def diff_gate_of(e):
    """The diff_gate field of a run log entry (D1, observe), reduced to the closed set; None when absent or malformed.
    An entry without the field (writer N-1) simply does not count; unknown values are dropped, never shown."""
    d = e.get("diff_gate")
    if not isinstance(d, dict) or d.get("mode") not in DG_MODES:
        return None
    reasons = d.get("reasons") if isinstance(d.get("reasons"), list) else []
    files = d.get("files")
    return {"mode": d["mode"], "reasons": sorted({r for r in reasons if r in DG_REASONS}),
            "files": files if isinstance(files, int) and not isinstance(files, bool) and files >= 0 else 0}


def diff_gate_stats(es):
    """Per pipeline and repo: runs with the diff gate, runs that would be held and runs per reason."""
    gs = [g for g in map(diff_gate_of, es) if g]
    if not gs:
        return None
    by = {r: sum(1 for g in gs if r in g["reasons"]) for r in DG_REASONS}
    return {"runs": len(gs), "would_hold": sum(1 for g in gs if g["reasons"]), "by_reason": by,
            "max_files": max(g["files"] for g in gs)}


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) and v >= 0 else None


def _med(xs):
    return round(statistics.median(xs)) if xs else None


def _repeat_reads(tl):
    """Total repeat reads of a run's `tools` block: the log's own counter when it is a non-negative int, otherwise the three
    worst files in `reads` (only n>1 counts, and a null / non-list `reads` is treated as empty)."""
    n = tl.get("repeat_reads")
    if isinstance(n, int) and not isinstance(n, bool) and n >= 0:
        return n
    reads = tl.get("reads")
    if not isinstance(reads, list):
        return 0
    return sum(r["n"] - 1 for r in reads
               if isinstance(r, dict) and isinstance(r.get("n"), int) and not isinstance(r.get("n"), bool) and r["n"] > 1)


def time_stats(entries):
    """Where the time of a run goes and where its agents wander, per pipeline (all repos together), from fields the run log already
    has: tasks {name: {s}} (Tekton tasks), agents [{task, s, tools}] (plan / implement / fix / review ...), gates [[name, p|f|w|i, s]].
    Names are allowlisted; only numbers and names reach the report."""
    out = []
    for pipeline in sorted({e.get("pipeline") or "?" for e in entries}):
        es = [e for e in entries if (e.get("pipeline") or "?") == pipeline and _num(e.get("duration_s"))]
        if not es:
            continue
        total = sum(e["duration_s"] for e in es)
        tasks, atasks, gates, tools, fixes, reads = {}, {}, {}, {}, [], 0
        bash_reads = tool_calls = 0
        for e in es:
            for name, t in (e.get("tasks") or {}).items() if isinstance(e.get("tasks"), dict) else []:
                if isinstance(t, dict) and _num(t.get("s")) is not None and GATE.match(str(name)):
                    tasks.setdefault(name, []).append(t["s"])
            agents = [a for a in (e.get("agents") or []) if isinstance(a, dict)]
            per = {}
            for a in agents:
                if GATE.match(str(a.get("task", ""))) and _num(a.get("s")) is not None:
                    per[a["task"]] = per.get(a["task"], 0) + a["s"]
                tl = a.get("tools")
                if isinstance(tl, dict):
                    tool_calls += _num(tl.get("n")) or 0
                    bash_reads += _num(tl.get("bash_reads")) or 0
                    # repeat_reads (total, no cap) when the run log has it; the older entries only list the 3 worst files in `reads`
                    reads += _repeat_reads(tl)
                    for k, v in (tl.get("by") or {}).items() if isinstance(tl.get("by"), dict) else []:
                        if re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,59}$", str(k)) and _num(v) is not None:
                            tools[k] = tools.get(k, 0) + v
            for k, v in per.items():
                atasks.setdefault(k, []).append(v)
            fixes.append(sum(1 for a in agents if a.get("task") == "fix"))
            for g in e.get("gates") or []:
                if isinstance(g, list) and len(g) == 3 and GATE.match(str(g[0])) and _num(g[2]) is not None:
                    r = gates.setdefault(g[0], {"s": [], "fail": 0})
                    r["s"].append(g[2]); r["fail"] += 1 if g[1] == "f" else 0
        share = lambda d: sorted(({"name": k, "n": len(v), "median_s": _med(v), "share": round(100 * sum(v) / total) if total else 0}
                                  for k, v in d.items()), key=lambda r: -r["share"])
        out.append({"pipeline": pipeline, "n": len(es), "median_s": _med([e["duration_s"] for e in es]), "tasks": share(tasks)[:8],
                    "agent_tasks": share(atasks)[:8],
                    "gates": sorted(({"name": k, "n": len(v["s"]), "median_s": _med(v["s"]), "p_fail": round(100 * v["fail"] / len(v["s"]))}
                                     for k, v in gates.items()), key=lambda r: -(r["median_s"] or 0))[:8],
                    "fix_rounds": round(sum(fixes) / len(fixes), 2) if fixes else None,
                    "tools": {"calls": tool_calls, "bash_reads": bash_reads, "repeat_reads": reads,
                              "by": sorted(tools.items(), key=lambda kv: -kv[1])[:6]}})
    return out


def analyse(entries, registry, min_tasks=3):
    entries = [e for e in entries if not excluded(e, registry)]
    key = task_keys(entries)
    groups = {}
    for e in entries:
        groups.setdefault((e.get("pipeline") or "?", e.get("repo") or "?"), []).append(e)
    rows = []
    for (pipeline, repo), es in sorted(groups.items()):
        results = {}
        for e in es:
            results[e.get("result", "?")] = results.get(e.get("result", "?"), 0) + 1
        durs = [e["duration_s"] for e in es if isinstance(e.get("duration_s"), (int, float))]
        queued = [e["queued_s"] for e in es if isinstance(e.get("queued_s"), (int, float))]
        tokens = [e["tokens"]["t"] for e in es
                  if isinstance(e.get("tokens"), dict) and _num(e["tokens"].get("t")) is not None]
        rows.append({
            "pipeline": pipeline, "repo": repo, "n": len(es), "results": results,
            "median_s": round(statistics.median(durs)) if durs else None,
            "p90_s": round(sorted(durs)[min(len(durs) - 1, int(len(durs) * 0.9))]) if durs else None,
            "median_queue_s": round(statistics.median(queued)) if queued else None,
            "fallback_runs": sum(1 for e in es if e.get("fallbacks")),
            "tokens": sum(tokens) if tokens else None, "runs_without_tokens": len(es) - len(tokens),
            "truncated": sum(1 for e in es if e.get("truncated")),
            "diff_gate": diff_gate_stats(es),
        })
    sigs = {}
    for e in entries:
        f = e.get("fail")
        if not isinstance(f, dict) or not f.get("cls"):
            continue
        gate = f.get("gate") if GATE.match(str(f.get("gate", ""))) else ""
        cls = f["cls"] if f["cls"] in FAIL_CLASSES else "other"
        s = (e.get("pipeline") or "?", e.get("repo") or "?", cls, gate)
        sigs.setdefault(s, set()).add(key(e))
    candidates = [{"pipeline": p, "repo": r, "cls": c, "gate": g, "tasks": len(t)}
                  for (p, r, c, g), t in sorted(sigs.items(), key=lambda kv: -len(kv[1])) if len(t) >= min_tasks]
    # Size of the task (@ai size, planning flow): only the enums of the log, runs without a valid pair are left out
    by_size = {}
    for e in entries:
        if e.get("size") in SIZES and e.get("size_src") in SIZE_SRC:
            r = by_size.setdefault((e["size"], e["size_src"]), {})
            r[e.get("result", "?")] = r.get(e.get("result", "?"), 0) + 1
    sizes = [{"size": z, "src": src, "n": sum(r.values()), "results": r} for (z, src), r in sorted(by_size.items())]
    return {"entries": len(entries), "excluded": 0, "rows": rows, "time": time_stats(entries), "candidates": candidates, "sizes": sizes,
            "all_signatures": [{"pipeline": p, "repo": r, "cls": c, "gate": g, "tasks": len(t)}
                               for (p, r, c, g), t in sorted(sigs.items(), key=lambda kv: -len(kv[1]))]}


def render(stats, window_days, today, min_n=10, llm_note="Etap LLM nie jest używany (wersja bez modelu)."):
    out = [f"{LEARNER_TITLE} ({today:%Y-%m-%d})", ""]
    out.append(f"Okno: {window_days} dni, wpisów dziennika: {stats['entries']}. Metryki czasu i kolejki pokazuję dla n≥{min_n}. {llm_note}")
    out += ["", "## Pipeline'y i repozytoria", "",
            "| pipeline | repo | n | wyniki | mediana | p90 | kolejka | fallbacki | tokeny |", "|---|---|---|---|---|---|---|---|---|"]
    for r in stats["rows"]:
        big = r["n"] >= min_n
        res = ", ".join(f"{safe(k)} {v}" for k, v in sorted(r["results"].items()))
        fmt = lambda v: f"{v}s" if big and v is not None else "n<%d" % min_n if not big else "-"
        tok = "-" if r["tokens"] is None else f"{r['tokens']} (brak w {r['runs_without_tokens']} z {r['n']} runów)"
        out.append(f"| {safe(r['pipeline'])} | {safe(r['repo'])} | {r['n']} | {res} | {fmt(r['median_s'])} | {fmt(r['p90_s'])} | "
                   f"{fmt(r['median_queue_s'])} | {r['fallback_runs']} | {tok} |")
    time_heading = False
    for t in stats.get("time", []):
        if t["n"] < min_n:
            continue
        if not time_heading:
            time_heading = True
            out += ["", "## Gdzie uciekł czas (udział w czasie runów, mediana na run)", ""]
        out += [f"**{safe(t['pipeline'])}**: {t['n']} runów, mediana {t['median_s']}s, rund fix na run: {t['fix_rounds']}", "",
                "| etap | n | mediana | udział |", "|---|---|---|---|"]
        out += [f"| Tekton `{safe(x['name'])}` | {x['n']} | {x['median_s']}s | {x['share']}% |" for x in t["tasks"]]
        out += [f"| agent `{safe(x['name'])}` | {x['n']} | {x['median_s']}s | {x['share']}% |" for x in t["agent_tasks"]]
        if t["gates"]:
            out += ["", "| bramka verify | n | mediana | czerwona |", "|---|---|---|---|"]
            out += [f"| `{safe(x['name'])}` | {x['n']} | {x['median_s']}s | {x['p_fail']}% |" for x in t["gates"]]
        out.append("")
    behav = [t for t in stats.get("time", []) if t["n"] >= min_n and t["tools"]["calls"]]
    if behav:
        out += ["", "## Gdzie agent błądzi (wywołania narzędzi)", "", "| pipeline | wywołań | bash zamiast read | powtórne odczyty tego samego pliku | najczęstsze narzędzia |", "|---|---|---|---|---|"]
        for t in behav:
            k = t["tools"]
            out.append(f"| {safe(t['pipeline'])} | {k['calls']} | {k['bash_reads']} | {k['repeat_reads']} | " + ", ".join(f"{safe(a)} {b}" for a, b in k["by"]) + " |")
    dg_rows = [r for r in stats["rows"] if r.get("diff_gate")]
    if dg_rows:
        out += ["", "## Bramka diffu (observe: tylko zliczenie, nic nie jest wstrzymywane)", "",
                "| pipeline | repo | runów | wstrzymałaby | factory | protected | classB | count | max plików |", "|---|---|---|---|---|---|---|---|---|"]
        for r in dg_rows:
            d = r["diff_gate"]
            out.append(f"| {safe(r['pipeline'])} | {safe(r['repo'])} | {d['runs']} | {d['would_hold']} | " +
                       " | ".join(str(d["by_reason"][k]) for k in DG_REASONS) + f" | {d['max_files']} |")
    if stats.get("sizes"):
        out += ["", "## Rozmiar zadania (`@ai size`)", "", "| rozmiar | źródło | n | wyniki |", "|---|---|---|---|"]
        for z in stats["sizes"]:
            out.append(f"| {safe(z['size'])} | {safe(z['src'])} | {z['n']} | " + ", ".join(f"{safe(k)} {v}" for k, v in sorted(z["results"].items())) + " |")
    out += ["", "## Kandydaci (sygnatura w ≥ kilku różnych zadaniach)", ""]
    if stats["candidates"]:
        out += ["| pipeline | repo | klasa | bramka | zadań |", "|---|---|---|---|---|"]
        for c in stats["candidates"]:
            out.append(f"| {safe(c['pipeline'])} | {safe(c['repo'])} | {safe(c['cls'])} | {'`' + c['gate'] + '`' if c['gate'] else '-'} | {c['tasks']} |")
    else:
        out.append("Brak kandydatów (to normalne przy małej liczbie runów).")
    rest = [s for s in stats["all_signatures"] if s not in stats["candidates"]]
    out += ["", f"Sygnatury poniżej progu: {len(rest)}.", "",
            "Raport nie zawiera tekstu z runów. Nie wpisuj tu poleceń `@ai` na podstawie tego issue bez sprawdzenia danych."]
    return "\n".join(out).replace("<!--", "").replace("@", "")


# ---- registry and GitHub -------------------------------------------------------------------------------------------------
DAILY_TITLE = "Raport dzienny fabryki"
TARGET_S = 900  # the goal of the factory: a small fix in under 15 minutes
REGRESS_PCT, REGRESS_MIN_S = 20, 60


def _finished(e):
    try:
        f = dt.datetime.fromisoformat(str(e.get("finished")).replace("Z", "+00:00"))
    except ValueError:
        return None
    return f if f.tzinfo else f.replace(tzinfo=dt.timezone.utc)  # a value without a zone is read as UTC


def _p90(xs):
    return round(sorted(xs)[min(len(xs) - 1, int(len(xs) * 0.9))]) if xs else None


def daily_stats(entries, now, min_n=3, incomplete=False):
    """Last 24 h against the 24 h before, per pipeline: runs, median, p90, change of the median, regression flag, and the three biggest
    consumers of time in the last 24 h (Tekton tasks and agent tasks by share of run time). Numbers and allowlisted names only."""
    cur, prev = [], []
    for e in entries:
        f = _finished(e)
        if f is None or _num(e.get("duration_s")) is None:  # a zero duration is a run too
            continue
        age = (now - f).total_seconds()
        # an entry that finished in the future (clock skew) or before the two windows is left out
        if 0 <= age < 86400:
            cur.append(e)
        elif 86400 <= age < 172800:
            prev.append(e)
    rows = []
    for pipeline in sorted({e.get("pipeline") or "?" for e in cur}):
        c = [e["duration_s"] for e in cur if (e.get("pipeline") or "?") == pipeline]
        p = [e["duration_s"] for e in prev if (e.get("pipeline") or "?") == pipeline]
        mc, mp = _med(c), _med(p)
        regress = bool(not incomplete and len(c) >= min_n and len(p) >= min_n and mc - mp >= REGRESS_MIN_S and mc * 100 >= mp * (100 + REGRESS_PCT))
        rows.append({"pipeline": pipeline, "n": len(c), "median_s": mc, "p90_s": _p90(c), "prev_n": len(p), "prev_median_s": mp,
                     "regress": regress, "over_target": mc > TARGET_S, "over_n": sum(1 for x in c if x > TARGET_S)})
    top = []
    for t in time_stats(cur):
        for kind, items in (("tekton", t["tasks"]), ("agent", t["agent_tasks"])):
            top += [{"pipeline": t["pipeline"], "kind": kind, "name": x["name"], "share": x["share"], "median_s": x["median_s"]} for x in items]
    top.sort(key=lambda x: -x["share"])
    return {"rows": rows, "top": top[:3], "runs": len(cur), "prev_runs": len(prev), "incomplete": incomplete}


def render_daily(d, today, min_n=3):
    out = [f"{DAILY_TITLE} ({today:%Y-%m-%d})", "",
           f"Ostatnie 24 h: {d['runs']} runów (poprzednie 24 h: {d['prev_runs']}). Cel: drobna poprawka poniżej {TARGET_S // 60} min. "
           f"Regres = mediana wyższa o ≥{REGRESS_PCT}% i ≥{REGRESS_MIN_S}s przy n≥{min_n} w obu oknach.", "",
           "| pipeline | n | mediana | p90 | wczoraj (n, mediana) | znacznik |", "|---|---|---|---|---|---|"]
    for r in d["rows"]:
        flag = ", ".join(x for x, on in (("REGRES", r["regress"]), (f"ponad {TARGET_S // 60} min", r["over_target"])) if on) or "-"
        prev = f"{r['prev_n']}, {r['prev_median_s']}s" if r["prev_n"] else "-"
        out.append(f"| {safe(r['pipeline'])} | {r['n']} ({r['over_n']} ponad {TARGET_S // 60} min) | {r['median_s']}s | {r['p90_s']}s | {prev} | {flag} |")
    if d["top"]:
        out += ["", "Trzy największe pochłaniacze czasu:", ""]
        out += [f"- {safe(x['pipeline'])} / {x['kind']} `{safe(x['name'])}`: {x['share']}% czasu runów, mediana {x['median_s']}s" for x in d["top"]]
    if d.get("incomplete"):
        out += ["", "Uwaga: dziennik przekroczył limit wpisów przy wczytywaniu, porównanie z poprzednią dobą jest niepełne i regres nie był oceniany."]
    out += ["", "Raport nie zawiera tekstu z runów. Źródło: dziennik runów (R2). Trend: dashboard w Grafanie oraz raport tygodniowy."]
    return "\n".join(out).replace("<!--", "").replace("@", "")


# ---- daily performance against the 7 days before, conclusions and "factory bug" issues ---------------------------------------------------
BASE_DAYS = 7
PERF_MIN_N = 5      # runs in the last 24 h and in the baseline before a metric is judged
MAX_BUG_ISSUES = 3
ENGINES = ("claude", "opencode", "agy")
BUG_TITLE = "Błąd fabryki: regres"


def _usd(e):
    t = e.get("tokens")
    return _num(t.get("usd")) if isinstance(t, dict) else None


def _denied(e):
    return sum(_num(a["tools"].get("denied")) or 0 for a in (e.get("agents") or []) if isinstance(a, dict) and isinstance(a.get("tools"), dict))


def _avg(xs):
    return sum(xs) / len(xs) if xs else None


def _metrics(es):
    """The numbers of one group of runs that are watched for a regression."""
    durs = [e["duration_s"] for e in es]
    queued = [e["queued_s"] for e in es if _num(e.get("queued_s")) is not None]
    usd = [_usd(e) for e in es if _usd(e) is not None]
    return {"n": len(es), "median_s": _med(durs), "p90_s": _p90(durs), "queue_med": _med(queued), "queue_p90": _p90(queued),
            "usd": _avg(usd), "usd_sum": sum(usd), "usd_n": len(usd), "queue_n": len(queued), "denied": _avg([_denied(e) for e in es]),
            "failed_pct": _avg([100.0 if e.get("result") in ("failed", "timeout") else 0.0 for e in es])}


# metric: (label, relative threshold in %, absolute threshold)
WATCHED = {"median_s": ("czas runu (mediana, s)", 20, 60), "queue_med": ("kolejka (mediana, s)", 50, 120),
           "usd": ("koszt na run (USD)", 30, 0.05), "denied": ("odmowy narzędzi na run", 50, 1),
           "failed_pct": ("odsetek nieudanych runów (%)", 50, 15)}


def perf_stats(entries, now, incomplete=False):
    """Last 24 h against the 7 days before: per pipeline and size, per agent phase, queue, cost, engines, refusals, learned-skill arms,
    and the regressions. Enums and numbers only."""
    cur, base = [], []
    for e in entries:
        f = _finished(e)
        if f is None or _num(e.get("duration_s")) is None:
            continue
        age = (now - f).total_seconds()
        if 0 <= age < 86400:
            cur.append(e)
        elif 86400 <= age < 86400 * (1 + BASE_DAYS):
            base.append(e)
    pipe = lambda e: pipeline_enum(e.get("pipeline"))
    size = lambda e: e.get("size") if e.get("size") in SIZES else "-"

    def group(es, key):
        out = {}
        for e in es:
            out.setdefault(key(e), []).append(e)
        return out

    bs = group(base, lambda e: (pipe(e), size(e)))
    sizes = [{"pipeline": p, "size": z, "cur": _metrics(es), "base": _metrics(bs[(p, z)]) if (p, z) in bs else None}
             for (p, z), es in sorted(group(cur, lambda e: (pipe(e), size(e))).items())]

    def phases(es):
        out = {}
        for e in es:
            per = {}
            for a in e.get("agents") or []:
                if isinstance(a, dict) and a.get("task") in AGENT_TASKS and _num(a.get("s")) is not None:
                    per[a["task"]] = per.get(a["task"], 0) + a["s"]
            for k, v in per.items():
                out.setdefault(k, []).append(v)
        return out

    bp = phases(base)
    ph = [{"phase": k, "n": len(v), "median_s": _med(v), "p90_s": _p90(v), "total_s": sum(v), "base_median_s": _med(bp.get(k, []))}
          for k, v in sorted(phases(cur).items(), key=lambda kv: -sum(kv[1]))]

    def engines(es):
        c = {}
        for e in es:
            for a in e.get("agents") or []:
                if isinstance(a, dict):
                    k = a.get("engine") if a.get("engine") in ENGINES else "inny"
                    c[k] = c.get(k, 0) + 1
        n = sum(c.values())
        return {k: round(100 * v / n) for k, v in c.items()} if n else {}

    bpipe = group(base, pipe)
    regress = []
    if not incomplete:
        for p, es in sorted(group(cur, pipe).items()):
            c, b = _metrics(es), _metrics(bpipe.get(p, []))
            if c["n"] < PERF_MIN_N or b["n"] < PERF_MIN_N:
                continue
            for m, (label, pct, absolute) in WATCHED.items():
                if c[m] is None or b[m] is None:
                    continue
                field = {"usd": "usd_n", "queue_med": "queue_n"}.get(m)
                if field and (c[field] < PERF_MIN_N or b[field] < PERF_MIN_N):
                    continue
                if c[m] - b[m] >= absolute and c[m] * 100 >= b[m] * (100 + pct):
                    regress.append({"pipeline": p, "metric": m, "label": label, "now": round(c[m], 2), "base": round(b[m], 2), "n": c["n"], "base_n": b["n"]})
    arms = {}
    for e in cur:
        sk = e.get("skills")
        if isinstance(sk, dict) and sk.get("arm") in ("on", "off", "shadow") and sk.get("learned"):
            arms.setdefault(sk["arm"], []).append(e["duration_s"])
    return {"cur": _metrics(cur), "base": _metrics(base), "sizes": sizes, "phases": ph, "engines": engines(cur), "base_engines": engines(base),
            "regress": regress, "arms": {k: (len(v), _med(v)) for k, v in sorted(arms.items())}, "incomplete": incomplete}


def _s(v, unit="s"):
    return "-" if v is None else f"{v}{unit}"


def _money(v):
    return "-" if v is None else f"${v:.2f}"


def conclusions(p):
    """3 to 5 sentences made by rules from the numbers (no model)."""
    c, b = p["cur"], p["base"]
    out = []
    if p["regress"]:
        r = p["regress"][0]
        out.append(f"Regresów: {len(p['regress'])}. Pierwszy: {r['pipeline']}, {r['label']}: {r['base']} → {r['now']}.")
    else:
        out.append("Brak regresu względem 7 dni" + (" (nieoceniany: niepełne dane)." if p["incomplete"] else "."))
    if p["phases"]:
        t = p["phases"][0]
        total = sum(x["total_s"] for x in p["phases"]) or 1
        out.append(f"Najwięcej czasu agentów zabiera faza {t['phase']}: {round(100 * t['total_s'] / total)}%, mediana {t['median_s']}s (7 dni: {_s(t['base_median_s'])}).")
    if c["queue_med"] is not None:
        out.append(f"Kolejka: mediana {c['queue_med']}s, p90 {c['queue_p90']}s (7 dni: {_s(b['queue_med'])} / {_s(b['queue_p90'])}).")
    out.append(f"Koszt: {_money(c['usd_sum'])} za dobę przy {c['n']} runach, średnio {_money(c['usd'])} na run (7 dni: {_money(b['usd'])}).")
    if c["denied"] is not None:
        out.append(f"Odmowy narzędzi: {c['denied']:.1f} na run (7 dni: {'-' if b['denied'] is None else format(b['denied'], '.1f')}).")
    return out[:5]


def render_perf(p):
    out = ["## Wnioski", ""] + [f"- {x}" for x in conclusions(p)]
    out += ["", "## Czas według pipeline i rozmiaru (24 h vs 7 dni)", "", "| pipeline | rozmiar | n | mediana | p90 | 7 dni: n, mediana, p90 | koszt na run |",
            "|---|---|---|---|---|---|---|"]
    for r in p["sizes"]:
        c, b = r["cur"], r["base"]
        prev = f"{b['n']}, {b['median_s']}s, {b['p90_s']}s" if b else "-"
        out.append(f"| {safe(r['pipeline'])} | {r['size']} | {c['n']} | {c['median_s']}s | {c['p90_s']}s | {prev} | {_money(c['usd'])} |")
    if p["phases"]:
        out += ["", "## Fazy agentów", "", "| faza | n | mediana | p90 | 7 dni mediana |", "|---|---|---|---|---|"]
        out += [f"| {x['phase']} | {x['n']} | {x['median_s']}s | {x['p90_s']}s | {_s(x['base_median_s'])} |" for x in p["phases"]]
    fmt = lambda d: ", ".join(f"{k} {v}%" for k, v in sorted(d.items(), key=lambda kv: -kv[1])) or "-"
    out += ["", f"Udział silników (zadania agentów): {fmt(p['engines'])}. 7 dni: {fmt(p['base_engines'])}."]
    if p["arms"]:
        out.append("Lekcje (ramię: n, mediana runu): " + ", ".join(f"{k}: {n}, {m}s" for k, (n, m) in p["arms"].items()) + ".")
    return "\n".join(out).replace("<!--", "").replace("@", "")


def bug_issues(p):
    """(title, body) of the factory-bug issues, one per regression; the title names the pipeline and metric, so an open one is not repeated."""
    out = []
    for r in p["regress"][:MAX_BUG_ISSUES]:
        title = f"{BUG_TITLE} {r['label']} w {r['pipeline']}"
        body = (f"Ostatnie 24 h (n={r['n']}): {r['now']}. Poprzednie {BASE_DAYS} dni (n={r['base_n']}): {r['base']}.\n\n"
                "Założone automatycznie przez raport dzienny. Do zrobienia: znaleźć przyczynę w logu runów, naprawić, sprawdzić w kolejnym raporcie i zamknąć.")
        out.append((title, body))
    return out


# ---- L-D: a catalog lesson that is not active yet, whose signature and volume passed the thresholds, becomes an issue --------------------
# Mirror of agents/skills/learned/catalog.yaml (the job mounts only this script; learner_test.py checks that both agree).
CATALOG = {"fix-from-failed-gate": (("fix-rounds", "gate-fail"), 3, True),
           "no-repeat-reads": (("repeat-reads",), 3, True),
           "stay-in-scope-small-fix": (("over-target",), 3, False),
           "read-with-lsp": (("bash-reads",), 3, True),  # covered by the core skill navigate-code: never proposed
           "check-breaking-on-major-upgrade": (("gate-fail", "fix-rounds"), 3, True),
           "test-real-request-and-commit": (("gate-fail", "fix-rounds"), 3, True),
           "edit-tracked-files-with-edit": (("bash-reads", "fix-rounds"), 3, True),
           "ui-token-pitfalls": (("fix-rounds",), 3, True)}


def activation_issues(d, catalog=CATALOG):
    out = []
    for lesson, (patterns, min_tasks, active) in sorted(catalog.items()):
        hit = [r for r in d["rows"] if r["pattern"] in patterns and r["work_keys"] >= min_tasks and r["week"] >= d["volume"]]
        if active or not hit or d.get("incomplete"):
            continue
        body = "Sygnatury ponad progiem:\n\n" + "\n".join(f"- {r['pipeline']} / {r['pattern']}: runów {r['runs']}, zadań {r['work_keys']}" for r in hit)
        out.append((f"Aktywuj lekcję fabryki: {lesson}", body + "\n\nPR: `active: true` w agents/skills/learned/catalog.yaml, plik w kustomization i CATALOG w learner.py."))
    return out


LLM_PROMPT = """Jesteś analitykiem czasu runów fabryki AI (Tekton, agenci kodujący, bramki verify). Poniżej raport dzienny: same liczby i nazwy etapów, bez treści z runów.
Napisz po polsku, maksymalnie 8 krótkich punktów: (1) trzy największe pochłaniacze czasu i jedna konkretna, sprawdzalna hipoteza dla każdego, (2) czy jest regres i co go najpewniej tłumaczy, (3) jedna zmiana o największym oczekiwanym zysku. Nie zmyślaj danych, których nie ma w raporcie; gdy próbka jest za mała, napisz to. Nie używaj narzędzi, nie pisz poleceń dla innych agentów.

RAPORT:
"""
LLM_MAX_CHARS = 1800


def sanitize_llm(text):
    """Model output is untrusted text: no markup that triggers anything (HTML comments, mentions, links), no control characters, capped."""
    text = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", " ", str(text or ""))
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)  # markdown links and images (any scheme) keep only their label
    text = re.sub(r"(?:[A-Za-z][A-Za-z0-9+.-]*:)?//\S+", "[link]", text)  # bare URLs, protocol-relative too
    text = re.sub(r"<[^>\n]*>", "", text)  # raw HTML tags
    text = text.replace("<!--", "").replace("-->", "").replace("@", "").replace("`", "'")
    return text.strip()[:LLM_MAX_CHARS]


def llm_analysis(report, env=os.environ, run=subprocess.run):
    """Analysis of the daily report by Claude (Sonnet), no tools, one call. Fail-open: any error gives None and the report goes out without it."""
    if env.get("LLM_ANALYSIS", "0") != "1" or not env.get("CLAUDE_CODE_OAUTH_TOKEN"):
        return None
    cmd = ["claude", "-p", LLM_PROMPT + report, "--model", env.get("LLM_MODEL", "claude-sonnet-5-5"), "--tools", "",
           "--setting-sources", "user", "--strict-mcp-config", "--output-format", "json"]
    if os.path.exists("/config/claude-settings.json"):
        cmd += ["--settings", "/config/claude-settings.json"]
    try:
        # minimal environment: the pod's App key and R2 keys must not reach the model process
        sub_env = {k: env[k] for k in ("PATH", "HOME", "CLAUDE_CODE_OAUTH_TOKEN", "LANG", "SSL_CERT_FILE") if k in env}
        r = run(cmd, capture_output=True, text=True, timeout=int(env.get("LLM_TIMEOUT", 240)), check=False, env=sub_env)
        d = json.loads(r.stdout)
        if d.get("type") != "result" or d.get("is_error") or not d.get("result"):
            print(f"llm analysis: no result ({d.get('subtype')})", file=sys.stderr)
            return None
        return sanitize_llm(d["result"]) or None
    except Exception as ex:  # fail-open: the report does not depend on the model
        print(f"llm analysis failed: {type(ex).__name__}", file=sys.stderr)
        return None


# ---- candidates for lessons (MODE=candidates, step L-A of learning-skills-design-v2): counts only, no model, no text from runs ----------
# Closed sets: every value that reaches the evidence pack or the report is one of these or a number. A gate the verify script of the
# repositories emits but this list does not know is "other"; the list can be extended with KNOWN_GATES (comma separated).
KNOWN_GATES = frozenset(["base-sync", "go", "bridge", "guards", "alembic", "backend", "infra", "unit-core"])
CAND_PATTERNS = ("gate-fail", "fix-rounds", "over-target", "bash-reads", "repeat-reads")
AGENT_TASKS = ("-", "plan", "implement", "fix", "review", "triage", "requirements", "ci-fix")
GATE_FAIL_CLASSES = ("verify", "ci", "review-blocker")
VOLUME_THRESHOLD = 15   # runs per week in the pipeline of a signature, below it only this report is useful (design v2, B1)
MIN_WORK_KEYS = 3       # distinct tasks (issue or PR mapped to its issue), also for the gate patterns
FIX_ROUNDS_MIN, BASH_READS_MIN, REPEAT_READS_MIN = 2, 5, 3


def pipeline_enum(v):
    return v if isinstance(v, str) and GATE.match(v) else "other"


def gate_enum(v, known=KNOWN_GATES):
    return v if isinstance(v, str) and v in known else "other"


def run_patterns(e, known=KNOWN_GATES):
    """Patterns seen in ONE run, from the fields of the run log: [(pattern, agent_task, detail)], all from closed sets."""
    out = []
    f = e.get("fail")
    if isinstance(f, dict) and f.get("cls") in GATE_FAIL_CLASSES:
        out.append(("gate-fail", "-", f"{f['cls']}/{gate_enum(f.get('gate'), known)}"))
    agents = [a for a in (e.get("agents") or []) if isinstance(a, dict)]
    if sum(1 for a in agents if a.get("task") == "fix") >= FIX_ROUNDS_MIN:
        out.append(("fix-rounds", "fix", "-"))
    if e.get("size") == "s" and e.get("size_src") in SIZE_SRC and (_num(e.get("duration_s")) or 0) > TARGET_S:
        out.append(("over-target", "-", "s"))
    bash_reads = repeats = 0
    for a in agents:
        tl = a.get("tools")
        if isinstance(tl, dict):
            bash_reads += _num(tl.get("bash_reads")) or 0
            repeats += _repeat_reads(tl)
    if bash_reads >= BASH_READS_MIN:
        out.append(("bash-reads", "-", "-"))
    if repeats >= REPEAT_READS_MIN:
        out.append(("repeat-reads", "-", "-"))
    return out


def evidence_pack(sig, runs, work_keys, days):
    """The only thing a later step may show a model or write into a PR: enums and numbers. Built from typed values, never from strings of a run."""
    pipeline, agent_task, pattern, detail = sig
    return {"pattern": pattern if pattern in CAND_PATTERNS else "other", "pipeline": pipeline_enum(pipeline),
            "agent_task": agent_task if agent_task in AGENT_TASKS else "-", "detail": detail if re.match(r"^[a-z0-9-]{1,20}(/[a-z0-9.-]{1,40})?$", str(detail)) else "other",
            "runs": int(runs), "work_keys": int(work_keys), "days": int(days)}


def candidates_stats(entries, now, min_work=MIN_WORK_KEYS, volume=VOLUME_THRESHOLD, known=KNOWN_GATES, incomplete=False):
    """Signatures (pipeline, agent_task, pattern, detail) with runs, distinct tasks and days, ALL of them (those below the threshold too),
    and the number of runs per week in every pipeline against the volume threshold."""
    # Runs started by the factory's own bot (initiator "bot", e.g. a requirements task issue) steer neither signatures nor volume: only runs
    # of a person with write access count (a run whose entry has no initiator, written before L-B1, counts as unknown and stays in).
    bot_runs = sum(1 for e in entries if e.get("initiator") == "bot")
    unknown = sum(1 for e in entries if e.get("initiator") not in ("bot", "maintainer"))
    entries = [e for e in entries if e.get("initiator") != "bot"]
    key = task_keys(entries)
    sigs, week = {}, {}
    for e in entries:
        pipeline = pipeline_enum(e.get("pipeline"))
        f = _finished(e)
        if f is not None and 0 <= (now - f).total_seconds() < 7 * 86400:
            week[pipeline] = week.get(pipeline, 0) + 1
        day = f.date().isoformat() if f else "?"
        for pattern, agent_task, detail in run_patterns(e, known):
            r = sigs.setdefault((pipeline, agent_task, pattern, detail), {"runs": 0, "keys": set(), "days": set()})
            r["runs"] += 1; r["keys"].add(key(e)); r["days"].add(day)
    rows = [dict(evidence_pack(s, r["runs"], len(r["keys"]), len(r["days"])), above=len(r["keys"]) >= min_work, week=week.get(s[0], 0))
            for s, r in sigs.items()]
    rows.sort(key=lambda x: (-x["work_keys"], -x["runs"], x["pipeline"], x["pattern"], x["detail"]))
    return {"rows": rows, "week": sorted(week.items()), "runs": len(entries), "min_work": min_work, "volume": volume, "incomplete": incomplete,
            "bot_runs": bot_runs, "unknown_initiator": unknown}


def render_candidates(d, today):
    out = [f"Kandydaci lekcji fabryki ({today:%Y-%m-%d})", "",
           f"Wpisów dziennika w oknie: {d['runs']}. Sygnatura = (pipeline, krok agenta, wzorzec, szczegół); próg kandydata: ≥{d['min_work']} różnych zadań. "
           f"Etapy po L-A (PR ze skillem, pomiar) mają sens od {d['volume']} runów tygodniowo w pipeline; poniżej tej liczby raport służy do ręcznych decyzji. "
           f"Runy zainicjowane przez bota fabryki (pole `initiator`) są pominięte: {d['bot_runs']}; wpisów bez pola (sprzed L-B1): {d['unknown_initiator']}.", "",
           "## Wolumen (ostatnie 7 dni)", "", f"| pipeline | runów | próg {d['volume']} |", "|---|---|---|"]
    out += [f"| {safe(p)} | {n} | {'tak' if n >= d['volume'] else 'nie'} |" for p, n in d["week"]] or ["| - | 0 | nie |"]
    for title, rows in (("Kandydaci (≥ progu zadań)", [r for r in d["rows"] if r["above"]]), ("Poniżej progu", [r for r in d["rows"] if not r["above"]])):
        out += ["", f"## {title}", ""]
        if not rows:
            out.append("Brak.")
            continue
        out += ["| pipeline | krok | wzorzec | szczegół | runów | zadań | dni | runów/tydz. w pipeline |", "|---|---|---|---|---|---|---|---|"]
        out += [f"| {safe(r['pipeline'])} | {r['agent_task']} | {r['pattern']} | {r['detail']} | {r['runs']} | {r['work_keys']} | {r['days']} | {r['week']} |" for r in rows]
    if d.get("incomplete"):
        out += ["", "Uwaga: dziennik przekroczył limit wpisów przy wczytywaniu, liczby są niepełne."]
    out += ["", "Raport nie zawiera tekstu z runów (tylko enumy i liczby). Nie wpisuj tu poleceń `@ai` na podstawie tego issue bez sprawdzenia danych."]
    return "\n".join(out).replace("<!--", "").replace("@", "")


def render_budget(ann):
    """Section of the daily report: month spend of claude-api (Lease claude-api-spend of budget.py). '' when there is none."""
    try:
        spent, limit, pct = float(ann["ai-factory/spent-usd"]), float(ann["ai-factory/limit-usd"]), float(ann["ai-factory/pct"])
    except (KeyError, TypeError, ValueError):
        return ""
    st = ann.get("ai-factory/state", "ok")
    period = ann.get("ai-factory/period") or ""
    cycle = (ann.get("ai-factory/month") or "").startswith("cycle-")
    until = "końca cyklu" if cycle else "końca okna" if period else "1. dnia następnego miesiąca"
    flag = {"warn": " — OSTRZEŻENIE: ponad próg", "blocked": f" — LIMIT WYCZERPANY: claude-api zablokowany do {until}"}.get(st, "")
    label = f"Cykl rozliczeniowy od {safe(period)}" if cycle else f"Okno od {safe(period)} (miesiąc {safe(ann.get('ai-factory/month'))})" if period else f"Miesiąc {safe(ann.get('ai-factory/month'))}"
    return (f"## Wydatki claude-api\n\n{label}: {spent:.2f} USD z {limit:.0f} USD ({pct:g}%){flag}. "
            f"Stan z {safe(ann.get('ai-factory/updated'))}.")


def k8s(method, path, body=None, ct="application/json"):
    sa = "/var/run/secrets/kubernetes.io/serviceaccount"
    req = urllib.request.Request("https://kubernetes.default.svc" + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + open(f"{sa}/token").read(), "Content-Type": ct})
    import ssl
    with urllib.request.urlopen(req, timeout=30, context=ssl.create_default_context(cafile=f"{sa}/ca.crt")) as r:
        return json.loads(r.read() or b"{}")


def gh(method, path, token, body=None):
    req = urllib.request.Request("https://api.github.com" + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read() or b"{}")


def now_utc(now=None):
    return now or dt.datetime.now(dt.timezone.utc)


def open_reports(repo, token, state="open", max_pages=20):
    """Issues with the report label in the given state (open, closed), newest first, all pages: [(number, title)]."""
    out = []
    for page in range(1, max_pages + 1):
        got = gh("GET", f"/repos/{repo}/issues?labels={REPORT_LABEL}&state={state}&per_page=100&sort=created&direction=desc&page={page}", token)
        if not isinstance(got, list):
            break
        out += [(i.get("number"), str(i.get("title"))) for i in got if isinstance(i, dict) and "pull_request" not in i]
        if len(got) < 100:
            break
    return out


def main(env=os.environ, now=None):
    today = (now or dt.datetime.now(dt.timezone.utc)).date()
    days, min_tasks, min_n = int(env.get("WINDOW_DAYS", 28)), int(env.get("MIN_TASKS", 3)), int(env.get("MIN_N", 10))
    log = RunLog(env["RUN_LOG_URL"], env["RUN_LOG_ACCESS_KEY_ID"], env["RUN_LOG_SECRET_ACCESS_KEY"], env.get("RUN_LOG_REGION", "auto"))
    ns = env.get("NAMESPACE", "ai-factory")
    registry, dry = [], env.get("DRY_RUN", "true") == "true"
    try:
        cm = k8s("GET", f"/api/v1/namespaces/{ns}/configmaps/run-learner-registry")
        registry = json.loads((cm.get("data") or {}).get("items", "[]"))
    except Exception as ex:  # fail-open for reading: without the registry the report may count its own issues once
        print(f"registry unreadable: {ex}", file=sys.stderr)
    mode = env.get("MODE", "weekly")
    extra = []  # further issues of this run: factory bugs (daily), lessons to activate (candidates)
    daily = mode == "daily"
    capped = []
    entries = load_entries(log, BASE_DAYS + 2 if daily else days, today, max_objects=20000 if daily else 5000, capped=capped)
    if capped:  # not silent: the regression check is skipped (incomplete) when the object cap was hit
        print("run log capped: the report is incomplete, regressions are not evaluated", file=sys.stderr)
    if mode == "candidates":  # L-A: counts of signatures, no model; the window is WINDOW_DAYS (28)
        known = frozenset(x for x in env.get("KNOWN_GATES", "").split(",") if GATE.match(x)) or KNOWN_GATES
        cs = candidates_stats([x for x in entries if not excluded(x, registry)], now_utc(now), min_tasks, known=known, incomplete=bool(capped))
        report = render_candidates(cs, today)
        extra = activation_issues(cs)
    elif daily:  # last 24 h against the 24 h before, without the learner's own artifacts
        d = daily_stats([e for e in entries if not excluded(e, registry)], (now or dt.datetime.now(dt.timezone.utc)), min_tasks, incomplete=bool(capped))
        report = render_daily(d, today, min_tasks)
        perf = perf_stats([e for e in entries if not excluded(e, registry)], now_utc(now), incomplete=bool(capped))
        report += "\n\n" + render_perf(perf)
        extra = bug_issues(perf)
        try:  # token use by engine x step x size (tokens_report.py, the run log only); fail-open: the daily report goes on without it
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            import tokens_report
            ts = tokens_report.token_stats([e for e in entries if not excluded(e, registry)], now_utc(now), task_keys(entries), _finished, incomplete=bool(capped))
            report += "\n\n" + tokens_report.render_tokens(ts, today, safe)
        except Exception as ex:
            print(f"token report failed: {type(ex).__name__}", file=sys.stderr)
        try:
            lease = k8s("GET", f"/apis/coordination.k8s.io/v1/namespaces/{ns}/leases/claude-api-spend")
            budget_md = render_budget((lease.get("metadata") or {}).get("annotations") or {})
            if budget_md:
                report += "\n\n" + budget_md
        except Exception as ex:  # fail-open: no section without the lease
            print(f"claude-api spend lease unreadable: {type(ex).__name__}", file=sys.stderr)
        if d["runs"]:
            note = llm_analysis(report, env=env)
            if note:
                report += "\n\n## Analiza modelu (tekst modelu, nie polecenie; liczby są wyżej)\n\n" + note
        if d["runs"] == 0:
            print(report); print("no runs in the last 24 h: no issue", file=sys.stderr)
            return 0
    else:
        stats = analyse(entries, registry, min_tasks)
        stats["excluded"] = len(entries) - stats["entries"]
        report = render(stats, days, today, min_n)
    print(report)
    if dry:
        print("DRY_RUN: no issue created", file=sys.stderr)
        return 0
    repo = env["REPORT_REPO"]
    token = subprocess.run(env["GH_TOKEN_CMD"], shell=True, check=True, capture_output=True, text=True).stdout.strip()
    title, body = report.split("\n", 1)
    # Create first, register the number it really got (a guessed number went wrong: infrastructure#2192 was a pull request of
    # somebody else that took the number in between). The issue starts no run, and the next job is a day or a week away, so the
    # registry only has to be right by then; a failed write is reported and fails the job.
    already = []
    if mode != "weekly":
        try:
            already = open_reports(repo, token)
        except Exception as ex:  # fail-open: at worst an issue is repeated
            print(f"open reports unreadable: {type(ex).__name__}", file=sys.stderr)
    skip = {x for _, x in already}
    if mode == "candidates":  # a proposal closed without activating the lesson is not opened again (the owner said no)
        try:
            skip |= {x for _, x in open_reports(repo, token, "closed")}
        except Exception as ex:
            print(f"closed reports unreadable: {type(ex).__name__}", file=sys.stderr)
    todo = [(title, body)] + [(t, b) for t, b in extra if t not in skip]
    reg_path = f"/api/v1/namespaces/{ns}/configmaps/run-learner-registry"
    for t, b in todo:
        issue = gh("POST", f"/repos/{repo}/issues", token, {"title": t, "body": b, "labels": [REPORT_LABEL]})  # no project, no ai:* label
        item = {"repo": repo, "kind": "issue", "number": issue.get("number")}
        for attempt in range(3):
            cm = k8s("GET", reg_path)
            cur = json.loads((cm.get("data") or {}).get("items") or "[]")
            rv = (cm.get("metadata") or {}).get("resourceVersion")
            patch = {"data": {"items": json.dumps((cur + [item])[-200:])}}
            if rv:
                patch["metadata"] = {"resourceVersion": rv}
            try:
                k8s("PATCH", reg_path, patch, "application/merge-patch+json")
                break
            except urllib.error.HTTPError as ex:
                if ex.code == 409 and attempt < 2:
                    continue
                raise
        print(f"issue {repo}#{issue.get('number')}", file=sys.stderr)
    if daily:  # only the newest daily report stays open
        for number, t in already:
            if t.startswith(DAILY_TITLE):
                gh("PATCH", f"/repos/{repo}/issues/{number}", token, {"state": "closed"})
    return 0


if __name__ == "__main__":
    sys.exit(main())
