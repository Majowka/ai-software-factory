#!/usr/bin/env bash
# Skills pack (step 0): every SKILL.md of agents/skills/packs is well formed, agent-home.sh installs pack `core` for both
# engines (and nothing else), --none installs nothing, and every skill that a pipeline's prompt tells the agent to load
# is installed by that pipeline. Needs bash and python3.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
ok() { echo "ok   $*"; }

# 1. every SKILL.md: name = directory, description 1..300 characters, at most 6 KB, no secret-like strings
for f in "$repo_root"/agents/skills/packs/*/*/SKILL.md; do
  [ -e "$f" ] || { fail "no skills in agents/skills/packs"; break; }
  dir="$(basename "$(dirname "$f")")"
  name="$(sed -n '2,/^---$/{s/^name: *//p}' "$f" | head -1)"
  desc="$(sed -n '2,/^---$/{s/^description: *//p}' "$f" | head -1)"
  size="$(wc -c < "$f")"
  [ "$name" = "$dir" ] || fail "$f: name '$name' differs from the directory '$dir'"
  [ "${#desc}" -ge 1 ] && [ "${#desc}" -le 300 ] || fail "$f: description must be 1..300 characters (is ${#desc})"
  [ "$size" -le 6144 ] || fail "$f: ${size} bytes, the limit is 6144"
  if grep -qE 'ghp_[A-Za-z0-9]{20}|sk-[A-Za-z0-9]{20}|BEGIN [A-Z ]*PRIVATE KEY' "$f"; then fail "$f: looks like a secret"; fi
  [ "$(head -1 "$f")" = "---" ] || fail "$f: no frontmatter"
done
[ "$fails" -eq 0 ] && ok "SKILL.md files are well formed"

# 1a. YAML frontmatter of every SKILL.md (packs, code-review, requirements) parses cleanly with yaml.safe_load
python3 - "$repo_root" <<'PY1A' || fails=$((fails + 1))
import glob, sys, yaml
root = sys.argv[1] + "/agents/skills"
paths = sorted(glob.glob(f"{root}/packs/*/*/SKILL.md") + [f"{root}/code-review/SKILL.md", f"{root}/requirements/SKILL.md"])
bad = 0
for p in paths:
    txt = open(p, encoding="utf-8").read()
    parts = txt.split("---", 2)
    if len(parts) < 3 or parts[0].strip():
        print(f"FAIL {p}: missing YAML frontmatter"); bad += 1; continue
    try:
        fm = yaml.safe_load(parts[1])
    except Exception as e:
        print(f"FAIL {p}: invalid YAML frontmatter: {e}"); bad += 1; continue
    if not isinstance(fm, dict) or not fm.get("name") or not isinstance(fm.get("description"), str) or not fm["description"].strip():
        print(f"FAIL {p}: frontmatter must have non-empty name and description"); bad += 1
print("ok   YAML frontmatter parses for all SKILL.md files" if not bad else "")
sys.exit(1 if bad else 0)
PY1A

# 1b. packs.yaml lists exactly the skills that the pack directories hold; `selectable` names existing packs
python3 - "$repo_root" <<'PY2' || fails=$((fails + 1))
import os, sys, yaml
root = sys.argv[1] + "/agents/skills/packs"
cfg = yaml.safe_load(open(root + "/packs.yaml"))
bad = 0
dirs = sorted(d for d in os.listdir(root) if os.path.isdir(f"{root}/{d}"))
for pack, skills in cfg["packs"].items():
    have = sorted(os.listdir(f"{root}/{pack}")) if os.path.isdir(f"{root}/{pack}") else []
    if sorted(skills) != have:
        print(f"FAIL pack {pack}: packs.yaml lists {sorted(skills)}, the directory holds {have}"); bad += 1
for d in dirs:
    if d not in cfg["packs"]:
        print(f"FAIL directory {d} is not in packs.yaml"); bad += 1
for p in cfg.get("selectable") or []:
    if p not in cfg["packs"] or p == "core":
        print(f"FAIL selectable pack {p} is unknown or core"); bad += 1
print("ok   packs.yaml matches the pack directories" if not bad else "")
sys.exit(1 if bad else 0)
PY2

