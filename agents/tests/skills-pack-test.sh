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
