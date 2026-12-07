#!/usr/bin/env bash
# `bash -n` on every shell script embedded in the manifests: the `script:` of each Tekton step and each *.sh key of the
# agent ConfigMap. A missing closing quote in a prompt string made every issue-comment run fail at start
# ("PROMPT: unbound variable"), and no test caught it. Tekton $(params.x) / $(workspaces.x) are replaced first.
# Needs python3 with yaml.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -c 'import yaml' 2>/dev/null || { echo "FAIL: python3 yaml missing"; exit 1; }
out="$(python3 - "$repo_root" <<'PY'
import glob, re, subprocess, sys, tempfile, yaml
root = sys.argv[1]
scripts = []
bad = 0
def walk(o, where):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "script" and isinstance(v, str):
                scripts.append((where + " script of " + str(o.get("name", "?")), v))
            elif isinstance(v, str) and str(k).endswith(".sh") and "data" in where:
                scripts.append((where + " " + k, v))
            else:
                walk(v, where + (" data" if k == "data" else ""))
    elif isinstance(o, list):
        for x in o:
            walk(x, where)
files = sorted(glob.glob(root + "/tekton/**/*.yaml", recursive=True) + glob.glob(root + "/agents/**/*.yaml", recursive=True))
for f in files:
    try:
        docs = list(yaml.safe_load_all(open(f)))
    except Exception as e:
        print("%s: does not parse as YAML, its scripts are unchecked: %s" % (f[len(root) + 1:], str(e).split("\n")[0]))
        bad += 1
        continue
    for d in docs:
        walk(d, f[len(root) + 1:])
for where, s in scripts:
    first = s.split("\n", 1)[0]
    if first.startswith("#!") and "bash" not in first and not first.startswith("#!/bin/sh"):
        continue
    s = re.sub(r"\$\((?:params|workspaces|context|tasks|results)\.[^)]*\)", "x", s)
    with tempfile.NamedTemporaryFile("w", suffix=".sh") as t:
        t.write(s); t.flush()
        r = subprocess.run(["bash", "-n", t.name], capture_output=True, text=True)
    if r.returncode:
        bad += 1
        print("%s: %s" % (where, r.stderr.strip().replace(t.name, "script")))
if not scripts:
    print("no embedded script found: the extraction is broken")
    bad += 1
print("CHECKED %d" % len(scripts) if bad == 0 else "")
PY
)"
case "$out" in
  CHECKED*) echo "ok   bash -n passes on ${out#CHECKED } embedded scripts" ;;
  *) echo "FAIL"; echo "$out"; exit 1 ;;
esac

# Regression checks (issue #427): case-insensitive @ai triage/review filters & stripping, and .agent-review-reply.md handoff
python3 - "$repo_root" <<'PY'
import os, re, subprocess, sys, tempfile, yaml

root = sys.argv[1]
fails = 0
def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += 0 if cond else 1

# 1. EventListener filters use (?i:triage) and (?i:review) in both positive triggers and negative exclusions
el_docs = [d for d in yaml.safe_load_all(open(os.path.join(root, "tekton/eventlistener-new-issue.yaml"))) if d and d.get("kind") == "EventListener"]
trig_filters = {}
for el in el_docs:
    for trig in el["spec"]["triggers"]:
        for ic in trig.get("interceptors", []):
            for p in ic.get("params", []):
                if p["name"] == "filter":
                    trig_filters[trig["name"]] = p["value"]
for name, pat in [
    ("issue-triage", "(?i:triage)"),
    ("issue-comment", "(?i:triage)"),
    ("pr-review-request", "(?i:review)"),
    ("pr-conversation-comment", "(?i:review)"),
]:
    check(f"eventlistener {name}: filter contains {pat}", pat in trig_filters.get(name, ""))

# 2. pipeline-triage-agent.yaml strips `@ai triage` case-insensitively (run the real sed line from the analyze step)
triage_doc = yaml.safe_load(open(os.path.join(root, "tekton/pipeline-triage-agent.yaml")))
analyze_script = ""
for task in triage_doc["spec"]["tasks"]:
    for step in task.get("taskSpec", {}).get("steps", []):
        if step.get("name") == "analyze":
            analyze_script = step.get("script", "")
