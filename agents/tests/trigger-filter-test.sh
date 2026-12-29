#!/usr/bin/env bash
# Tests of the `@ai` mention in the CEL filters of tekton/eventlistener-new-issue.yaml (issue #74): every trigger that
# reads a comment or review body must match `@ai` as a whole word, so a mention of another account that starts with
# "ai" (`@aidevops`, `@aibot`) never starts a run. The regexes are checked with Python `re` (the same syntax as the
# RE2 subset the filters use); a prefix check (`startsWith('@ai')`) is refused outright.
# Needs bash, python3 (PyYAML).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 - "$repo_root/tekton/eventlistener-new-issue.yaml" <<'PY'
import re, sys, yaml

fails = 0
def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += 0 if cond else 1

docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "EventListener"]
filters = []
for el in docs:
    for trig in el["spec"]["triggers"]:
        for ic in trig.get("interceptors", []):
            for p in ic.get("params", []):
                if p["name"] == "filter" and "@ai" in p["value"]:
                    filters.append((trig["name"], p["value"]))
check("found the @ai triggers", len(filters) >= 5)

for name, f in filters:
    check(f"{name}: no prefix check startsWith('@ai')", not re.search(r"startsWith\('@ai", f))
    # CEL string literal -> regex: '\\s' in the YAML is \s for RE2
    pats = [m.replace("\\\\", "\\") for m in re.findall(r"\.matches\('([^']*@ai[^']*)'\)", f)]
    pats = [m.replace("\\z", "\\Z") for m in pats]  # RE2 \z = end of text, Python \Z
    # the reserved command prefix (\A ... \z, RE2 only) is tested on real RE2 in commands-test.sh, not with Python `re`
    pats = [p for p in pats if not p.startswith("\\A@ai")]
    check(f"{name}: has an @ai regex", bool(pats) or name == "wake")  # wake: only the reserved prefix
    for pat in pats:
        for text in ("@aidevops approve issue 12", "@aibot hi", "@ai_x review", "hi @aidevops review"):
            check(f"{name}: {pat!r} ignores {text!r}", re.search(pat, text) is None)
    # a trigger without a subcommand still answers a plain `@ai ...`
    plain = [p for p in pats if not re.search(r"triage|review", p)]
    for pat in plain:
        for text in ("@ai please fix", "@ai", "@ai\nsecond line"):
            check(f"{name}: {pat!r} matches {text!r}", re.search(pat, text) is not None)

# --- case-insensitive @ai triage / @ai review routing (issue #427) ---
by_name = dict(filters)
def comment_matches(trig_name, text):
    f = by_name[trig_name]
    pos = [m.replace("\\\\", "\\") for m in re.findall(r"(?<!!)body\.comment\.body\.matches\('([^']+)'\)", f)]
    neg = [m.replace("\\\\", "\\") for m in re.findall(r"!body\.comment\.body\.matches\('([^']+)'\)", f)]
    pos = [p for p in pos if not p.startswith("\\A@ai")]
    neg = [p for p in neg if not p.startswith("\\A@ai")]
    pos = [p.replace("\\z", "\\Z") for p in pos]  # RE2 \z = end of text, Python \Z
    neg = [p.replace("\\z", "\\Z") for p in neg]
    return bool(pos) and all(re.search(p, text) is not None for p in pos) and all(re.search(p, text) is None for p in neg)

for text in ("@ai triage", "@ai Triage", "@ai TRIAGE", "@ai Triage focus on auth", "@ai\tTrIaGe\nmore"):
    check(f"issue-triage matches {text!r}", comment_matches("issue-triage", text))
    check(f"issue-comment excludes {text!r}", not comment_matches("issue-comment", text))
for text in ("@ai triaged", "@ai please fix"):
    check(f"issue-triage ignores {text!r}", not comment_matches("issue-triage", text))
    check(f"issue-comment matches {text!r}", comment_matches("issue-comment", text))

for text in ("@ai review", "@ai Review", "@ai REVIEW", "@ai Review focus on auth", "@ai\tReViEw\nmore"):
    check(f"pr-review-request matches {text!r}", comment_matches("pr-review-request", text))
    check(f"pr-conversation-comment excludes {text!r}", not comment_matches("pr-conversation-comment", text))
for text in ("@ai reviewer", "@ai please fix"):
    check(f"pr-review-request ignores {text!r}", not comment_matches("pr-review-request", text))
    check(f"pr-conversation-comment matches {text!r}", comment_matches("pr-conversation-comment", text))