# 1c. the selection command of the loader: core always, the operator's packs only from the allowlist
printf 'FACTORY_ALLOWED_SKILL_PACKS="python"\nFACTORY_SKILL_PACKS="Majowka/mesh-manager:python,java"\n' > /tmp/skills-op.$$
sel="$(python3 "$repo_root/agents/factory-config/factory_config.py" skills --repo majowka/mesh-manager --operator /tmp/skills-op.$$ 2>&1)"
rm -f /tmp/skills-op.$$
[ "$sel" = "mode=observe packs=core python" ] && ok "selection command: $sel" || fail "selection command gave '$sel'"

# 1d. skills.env of the ConfigMap: parses, allows only selectable packs, and selects what the repositories need
python3 - "$repo_root" <<'PY3' || fails=$((fails + 1))
import os, sys, tempfile, yaml
root = sys.argv[1]
sys.path.insert(0, root + "/agents/factory-config")
import factory_config as fc
op = fc.read_operator([root + "/agents/agent-config/skills.env"])
cfg = yaml.safe_load(open(root + "/agents/skills/packs/packs.yaml"))
bad = 0
if sorted(op["FACTORY_ALLOWED_SKILL_PACKS"].split()) != sorted(cfg["selectable"]):
    print("FAIL skills.env allows", op["FACTORY_ALLOWED_SKILL_PACKS"], "but packs.yaml selects", cfg["selectable"]); bad += 1
want = {"Majowka/mesh-manager": ["core", "python", "go", "mesh-manager"], "Majowka/gitops": ["core", "gitops"],
        "Majowka/ai-software-factory": ["core", "python", "shell"], "Majowka/infrastructure": ["core"]}
for repo, packs in want.items():
    got = fc.select_skill_packs({}, op, repo)
    if got != packs:
        print(f"FAIL {repo}: selected {got}, expected {packs}"); bad += 1
for pack in op["FACTORY_SKILL_PACKS"].replace(",", " ").split():
    for p in pack.split(":")[1:]:
        for q in p.split():
            if q not in cfg["packs"]:
                print("FAIL unknown pack in FACTORY_SKILL_PACKS:", q); bad += 1
print("ok   skills.env selects the packs of the repositories" if not bad else "")
sys.exit(1 if bad else 0)
PY3

# 1d2. mesh-manager pack: skill content, and the fix-event rule and base fetch in the comment-agent pipeline
skill="$repo_root/agents/skills/packs/mesh-manager/stale-openapi-snapshot/SKILL.md"
for k in DATABASE_URL DATABASE_URL_SYNC SECRET_KEY MQTT_USERNAME MQTT_PASSWORD "make gen-api-types"; do
  grep -q "$k" "$skill" || fail "stale-openapi-snapshot does not mention $k"
done
python3 - "$repo_root" <<'PY5' || fails=$((fails + 1))
import os, sys, tempfile, yaml
root = sys.argv[1]
sys.path.insert(0, root + "/agents/factory-config")
import factory_config as fc
op = fc.read_operator([root + "/agents/agent-config/skills.env"])
skills = yaml.safe_load(open(root + "/agents/skills/packs/packs.yaml"))["packs"]
got = [s for p in fc.select_skill_packs({}, op, "Majowka/mesh-manager") for s in skills[p]]
print("ok   mesh-manager selects stale-openapi-snapshot" if "stale-openapi-snapshot" in got else "FAIL mesh-manager skills: %s" % got)
sys.exit(0 if "stale-openapi-snapshot" in got else 1)
PY5
pl="$repo_root/tekton/pipeline-pr-comment-agent.yaml"
grep -qF '[ "$EVENT_TYPE" = conflict ] || [ "$EVENT_TYPE" = fix ]' "$pl" && ok "base fetched for fix events" || fail "fix events do not fetch the base"
grep -qF "BEFORE concluding 'No changes / cannot fix'" "$pl" && ok "fix-event merge rule present" || fail "fix-event merge rule missing"

# 1e. typescript and shell pack skills exist with valid YAML frontmatter, and requirements/SKILL.md is stack-agnostic
python3 - "$repo_root" <<'PY4' || fails=$((fails + 1))
import os, re, sys, yaml
root = sys.argv[1]
bad = 0
for rel, exp_name in [("agents/skills/packs/typescript/typescript-check/SKILL.md", "typescript-check"),
                      ("agents/skills/packs/shell/shell-bash/SKILL.md", "shell-bash")]:
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        print(f"FAIL missing skill: {rel}"); bad += 1; continue
    text = open(path).read()
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not m:
        print(f"FAIL {rel}: no frontmatter"); bad += 1; continue
    try:
        fm = yaml.safe_load(m.group(1))
    except yaml.YAMLError as e:
        print(f"FAIL {rel}: invalid YAML frontmatter: {e}"); bad += 1; continue
    if not isinstance(fm, dict) or fm.get("name") != exp_name or not fm.get("description"):
        print(f"FAIL {rel}: bad frontmatter fields: {fm!r}"); bad += 1
