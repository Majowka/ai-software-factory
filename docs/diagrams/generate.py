#!/usr/bin/env python3
"""Generates the factory diagrams in docs/diagrams/*.svg (same visual style for all).

Run: python3 docs/diagrams/generate.py
Facts come from agents/agent-config/routing.env, review.env and tekton/pipeline-*.yaml; when
routing, engines or pipeline steps change, edit the SCENARIOS below and regenerate.
Each numbered step is animated in order (a dot runs along its arrow); cards carry <title> tooltips
and link to the source file (works when the SVG is opened directly, not inside <img>).
"""
import html
import os

OUT = os.path.dirname(os.path.abspath(__file__))
GH = "https://github.com/Majowka/ai-software-factory/blob/master/"
FONT = "Helvetica, Arial, sans-serif"
NAVY, GREY, RED = "#1F2A44", "#5B6678", "#EE0000"

ICONS = {
    "person": lambda c: f'<circle cx="24" cy="15" r="9" fill="{c}"/><path d="M6 44 Q6 27 24 27 Q42 27 42 44 Z" fill="{c}"/>',
    "app": lambda c: f'<circle cx="14" cy="24" r="9" fill="none" stroke="{c}" stroke-width="5"/><path d="M23 24 H44 M36 24 V32 M43 24 V30" fill="none" stroke="{c}" stroke-width="5" stroke-linecap="round"/>',
    "repo": lambda c: f'<circle cx="13" cy="9" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><circle cx="13" cy="39" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><circle cx="35" cy="17" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><path d="M13 15 V33 M35 23 Q35 29 13 31" fill="none" stroke="{c}" stroke-width="3.5" stroke-linecap="round"/>',
    "globe": lambda c: f'<circle cx="24" cy="24" r="18" fill="none" stroke="{c}" stroke-width="3.5"/><ellipse cx="24" cy="24" rx="8" ry="18" fill="none" stroke="{c}" stroke-width="3"/><path d="M6 24 H42 M9 14 H39 M9 34 H39" fill="none" stroke="{c}" stroke-width="3"/>',
    "funnel": lambda c: f'<path d="M5 8 H43 L28 26 V41 L20 36 V26 Z" fill="{c}" stroke="{c}" stroke-width="2" stroke-linejoin="round"/>',
    "queue": lambda c: f'<rect x="6" y="8" width="36" height="8" rx="3" fill="{c}"/><rect x="6" y="20" width="36" height="8" rx="3" fill="{c}" fill-opacity="0.7"/><rect x="6" y="32" width="36" height="8" rx="3" fill="{c}" fill-opacity="0.4"/>',
    "gear": lambda c: f'<circle cx="24" cy="24" r="8" fill="none" stroke="{c}" stroke-width="4"/><path d="M24 4 V12 M24 36 V44 M4 24 H12 M36 24 H44 M10 10 L16 16 M32 32 L38 38 M38 10 L32 16 M16 32 L10 38" stroke="{c}" stroke-width="4" stroke-linecap="round"/>',
    "chip": lambda c: f'<path d="M16 3 V11 M16 37 V45 M24 3 V11 M24 37 V45 M32 3 V11 M32 37 V45 M3 16 H11 M37 16 H45 M3 24 H11 M37 24 H45 M3 32 H11 M37 32 H45" stroke="{c}" stroke-width="3.5" stroke-linecap="round"/><rect x="10" y="10" width="28" height="28" rx="5" fill="{c}"/><rect x="17" y="17" width="14" height="14" rx="2" fill="#FFFFFF" fill-opacity="0.85"/>',
    "shield": lambda c: f'<path d="M24 3 L42 10 V24 Q42 38 24 45 Q6 38 6 24 V10 Z" fill="{c}"/><path d="M15 24 L22 31 L34 17" fill="none" stroke="#FFFFFF" stroke-width="4.5" stroke-linecap="round" stroke-linejoin="round"/>',
    "merge": lambda c: f'<circle cx="13" cy="9" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><circle cx="13" cy="39" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><circle cx="35" cy="27" r="5.5" fill="none" stroke="{c}" stroke-width="3.5"/><path d="M13 15 V33 M13 15 Q13 27 29 27" fill="none" stroke="{c}" stroke-width="3.5" stroke-linecap="round"/>',
    "clock": lambda c: f'<circle cx="24" cy="24" r="18" fill="none" stroke="{c}" stroke-width="3.5"/><path d="M24 12 V24 L32 29" fill="none" stroke="{c}" stroke-width="3.5" stroke-linecap="round"/>',
}


def esc(s):
    return html.escape(s, quote=True)


