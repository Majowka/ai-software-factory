#!/usr/bin/env bash
# Test of the permissions of the agents (opencode.json, opencode-isolated.json, claude-settings.json in the agent-config ConfigMap):
# printing a source file through the shell stays refused, filters and pipelines of harmless reads stay allowed. A refused part
# refuses a whole compound command, so a rule broader than needed costs the agent a turn (mm runs 6964, 6878, 6702, 6966).
# The matching is that of both tools: `*` matches any characters, a rule matches one simple command (split at ; && || |).
# Needs python3 with yaml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 - "$repo_root/agents/configmap-agent-config.yaml" <<'PY'
import sys, re, json, yaml
d = yaml.safe_load(open(sys.argv[1]))["data"]

def rx(p):
    return re.compile("^" + ".*".join(re.escape(x) for x in p.split("*")) + "$")

def split(cmd):
    return [c.strip() for c in re.split(r"&&|\|\||;|\|", cmd) if c.strip()]

oc = {k: json.loads(d[k])["permission"]["bash"] for k in ("opencode.json", "opencode-isolated.json")}
cl = json.loads(d["claude-settings.json"])["permissions"]
cl_deny = [re.fullmatch(r"Bash\((.*)\)", x).group(1) for x in cl["deny"] if x.startswith("Bash(")]

def oc_denied(rules, cmd):
    verdict = None  # the last matching rule wins
    for p, v in rules.items():
        if rx(p).match(cmd):
            verdict = v
    return verdict == "deny"

def cl_denied(cmd):
    return any(rx(p.replace(":*", " *") if p.endswith(":*") else p).match(cmd) for p in cl_deny)

allowed = [
    "grep -rn Foo . | head -n 20",
    "grep -n 'def foo' app/x.py; ls app | head",
    "git log --oneline | head -5",
    "sed -n '1,20p' README.md",
    "sed -n 1,5p run.log | head",
    "grep -n Foo a.go | sed -n 1,3p",
    "nl notes.txt",
    "cat README.md | head -20",
    "go test ./... 2>&1 | tail -n 40",
    "sed -n 1,5p x.json",
    "sed -i 's/a/b/' x.py",
]
denied = [
    "sed -n 1,20p main.go",
    "sed -n '5,9p' app/x.py && grep -n y app/x.py",
    "nl a.ts",
    "cat a.go | head",
    "head -n 5 a.tsx",
    "tail -n 5 a.js",
    "sed -n 1,20p main.go 2>&1",
    "nl a.py > /dev/null",
    "git commit -m x",
    "git push origin main",
    "gh pr list",
]
# Claude Code only: no Monitor / background waiting (the agent lost ~10 min to it in mm run 6747)
for tool in ("Monitor", "TaskOutput", "TaskStop"):
    assert tool in cl["deny"], f"claude-settings.json: {tool} not denied"
env = json.loads(d["claude-settings.json"])["env"]
assert env.get("CLAUDE_CODE_DISABLE_BACKGROUND_TASKS") == "1", "background tasks not disabled in claude-settings.json env"
assert "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1" in d["agent-run.sh"], "run_claude does not set CLAUDE_CODE_DISABLE_BACKGROUND_TASKS"
for cmd in ("sleep 240", "go test ./... && sleep 5"):
    if re.match(r"(git|gh)\b", cmd):
        assert any(cl_denied(c) for c in split(cmd)), f"claude-settings.json: allowed {cmd!r}"
# Claude Code matches a wildcard rule against segments of the command cut at | only (checked with 2.1.335 and a mock API): `cat *.go`
# refused a whole heredoc `cat >> x.go <<EOF ... EOF; grep ... y.go` and `head -20; grep ... *.go | head`, with no reason given.
# Source prints are refused by the PreToolUse hook instead (tested below), so no such rule may be in the Claude deny list.
assert not [x for x in cl_deny if re.match(r"(cat|head|tail|nl|sed)\b", x)], cl_deny
for cmd in allowed:
    for name, rules in oc.items():
        assert not any(oc_denied(rules, c) for c in split(cmd)), f"{name}: refused {cmd!r}"
for cmd in denied:
    for name, rules in oc.items():
        assert any(oc_denied(rules, c) for c in split(cmd)), f"{name}: allowed {cmd!r}"
    if re.match(r"(git|gh)\b", cmd):
        assert any(cl_denied(c) for c in split(cmd)), f"claude-settings.json: allowed {cmd!r}"
# Claude Code matches a wildcard rule against segments of the command cut at | only (checked with 2.1.335 and a mock API): `cat *.go`
# refused a whole heredoc `cat >> x.go <<EOF ... EOF; grep ... y.go` and `head -20; grep ... *.go | head`, with no reason given.
# Source prints are refused by the PreToolUse hook instead (tested below), so no such rule may be in the Claude deny list.
assert not [x for x in cl_deny if re.match(r"(cat|head|tail|nl|sed)\b", x)], cl_deny
print("ok: source printing refused, filters and pipelines allowed (opencode, opencode-isolated, claude)")
PY

# --- the PreToolUse hook: a refusal with a reason the agent reads, for the exact commands of mm run issue-comment-agent-7373652504 ---
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$w" <<'PY'
import sys, json, yaml
d = yaml.safe_load(open(sys.argv[1]))["data"]
open(sys.argv[2] + "/hook.sh", "w").write(d["deny-source-print.sh"])
h = json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"][0]
assert h["matcher"] == "Bash" and h["hooks"][0]["command"] == "bash /config/deny-source-print.sh", h
PY
hook() { jq -cn --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}}' | bash "$w/hook.sh"; }
refused() { out="$(hook "$1")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'Read tool' || { echo "FAIL: not refused with a reason: $1" >&2; exit 1; }; }
passes() { [ -z "$(hook "$1")" ] || { echo "FAIL: refused: $1" >&2; exit 1; }; }
refused 'cd bridge-go && grep -n "HeartbeatData" -r internal | head -20; grep -n x go.mod | head; cat internal/contractfixture/contractfixture.go | head -150; grep -n "x/sys" go.mod'
refused "$(printf "python3 - <<'EOF'\nprint(1)\nEOF\nsed -n 1,30p client_test.go")"
refused "sed -n 1,5p 'main.go'"
refused 'tail -n 20 app/x.ts 2>&1'
refused 'cat internal/a.go 2>/dev/null | head'
passes 'grep -rn Foo . --include=*.go | head -20; ls | head'
passes 'sed -n 1,5p run.log | head; cat README.md | head -20; cat data.json'
passes "$(printf "cat > foo.py <<'EOF'\nprint(1)\nEOF")"
passes 'cat a.txt > out.go'
passes "$(printf "cat > internal/router.go <<'EOF'\npackage x\ncat internal/a.go\nhead -n 3 b.go\nEOF")"
passes "$(printf "python3 - <<-EOF\n\tcat a.py\n\tEOF\ngrep -rn Route internal --include=*.go | head -50")"
refused "$(printf "cat > r.go <<'EOF'\npackage x\nEOF\nsed -n 1,30p client_test.go")"
refused "$(printf "cat <<< foo\ncat internal/a.go")"
refused "$(printf "echo \$((1 << n))\ncat internal/a.go")"
refused "$(printf "cat > r.go <<'EOF'\npackage x\ncat internal/a.go")"
passes 'go test ./... 2>&1 | tail -n 40'
passes "$(printf "python3 - <<'EOF'\nimport json\nprint(json.load(open('a.json')))\nEOF")"
echo "ok: the hook refuses source printing with a reason, anything else passes through"