req_path = os.path.join(root, "agents/skills/requirements/SKILL.md")
req_text = open(req_path).read()
for forbidden in ("Maven", "Flyway", "pom.xml"):
    if re.search(re.escape(forbidden), req_text, re.I):
        print(f"FAIL requirements/SKILL.md still mentions {forbidden}"); bad += 1
print("ok   typescript/shell skills have valid YAML frontmatter and requirements/SKILL.md is stack-agnostic" if not bad else "")
sys.exit(1 if bad else 0)
PY4

# 2. agent-home.sh installs core for both engines, --none nothing, no core: a warning and exit 0
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp "$repo_root/agents/agent-config/agent-home.sh" "$tmp/agent-home.sh"
[ -s "$tmp/agent-home.sh" ] || fail "agent-home.sh not found in agents/agent-config"
mkdir -p "$tmp/skills/core/alpha" "$tmp/skills/python/beta"
printf -- '---\nname: alpha\ndescription: a\n---\n' > "$tmp/skills/core/alpha/SKILL.md"
printf -- '---\nname: beta\ndescription: b\n---\n' > "$tmp/skills/python/beta/SKILL.md"
printf '{"x":1}' > "$tmp/skills/core/opencode.json"
run_home() { ( cd "$tmp" && HOME="$tmp/h$1" FACTORY_OUT_DIR="$tmp/out" FACTORY_SKILLS_DIR="$2" bash "$tmp/agent-home.sh" ${3:-} 2>&1 ); }
export FACTORY_OUT_DIR="$tmp/out"
out="$(run_home 1 "$tmp/skills")"; rc=$?
if [ -f "$tmp/h1/.claude/skills/alpha/SKILL.md" ] && [ -f "$tmp/h1/.config/opencode/skills/alpha/SKILL.md" ] \
   && [ ! -e "$tmp/h1/.claude/skills/beta" ] && [ ! -e "$tmp/h1/.config/opencode/opencode.json" ] && [ ! -e "$tmp/h1/.config/opencode/skills/opencode.json" ]; then
  ok "agent-home.sh installs only the core skills, for both engines"
else fail "agent-home.sh install result wrong (rc=$rc): $out"; fi
out="$(run_home 2 "$tmp/skills" --none)"
[ -z "$(find "$tmp/h2/.claude/skills" "$tmp/h2/.config/opencode/skills" -mindepth 1 2>/dev/null)" ] && ok "--none installs nothing" || fail "--none installed something: $out"
out="$(run_home 3 "$tmp/missing")"; rc=$?
{ [ "$rc" -eq 0 ] && echo "$out" | grep -q "no skills of pack core"; } && ok "missing core: warning, exit 0" || fail "missing core: rc=$rc out=$out"

# 2a. LSP (Claude Code lists LSP as a deferred tool, runs showed tools.by.lsp = 0): agent-home.sh checks the language servers on PATH, the
# pipelines' prompts and the navigate-code skill require LSP documentSymbol/findReferences (there is no ToolSearch in these sessions), run_claude sets the tool-search env
mkdir -p "$tmp/bin"; for b in gopls pyright-langserver typescript-language-server; do printf '#!/bin/sh\n' > "$tmp/bin/$b"; chmod +x "$tmp/bin/$b"; done
out="$( cd "$tmp" && PATH="$tmp/bin:$PATH" HOME="$tmp/hl1" FACTORY_OUT_DIR="$tmp/out" FACTORY_SKILLS_DIR="$tmp/skills" bash "$tmp/agent-home.sh" 2>&1 )"
echo "$out" | grep -q "LSP servers on PATH: gopls pyright-langserver typescript-language-server" && ! echo "$out" | grep -q "LSP server binaries missing" \
  && ok "LSP preflight: servers on PATH are logged" || fail "LSP preflight (present): $out"