class Svg:
    def __init__(self, w, h):
        self.w, self.h, self.parts, self.anims, self.cycle = w, h, [], [], 1.0

    def add(self, s):
        self.parts.append(s)

    def text(self, x, y, s, size=13.5, weight=400, fill=GREY, anchor="start"):
        self.add(f'<text x="{x}" y="{y}" text-anchor="{anchor}" font-family="{FONT}" font-size="{size}" font-weight="{weight}" fill="{fill}">{esc(s)}</text>')

    def rect(self, x, y, w, h, fill="#FFFFFF", stroke="#C9CED6", sw=1.6, rx=14, extra=""):
        self.add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{extra}/>')

    def icon(self, name, x, y, scale, color, opacity=None):
        op = f' opacity="{opacity}"' if opacity else ""
        self.add(f'<g transform="translate({x},{y}) scale({scale:.4f})"{op}>{ICONS[name](color)}</g>')

    def card(self, x, y, w, h, icon, color, title, lines, tip="", link=None, sw=2.2, dim=False, bold_lines=(), ly0=62):
        """Icon card in the style of the original diagrams (icon + title, then lines)."""
        g = ['<g' + (' opacity="0.5"' if dim else "") + ">"]
        if link:
            g.append(f'<a href="{GH}{link}" target="_blank">')
        if tip:
            g.append(f"<title>{esc(tip)}</title>")
        self.parts.append("".join(g))
        self.rect(x, y, w, h, stroke=color, sw=sw)
        ix = x + 14
        if icon:
            self.icon(icon, ix, y + 12, 0.8, color)
            tx = ix + 48
        else:
            tx = ix
        self.text(tx, y + 32, title, 16, 700, NAVY)
        ly = y + ly0
        for i, ln in enumerate(lines):
            self.text(x + 14, ly, ln, 13, 700 if i in bold_lines else 400, NAVY if i in bold_lines else GREY)
            ly += 18
        self.add("</a></g>" if link else "</g>")

    def pill(self, x, y, label, tip=""):
        w = int(len(label) * 7.1 + 30)
        t = f"<title>{esc(tip)}</title>" if tip else ""
        self.add(f'<g>{t}')
        self.rect(x, y, w, 30, fill="#F3F4F6", stroke="#C9CED6", sw=1.4, rx=15)
        self.text(x + w / 2, y + 20, label, 13, 700, NAVY, "middle")
        self.add("</g>")
        return w

    def arrow(self, path, color=NAVY, both=False, dash=False, sw=3):
        ms = ' marker-start="url(#ah)"' if both else ""
        d = ' stroke-dasharray="7 5"' if dash else ""
        self.add(f'<path d="{path}" fill="none" stroke="{color}" stroke-width="{sw}"{d} marker-end="url(#ah)"{ms}/>')

    def badge(self, x, y, n, color=RED):
        self.add(f'<circle cx="{x}" cy="{y}" r="14" fill="{color}" stroke="#FFFFFF" stroke-width="2"/>')
        self.text(x, y + 5, str(n), 14, 700, "#FFFFFF", "middle")

    def dot(self, path, slot, nslots, color=RED):
        a, b = slot / nslots, (slot + 1) / nslots
        cyc = nslots * 1.3
        self.anims.append(
            f'<circle r="6" fill="{color}" stroke="#FFFFFF" stroke-width="1.5" opacity="0">'
            f'<animateMotion dur="{cyc:.1f}s" repeatCount="indefinite" path="{path}" calcMode="linear" keyPoints="0;0;1;1" keyTimes="0;{a:.4f};{b:.4f};1"/>'
            f'<animate attributeName="opacity" dur="{cyc:.1f}s" repeatCount="indefinite" calcMode="discrete" values="0;1;0;0" keyTimes="0;{a:.4f};{b:.4f};1"/></circle>')

    def render(self):
        defs = (f'<defs><marker id="ah" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">'
                f'<path d="M0 0 L10 5 L0 10 Z" fill="{NAVY}"/></marker></defs>')
        return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.w}" height="{self.h}" viewBox="0 0 {self.w} {self.h}">'
                + defs + f'<rect width="{self.w}" height="{self.h}" fill="#FFFFFF"/>' + "\n".join(self.parts) + "\n".join(self.anims) + "</svg>\n")


# Engines: key -> (title, colour, icon, source file)
ENG = {
    "api": ("claude-api", "#D97757", "chip", "agents/agent-config/routing.env"),
    "go": ("OpenCode Go", "#24292F", "chip", "agents/agent-config/routing.env"),
    "free": ("OpenCode Free", "#1F9D55", "chip", "agents/agent-config/free-egress-routing.sh"),
    "agy": ("agy (last resort)", "#7C3AED", "chip", "agents/agent-config/routing.env"),
}
ENG_ORDER = ["api", "go", "free", "agy"]
ENG_CX = {"api": 195, "go": 525, "free": 855, "agy": 1185}

# Default text of an engine card; a scenario can replace the two lines of any engine.
ENG_TEXT = {
    "api": ["Anthropic API via k8s OIDC WIF", "plan Sonnet, Haiku for S and PR work"],
    "go": ["deepseek-v4.1-flash, 8 slots", "default; used-up quota goes to Claude"],
    "free": ["size S/M on mesh-manager, cap 360/600/900 s", "per-IP quota; cap or refusal: Haiku"],
    "agy": ["Antigravity CLI, 2 slots", "only when others are out, or by label"],
}