extra_lines = [ln.strip() for ln in analyze_script.splitlines() if ln.strip().startswith("extra=")]
check("pipeline-triage-agent: found extra= stripping line", len(extra_lines) == 1)
if extra_lines:
    cmd = extra_lines[0] + '\nprintf "%s" "$extra"'
    for body, want in [
        ("@ai triage focus on auth", "focus on auth"),
        ("@ai Triage focus on auth", "focus on auth"),
        ("@ai TRIAGE", ""),
        ("@ai TrIaGe\nsecond line", "\nsecond line"),
    ]:
        r = subprocess.run(["bash", "-euo", "pipefail", "-c", cmd], env={**os.environ, "COMMENT_BODY": body}, capture_output=True, text=True)
        check(f"pipeline-triage-agent: strips {body!r} -> {want!r} (got {r.stdout!r})", r.returncode == 0 and r.stdout == want)

# 3. task-verify-build.yaml captures .agent-review-reply.md (capped at 2 KB) before deleting it and passes it to self_review_start
verify_doc = yaml.safe_load(open(os.path.join(root, "tekton/task-verify-build.yaml")))
verify_script = "\n".join(s.get("script", "") for s in verify_doc["spec"]["steps"])
has_helper = "take_review_reply() {" in verify_script
check("task-verify-build: defines take_review_reply helper", has_helper)
if has_helper:
    i = verify_script.index("take_review_reply() {")
    helper_src = verify_script[i:verify_script.index("\n}\n", i) + 3]
    with tempfile.TemporaryDirectory() as tmp:
        repo_dir = os.path.join(tmp, "repo")
        out_dir = os.path.join(tmp, "out")
        os.makedirs(repo_dir); os.makedirs(out_dir)
        payload = "R" * 3000
        open(os.path.join(repo_dir, ".agent-review-reply.md"), "w").write(payload)
        r = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", helper_src + "\ntake_review_reply"],
            cwd=repo_dir, env={**os.environ, "OUT": out_dir}, capture_output=True, text=True,
        )
        saved_path = os.path.join(out_dir, "review-reply.md")
        saved = open(saved_path).read() if os.path.exists(saved_path) else ""
        check("task-verify-build: take_review_reply copies .agent-review-reply.md capped at 2048 bytes and deletes source",
              r.returncode == 0 and not os.path.exists(os.path.join(repo_dir, ".agent-review-reply.md")) and saved == payload[:2048])
        # When no reply is written in the next round, stale review-reply.md is cleared
        r2 = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", helper_src + "\ntake_review_reply"],
            cwd=repo_dir, env={**os.environ, "OUT": out_dir}, capture_output=True, text=True,
        )
        check("task-verify-build: take_review_reply clears stale review-reply.md when absent",
              r2.returncode == 0 and not os.path.exists(saved_path))

# Both fix paths invoke take_review_reply and no raw rm -f deletes .agent-review-reply.md outside take_review_reply
body_without_helper = verify_script.replace(verify_script[verify_script.index("take_review_reply() {"):verify_script.index("\n}\n", verify_script.index("take_review_reply() {")) + 3], "") if has_helper else verify_script
check("task-verify-build: both fix rounds invoke take_review_reply", len(re.findall(r"(?m)^\s*take_review_reply\b", body_without_helper)) >= 2)
check("task-verify-build: no uncaptured rm -f of .agent-review-reply.md", not re.search(r"rm\s+-f[^\n]*\.agent-review-reply\.md", body_without_helper))

# self_review_start consumes $OUT/review-reply.md into previous before removing it
sr_start = verify_script.index("self_review_start() {")
sr_end = verify_script.index("\n}\n", sr_start) + 3
sr_src = verify_script[sr_start:sr_end]
read_m = re.search(r'review-reply\.md', sr_src)
rm_m = re.search(r'rm\s+-f[^\n]*review-reply\.md', sr_src)
check("task-verify-build: self_review_start reads $OUT/review-reply.md into previous before removing it",
      bool(read_m and rm_m and read_m.start() < rm_m.start() and "The author's reply to the earlier remarks:" in sr_src))

print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
PY