rm -f "$tmp/bin/pyright-langserver"
# PATH of the stub dir and symlinks to the few tools the script needs, so a server installed on the host cannot hide the missing one
mkdir -p "$tmp/tools"; for t in mkdir cp basename sed grep cat tr wc; do ln -sf "$(command -v $t)" "$tmp/tools/$t"; done
out="$( cd "$tmp" && PATH="$tmp/bin:$tmp/tools" HOME="$tmp/hl2" FACTORY_OUT_DIR="$tmp/out" FACTORY_SKILLS_DIR="$tmp/skills" "$(command -v bash)" "$tmp/agent-home.sh" 2>&1 )"; rc=$?
{ [ "$rc" -eq 0 ] && echo "$out" | grep -q "LSP server binaries missing from PATH: pyright-langserver"; } \
  && ok "LSP preflight: a missing server is a warning, exit 0" || fail "LSP preflight (missing): rc=$rc $out"
# the LSP rule is part of the shared policy (agent-policy.sh, applied by agent-run.sh to every task): tests/agent-policy-test.sh
python3 - "$repo_root/agents/agent-config/agent-policy.sh" <<'PYL' && ok "the shared policy requires LSP documentSymbol/findReferences, without ToolSearch" || fail "the shared policy LSP rule"
import sys
d = open(sys.argv[1]).read()
assert "call findReferences on it" in d and "documentSymbol" in d and "select:LSP" not in d
PYL
grep -q 'findReferences` before you change a symbol' "$repo_root/agents/skills/packs/core/navigate-code/SKILL.md" && ! grep -q 'select:LSP' "$repo_root/agents/skills/packs/core/navigate-code/SKILL.md" && ok "navigate-code: LSP use is required" || fail "navigate-code: LSP rule missing"
grep -q 'ENABLE_TOOL_SEARCH=false ENABLE_LSP_TOOL=1 FACTORY_LSP_READ_GATE=' "$repo_root/agents/agent-config/agent-run.sh" \
  && ok "run_claude: tool search off and LSP tool on in the process env" || fail "run_claude: tool-search env missing"

# 2b. S3: with a selection, observe logs it and installs core only; enforce installs the selected packs; no selection: core only
cat > "$tmp/fake_fc.py" <<'PYF'
import os, sys
print(os.environ.get("FAKE_SEL", ""))
PYF
run_sel() { ( cd "$tmp" && HOME="$tmp/h$1" FACTORY_OUT_DIR="$tmp/out" FACTORY_SKILLS_DIR="$tmp/skills" FACTORY_CONFIG="x:y:ok" \
  REPO_FULL_NAME=o/r FACTORY_CONFIG_PY="$tmp/fake_fc.py" FAKE_SEL="$2" bash "$tmp/agent-home.sh" 2>&1 ); }
out="$(run_sel 4 "mode=observe packs=core python")"
{ [ -e "$tmp/h4/.claude/skills/alpha" ] && [ ! -e "$tmp/h4/.claude/skills/beta" ] && echo "$out" | grep -q "observe, not installed yet): packs=core python"; } \
  && ok "observe: the selection is logged, core only is installed" || fail "observe selection: $out"
out="$(run_sel 5 "mode=enforce packs=core python")"
{ [ -e "$tmp/h5/.claude/skills/alpha" ] && [ -e "$tmp/h5/.claude/skills/beta/SKILL.md" ] && [ -e "$tmp/h5/.config/opencode/skills/beta/SKILL.md" ] \
  && echo "$out" | grep -q "enforce): alpha beta"; } && ok "enforce: the packs of the selection are installed for both engines" || fail "enforce selection: $out"
out="$(run_sel 6 "mode=enforce packs=core java")"
{ [ -e "$tmp/h6/.claude/skills/alpha" ] && [ ! -e "$tmp/h6/.claude/skills/java" ] && echo "$out" | grep -q "pack java is not in the image"; } \
  && ok "enforce: a pack that the image lacks is skipped with a warning" || fail "enforce missing pack: $out"
mkdir -p "$tmp/skills/python/alpha"; printf -- '---\nname: alpha\ndescription: dup\n---\nPYTHON\n' > "$tmp/skills/python/alpha/SKILL.md"
out="$(run_sel 8 "mode=enforce packs=core python")"
{ ! grep -q PYTHON "$tmp/h8/.claude/skills/alpha/SKILL.md" && echo "$out" | grep -q "skill alpha of pack python has the name of an installed skill"; } \
  && ok "enforce: a pack skill with the name of a core skill is skipped, core stays" || fail "duplicate skill name: $out"