def scenario(name, title, subtitle, actor, row1, pipeline, steps, arrows, banner, pills, footer, engines, ptip="", app_lines=None, reviewer=None, pipeline_link="tekton/pipeline-issue-agent.yaml"):
    s = Svg(1400, 930)
    s.text(24, 36, title, 26, 700, NAVY)
    s.text(24, 58, subtitle, 15, 400, GREY)
    # lanes
    s.rect(20, 70, 1360, 192, fill="#F3F4F6", stroke="#C9CED6", rx=16)
    s.text(36, 94, "GITHUB", 13, 700, "#57606A")
    s.add('<path d="M20 276 H1380 V684 H1380 V862 H20 Z" fill="#FFF6F6" stroke="#EE0000" stroke-width="2.2" stroke-linejoin="round"/>')
    s.text(36, 298, "K3S CLUSTER", 13, 700, "#B91C1C")
    s.rect(34, 308, 1332, 366, fill="#E8F1FB", stroke="#9DBBE3", rx=14)
    s.text(236, 329, "namespace: ai-factory  (Tekton, run-dispatcher, reconcile)", 13, 700, "#245A9E")
    s.rect(34, 686, 1332, 172, fill="#FDF1E7", stroke="#EBB98B", rx=14)
    s.text(1350, 852, "ENGINES (hosted APIs and accounts, outside the cluster)", 12, 700, "#B45309", "end")

    # GitHub cards
    a = actor
    s.card(50, 104, 200, 128, "person", "#24292F", a[0], [a[1], a[2], a[3]], bold_lines=(1,), tip=a[4] if len(a) > 4 else "")
    rv = reviewer or ("Reviewer", "merges where auto-merge", "is off (a person)")
    s.card(270, 104, 200, 128, "person", "#1F9D55", rv[0], [rv[1], rv[2]], sw=3.4)
    al = app_lines or ["bot identity", "installation token", "API and git access"]
    s.card(488, 104, 190, 128, "app", "#24292F", "GitHub App", al, tip="Short-lived installation tokens; the agent process holds no GitHub credentials.")
    s.rect(698, 104, 642, 128, stroke="#24292F", sw=2.2)
    s.icon("repo", 714, 116, 0.9167, "#24292F")
    s.text(770, 140, "Repository", 16, 700, NAVY)
    s.text(770, 160, "issues, pull requests, labels ai:*", 13.5, 400, GREY)
    px, py = 714, 186
    for p in pills:
        px += s.pill(px, py, p) + 8

    # row 1 (cluster entry)
    for c in row1:
        s.card(c["x"], 344, c["w"], 84, c["icon"], c["color"], c["title"], c["lines"], tip=c.get("tip", ""), link=c.get("link"), ly0=56)

    # pipeline container
    n = len(steps)
    s.rect(50, 452, 1300, 208, fill="#FFFFFF", stroke="#1E6FD9", sw=2, rx=14, extra=' stroke-dasharray="6 4"')
    s.text(64, 474, pipeline, 14, 700, "#0F4C9A")
    gap = 14
    sw_ = (1268 - gap * (n - 1)) / n
    xs, cxs = [], []
    for i, st in enumerate(steps):
        x = 66 + i * (sw_ + gap)
        xs.append(x)
        cxs.append(x + sw_ / 2)
        llm = st.get("eng")
        col = "#EA580C" if llm else "#1E6FD9"
        link = st.get("link") or pipeline_link
        s.add(f'<a href="{GH}{link}" target="_blank"><g><title>{esc(st.get("tip", st["name"]))}</title>')
        s.rect(round(x), 492, round(sw_), 150, stroke=col, sw=3.4 if llm else 2.2, extra=f' fill-opacity="1"')
        s.icon(st.get("icon", "gear"), round(x) + 10, 502, 0.62, col)
        s.text(round(x) + 50, 526, st["name"], 15, 700, NAVY)
        ly = 556
        for ln in st["lines"]:
            s.text(round(x) + 10, ly, ln, 12.5, 400, GREY)
            ly += 17
        s.add("</g></a>")
        if i:
            s.arrow(f"M{round(xs[i-1] + sw_)} 567 H{round(x)}", sw=2.5)

    # engines
    used = {}
    for e in ENG_ORDER:
        t, col, ic, link = ENG[e]
        lines = engines.get(e, ENG_TEXT[e])
        isused = e in engines
        s.card(ENG_CX[e] - 155, 722, 310, 116, ic, col, t, lines, link=link, sw=3.4 if isused else 2.2, dim=not isused,
               tip=f"{t}: {' / '.join(lines)}")

    # arrows + numbered steps, in order
    nslots = len(arrows)
    for k, ar in enumerate(arrows):
        path = ar["path"] if "path" in ar else None
        if "step" in ar:  # step card -> engine
            si, e = ar["step"], ar["to"]
            lvl = ar.get("lvl", 0)
            ex = ENG_CX[e] + ar.get("dx", 0)
            sx = round(cxs[si]) + ar.get("sdx", 0)
            path = f"M{sx} 642 V{660 + lvl * 8} H{ex} V720"
            s.arrow(path, color=ENG[e][1], both=True)
            s.badge(sx, 660 + lvl * 8 - (0), ar["n"]) if False else None
            bx, by = ar.get("badge", (ex, 700))
        elif "up" in ar:  # step card -> repository
            si, cx, lv = ar["up"], ar["cx"], ar.get("lvl", 0)
            sx = round(cxs[si]) + ar.get("sdx", 0)
            path = f"M{sx} 492 V{482 - lv * 6} H{cx} V234"
            s.arrow(path, color="#1F9D55")
            bx, by = ar.get("badge", (cx, 252))
        else:
            if ar.get("draw", True):
                s.arrow(path, color=ar.get("color", NAVY), both=ar.get("both", False), dash=ar.get("dash", False))
            bx, by = ar["badge"]
        s.badge(bx, by, ar["n"])
        if "label" in ar:
            lx, ly, anc = ar.get("lpos", (bx + 22, by + 5, "start"))
            s.text(lx, ly, ar["label"], 13.5, 700, NAVY, anc)
        s.dot(path, k, nslots)

    # banner (last step in the GitHub lane)
    if banner:
        bw = int(len(banner[1]) * 7.2 + 44)
        s.rect(560, 76, bw, 24, fill="#F3F4F6", stroke="none", sw=0, rx=12)
        s.badge(560, 88, banner[0])
        s.text(584, 93, banner[1], 13.5, 700, "#1D7A45")
        s.arrow(f"M1000 104 V88 H{max(560 + bw + 6, 700)}", color="#1F9D55", sw=3.4)

    # footer
    s.rect(20, 874, 1360, 46, fill="#FFFFFF", stroke="#C9CED6", rx=12)
    s.text(36, 903, footer, 13.5, 400, GREY)
    s.text(36, 903, "", 1)
    svg = s.render()
    with open(os.path.join(OUT, name), "w") as f:
        f.write(svg)
    return name