# `@ai review` at the END of a comment (pr-review-request-tail): a person writes the request after the explanation
for text in ("Fixed all 5 remarks. @ai review", "Fixed.\n@ai review", "Fixed. @ai Review.", "done @ai REVIEW!\n", "line1\nline2 @ai review  \n\n"):
    check(f"pr-review-request-tail matches {text!r}", comment_matches("pr-review-request-tail", text))
    check(f"pr-review-request does not also match {text!r}", not comment_matches("pr-review-request", text))
    check(f"pr-conversation-comment ignores {text!r}", not comment_matches("pr-conversation-comment", text))
for text in ("@ai review", "@ai review\nthanks @ai review", "@ai fix\nthen @ai review", "see @ai review please", "ask @aidevops review", "not an @ai reviewer", "x @ai_x review", "no command here", "@ai reviewing"):
    check(f"pr-review-request-tail ignores {text!r}", not comment_matches("pr-review-request-tail", text))

# --- pr-auto-review (automatic review in mode observe): the CEL filter, translated to Python, and the wiring ---
import os
root = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[1])))
trigs = {t["name"]: t for el in docs for t in el["spec"]["triggers"]}
t = trigs.get("pr-auto-review")
check("pr-auto-review: trigger exists, uses template pr-review and binding pr-auto-review", bool(t) and t["template"]["ref"] == "pr-review" and t["bindings"][0]["ref"] == "pr-auto-review")
if t:
    params = {p["name"]: p["value"] for ic in t["interceptors"] for p in ic.get("params", [])}
    flt = " ".join(params["filter"].split())
    check("pr-auto-review: only the pull_request event of the github interceptor", any(p["name"] == "eventTypes" and p["value"] == ["pull_request"] for ic in t["interceptors"] for p in ic["params"]))
    def ev(action="opened", state="open", draft=False, utype="User", head_repo=1, base_repo=1, base_ref="main", default="main"):
        class D(dict):
            __getattr__ = dict.get
        body = D(action=action, repository=D(default_branch=default), pull_request=D(state=state, draft=draft, user=D(type=utype),
                 head=D(repo=D(id=head_repo)), base=D(repo=D(id=base_repo), ref=base_ref)))
        py = flt.replace("&&", " and ").replace("!body", "not body").replace("!= null", "is not None").replace("true", "True")
        return bool(eval(py, {"body": body}))
    check("pr-auto-review: opened, ready_for_review and synchronize of a person's PR in the same repo match", all(ev(a) for a in ("opened", "ready_for_review", "synchronize")))
    check("pr-auto-review: other actions do not match", not any(ev(a) for a in ("closed", "edited", "labeled", "reopened", "converted_to_draft")))
    check("pr-auto-review: draft, closed, bot author, fork and non-default base do not match",
          not ev(draft=True) and not ev(state="closed") and not ev(utype="Bot") and not ev(head_repo=2) and not ev(base_ref="dev"))
    ov = [o for p in t["interceptors"][1]["params"] if p["name"] == "overlays" for o in p["value"]]
    check("pr-auto-review: head_short is the first 12 characters of the head commit", len(ov) == 1 and ov[0]["key"] == "head_short" and "substring(0, 12)" in ov[0]["expression"])
bind = yaml.safe_load(open(os.path.join(root, "tekton/triggerbinding-pr-auto-review.yaml")))
bp = {p["name"]: p["value"] for p in bind["spec"]["params"]}
check("pr-auto-review: mode observe, author is the PR author, run named after the head commit", bp["mode"] == "observe"
      and bp["comment-author"] == "$(body.pull_request.user.login)" and bp["comment-id"] == "obs-$(body.repository.id)-$(body.pull_request.number)-$(extensions.head_short)")
check("pr-auto-review: binding is in the kustomization", "triggerbinding-pr-auto-review.yaml" in open(os.path.join(root, "tekton/kustomization.yaml")).read())
cm = open(os.path.join(root, "agents/agent-config/review.env")).read()
check("pr-auto-review: REVIEW_AUTO_REPOS lists the repositories of the automatic review (infrastructure, gitops, ai-software-factory, mesh-manager)",
      'REVIEW_AUTO_REPOS="Majowka/infrastructure Majowka/gitops Majowka/ai-software-factory Majowka/mesh-manager"' in cm)