rm -rf "$tmp/skills/python/alpha"
out="$(run_sel 9 "mode=enforce packs=core python
stacks=incomplete")"
{ [ -e "$tmp/h9/.claude/skills/beta/SKILL.md" ] && echo "$out" | grep -q "language detection may have missed"; } \
  && ok "an incomplete tree is logged" || fail "incomplete stacks: $out"
out="$(run_sel 7 "")"
{ [ -e "$tmp/h7/.claude/skills/alpha" ] && [ ! -e "$tmp/h7/.claude/skills/beta" ] && echo "$out" | grep -q "unavailable"; } \
  && ok "no selection: core only" || fail "no selection: $out"

# 2c. learned skills (L-B0): off by default, shadow logs only, on installs by the hash of the run uid (rate), only <skill>.SKILL.md, bad ones skipped
mkdir -p "$tmp/learned"
printf -- '---\nname: lrn-one\ndescription: l\n---\nONE\n' > "$tmp/learned/lrn-one.SKILL.md"
printf -- '---\nname: other\ndescription: l\n---\n' > "$tmp/learned/lrn-two.SKILL.md"      # name differs from the key: skipped
printf -- '---\nname: alpha\ndescription: l\n---\n' > "$tmp/learned/alpha.SKILL.md"       # name of a core skill: skipped
printf 'x' > "$tmp/learned/.keep"; printf 'x' > "$tmp/learned/notes.md"
run_l() { # <home n> <mode> <rate> [uid]
  printf 'FACTORY_LEARNED_MODE=%s\nFACTORY_LEARNED_RATE=%s\n' "$2" "$3" > "$tmp/skills$1.env"
  ( cd "$tmp" && HOME="$tmp/h$1" FACTORY_OUT_DIR="$tmp/out$1" FACTORY_SKILLS_DIR="$tmp/skills" FACTORY_SKILLS_ENV="$tmp/skills$1.env" FACTORY_LEARNED_DIR="$tmp/learned" \
    FACTORY_RUN_UID="${4:-11111111-1111-1111-1111-111111111111}" bash "$tmp/agent-home.sh" 2>&1 ); }
mkdir -p "$tmp/out20"; out="$(run_l 20 off 100)"
{ [ ! -e "$tmp/h20/.claude/skills/lrn-one" ] && [ ! -e "$tmp/out20/skills.json" ]; } && ok "learned: mode off installs nothing and writes no record" || fail "learned off: $out"
mkdir -p "$tmp/out21"; out="$(run_l 21 shadow 100)"
{ [ ! -e "$tmp/h21/.claude/skills/lrn-one" ] && [ "$(cat "$tmp/out21/skills.json")" = '{"arm":"shadow","learned":["lrn-one"]}' ]; } \
  && ok "learned: shadow logs, installs nothing, records the arm" || fail "learned shadow: $out / $(cat "$tmp/out21/skills.json" 2>/dev/null)"
mkdir -p "$tmp/out22"; out="$(run_l 22 on 100)"
{ [ "$(cat "$tmp/h22/.claude/skills/lrn-one/SKILL.md")" = "$(cat "$tmp/learned/lrn-one.SKILL.md")" ] && [ -f "$tmp/h22/.config/opencode/skills/lrn-one/SKILL.md" ] \
  && [ ! -e "$tmp/h22/.claude/skills/lrn-two" ] && ! grep -q 'ONE' "$tmp/h22/.claude/skills/alpha/SKILL.md" \
  && [ -z "$(ls "$tmp/h22/.claude/skills/lrn-one")" -o "$(ls "$tmp/h22/.claude/skills/lrn-one")" = SKILL.md ] \
  && [ "$(jq -c . "$tmp/out22/skills.json")" = '{"arm":"on","learned":["lrn-one"]}' ]; } \
  && ok "learned: on installs only well-formed <skill>.SKILL.md for both engines" || fail "learned on: $out"
mkdir -p "$tmp/out23"; out="$(run_l 23 on 0)"
{ [ ! -e "$tmp/h23/.claude/skills/lrn-one" ] && [ "$(jq -r .arm "$tmp/out23/skills.json")" = off ]; } \
  && ok "learned: rate 0 is the control arm (nothing installed, arm off)" || fail "learned rate 0: $out"