def C(x, w, icon, color, title, *lines, tip="", link=None):
    return dict(x=x, w=w, icon=icon, color=color, title=title, lines=list(lines), tip=tip, link=link)


RELAY = C(60, 240, "globe", "#1E6FD9", "Cloudflare relay", "Worker + tunnel to k3s", "FACTORY_REPO_IDS filter",
          tip="Worker github-openbot-relay forwards only repositories in FACTORY_REPO_IDS; cloudflared in k3s carries the webhook in.", link="docs/k3s-migration-todo.md")


def EL(cel):
    return C(350, 270, "funnel", "#1E6FD9", "EventListener", "github: HMAC signature", cel,
             tip="Tekton Triggers EventListener: signature check and CEL filter, then TriggerBinding and TriggerTemplate create the PipelineRun.",
             link="tekton/eventlistener-new-issue.yaml")


DISP = C(670, 330, "queue", "#1E6FD9", "run-dispatcher", "PipelineRun is held (pending), FIFO,", "released when an engine slot is free",
         tip="Deployment run-dispatcher: FIFO queue, slots per engine, Leases, resume after transient failures; reconcile mirrors ai:* labels every 60 s.",
         link="tekton/deployment-run-dispatcher.yaml")

S_AUTH = dict(name="authorize", lines=["write access of", "the author, else the", "run ends silently"], icon="shield", link="tekton/task-authorize-author.yaml",
              tip="authorize-author: write, maintain or admin permission through the App API (or the App itself).")
S_CONF = dict(name="load-config", lines=[".factory/factory.yaml", "size, gates, skills"], icon="gear", link="tekton/task-load-factory-config.yaml",
              tip="Loads .factory/factory.yaml of the repository; size comes from @ai size.")
S_REC = dict(name="record-run", lines=["run log, cost, time", "report-failure runs", "when a run fails"], icon="clock", link="tekton/task-record-run.yaml",
             tip="record-run writes the run log entry; report-failure comments on failure and marks a resumable cause.")


def UP(si, cx, n, label, lvl=0, **kw):
    lp = (cx - 18, 252, "end") if cx > 1100 else (cx + 18, 252, "start")
    return dict(n=n, up=si, cx=cx, label=label, lvl=lvl, lpos=lp, badge=(cx, 252), **kw)


def TO(si, e, n, label, lvl=0, dx=0, sdx=0, bx=None):
    cxp = ENG_CX[e] + dx
    lp = (cxp + 20, 707, "start")
    return dict(n=n, step=si, to=e, label=label, lvl=lvl, dx=dx, sdx=sdx, badge=(cxp, 702), lpos=lp)


