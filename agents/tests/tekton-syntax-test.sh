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
case "$out" in CHECKED*) echo "ok   bash -n passes on ${out#CHECKED } embedded scripts"; exit 0 ;; esac
echo "FAIL"; echo "$out"; exit 1