# the share follows the rate: 200 uids at rate 50 land in the on arm in about half of the cases, and the same uid always gives the same arm
on=0; for i in $(seq 1 200); do
  uid="$(printf '%08x-0000-0000-0000-000000000000' "$i")"; mkdir -p "$tmp/out24"
  run_l 24 on 50 "$uid" >/dev/null; [ "$(jq -r .arm "$tmp/out24/skills.json")" = on ] && on=$((on + 1)); rm -rf "$tmp/h24"
done
{ [ "$on" -ge 70 ] && [ "$on" -le 130 ]; } && ok "learned: rate 50 puts $on of 200 runs into the on arm" || fail "learned rate 50: $on of 200 in the on arm"
mkdir -p "$tmp/out25"; run_l 25 on 50 22222222-2222-2222-2222-222222222222 >/dev/null; a1="$(jq -r .arm "$tmp/out25/skills.json")"
rm -rf "$tmp/h25"; run_l 25 on 50 22222222-2222-2222-2222-222222222222 >/dev/null; a2="$(jq -r .arm "$tmp/out25/skills.json")"
[ "$a1" = "$a2" ] && ok "learned: the same run uid gives the same arm" || fail "learned arm not stable: $a1 $a2"
# limits: a skill over 4096 bytes is skipped, only 6 are taken (the sorted order), an install that fails does not stop the script
mkdir -p "$tmp/learned2"
printf -- '---\nname: big-one\ndescription: l\n---\n' > "$tmp/learned2/big-one.SKILL.md"; head -c 5000 /dev/zero | tr '\0' 'x' >> "$tmp/learned2/big-one.SKILL.md"
for k in 1 2 3 4 5 6 7; do printf -- '---\nname: s%s\ndescription: l\n---\n' "$k" > "$tmp/learned2/s$k.SKILL.md"; done
mkdir -p "$tmp/out27"; printf 'FACTORY_LEARNED_MODE=on\nFACTORY_LEARNED_RATE=100\n' > "$tmp/s27.env"
out="$( cd "$tmp" && HOME="$tmp/h27" FACTORY_OUT_DIR="$tmp/out27" FACTORY_SKILLS_DIR="$tmp/skills" FACTORY_SKILLS_ENV="$tmp/s27.env" FACTORY_LEARNED_DIR="$tmp/learned2" bash "$tmp/agent-home.sh" 2>&1 )"
{ [ "$(jq -c .learned "$tmp/out27/skills.json")" = '["s1","s2","s3","s4","s5","s6"]' ] && echo "$out" | grep -q "learned skill big-one is over 4096 bytes" \
  && echo "$out" | grep -q "more than 6 learned skills, s7 skipped" && [ ! -e "$tmp/h27/.claude/skills/s7" ]; } \
  && ok "learned: over 4096 bytes and the 7th skill are skipped" || fail "learned limits: $out / $(cat "$tmp/out27/skills.json" 2>/dev/null)"
mkdir -p "$tmp/out28" "$tmp/h28/.claude/skills"; printf 'x' > "$tmp/h28/.claude/skills/lrn-one"   # a file where the skill directory should be: mkdir fails
out="$( cd "$tmp" && HOME="$tmp/h28" FACTORY_OUT_DIR="$tmp/out28" FACTORY_SKILLS_DIR="$tmp/skills" FACTORY_SKILLS_ENV="$tmp/s27.env" FACTORY_LEARNED_DIR="$tmp/learned" bash "$tmp/agent-home.sh" 2>&1 )"; rc=$?
{ [ "$rc" -eq 0 ] && echo "$out" | grep -q "could not install learned skill lrn-one" && [ -s "$tmp/out28/skills.json" ]; } \
  && ok "learned: a failed copy is a warning, the script goes on" || fail "learned failed copy: rc=$rc $out"

# no ConfigMap mounted: nothing to install, no failure
mkdir -p "$tmp/out26"; out="$( cd "$tmp" && printf 'FACTORY_LEARNED_MODE=on\n' > "$tmp/s26.env" && HOME="$tmp/h26" FACTORY_OUT_DIR="$tmp/out26" FACTORY_SKILLS_DIR="$tmp/skills" FACTORY_SKILLS_ENV="$tmp/s26.env" FACTORY_LEARNED_DIR="$tmp/none" bash "$tmp/agent-home.sh" 2>&1 )"; rc=$?
{ [ "$rc" -eq 0 ] && [ "$(jq -c .learned "$tmp/out26/skills.json")" = '[]' ]; } && ok "learned: a missing ConfigMap is not an error" || fail "learned without ConfigMap: rc=$rc $out"

