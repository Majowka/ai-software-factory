#!/usr/bin/env python3
"""Token use report (a section of the daily run-learner report): where the tokens of the factory go, from the run log only.

Per agent line (`agents[]` of a run-log entry: task, ran, tok.t, tools): engine x step x size over the last 24 h, a daily trend,
steps repeated on the same task, the biggest runs, and what fills the context where the log keeps per-tool data. No model, no text
from runs: names go through `safe` (allowlist) and only numbers are summed. `tok.t` = all tokens of the line including cache reads
(the quantity of the engines' limits that the one-off analysis go-analytics.md used). Per-agent `tools` are dropped from the log when
a run's summary is too big (task-record-run.yaml), so the context section covers a part of the steps and says how many.
"""
import datetime as dt
import re
import statistics

TOP_ROWS = 14
DAYS = 8
TASK = re.compile(r"^[a-z0-9][a-z0-9-]{0,29}$")
SIZES = ("s", "m", "l")


def engine_of(a):
    """Engine class of an agent line: the LAST entry of `ran` is the engine that finished the step (earlier ones are fallbacks)."""
    ran = [x for x in (a.get("ran") or []) if isinstance(x, str)]
    last = ran[-1] if ran else str(a.get("engine") or "")
    if last.startswith("opencode-free") or "free" in last:
        return "free"
    if last.startswith("opencode"):
        return "go"
    if "api" in last and last.startswith("claude"):
        return "claude-api"
    if last.startswith("claude"):
        return "claude"
    if last.startswith("agy") or last.startswith("gemini"):
        return "agy"
    return "other"


def _t(a):
    tok = a.get("tok")
    t = tok.get("t") if isinstance(tok, dict) else None
    return t if isinstance(t, (int, float)) and not isinstance(t, bool) and t > 0 else None


def _lines(entries, now, key, parse):
    """All agent lines with tokens: day, finished, task key, engine, step, size, run id, t."""
    out = []
    for e in entries:
        f = parse(e)
        if f is None:
            continue
        task = key(e)
        for a in e.get("agents") or []:
            t = _t(a) if isinstance(a, dict) else None
            if t is None:
                continue
            step = a.get("task") if isinstance(a.get("task"), str) and TASK.match(a["task"]) else "?"
            size = e.get("size") if e.get("size") in SIZES else "-"
            out.append({"fin": f, "age": (now - f).total_seconds(), "task": task, "engine": engine_of(a), "step": step, "size": size,
                        "pipeline": e.get("pipeline") or "?", "run": e.get("uid") or e.get("run") or id(e), "t": t, "a": a})
    return out


def token_stats(entries, now, key, parse, incomplete=False):
    lines = _lines(entries, now, key, parse)
    cur = [x for x in lines if 0 <= x["age"] < 86400]
    total = sum(x["t"] for x in cur)

    groups = {}
    for x in cur:
        groups.setdefault((x["engine"], x["step"], x["size"]), []).append(x["t"])
    rows = [{"engine": k[0], "step": k[1], "size": k[2], "n": len(v), "sum": sum(v), "median": statistics.median(v),
             "share": round(100 * sum(v) / total, 1) if total else 0} for k, v in groups.items()]
    rows.sort(key=lambda r: -r["sum"])

    # steps repeated on the same task: the 2nd and later line of the same (task, step) in the whole window, oldest first
    seen, repeat = {}, set()
    for x in sorted(lines, key=lambda x: x["fin"]):
        k = (x["task"], x["step"])
        seen[k] = seen.get(k, 0) + 1
        if seen[k] > 1:
            repeat.add(id(x))
    rep_tokens = {}
    for x in cur:
        if id(x) in repeat:
            r = rep_tokens.setdefault(x["task"], [0, 0])
            r[0] += x["t"]
            r[1] += 1
    top_rep = sorted(rep_tokens.items(), key=lambda kv: -kv[1][0])[:3]

    days = {}
    for x in lines:
        d = x["fin"].date()
        if (now.date() - d).days < DAYS:
            r = days.setdefault(d, {"engines": {}, "total": 0, "repeat": 0, "runs": set()})
            r["engines"][x["engine"]] = r["engines"].get(x["engine"], 0) + x["t"]
            r["total"] += x["t"]
            r["runs"].add(x["run"])
            if id(x) in repeat:
                r["repeat"] += x["t"]

    runs = {}
    for x in cur:
        r = runs.setdefault(x["run"], {"task": x["task"], "pipeline": x["pipeline"], "size": x["size"], "t": 0, "steps": 0})
        r["t"] += x["t"]
        r["steps"] += 1
    top_runs = sorted(runs.values(), key=lambda r: -r["t"])[:5]

    out_chars, reads, with_tools = {}, {}, 0
    for x in cur:
        tl = x["a"].get("tools")
        if not isinstance(tl, dict):
            continue
        with_tools += 1
        for name, n in (tl.get("out_chars") or {}).items() if isinstance(tl.get("out_chars"), dict) else []:
            if isinstance(n, (int, float)) and not isinstance(n, bool) and n >= 0 and isinstance(name, str):
                out_chars[name] = out_chars.get(name, 0) + n
        for rd in tl.get("reads") or [] if isinstance(tl.get("reads"), list) else []:
            if isinstance(rd, dict) and isinstance(rd.get("f"), str) and isinstance(rd.get("n"), int) and rd["n"] > 1:
                reads[rd["f"]] = reads.get(rd["f"], 0) + rd["n"] - 1
    return {"total": total, "steps": len(cur), "rows": rows, "top_repeat": top_rep, "repeat_total": sum(v[0] for v in rep_tokens.values()),
            "days": days, "top_runs": top_runs, "out_chars": out_chars, "reads": reads, "with_tools": with_tools, "incomplete": incomplete}