def build():
    out = []
    # 1 new issue
    steps = [S_AUTH, S_CONF,
             dict(name="plan", eng=True, icon="clock", lines=["Sonnet (L: Opus)", "criteria + tests,", "or at most 3 questions"], tip="plan: checklist with acceptance criteria, each with its test or 'Not testable: <reason>'. Haiku for a PR fix plan."),
             dict(name="agent", eng=True, icon="chip", lines=["implements the plan:", "Free S/M, OpenCode Go,", "Haiku on a fallback"], tip="Implementation. Free model first for size S/M on mesh-manager (360/600/900 s caps), Haiku takes over on cap, refusal or blocked IP."),
             dict(name="verify", eng=True, icon="shield", lines=["build + tests, stub scan", "self-review (Haiku)", "fix rounds, diff gates"], link="tekton/task-verify-build.yaml", tip="verify-build: repo gates, stub-scan, self-review (Haiku, Sonnet for a big diff), fix attempts."),
             dict(name="publish", icon="repo", lines=["push, open PR", "(draft if verify red),", "summary comment"], tip="publish: fresh token, commit, push, PR, auto-merge gate (independent review)."),
             S_REC]
    arrows = [
        dict(n=1, path="M150 232 V342", label="webhook", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386), draw=True),
        dict(n=3, path="M620 386 H670", badge=(645, 386)),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="released", lpos=(857, 445, "start")),
        TO(2, "api", 5, "plan (Sonnet)", lvl=0, dx=-40),
        UP(2, 1030, 6, "plan comment", lvl=0),
        TO(3, "free", 7, "implement", lvl=1),
        TO(4, "api", 8, "self-review (Haiku)", lvl=2, dx=100),
        UP(5, 1170, 9, "push, PR, summary", lvl=1),
    ]
    out.append(scenario(
        "new-issue.svg", "Scenario 1: new issue",
        "A member opens an issue. The factory plans, implements, verifies, opens a pull request and asks for an independent review before auto-merge.",
        ("Member", "opens", "a new issue", "event: issues / opened"),
        [RELAY, EL("CEL: opened, not a bot"), DISP], "PipelineRun: issue-agent   (skipped when labeled manual or requirements)", steps, arrows,
        (10, "independent review, approve, merge (scenario 6)"),
        ["plan comment", "branch + PR", "summary", "ai:* labels"],
        "Orange frame = an LLM engine runs. Free model first for size S/M on mesh-manager; Haiku on a cap or refusal. Source: tekton/pipeline-issue-agent.yaml, routing.env.",
        {"api": ["plan Sonnet (L: Opus)", "self-review and S review: Haiku"], "free": ENG_TEXT["free"], "go": ["default for bigger tasks,", "bugs are implemented by Claude"]},
        pipeline_link="tekton/pipeline-issue-agent.yaml"))

    # 2 issue comment
    steps2 = [S_AUTH, S_CONF,
              dict(name="plan", eng=True, icon="clock", lines=["checklist if a change", "none for a question", "Sonnet"], tip="Plan only when the comment asks for a change."),
              dict(name="agent", eng=True, icon="chip", lines=["answers, or implements", "Free S/M, OpenCode Go"], tip="Answers the question or implements."),
              dict(name="verify", eng=True, icon="shield", lines=["build + tests", "self-review (Haiku)"], link="tekton/task-verify-build.yaml"),
              dict(name="publish", icon="repo", lines=["PR if changed,", "reply on the issue"], tip="Opens a PR when there is a change; otherwise posts the answer."),
              S_REC]
    arrows2 = [
        dict(n=1, path="M150 232 V342", label="webhook", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386)),
        dict(n=3, path="M620 386 H670", badge=(645, 386)),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="released", lpos=(857, 445, "start")),
        TO(2, "api", 5, "plan (if change)", dx=-40),
        UP(2, 1030, 6, "plan comment"),
        TO(3, "free", 7, "answer / implement", lvl=1),
        TO(4, "api", 8, "self-review (Haiku)", lvl=2, dx=100),
        UP(5, 1170, 9, "PR / reply", lvl=1),
    ]
    out.append(scenario(
        "issue-comment.svg", "Scenario 2: comment on an issue",
        "A comment starting with @ai is an instruction: a question gets an answer, a change gets a plan, a branch and a pull request. @ai triage starts triage-agent instead.",
        ("Member", "comments", '"@ai ..." on an issue', "event: issue_comment"),
        [RELAY, EL("CEL: @ai, not a PR, write access"), DISP], "PipelineRun: issue-comment-agent", steps2, arrows2,
        (10, "review and merge as in scenario 6"),
        ["conversation", "plan (if change)", "branch + PR", "answer"],
        "Orange frame = an LLM engine runs. @ai size s|m|l sets the size that picks the model; engine:* labels override routing. Source: tekton/pipeline-issue-comment-agent.yaml.",
        {"api": ["plan Sonnet, Haiku for size S", "self-review: Haiku"], "free": ENG_TEXT["free"]},
        pipeline_link="tekton/pipeline-issue-comment-agent.yaml"))

    # 3 pr-review
    steps3 = [S_AUTH,
              dict(name="prepare", icon="gear", lines=["fresh clone of the PR,", "diff, CI state,", "linked issue only"], tip="Fresh clone with only the linked issue, the diff and the CI state: no plan or notes of the implementing agent."),
              dict(name="review", eng=True, icon="chip", lines=["code-review skill on the", "engine other than the", "implementer"], tip="Read-only review. Engine other than the IMPLEMENT task's; Haiku for size S on Claude, Sonnet for M/L."),
              dict(name="publish", icon="shield", lines=["one PR review, inline", "comments quote the line,", "approve gate"], link="agents/agent-config/review-publish.sh", tip="review-publish.sh: verdict, approve gate (REVIEW_APPROVE_REPOS), auto-merge on only in AUTO_MERGE_REPOS."),
              S_REC]
    arrows3 = [
        dict(n=1, path="M150 232 V342", label="webhook", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386)),
        dict(n=3, path="M620 386 H670", badge=(645, 386)),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="released", lpos=(857, 445, "start")),
        TO(2, "api", 5, "review (Haiku S, Sonnet M/L)", dx=-40),
        TO(2, "agy", 6, "or agy / OpenCode", lvl=1, dx=0, sdx=0),
        UP(3, 1030, 7, "review + inline comments"),
        UP(3, 1290, 8, "verdict", lvl=2),
    ]
    out.append(scenario(
        "pr-review.svg", "Scenario 3: independent review of a pull request",
        "@ai review on any open pull request (or started by the factory for its own PRs). Read-only: never pushes. Blocker means request changes, otherwise a comment or approve.",
        ("Member", "comments", '"@ai review" on a PR', "event: issue_comment on a PR"),
        [RELAY, EL("CEL: @ai review, PR open, write access"), DISP], "PipelineRun: pr-review-agent", steps3, arrows3,
        (9, "approve in REVIEW_APPROVE_REPOS, auto-merge: gitops, asf"),
        ["review", "inline comments", "approve", "auto-merge"],
        "A new review supersedes the previous one of the factory. A remark whose quote is not on that line cannot block. Source: tekton/pipeline-pr-review-agent.yaml, review.env.",
        {"api": ["Haiku for S, Sonnet for M and L", "claude-api spend soft mark at 50%"], "agy": ["review weight 0.8 (not default)", "used when Claude is above mix threshold"],
         "go": ["OpenCode reviews when Claude implemented", "(AUTO_REVIEW_ENGINE_FOR_CLAUDE)"]},
        pipeline_link="tekton/pipeline-pr-review-agent.yaml"))

    # 4 fix / ci-fix
    steps4 = [S_AUTH, S_CONF,
              dict(name="plan", eng=True, icon="clock", lines=["Haiku (small by", "nature of a fix);", "reads PR + CI logs"], tip="CLAUDE_MODEL_PLAN_PR=haiku since 2026-12-15; a person's @ai size m|l on the PR still plans on Sonnet/Opus."),
              dict(name="agent", eng=True, icon="chip", lines=["fixes the remarks", "or the red CI:", "Free S/M, OpenCode Go"], tip="Pushes the requested change as a new commit; never a force push."),
              dict(name="verify", eng=True, icon="shield", lines=["build + tests,", "regression test", "for a bug fix"], link="tekton/task-verify-build.yaml"),
              dict(name="publish", icon="repo", lines=["new commit on the", "PR branch, reply", "on the PR"], tip="Commits of the agent are pushed as merges of the bot; no force push."),
              S_REC]
    arrows4 = [
        dict(n=1, path="M150 232 V342", label="review / @ai fix", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386)),
        dict(n=3, path="M620 386 H670", badge=(645, 386)),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="released", lpos=(857, 445, "start")),
        TO(2, "api", 5, "plan (Haiku)", dx=-40),
        TO(3, "free", 6, "fix", lvl=1),
        TO(4, "api", 7, "self-review (Haiku)", lvl=2, dx=100),
        UP(5, 1170, 8, "commit + reply", lvl=1),
    ]
    out.append(scenario(
        "pr-fix.svg", "Scenario 4: fix and ci-fix on a pull request",
        "A review with remarks, @ai fix, or red CI starts one run per pull request. ci-sweep (:13 and :43) does the same for dependency-update PRs. After the push a new review follows.",
        ("Reviewer / bot", "requests changes", '"@ai fix" or red CI', "event: PR review / comment"),
        [RELAY, EL("CEL: factory PR review, or @ai on any PR"), DISP], "PipelineRun: pr-comment-agent   (one active run per pull request; forks refused)", steps4, arrows4,
        (9, "new independent review of the new head commit"),
        ["fix commit", "reply", "CI re-run", "new review"],
        "Auto-review fix round: AUTO_REVIEW_FIX_ROUNDS=1 (event factory_review_fix), after that a person decides. Source: tekton/pipeline-pr-comment-agent.yaml.",
        {"api": ["plan and self-review: Haiku", "bug fixes may be implemented by Claude"], "free": ENG_TEXT["free"]},
        pipeline_link="tekton/pipeline-pr-comment-agent.yaml"))

    # 5 conflict
    row5 = [
        C(60, 240, "clock", "#1E6FD9", "reconcile (60 s)", "mirror sees the PR", "does not merge cleanly", tip="agents/reconcile/conflict.sh; none while a gate waits", link="agents/reconcile/conflict.sh"),
        C(350, 270, "merge", "#1E6FD9", "update-branch", "GitHub merges the base,", "a merge commit, no LLM", tip="First attempt: update-branch through the API (CONFLICT_JIT_TOKEN scopes the token to that call).", link="agents/reconcile/conflict.sh"),
        DISP,
    ]
    steps5 = [S_AUTH, S_CONF,
              dict(name="plan", eng=True, icon="clock", lines=["Haiku", "merge base into", "the PR branch"], tip="pr-comment-agent started by reconcile (CONFLICT_RUNS_MAX 1 per task)."),
              dict(name="agent", eng=True, icon="chip", lines=["merges the base with", "git, resolves the", "conflict"], tip="A real conflict gets exactly one agent run."),
              dict(name="verify", eng=True, icon="shield", lines=["build + tests", "self-review"], link="tekton/task-verify-build.yaml"),
              dict(name="publish", icon="repo", lines=["push the merge", "to the PR branch"]),
              S_REC]
    arrows5 = [
        dict(n=1, path="M150 232 V342", label="base moved on", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386)),
        dict(n=3, path="M620 386 H670", badge=(645, 386), label="", dash=True),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="real conflict: 1 run", lpos=(857, 445, "start")),
        TO(2, "api", 5, "plan (Haiku)", dx=-40),
        TO(3, "free", 6, "resolve", lvl=1),
        UP(5, 1170, 7, "merge commit", lvl=1),
    ]
    out.append(scenario(
        "pr-conflict.svg", "Scenario 5: pull request that conflicts with its base",
        "Handled by reconcile, not by a webhook. A plain out-of-date PR is updated by GitHub without an LLM; a real conflict gets one agent run, the next one goes to a person.",
        ("GitHub", "base branch moved", "PR has a conflict", "seen by reconcile tick"),
        row5, "PipelineRun: pr-comment-agent   (only for a real conflict, CONFLICT_RUNS_MAX 1 per task)", steps5, arrows5,
        (8, "still conflicting: ai:needs-human (konflikt)"),
        ["merge commit", "ai:* labels", "konflikt (needs-human)"],
        "Second failure of update-branch on a head is treated as a real conflict. Source: agents/reconcile/conflict.sh, README section 6.12.",
        {"api": ["plan and self-review: Haiku", ""], "free": ENG_TEXT["free"]},
        pipeline_link="tekton/pipeline-pr-comment-agent.yaml"))

    # 6 review gate + auto-merge
    row6 = [
        C(60, 240, "shield", "#1E6FD9", "publish step", "green build, no self-review", "remark, change not partial", tip="auto_merge_gate in review-gate.sh", link="agents/agent-config/review-gate.sh"),
        C(350, 270, "funnel", "#1E6FD9", "EventListener", "event factory_review,", "signed with the webhook secret", tip="GitHub never sends this event type; bots' events are dropped, so a bot comment cannot trigger it.", link="tekton/triggerbinding-factory-review.yaml"),
        DISP,
    ]
    steps6 = [S_AUTH,
              dict(name="prepare", icon="gear", lines=["fresh clone of the", "pushed branch, diff,", "issue, CI state"], tip="No PR description, plan, self-review or notes of the writer."),
              dict(name="review", eng=True, icon="chip", lines=["the other engine than", "IMPLEMENT (Claude vs", "OpenCode)"], tip="AUTO_REVIEW_ENGINE_FOR_OPENCODE=claude, _FOR_CLAUDE=opencode; fallback to Claude when OpenCode is out."),
              dict(name="publish", icon="shield", lines=["quotes verified,", "no blocker: auto-merge on", "(pinned to the commit)"], link="agents/agent-config/review-publish.sh"),
              S_REC]
    arrows6 = [
        dict(n=1, path="M150 232 V342", label="PR opened", badge=(150, 300), lpos=(172, 305, "start")),
        dict(n=2, path="M300 386 H350", badge=(325, 386)),
        dict(n=3, path="M620 386 H670", badge=(645, 386)),
        dict(n=4, path="M835 428 V452", badge=(835, 440), label="mode auto, 1 run / head", lpos=(857, 445, "start")),
        TO(2, "api", 5, "review (other engine)", dx=-40),
        UP(3, 1030, 6, "review verdict"),
        dict(n=7, path="M1190 232 V250", badge=(1190, 252), label="blocker: 1 fix round", lpos=(1210, 257, "start"), draw=False),
    ]
    out.append(scenario(
        "auto-merge.svg", "Scenario 6: independent review and auto-merge",
        "The factory does not merge its own code on the agent's word. Only gitops and ai-software-factory (AUTO_MERGE_REPOS) get auto-merge; elsewhere a person merges.",
        ("Factory", "publish asks for", "an independent review", "event: factory_review"),
        row6, "PipelineRun: pr-review-agent   (mode auto, one run per head commit)", steps6, arrows6,
        (8, "checks green: merged, ai:done, next task released"),
        ["review", "auto-merge", "ai:merge, ai:done"],
        "A blocker: auto-merge off, one fix round (factory_review_fix, scenario 4), then a person. Source: README section 6.14, review.env.",
        {"api": ["Claude reviews OpenCode's code", "size S on Haiku, M and L on Sonnet"], "go": ["OpenCode reviews Claude's code", "(or Claude when its quota is out)"]},
        reviewer=("Reviewer", "merges where auto-merge", "is off (person)"),
        pipeline_link="tekton/pipeline-pr-review-agent.yaml"))
    return out