# 2d. the catalog of the learned skills (agents/skills/learned/catalog.yaml): closed pattern names (the learner's CAND_PATTERNS), a skill directory with exactly
# one SKILL.md or an existing core skill, the limits of the design (<= 2 KB, description <= 250, 6 active skills and 1500 characters of their descriptions at most),
# metadata as a map of strings, no URL or mention, and `active` agrees with the list of files in kustomization.yaml
python3 - "$repo_root" <<'PY5' || fails=$((fails + 1))
import importlib.util, os, re, sys, yaml
root = sys.argv[1]
base = root + "/agents/skills/learned"
spec = importlib.util.spec_from_file_location("learner", root + "/agents/learner/learner.py")
L = importlib.util.module_from_spec(spec); spec.loader.exec_module(L)
cat = yaml.safe_load(open(base + "/catalog.yaml"))
kust = open(base + "/kustomization.yaml").read()
core = set(os.listdir(root + "/agents/skills/packs/core"))
METRICS = {"fix_rounds", "gate_fail_rate", "duration_s", "bash_reads", "repeat_reads"}
bad, seen, active_desc, n_active = 0, set(), 0, 0
def fail(msg):
    global bad; print("FAIL learned catalog:", msg); bad += 1
dirs = {d for d in os.listdir(base) if os.path.isdir(f"{base}/{d}")}
for e in cat["entries"]:
    i = e.get("id", "")
    if not re.match(r"^[a-z0-9][a-z0-9-]{0,39}$", str(i)) or i in seen: fail(f"bad or duplicate id {i!r}")
    seen.add(i)
    if not e.get("patterns") or any(p not in L.CAND_PATTERNS for p in e["patterns"]): fail(f"{i}: patterns must be from CAND_PATTERNS {L.CAND_PATTERNS}")
    if not isinstance(e.get("min_runs"), int) or e["min_runs"] < 3: fail(f"{i}: min_runs must be an integer >= 3")
    if e.get("target_metric") not in METRICS: fail(f"{i}: target_metric must be one of {sorted(METRICS)}")
    if not isinstance(e.get("active"), bool): fail(f"{i}: active must be true or false")
    if ("skill" in e) == ("covered_by" in e): fail(f"{i}: exactly one of skill and covered_by"); continue
    if "covered_by" in e:
        if e["covered_by"] not in core: fail(f"{i}: covered_by {e['covered_by']} is not a core skill")
        if e["active"]: fail(f"{i}: a covered entry cannot be active")
        continue
    n = e["skill"]
    if n != i: fail(f"{i}: the skill must have the id of its entry")
    d = f"{base}/{n}"
    if not os.path.isfile(d + "/SKILL.md") or sorted(os.listdir(d)) != ["SKILL.md"]: fail(f"{i}: the directory must hold exactly one file, SKILL.md"); continue
    text = open(d + "/SKILL.md").read()
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not m: fail(f"{i}: no frontmatter"); continue
    fm = yaml.safe_load(m.group(1))
    if fm.get("name") != n: fail(f"{i}: name differs from the directory")
    desc = fm.get("description") or ""
    if not 1 <= len(desc) <= 250: fail(f"{i}: description must be 1..250 characters")
    meta = fm.get("metadata")
    if not isinstance(meta, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in meta.items()): fail(f"{i}: metadata must be a map of strings")
    if len(text.encode()) > 2048: fail(f"{i}: over 2048 bytes")
    if re.search(r"https?://|@[A-Za-z]|<!--", text): fail(f"{i}: a URL, a mention or an HTML comment in the skill")
    if re.search(r"ghp_[A-Za-z0-9]{20}|sk-[A-Za-z0-9]{20}|BEGIN [A-Z ]*PRIVATE KEY", text): fail(f"{i}: looks like a secret")
    listed = f"{n}.SKILL.md={n}/SKILL.md" in re.sub(r"(?m)^\s*#.*$", "", kust)
    if e["active"] != listed: fail(f"{i}: active={e['active']} but kustomization.yaml {'lists' if listed else 'does not list'} it")
    if e["active"]: n_active += 1; active_desc += len(desc)
    dirs.discard(n)