# --- new-issue (#264): automatic runs for the three main factory repositories (not factory-canary) ---
ni = trigs.get("new-issue")
check("new-issue: trigger exists", bool(ni))
if ni:
    ni_flt = " ".join(p["value"] for ic in ni["interceptors"] for p in ic.get("params", []) if p["name"] == "filter")
    m = re.search(r"body\.repository\.full_name\s+in\s+\[([^\]]+)\]", ni_flt)
    repos = re.findall(r"'([^']+)'", m.group(1)) if m else []
    check("new-issue: covers ai-software-factory, mesh-manager and infrastructure (not factory-canary)",
          set(repos) == {"Majowka/ai-software-factory", "Majowka/mesh-manager", "Majowka/infrastructure"})

    # aidevops-owned issues (bot account katarzynacc, its labels) never start a run on their own
    check("new-issue: skips issues of katarzynacc", "body.issue.user.login != 'katarzynacc'" in ni_flt)
    check("new-issue: skips label consolidation-task", "'consolidation-task'" in ni_flt)
    check("new-issue: skips the opt-out label no-auto-dispatch", "'no-auto-dispatch'" in ni_flt)
    for pre in ("status:", "tier:", "origin:"):
        check(f"new-issue: does not skip {pre} (people's issues carry it)", pre not in ni_flt)
    check("new-issue: unlabeled no-auto-dispatch starts a run", "body.action == 'unlabeled'" in ni_flt and "body.label.name == 'no-auto-dispatch'" in ni_flt)
    check("new-issue: labeled auto-dispatch starts a run", "body.action == 'labeled'" in ni_flt and "body.label.name == 'auto-dispatch'" in ni_flt)
    check("new-issue: unlabeled needs open issue, auto-dispatch, no ai:* label", "body.issue.state == 'open'" in ni_flt and "l.name == 'auto-dispatch'" in ni_flt and "startsWith('ai:')" in ni_flt)
    check("new-issue: does not skip the positive auto-dispatch label", "'auto-dispatch'" not in re.search(r"l\.name in \[([^\]]+)\]", ni_flt).group(1))
    # the label may come a second after the event (mm#8446/#8449/#8538/#8541): authorize-author refuses a webhook run of such an issue
    tt = open(os.path.join(root, "tekton/triggertemplate-new-issue.yaml")).read()
    check("new-issue template: started-by defaults to webhook and goes to the pipeline", "name: started-by" in tt and "default: webhook" in tt and "value: $(tt.params.started-by)" in tt)
    pl = open(os.path.join(root, "tekton/pipeline-issue-agent.yaml")).read()
    check("issue-agent: started-by param goes to authorize", "name: started-by" in pl and "value: $(params.started-by)" in pl)
    au = open(os.path.join(root, "tekton/task-authorize-author.yaml")).read()
    check("authorize-author: webhook run of a no-auto-dispatch issue is refused", 'STARTED_BY:-person}" = webhook' in au and "grep -qx 'no-auto-dispatch'" in au and "Could not read the labels" in au)
    check("authorize-author: other pipelines default to person (no check)", "default: person" in au)
    inp = open(os.path.join(root, "agents/reconcile/input.sh")).read()
    check("input.sh: a person's ai:queued run is started-by person", '"started-by": "person"' in inp)

# --- ci-failure: automatic CI fix also on dependency bot branches ---
cf = trigs.get("ci-failure")
check("ci-failure: trigger exists", bool(cf))
if cf:
    cf_flt = " ".join(p["value"] for ic in cf["interceptors"] for p in ic.get("params", []) if p["name"] == "filter")
    for pre in ("issue-", "renovate/", "dependabot/"):
        check(f"ci-failure: branch prefix {pre} accepted", f"startsWith('{pre}')" in cf_flt)
    check("ci-failure: no catch-all on every branch", "startsWith('')" not in cf_flt)
    # GitHub check_suite.head_branch can be null (deleted branch / detached HEAD); CEL throws
    # "no such overload" if startsWith is called on null (#334).
    check("ci-failure: guards head_branch != null before startsWith",
          "body.check_suite.head_branch != null" in cf_flt
          and cf_flt.find("body.check_suite.head_branch != null") < cf_flt.find("startsWith("))
    def ci_ev(action="completed", conclusion="failure", prs=1, head_branch="issue-1"):
        class D(dict):
            __getattr__ = dict.get
        class S(str):
            def startsWith(self, p):  # CEL name used by the filter
                return self.startswith(p)
        hb = None if head_branch is None else S(head_branch)
        body = D(action=action, check_suite=D(conclusion=conclusion, pull_requests=[1] * prs, head_branch=hb))
        py = (cf_flt.replace("&&", " and ").replace("||", " or ")
              .replace("!= null", "is not None")
              .replace("size(body.check_suite.pull_requests)", "len(body.check_suite.pull_requests)"))
        return bool(eval(py, {"body": body, "len": len}))
    check("ci-failure: issue-/renovate-/dependabot/ branches match",
          ci_ev(head_branch="issue-12") and ci_ev(head_branch="renovate/foo") and ci_ev(head_branch="dependabot/bar"))
    check("ci-failure: null head_branch does not match (no CEL overload)", not ci_ev(head_branch=None))
    check("ci-failure: other branch, non-failure conclusion, empty PRs do not match",
          not ci_ev(head_branch="feature/x") and not ci_ev(conclusion="success") and not ci_ev(prs=0))

print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
PY