def overview():
    """Architecture + engine routing, same style as the scenarios (docs/images/factory-overview.svg)."""
    s = Svg(1400, 930)
    s.text(24, 36, "AI Software Factory: architecture and engine routing", 26, 700, NAVY)
    s.text(24, 58, "Two ways in (a GitHub event, or a scheduled scan), one queue, one agent pod per run, four engines, and a loop back through reconcile.", 15, 400, GREY)
    s.rect(20, 70, 1360, 192, fill="#F3F4F6", stroke="#C9CED6", rx=16)
    s.text(36, 94, "GITHUB", 13, 700, "#57606A")
    s.add('<path d="M20 276 H1380 V862 H20 Z" fill="#FFF6F6" stroke="#EE0000" stroke-width="2.2"/>')
    s.text(36, 298, "K3S CLUSTER", 13, 700, "#B91C1C")
    s.rect(34, 308, 1332, 366, fill="#E8F1FB", stroke="#9DBBE3", rx=14)
    s.text(236, 329, "namespace: ai-factory", 13, 700, "#245A9E")
    s.rect(34, 686, 1332, 172, fill="#FDF1E7", stroke="#EBB98B", rx=14)
    s.text(1350, 852, "ENGINES (hosted APIs and accounts, outside the cluster)", 12, 700, "#B45309", "end")
    s.card(50, 104, 300, 128, "person", "#24292F", "People", ["issues, @ai comments,", "PR reviews, labels, project board", "webhook events"], bold_lines=(0,))
    s.card(370, 104, 300, 128, "app", "#24292F", "GitHub App", ["bot identity, short-lived tokens", "no GitHub credentials in the agent", "CI status, labels ai:*"])
    s.rect(690, 104, 650, 128, stroke="#24292F", sw=2.2)
    s.icon("repo", 706, 116, 0.9167, "#24292F")
    s.text(762, 140, "Repositories", 16, 700, NAVY)
    s.text(762, 160, "infrastructure, gitops, ai-software-factory, mesh-manager", 13.5, 400, GREY)
    px = 706
    for p in ["plan + summary", "pull request", "independent review", "auto-merge"]:
        px += s.pill(px, 186, p) + 8
    s.card(60, 344, 240, 92, "globe", "#1E6FD9", "Cloudflare relay", ["Worker + tunnel to k3s", "FACTORY_REPO_IDS filter"], link="docs/k3s-migration-todo.md", ly0=56)
    s.card(340, 344, 270, 92, "funnel", "#1E6FD9", "EventListener", ["HMAC signature, CEL filter", "authorize: write access"], link="tekton/eventlistener-new-issue.yaml", ly0=56)
    s.card(650, 344, 330, 92, "queue", "#1E6FD9", "run-dispatcher", ["FIFO queue, slots per engine", "resume, Leases, run-pruner"], link="tekton/deployment-run-dispatcher.yaml", ly0=56)
    s.card(1020, 344, 240, 92, "clock", "#1E6FD9", "reconcile (60 s)", ["ai:* labels, board, conflicts", "Daily Digest 06:00 UTC"], link="agents/reconcile/reconcile-mode.yaml", ly0=56)
    s.rect(50, 456, 1300, 206, fill="#FFFFFF", stroke="#1E6FD9", sw=2, rx=14, extra=' stroke-dasharray="6 4"')
    s.text(64, 478, "Pipelines (one PipelineRun and one agent pod per run)", 14, 700, "#0F4C9A")
    pipes = [("issue-agent", "new issue: plan,", "implement, verify, PR", True, "tekton/pipeline-issue-agent.yaml"),
             ("issue-comment-agent", "@ai on an issue:", "answer or implement", True, "tekton/pipeline-issue-comment-agent.yaml"),
             ("pr-comment-agent", "@ai fix, ci-fix, review", "remarks, conflicts", True, "tekton/pipeline-pr-comment-agent.yaml"),
             ("pr-review-agent", "independent review,", "approve gate, auto-merge", True, "tekton/pipeline-pr-review-agent.yaml"),
             ("triage-agent", "@ai triage: technical", "spec, size S/M/L", True, "tekton/pipeline-triage-agent.yaml"),
             ("requirements-agent", "hourly scan: task", "issues, max 2 open", True, "tekton/pipeline-requirements-agent.yaml")]
    w = (1268 - 14 * 5) / 6
    for i, (n, l1, l2, llm, link) in enumerate(pipes):
        x = round(66 + i * (w + 14))
        s.add(f'<a href="{GH}{link}" target="_blank"><g><title>{esc(n)}: {esc(l1)} {esc(l2)}</title>')
        s.rect(x, 494, round(w), 156, stroke="#EA580C", sw=3.4)
        s.icon("gear", x + 10, 504, 0.62, "#EA580C")
        s.text(x + 10, 560, n, 13.5, 700, NAVY)
        s.text(x + 10, 582, l1, 12.5, 400, GREY)
        s.text(x + 10, 599, l2, 12.5, 400, GREY)
        s.text(x + 10, 620, "every run: authorize,", 12, 400, GREY)
        s.text(x + 10, 636, "load-config, record-run", 12, 400, GREY)
        s.add("</g></a>")
    for e in ENG_ORDER:
        t, col, ic, link = ENG[e]
        lines = {"api": ["default Claude: plan Sonnet (L: Opus)", "Haiku: S work, PR plan, triage, self-review"],
                 "go": ["deepseek-v4.1-flash, 8 slots", "default for implement, fix, review"],
                 "free": ["default for S/M on mesh-manager", "caps 360/600/900 s, per-IP quota, then Haiku"],
                 "agy": ["Antigravity CLI, 2 slots", "last resort, or review weight 0.8"]}[e]
        s.card(ENG_CX[e] - 155, 722, 310, 116, ic, col, t, lines, link=link, sw=3.4, tip=" / ".join(lines))
    flows = [
        ("M200 232 V342", 1, "event", (200, 300), (222, 305, "start")),
        ("M300 390 H340", 2, "", (320, 390), None),
        ("M610 390 H650", 3, "", (630, 390), None),
        ("M815 436 V456", 4, "released", (815, 446), (837, 451, "start")),
        ("M525 662 V720", 5, "router picks the engine per task", (525, 700), (545, 705, "start")),
        ("M1300 456 V234", 6, "PR, comments, review", (1300, 252), (1282, 257, "end")),
        ("M1180 436 V470 H1180 V450", 7, "", (1180, 452), None)]
    n = len(flows)
    for e in ("api", "free", "agy"):
        s.arrow(f"M{ENG_CX[e]} 662 V720", color=ENG[e][1], both=True)
    for k, (path, num, label, b, lp) in enumerate(flows):
        if num == 7:
            continue
        col = "#1F9D55" if num == 6 else (ENG["go"][1] if num == 5 else NAVY)
        s.arrow(path, color=col, both=(num == 5))
        s.badge(b[0], b[1], num)
        if label:
            s.text(lp[0], lp[1], label, 13.5, 700, NAVY, lp[2])
        s.dot(path, k, n)
    s.rect(560, 76, 440, 24, fill="#F3F4F6", stroke="none", sw=0, rx=12)
    s.badge(560, 88, 7)
    s.text(584, 93, "merged PR closes its task; next scan releases the waiting ones", 13.5, 700, "#1D7A45")
    s.rect(20, 874, 1360, 46, fill="#FFFFFF", stroke="#C9CED6", rx=12)
    s.text(36, 903, "Scheduled: requirements-scan hourly, ci-sweep :13/:43, webhook-replay and claude-api-budget 10 min, run-pruner 15 min, run-learner daily 05:07, canary 02:41. Sources: tekton/, routing.env.", 13, 400, GREY)
    with open(os.path.join(OUT, "..", "images", "factory-overview.svg"), "w") as f:
        f.write(s.render())
    return "../images/factory-overview.svg"


if __name__ == "__main__":
    for n in build() + [overview()]:
        print("wrote", n)