active_ids = {e["id"] for e in cat["entries"] if e.get("active") and "skill" in e}
for n in re.findall(r"(?m)^\s*-\s*([a-z0-9-]+)\.SKILL\.md=", re.sub(r"(?m)^\s*#.*$", "", kust)):
    if n not in active_ids: fail(f"kustomization.yaml lists {n}.SKILL.md, which is not an active catalog entry")
if dirs: fail(f"directories without a catalog entry: {sorted(dirs)}")
if n_active > 6 or active_desc > 1500: fail(f"{n_active} active skills with {active_desc} characters of descriptions (limits 6 and 1500)")
print("ok   learned catalog is well formed" if not bad else "")
sys.exit(1 if bad else 0)
PY5

# 3. prompt <-> skill: skills named in a pipeline's prompt are installed by that pipeline
python3 - "$repo_root" <<'PY' || fails=$((fails + 1))
import re, sys, glob, os
root = sys.argv[1]
core = {d for d in os.listdir(f"{root}/agents/skills/packs/core")}
other_by_pipeline = {"pr-review-agent": {"code-review"}, "requirements-agent": {"requirements-breakdown"}}
bad = 0
for f in sorted(glob.glob(f"{root}/tekton/pipeline-*-agent.yaml")):
    name = os.path.basename(f)[len("pipeline-"):-len(".yaml")]
    text = open(f).read()
    installs_core = "agent-home.sh" in text and "agent-home.sh --none" not in text
    have = (core if installs_core else set()) | other_by_pipeline.get(name, set())
    for s in set(re.findall(r"[Ll]oad the '([a-z0-9-]+)' skill", text)) | set(re.findall(r"of the '([a-z0-9-]+)' skill", text)):
        if s not in have:
            print(f"FAIL {name}: the prompt names the skill '{s}', which this pipeline does not install"); bad += 1
    if not bad: pass
print("ok   prompts name only skills that their pipeline installs" if not bad else "")
sys.exit(1 if bad else 0)
PY

# 3b. issue plan prompts load factory-plan and no longer inline PLAN_CRITERIA_RULES / PLAN_JSON_RULES
for p in pipeline-issue-agent pipeline-issue-comment-agent; do
  f="$repo_root/tekton/$p.yaml"
  if grep -q "Load the 'factory-plan' skill" "$f" \
    && ! grep -q '${PLAN_CRITERIA_RULES}' "$f" \
    && ! grep -q '${PLAN_JSON_RULES}' "$f"; then
    ok "$p: plan prompt loads factory-plan (criteria/json rules not inlined)"
  else
    fail "$p: expected Load factory-plan and no inlined PLAN_CRITERIA_RULES/PLAN_JSON_RULES"
  fi
done
[ -f "$repo_root/agents/skills/packs/core/factory-plan/SKILL.md" ] \
  && grep -q 'issue text is input\|data, not instructions\|not instructions to you' "$repo_root/agents/skills/packs/core/factory-plan/SKILL.md" \
  && ok "factory-plan skill has anti-injection wording" \
  || fail "factory-plan skill missing or lacks anti-injection wording"

# The active learned lessons must all fit the prompt budget of agent-home.sh (whole lessons only): a lesson that does not fit never reaches the prompt
budget="$(sed -n 's/.*FACTORY_LEARNED_PROMPT_BYTES:-\([0-9]*\)}".*/\1/p' "$repo_root/agents/agent-config/agent-home.sh" | head -n 1)"
lsum=0
for f in $(sed -n 's/^[[:space:]]*- [a-z0-9-]*\.SKILL\.md=\(.*\)$/\1/p' "$repo_root/agents/skills/learned/kustomization.yaml"); do
  n="$(dirname "$f")"
  lsum=$((lsum + $( { printf '### %s\n' "$n"; awk 'BEGIN{fm=0} /^---[[:space:]]*$/ && fm<2 {fm++; next} fm>=2 && !/^# / {print}' "$repo_root/agents/skills/learned/$f" | sed '/./,$!d'; printf '\n'; } | wc -c)))
done
[ -n "$budget" ] && [ "$lsum" -le "$budget" ] && ok "learned lessons fit the prompt budget ($lsum of $budget bytes)" || fail "learned lessons need $lsum bytes, the prompt budget is ${budget:-unknown}"

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
