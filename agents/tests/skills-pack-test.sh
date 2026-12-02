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
env = next(d["data"]["skills.env"] for d in yaml.safe_load_all(open(root + "/agents/configmap-agent-config.yaml"))
           if d and "skills.env" in (d.get("data") or {}))
with tempfile.NamedTemporaryFile("w", suffix=".env", delete=False) as f:
    f.write(env)
op = fc.read_operator([f.name]); os.unlink(f.name)
cfg = yaml.safe_load(open(root + "/agents/skills/packs/packs.yaml"))
bad = 0
if sorted(op["FACTORY_ALLOWED_SKILL_PACKS"].split()) != sorted(cfg["selectable"]):
    print("FAIL skills.env allows", op["FACTORY_ALLOWED_SKILL_PACKS"], "but packs.yaml selects", cfg["selectable"]); bad += 1
want = {"Majowka/mesh-manager": ["core", "python", "go"], "Majowka/gitops": ["core", "gitops"],
        "Majowka/ai-software-factory": ["core", "python"], "Majowka/infrastructure": ["core"]}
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

# 2. agent-home.sh installs core for both engines, --none nothing, no core: a warning and exit 0
extract_home() {
  python3 - "$repo_root/agents/configmap-agent-config.yaml" <<'PY'
import sys, yaml
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and "agent-home.sh" in (doc.get("data") or {}):
        print(doc["data"]["agent-home.sh"]); break
PY
}
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
extract_home > "$tmp/agent-home.sh"
[ -s "$tmp/agent-home.sh" ] || fail "agent-home.sh not found in configmap-agent-config.yaml"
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
[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