def _m(v):
    return f"{v / 1e6:.1f}"


def render_tokens(s, today, safe):
    if not s["steps"]:
        return "## Zużycie tokenów\n\nBrak linii agentów z tokenami w ostatnich 24 h."
    out = ["## Zużycie tokenów (silnik × krok × rozmiar, ostatnie 24 h)", "",
           f"Razem {_m(s['total'])} mln t w {s['steps']} krokach agentów (t = wszystkie tokeny kroku z cache read; to ta sama miara co w analizie go-analytics). "
           "Silnik = ostatni wpis `ran` kroku. Przydział zadań do silników nie jest losowy, więc to opis, nie test A/B.", "",
           "| silnik | krok | rozmiar | n | mln t | udział | mediana tys. t |", "|---|---|---|---|---|---|---|"]
    for r in s["rows"][:TOP_ROWS]:
        out.append(f"| {safe(r['engine'])} | {safe(r['step'])} | {r['size']} | {r['n']} | {_m(r['sum'])} | {r['share']}% | {round(r['median'] / 1000)} |")
    if len(s["rows"]) > TOP_ROWS:
        rest = sum(r["sum"] for r in s["rows"][TOP_ROWS:])
        out.append(f"| (pozostałe {len(s['rows']) - TOP_ROWS} grup) | | | | {_m(rest)} | {round(100 * rest / s['total'], 1)}% | |")
    out += ["", f"Powtórzone kroki na tym samym zadaniu (2. i dalszy krok tego typu na tym samym issue/PR): {_m(s['repeat_total'])} mln t, "
            f"{round(100 * s['repeat_total'] / s['total'])}% doby."]
    for task, (t, n) in s["top_repeat"]:
        out.append(f"- {safe(task)}: {n} powtórzeń, {_m(t)} mln t")
    out += ["", "Trend dzienny (mln t wg silnika, kroki powtórzone, liczba runów):", "",
            "| dzień (UTC) | razem | go | free | claude | claude-api | agy | powtórzone | runów |", "|---|---|---|---|---|---|---|---|---|"]
    for d in sorted(s["days"], reverse=True):
        r = s["days"][d]
        e = r["engines"]
        out.append(f"| {d:%Y-%m-%d} | {_m(r['total'])} | {_m(e.get('go', 0))} | {_m(e.get('free', 0))} | {_m(e.get('claude', 0))} | "
                   f"{_m(e.get('claude-api', 0))} | {_m(e.get('agy', 0))} | {_m(r['repeat'])} ({round(100 * r['repeat'] / r['total']) if r['total'] else 0}%) | {len(r['runs'])} |")
    out += ["", "Najdroższe runy doby:", ""]
    out += [f"- {safe(r['task'])} ({safe(r['pipeline'])}, rozmiar {r['size']}): {_m(r['t'])} mln t w {r['steps']} krokach" for r in s["top_runs"]]
    out += ["", f"Co wypełnia kontekst (tylko kroki z danymi narzędzi w dzienniku: {s['with_tools']} z {s['steps']}; reszta ma je obcięte przy zbyt dużym podsumowaniu runu):", ""]
    oc = sorted(s["out_chars"].items(), key=lambda kv: -kv[1])[:5]
    tot = sum(s["out_chars"].values())
    if oc and tot:
        out.append("Wyniki narzędzi w kontekście (znaki, OpenCode): " + ", ".join(f"{safe(n)} {round(100 * v / tot)}%" for n, v in oc))
    else:
        out.append("Brak danych o wynikach narzędzi.")
    rd = sorted(s["reads"].items(), key=lambda kv: -kv[1])[:5]
    if rd:
        out.append("Najczęściej powtarzane odczyty plików (końcówka ścieżki, liczba powtórzeń): " + ", ".join(f"`{safe(f.lstrip('/'))}` {n}" for f, n in rd))
    if s.get("incomplete"):
        out += ["", "Uwaga: dziennik przekroczył limit wpisów przy wczytywaniu, starsze dni w trendzie są niepełne."]
    out += ["", "Źródło: dziennik runów (R2), bez modelu. Szczegóły transkryptów (co czytał agent, rozbicie narzędzi): analiza jednorazowa go-analytics.md."]
    return "\n".join(out)
