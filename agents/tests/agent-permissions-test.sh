#!/usr/bin/env bash
# Test of the permissions of the agents (opencode.json, opencode-isolated.json, claude-settings.json in the agent-config ConfigMap):
# printing a source file through the shell stays refused, filters and pipelines of harmless reads stay allowed. A refused part
# refuses a whole compound command, so a rule broader than needed costs the agent a turn (mm runs 6964, 6878, 6702, 6966).
# The matching is that of both tools: `*` matches any characters, a rule matches one simple command (split at ; && || |).
# Needs python3 with yaml.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 - "$repo_root/agents/agent-config" <<'PY'
import os, sys, re, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("opencode.json", "opencode-isolated.json", "claude-settings.json", "agent-run.sh")}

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
    assert any(cl_denied(c) for c in split(cmd)), f"claude-settings.json: allowed {cmd!r}"
# Claude Code matches a wildcard rule against segments of the command cut at | only (checked with 2.1.335 and a mock API): `cat *.go`
# refused a whole heredoc `cat >> x.go <<EOF ... EOF; grep ... y.go` and `head -20; grep ... *.go | head`, with no reason given.
# Tools no factory task uses: a bare name in deny takes the definition out of every request (they were 83% of the tool schema, ~19k tokens per call)
for tool in ("Agent", "CronCreate", "CronDelete", "CronList", "DesignSync", "EnterWorktree", "ExitWorktree", "ListAgents", "NotebookEdit", "ReportFindings", "ScheduleWakeup", "SendMessage", "Workflow"):
    assert tool in cl["deny"], f"claude-settings.json: {tool} not denied"
    assert tool not in cl["allow"], f"claude-settings.json: {tool} allowed and denied"
# Source prints are refused by the PreToolUse hook instead (tested below), so no such rule may be in the Claude deny list.
assert not [x for x in cl_deny if re.match(r"(cat|head|tail|nl|sed)\b", x)], cl_deny
for cmd in allowed:
    for name, rules in oc.items():
        assert not any(oc_denied(rules, c) for c in split(cmd)), f"{name}: refused {cmd!r}"
    assert not any(cl_denied(c) for c in split(cmd)), f"claude-settings.json: refused {cmd!r}"
for cmd in denied:
    for name, rules in oc.items():
        assert any(oc_denied(rules, c) for c in split(cmd)), f"{name}: allowed {cmd!r}"
    if re.match(r"(git|gh)\b", cmd):
        assert any(cl_denied(c) for c in split(cmd)), f"claude-settings.json: allowed {cmd!r}"
print("ok: source printing refused, filters and pipelines allowed (opencode, opencode-isolated, claude)")
PY

# --- the PreToolUse hook: a refusal with a reason the agent reads, for the exact commands of mm run issue-comment-agent-7373652504 ---
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
python3 - "$repo_root/agents/agent-config" "$w" <<'PY'
import os, sys, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("bash-guard.py", "deny-source-print.sh", "claude-settings.json")}
open(sys.argv[2] + "/bash-guard.py", "w").write(d["bash-guard.py"])
open(sys.argv[2] + "/hook.sh", "w").write(d["deny-source-print.sh"].replace("/config/bash-guard.py", sys.argv[2] + "/bash-guard.py"))
h = json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"][0]
assert h["matcher"] == "Bash" and h["hooks"][0]["command"] == "bash /config/deny-source-print.sh", h
PY
hook() { jq -cn --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}}' | bash "$w/hook.sh"; }
# refused: the source print does not run, either the whole command is refused with a reason or the printing part is cut out (cut_out)
refused() { out="$(hook "$1")"; { [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'Read tool'; } \
  || { [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = allow ] && jq -r '.hookSpecificOutput.updatedInput.command' <<<"$out" | grep -q "echo factory: not run, .*Read tool"; } \
  || { echo "FAIL: not refused with a reason: $1 -> $out" >&2; exit 1; }; }
refused_whole() { out="$(hook "$1")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] || { echo "FAIL: not refused whole: $1 -> $out" >&2; exit 1; }; }
passes() { [ -z "$(hook "$1")" ] || { echo "FAIL: refused: $1" >&2; exit 1; }; }
# a command that does more than print a source file runs with only the printing parts replaced by an echo that names the Read tool
cut_out() { out="$(hook "$1")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = allow ] \
  && c="$(jq -r '.hookSpecificOutput.updatedInput.command' <<<"$out")" && grep -q 'Read tool' <<<"$c" && [ "$c" = "$2" ] \
  || { echo "FAIL: not cut out: $1 -> ${c:-$out}" >&2; exit 1; }; }
N="echo factory: not run, printing a source file in bash is refused here, read it with the Read tool or the LSP tool"
cut_out 'cd bridge-go && grep -n "HeartbeatData" -r internal | head -20; grep -n x go.mod | head; cat internal/contractfixture/contractfixture.go | head -150; grep -n "x/sys" go.mod' \
  'cd bridge-go && grep -n "HeartbeatData" -r internal | head -20; grep -n x go.mod | head; '"$N"' | head -150; grep -n "x/sys" go.mod'
cut_out 'grep -n x a.go; head -n 5 a.go; cat x.go' "grep -n x a.go; $N; $N"
cut_out "$(printf "cat > r.go <<'EOF'\npackage x\nEOF\nsed -n 1,30p client_test.go; go vet ./...")" "$(printf "cat > r.go <<'EOF'\npackage x\nEOF\n%s; go vet ./..." "$N")"
# refused whole: nothing else in the command, the part is not found as typed, or it also appears in a heredoc that writes a file
refused_whole 'cat internal/a.go 2>/dev/null'
# a part inside a quoted string (review of #248): the note has no quotes, so the quoting holds; a part that straddles a quote is refused whole
cut_out "bash -c 'grep -n x a.go; cat a.go; ls'" "bash -c 'grep -n x a.go; $N; ls'"
refused_whole "bash -c 'grep -n x a.go; cat a.go'"
refused_whole 'tail -n 20 2>&1 app/x.ts; ls'
refused_whole "$(printf "cat > r.go <<'EOF'\ncat internal/a.go\nEOF\ncat internal/a.go")"
cut_out "$(printf "python3 - <<'EOF'\nprint(1)\nEOF\nsed -n 1,30p client_test.go")" "$(printf "python3 - <<'EOF'\nprint(1)\nEOF\n%s" "$N")"
refused_whole "sed -n 1,5p 'main.go'"
refused_whole 'tail -n 20 app/x.ts 2>&1'
cut_out 'cat internal/a.go 2>/dev/null | head' "$N 2>/dev/null | head"
passes 'grep -rn Foo . --include=*.go | head -20; ls | head'
passes 'sed -n 1,5p run.log | head; cat out.txt | head -20; cat data.csv'
# 2026-12-09: only code of the language servers (go, py, ts, tsx, js) is guarded; config, docs and shell files read through bash cost the same as Read and have no LSP
passes 'cat package.json'; passes 'head -n 20 README.md'; passes 'sed -n 1,5p deploy/values.yaml'; passes 'cat run.sh | head -5'; refused 'cat src/app.js'
passes "$(printf "cat > foo.py <<'EOF'\nprint(1)\nEOF")"
passes 'cat a.txt > out.go'
passes "$(printf "cat > internal/router.go <<'EOF'\npackage x\ncat internal/a.go\nhead -n 3 b.go\nEOF")"
passes "$(printf "python3 - <<-EOF\n\tcat a.py\n\tEOF\ngrep -rn Route internal --include=*.go | head -50")"
refused "$(printf "cat > r.go <<'EOF'\npackage x\nEOF\nsed -n 1,30p client_test.go")"
passes "$(printf "cat /workspace/review-context.md")"
passes "$(printf "cat .git/MERGE_HEAD; git grep -n '^<<<<<<<' | head -3")"
passes "$(printf "cat /workspace/start-sha")"
refused "$(printf "cat <<< foo\ncat internal/a.go")"
refused "$(printf "echo \$((1 << n))\ncat internal/a.go")"
refused "$(printf "cat > r.go <<'EOF'\npackage x\ncat internal/a.go")"
passes 'go test ./... 2>&1 | tail -n 40'
# a heredoc body that is executed or expanded is still checked (review of #241): a shell reads it, an unquoted delimiter expands $( ) and backticks
refused "$(printf "bash <<'EOF'\ncat internal/a.go\nEOF")"
refused "$(printf "sh -s <<EOF\nsed -n 1,5p main.go\nEOF")"
refused "$(printf "cat <<EOF\n\$(cat internal/a.go)\nEOF")"
refused "$(printf "cat <<EOF\n\`head -n 5 b.py\`\nEOF")"
passes "$(printf "cat <<'EOF' > notes.txt\n\$(cat internal/a.go)\nEOF")"
passes "$(printf "cat > x.go <<'EOF'\npackage x\nEOF\nbash run.sh")"
passes "$(printf "cat > source.go <<'EOF'\ncat internal/a.go\nEOF")"
passes "$(printf "cat > sh.py <<'EOF'\nhead -n 3 b.py\nEOF")"
refused "$(printf "cd app && bash <<'EOF'\ncat internal/a.go\nEOF")"
refused "$(printf "cat run.txt | sh <<'EOF'\ncat internal/a.go\nEOF")"
refused "$(printf "/bin/bash <<'EOF'\ncat internal/a.go\nEOF")"
refused "$(printf "env bash <<'EOF'\ncat internal/a.go\nEOF")"
refused "$(printf "exec bash <<'EOF'\ncat internal/a.go\nEOF")"
passes "$(printf "python3 - <<'EOF'\nimport json\nprint(json.load(open('a.json')))\nEOF")"
echo "ok: the hook refuses source printing with a reason, anything else passes through"

# --- corpus of real commands (fixtures/permission-corpus.tsv): the verdict of every layer must match the intent ---
# A rule is matched against each simple command AND against the whole command (`*` also matches newlines; Claude Code cuts at | only): a heredoc
# `cat >> router.go <<EOF ... EOF` was refused whole by `cat *.go` (mm runs of 2026-12-03). Allowed commands must pass every
# layer that applies; refused ones must be refused by the hook (with a reason) and, for layers=all, by the OpenCode rules too.
python3 - "$repo_root/agents/agent-config" "$repo_root/agents/tests/fixtures/permission-corpus.tsv" "$w/hook.sh" <<'CORPUS'
import os, sys, re, json, subprocess
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("opencode.json", "opencode-isolated.json", "claude-settings.json")}
hook = sys.argv[3]

def rx(p):
    return re.compile("^" + ".*".join(re.escape(x) for x in p.split("*")) + "$", re.S)

def parts(cmd, tool):
    # OpenCode cuts a command at ; && || |, Claude Code at | only (checked with a mock API); both also match the whole command
    sep = r"&&|\|\||;|\|" if tool == "opencode" else r"\|"
    return [cmd] + [c.strip() for c in re.split(sep, cmd) if c.strip()]

oc = {k: json.loads(d[k])["permission"]["bash"] for k in ("opencode.json", "opencode-isolated.json")}
cl = json.loads(d["claude-settings.json"])["permissions"]
cl_deny = [re.fullmatch(r"Bash\((.*)\)", x).group(1) for x in cl["deny"] if x.startswith("Bash(")]

def oc_denied(rules, cmd):
    verdict = None
    for p, v in rules.items():
        if rx(p).match(cmd):
            verdict = v
    return verdict == "deny"

def cl_denied(cmd):
    return any(rx(p.replace(":*", " *") if p.endswith(":*") else p).match(cmd) for p in cl_deny)

def hook_outcome(cmd):
    # "deny" (the whole command refused), "cut" (the printing parts replaced by an echo, the rest runs) or "allow"
    out = subprocess.run(["bash", hook], input=json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}}),
                         capture_output=True, text=True).stdout
    if not out:
        return "allow"
    o = json.loads(out)["hookSpecificOutput"]
    if o["permissionDecision"] == "allow" and "echo factory: not run," in o["updatedInput"]["command"]:
        return "cut"
    return o["permissionDecision"]

n = 0
for line in open(sys.argv[2]):
    if line.startswith("#") or not line.strip():
        continue
    expect, layers, cmd, src = line.rstrip("\n").split("\t")
    cmd = cmd.replace("\\n", "\n")
    got = hook_outcome(cmd)
    assert got == expect, f"corpus ({src}): hook gave {got} for {cmd!r}, expected {expect}"
    layer = {"claude rules": any(cl_denied(c) for c in parts(cmd, "claude"))}
    if layers == "all":
        for name, rules in oc.items():
            layer[name] = any(oc_denied(rules, c) for c in parts(cmd, "opencode"))
    for name, denied in layer.items():
        if name == "claude rules" and expect != "allow":
            continue  # Claude Code: the hook is the guard for source printing, its deny rules do not list it
        assert denied == (expect != "allow"), f"corpus ({src}): {name} {'refused' if denied else 'allowed'} {cmd!r}, expected {expect}"
    n += 1
print(f"ok: permission corpus, {n} real commands, hook and rules agree with the intent")
CORPUS

# --- the LSP gate: the first edit of an existing Go/Python/TypeScript file is refused with a reason until the session called LSP ---
python3 - "$repo_root/agents/agent-config" "$w" <<'PY'
import os, sys, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("lsp-gate.sh", "claude-settings.json")}
open(sys.argv[2] + "/lsp-gate.sh", "w").write(d["lsp-gate.sh"])
hooks = json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"]
cmds = {h["matcher"]: h["hooks"][0]["command"] for h in hooks}
assert cmds.get("LSP") == "bash /config/lsp-gate.sh mark", cmds
assert cmds.get("Edit|Write|MultiEdit") == "bash /config/lsp-gate.sh gate", cmds
PY
export FACTORY_LSP_GATE_DIR="$w/gate"
mkdir -p "$w/repo"; for f in a.go b.py c.ts d.tsx e.md f.yaml; do echo x > "$w/repo/$f"; done
git -C "$w/repo" init -q && git -C "$w/repo" add -A    # the gate only guards files that git tracks
gate() { jq -cn --arg s "$1" --arg f "$2" --arg t "${3:-Edit}" '{session_id: $s, tool_name: $t, tool_input: {file_path: $f}}' | bash "$w/lsp-gate.sh" gate; }
mark() { jq -cn --arg s "$1" '{session_id: $s, tool_name: "LSP", tool_input: {operation: "documentSymbol"}}' | bash "$w/lsp-gate.sh" mark; }
g_refused() { out="$(gate "$@")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'Call the LSP tool now' || { echo "FAIL: not refused with a reason: $*" >&2; exit 1; }; }
g_passes() { [ -z "$(gate "$@")" ] || { echo "FAIL: refused: $*" >&2; exit 1; }; }
for f in a.go b.py c.ts d.tsx; do g_refused "s-$f" "$w/repo/$f"; done
g_refused s-w "$w/repo/a.go" Write; g_refused s-m "$w/repo/a.go" MultiEdit
g_passes s-md "$w/repo/e.md"; g_passes s-yaml "$w/repo/f.yaml"
g_passes s-new "$w/repo/new_file.go" Write            # a file that does not exist yet has no symbols
echo x > "$w/repo/made.go"; echo x > "$w/repo/made.py"      # created in this session (not tracked): an Edit of it is not gated
g_passes s-made "$w/repo/made.go" Edit; g_passes s-made "$w/repo/made.py" Edit
mark s-ok; g_passes s-ok "$w/repo/a.go"; g_passes s-ok "$w/repo/b.py"      # after one LSP call (whatever it returned) edits pass
g_refused s-other "$w/repo/a.go"                       # another session is not affected
{ grep -qxF "$w/repo/a.go" "$w/gate/refused-paths" && ! grep -q 'made' "$w/gate/refused-paths"; } || { echo "FAIL: refused-paths wrong: $(cat "$w/gate/refused-paths" 2>&1)" >&2; exit 1; }
g_refused s-cap "$w/repo/a.go"; g_refused s-cap "$w/repo/a.go"; g_passes s-cap "$w/repo/a.go"   # at most two refusals per file
# a batch of parallel edits of different files (haiku sends 3 Edit calls in one message) is refused as a whole, then the session cap of 8 applies
for f in a.go b.py c.ts d.tsx; do g_refused s-batch "$w/repo/$f"; done
for i in 1 2 3 4 5 6; do echo x > "$w/repo/m$i.go"; done
git -C "$w/repo" add -A
for i in 1 2 3 4; do g_refused s-batch "$w/repo/m$i.go"; done        # 8 refusals so far
g_passes s-batch "$w/repo/m5.go"; g_passes s-batch "$w/repo/m6.go"
[ -z "$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$w/repo/a.go" | bash "$w/lsp-gate.sh" gate)" ] || { echo "FAIL: refused without a session id" >&2; exit 1; }
[ -z "$(printf 'not json' | bash "$w/lsp-gate.sh" gate)" ] || { echo "FAIL: refused on bad input" >&2; exit 1; }
echo "ok: the LSP gate refuses the first edit of Go/Python/TypeScript files with a reason, passes after an LSP call, after two refusals per file (8 per session) and on any error"
# the hint: after a Read of a gated file (no LSP call yet) the agent is told once, before it sends edits, that the first edit needs an LSP call
# (canary run issue-comment-agent-7571955298: two parallel edits refused right after two reads, tools.denied 2)
python3 - "$repo_root/agents/agent-config" <<'PYH'
import os, sys, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("claude-settings.json", "agent-policy.sh")}
post = json.loads(d["claude-settings.json"])["hooks"]["PostToolUse"]
assert {h["matcher"]: h["hooks"][0]["command"] for h in post}.get("Read") == "bash /config/lsp-gate.sh hint", post
assert "The edit tool also REFUSES the first edit of an existing Go, Python or TypeScript file" in d["agent-policy.sh"], "the nav prompt does not name the edit gate"
PYH
hint() { jq -cn --arg s "$1" --arg f "$2" '{session_id: $s, tool_name: "Read", tool_input: {file_path: $f}}' | FACTORY_LSP_READ_GATE="${3-1}" bash "$w/lsp-gate.sh" hint; }
h_says() { out="$(hint "$@")"; [ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$out" 2>/dev/null)" = PostToolUse ] && jq -r '.hookSpecificOutput.additionalContext' <<<"$out" | grep -q 'Make one LSP call now' && [ "$(jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$out")" = "" ] || { echo "FAIL: no hint: $* -> $out" >&2; exit 1; }; }
h_quiet() { [ -z "$(hint "$@")" ] || { echo "FAIL: hint where none is due: $*" >&2; exit 1; }; }
h_says h1 "$w/repo/a.go"; h_quiet h1 "$w/repo/b.py"                  # once per session
echo x > "$w/repo/untracked.go"
h_quiet h2 "$w/repo/e.md"; h_quiet h2 "$w/repo/untracked.go"; h_says h2 "$w/repo/c.ts"   # not for docs or untracked files
mark h3; h_quiet h3 "$w/repo/a.go"                                    # not after an LSP call
h_quiet h4 "$w/repo/a.go" ""; h_quiet h4 "$w/repo/a.go" 0         # no LSP tool in the session (review of a pull request): no hint
h_says h4 "$w/repo/a.go" soft                                         # the soft gate keeps it
[ -z "$(printf 'not json' | FACTORY_LSP_READ_GATE=1 bash "$w/lsp-gate.sh" hint)" ] || { echo "FAIL: hint on bad input" >&2; exit 1; }
echo "ok: the LSP hint after a Read of a gated file comes once per session, only before an LSP call, never as a refusal"
# the Read gate: the first Read of a large tracked source file is refused until an LSP call, only where the session has the LSP plugins
python3 - "$repo_root/agents/agent-config" <<'PYR'
import os, sys, json, re
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("claude-settings.json", "agent-run.sh")}
cmds = {h["matcher"]: h["hooks"][0]["command"] for h in json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"]}
assert cmds.get("Read") == "bash /config/read-guard.sh", cmds
assert 'FACTORY_LSP_READ_GATE="$lsp_read_gate"' in d["agent-run.sh"] and 'policy_has "$task" nav && [ -n "$lsp_plugins" ]' in d["agent-run.sh"], "run_claude does not set FACTORY_LSP_READ_GATE from the policy and lsp_plugins"
PYR
seq 1 400 > "$w/repo/big.go"; seq 1 40 > "$w/repo/small.go"; seq 1 400 > "$w/repo/big.md"
mkdir -p "$w/repo/vendor/x" "$w/repo/node_modules/y"; seq 1 400 > "$w/repo/vendor/x/v.go"; seq 1 400 > "$w/repo/types.d.ts"; seq 1 400 > "$w/repo/a.pb.go"
git -C "$w/repo" add -A
rgate() { jq -cn --arg s "$1" --arg f "$2" '{session_id: $s, tool_name: "Read", tool_input: {file_path: $f}}' | FACTORY_LSP_READ_GATE="${3-1}" bash "$w/lsp-gate.sh" read; }
r_refused() { out="$(rgate "$@")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'not allowed here' || { echo "FAIL: read not refused: $*" >&2; exit 1; }; }
r_passes() { [ -z "$(rgate "$@")" ] || { echo "FAIL: read refused: $*" >&2; exit 1; }; }
r_refused r1 "$w/repo/big.go"
rgate_lim() { jq -cn --arg s "$1" --arg f "$2" --argjson l "$3" '{session_id: $s, tool_name: "Read", tool_input: {file_path: $f, offset: 1, limit: $l}}' | FACTORY_LSP_READ_GATE="$4" bash "$w/lsp-gate.sh" read; }
[ -z "$(rgate_lim rs1 "$w/repo/big.go" 100 soft)" ] || { echo "FAIL: soft gate refused a ranged read" >&2; exit 1; }
[ -n "$(rgate_lim rs2 "$w/repo/big.go" 400 soft)" ] || { echo "FAIL: soft gate passed a wide range" >&2; exit 1; }
[ -n "$(rgate_lim rs3 "$w/repo/big.go" 100 1)" ] || { echo "FAIL: hard gate passed a ranged read" >&2; exit 1; }
r_passes rv "$w/repo/vendor/x/v.go"; r_passes rv "$w/repo/types.d.ts"; r_passes rv "$w/repo/a.pb.go"   # vendored, stubs, generated: not gated
r_passes r2 "$w/repo/small.go"; r_passes r2 "$w/repo/big.md"; r_passes r2 "$w/repo/new_file.go"
r_passes r3 "$w/repo/big.go" ""                         # no LSP plugins in the session (review of a pull request): never gated
mark r4; r_passes r4 "$w/repo/big.go"                   # after one LSP call
r_refused r5 "$w/repo/big.go"; r_refused r5 "$w/repo/big.go"; r_passes r5 "$w/repo/big.go"     # two refusals per file
[ ! -e "$w/gate/refused-paths" ] || ! grep -q 'big.go' "$w/gate/refused-paths" || { echo "FAIL: a refused read is in refused-paths" >&2; exit 1; }
echo "ok: the Read gate refuses the first read of a large source file until an LSP call, only with LSP plugins, two refusals per file"
# the run log counts refusals (`tools.denied`, tool_calls_claude) by the wording of their reasons: the reasons of our own hooks must match that pattern
python3 - "$repo_root/agents/agent-config/agent-run.sh" "$w" <<'PY2'
import sys, re, subprocess, json
src = open(sys.argv[1]).read()
pat = re.search(r'select\(test\("(has been denied[^"]*)"; "i"\)\)', src).group(1)
rx = re.compile(pat, re.I)
w = sys.argv[2]
out1 = subprocess.run(["bash", w + "/hook.sh"], input=json.dumps({"tool_name": "Bash", "tool_input": {"command": "cat internal/a.go"}}), capture_output=True, text=True).stdout
r1 = json.loads(out1)["hookSpecificOutput"]["permissionDecisionReason"]
out2 = subprocess.run(["bash", w + "/lsp-gate.sh", "gate"], input=json.dumps({"session_id": "s-pat", "tool_name": "Edit", "tool_input": {"file_path": w + "/repo/a.go"}}), capture_output=True, text=True, env={"FACTORY_LSP_GATE_DIR": w + "/gate-pat", "PATH": "/usr/bin:/bin"}).stdout
r2 = json.loads(out2)["hookSpecificOutput"]["permissionDecisionReason"]
for name, r in (("deny-source-print.sh", r1), ("lsp-gate.sh", r2)):
    assert rx.search(r), f"the refusal reason of {name} does not match the pattern of tool_calls_claude ({pat}): {r}"
print("ok: refusal reasons of the hooks match the pattern that counts tools.denied")
PY2

# --- bash-guard.py: prints in any part of a compound command (loops, variables, quoted ; in a sed script) and shell rewrites of tracked files
# (mm #6520 run ce3ec24e: several sed -n in one command; a python heredoc edited install.sh and a test file, past the Edit tool and its LSP gate) ---
python3 - "$repo_root/agents/agent-config" "$w" <<'PYG'
import sys, subprocess, json, os, shutil
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("bash-guard.py", "deny-source-print.sh")}
w = sys.argv[2]
os.makedirs(w + "/gcfg", exist_ok=True)
open(w + "/gcfg/bash-guard.py", "w").write(d["bash-guard.py"])
open(w + "/gcfg/hook.sh", "w").write(d["deny-source-print.sh"].replace("/config/bash-guard.py", w + "/gcfg/bash-guard.py"))
repo = w + "/grepo"
shutil.rmtree(repo, ignore_errors=True); os.makedirs(repo)
def sh(*a): subprocess.run(a, cwd=repo, check=True, capture_output=True)
sh("git", "init", "-q"); open(repo + "/a.py", "w").write("x=1\n"); open(repo + "/a.go", "w").write("package main\n"); open(repo + "/b.go", "w").write("package x\n"); open(repo + "/install.sh", "w").write("echo\n")
sh("git", "add", "-A"); sh("git", "-c", "user.email=a@b", "-c", "user.name=n", "commit", "-qm", "i"); open(repo + "/new.py", "w").write("hi\n")
n = 0
def run(c):
    global n; n += 1
    out = subprocess.run(["bash", w + "/gcfg/hook.sh"], input=json.dumps({"tool_name": "Bash", "cwd": repo, "session_id": f"g{n}", "tool_input": {"command": c}}),
                         capture_output=True, text=True, env={"PATH": os.environ["PATH"], "FACTORY_LSP_GATE_DIR": w + "/ggate"}).stdout
    if not out: return "allow"
    o = json.loads(out)["hookSpecificOutput"]
    # the older hook cuts a print of a source / doc file out of the command (allow + echo): that is a refusal of the print too
    return "deny" if o["permissionDecision"] == "deny" or "factory: not run" in o.get("updatedInput", {}).get("command", "") else "allow"
deny = [
  "for f in a.py b.py; do sed -n 1,20p $f; done", "sed -n '1,20p;30,40p' a.py", "sed --quiet -e 1,5p a.py", "f=a.py; sed -n 1,20p $f", "less a.py", "sed -n 1,5p < a.py",
  "echo a; sed -n 1,5p a.py; echo b", "grep x f && sed -n 1,5p a.py && sed -n 9,12p a.py",
  "python3 - <<'EOF'\nfrom pathlib import Path\np=Path('install.sh'); p.write_text(p.read_text().replace('echo','echo x'))\nEOF", "sed -i 's/1/2/' a.py", "sed -Ei 's/1/2/' b.go",
  "echo x | tee a.py", "echo x >> a.py", "cat > a.py <<'EOF'\nx=2\nEOF", "cp new.py a.py", "python3 -c \"open('a.py','w').write('x')\"", "bash <<'EOF'\nsed -i s/1/2/ a.py\nEOF",
  "cat a.py 2>/dev/null", "cat a.py 2>>/dev/null", "cat a.py 2>&1", "sed -n '1,5p' a.py 2>/dev/null",
  "ls 2>a.py", "ls 2>>a.py", "echo x 2 > a.py",
  "cat a.go 2>/tmp/err", "cat a.py 2>err.log", "head -n 20 >&2 a.py",
]
allow = [
  "sed -n 1,5p run.log | head", "go test ./... | tail -40", "git diff | head", "grep x f | sed -n 1,3p", "cat > fresh.py <<'EOF'\nx\nEOF", "cat a.txt b.txt > c.txt", "sed -i s/a/b/ new.py",
  "echo x >> new.py", "python3 - <<'EOF'\nprint(open('a.py').read())\nEOF", "tail -n 50 /tmp/build.out", "ls | head -3", "git log --oneline | head", "go test ./... 2>&1 | tail -n 40",
  "cat > /tmp/x.py <<'EOF'\nx\nEOF", "tail -n 20 run.log 2>&1",
]
for c in deny:
    assert run(c) == "deny", f"not refused: {c!r}"
for c in allow:
    assert run(c) == "allow", f"refused: {c!r}"
# the refusal names the right tool and matches the pattern that counts tools.denied
import re
out = subprocess.run(["bash", w + "/gcfg/hook.sh"], input=json.dumps({"tool_name": "Bash", "cwd": repo, "session_id": "gr", "tool_input": {"command": "sed -i s/1/2/ a.py"}}), capture_output=True, text=True, env={"PATH": os.environ["PATH"], "FACTORY_LSP_GATE_DIR": w + "/ggate"}).stdout
why = json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"]
assert "Edit tool" in why and re.search("not allowed here", why, re.I), why
# after one LSP call in the session a shell rewrite dodges nothing: allowed; a print of code is still refused
os.makedirs(w + "/ggate/glsp", exist_ok=True); open(w + "/ggate/glsp/lsp", "w").close()
def after_lsp(c):
    return bool(subprocess.run(["bash", w + "/gcfg/hook.sh"], input=json.dumps({"tool_name": "Bash", "cwd": repo, "session_id": "glsp", "tool_input": {"command": c}}), capture_output=True, text=True, env={"PATH": os.environ["PATH"], "FACTORY_LSP_GATE_DIR": w + "/ggate"}).stdout)
assert not after_lsp("sed -i s/1/2/ a.py"), "shell rewrite refused after the LSP call"
assert after_lsp("sed -n 1,5p a.py"), "print of code allowed after the LSP call"
# the cap: 6 refusals per session, then the command goes through (a refusal that does not help cannot stall a run)
res = []
for i in range(8):
    o = subprocess.run(["bash", w + "/gcfg/hook.sh"], input=json.dumps({"tool_name": "Bash", "cwd": repo, "session_id": "gcap", "tool_input": {"command": "sed -i s/1/2/ a.py"}}), capture_output=True, text=True, env={"PATH": os.environ["PATH"], "FACTORY_LSP_GATE_DIR": w + "/ggate"}).stdout
    res.append(bool(o))
assert res == [True] * 6 + [False] * 2, res
# fail-open: no python guard file, bad input
open(w + "/gcfg/nohook.sh", "w").write(d["deny-source-print.sh"].replace("/config/bash-guard.py", w + "/gcfg/missing.py"))
assert subprocess.run(["bash", w + "/gcfg/nohook.sh"], input=json.dumps({"tool_name": "Bash", "cwd": repo, "tool_input": {"command": "sed -n 1,3p $f"}}), capture_output=True, text=True).stdout == ""
# compound command mixing a source print with a tracked-file edit must be denied, never allowed through echo replacement
def raw(c, hook_path=w + "/gcfg/hook.sh"):
    global n; n += 1
    out = subprocess.run(["bash", hook_path], input=json.dumps({"tool_name": "Bash", "cwd": repo, "session_id": f"grw{n}", "tool_input": {"command": c}}),
                         capture_output=True, text=True, env={"PATH": os.environ["PATH"], "FACTORY_LSP_GATE_DIR": w + "/ggate"}).stdout
    assert out, f"expected hook output for {c!r}"
    return json.loads(out)["hookSpecificOutput"]
o_edit = raw("cat a.go; sed -i 's/x/y/' a.go")
assert o_edit["permissionDecision"] == "deny", f"compound edit bypassed guard: {o_edit}"
assert "Edit tool" in o_edit["permissionDecisionReason"], o_edit
o_redir = raw("cat a.go; echo x >> a.go")
assert o_redir["permissionDecision"] == "deny", f"compound redirect bypassed guard: {o_redir}"
o_ls = raw("cat a.go; ls")
assert o_ls["permissionDecision"] == "allow" and "echo factory: not run," in o_ls["updatedInput"]["command"] and o_ls["updatedInput"]["command"].endswith("; ls"), o_ls
# without bash-guard.py available, a matched compound print falls through to deny rather than returning unchecked allow
o_missing = raw("cat a.go; sed -i 's/x/y/' a.go", hook_path=w + "/gcfg/nohook.sh")
assert o_missing["permissionDecision"] == "deny", f"missing bash-guard allowed compound command: {o_missing}"
print(f"ok: bash-guard refuses prints in compound commands and shell rewrites of tracked files ({len(deny)} refused, {len(allow)} allowed, capped, fail-open)")
PYG

# --- the workflow guard: no edit of .github/workflows/ (mm round 5, PR 6985), reading them stays allowed ---
python3 - "$repo_root/agents/agent-config" "$w" <<'PY3'
import os, sys, re, subprocess, json
src = open(os.path.join(sys.argv[1], "agent-run.sh")).read()
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("deny-workflow-edit.sh", "workflow-guard-safe.py", "claude-settings.json")}
w = sys.argv[2]
open(w + "/wf.sh", "w").write(d["deny-workflow-edit.sh"])
open(w + "/workflow-guard-safe.py", "w").write(d["workflow-guard-safe.py"])
hooks = json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"]
cmds = {h["matcher"]: h["hooks"][0]["command"] for h in hooks}
assert cmds.get("Edit|Write|MultiEdit|NotebookEdit|Bash") == "bash /config/deny-workflow-edit.sh", cmds
rx = re.compile(re.search(r'select\(test\("(has been denied[^"]*)"; "i"\)\)', src).group(1), re.I)
env = {"FACTORY_LSP_GATE_DIR": w + "/gate-wf", "PATH": "/usr/bin:/bin", "FACTORY_CONFIG_DIR": w}
def run(tool, arg):
    inp = {"tool_name": tool, "tool_input": {"command": arg} if tool == "Bash" else {"file_path": arg}}
    out = subprocess.run(["bash", w + "/wf.sh"], input=json.dumps(inp), capture_output=True, text=True, env=env).stdout
    return json.loads(out)["hookSpecificOutput"] if out.strip() else None
deny = [("Edit", "/workspace/repo/.github/workflows/ci-backend.yml"), ("Write", ".github/workflows/new.yml"),
        ("MultiEdit", "/workspace/repo/.github/workflows/ci.yml"),
        ("Bash", "sed -i 's/a/b/' .github/workflows/ci-backend.yml"), ("Bash", "echo x >> .github/workflows/ci.yml"),
        ("Bash", "cp /tmp/x .github/workflows/ci.yml"), ("Bash", "git checkout -- .github/workflows/ci.yml"),
        ("Bash", "cd /workspace/repo && tee .github/workflows/ci.yml < /tmp/x"),
        ("Bash", "cat > .github/workflows/ci.yml <<'E'\non: push\nE"), ("Bash", "cat > \".github/workflows/ci.yml\" <<EOF\nx\nEOF"),
        ("Bash", "bash <<'E'\nsed -i s/a/b/ .github/workflows/ci.yml\nE"),
        ("Bash", "cd .github/workflows && echo x > ci.yml"), ("Bash", "cd /workspace/repo/.github/workflows; printf x > ci.yml"),
        ("Bash", "ruby <<'E'\nsystem 'x' && cp x .github/workflows/ci.yml\nE"),
        # review of asf#552: << inside quotes is no heredoc, the lines after it are commands; programs run through options of read-only commands
        ("Bash", "echo '<<E'\ncp x .github/workflows/ci.yml\nE"), ("Bash", "echo \"<<E\"\ncp x .github/workflows/ci.yml\nE"),
        ("Bash", "echo x <<'E'\nbody\nE\ncp x .github/workflows/ci.yml"),
        ("Bash", "echo 'BEGIN{system(\"cp x .github/workflows/ci.yml\")}' > a.txt; awk -fa.txt /dev/null"), ("Bash", "echo x > a.txt; awk --file=a.txt /dev/null; echo .github/workflows > n.md; cp x .github/workflows/ci.yml"),
        ("Bash", "echo a#b; cp x .github/workflows/ci.yml"), ("Bash", "echo x # <<E\ncp x .github/workflows/ci.yml\nE"),
        ("Bash", "sort --compress-program=sh a > /dev/null; cp x .github/workflows/ci.yml"),
        # inline text that names workflows stays with the full scan (a later call could run the note; review of asf#552)
        ("Bash", "cd /workspace/out || echo .github/workflows > plan.json"), ("Bash", "cd /workspace/out && cd && echo '.github/workflows' > plan.json"),
        ("Bash", "cd /workspace/repo && echo '.github/workflows' > plan.json"), ("Bash", "echo '.github/workflows' ->plan.json"), ("Bash", "echo see .github/workflows > notes.md"),
        ("Bash", "cat > notes.md <<E\n$(cp /tmp/x .github/workflows/ci.yml)\nE"),
        ("Bash", "cat > notes.md <<E\n`cp /tmp/x .github/workflows/ci.yml`\nE"),
        ("Bash", "cat > notes.md <<'END-NOTE'\nhello\nEND-NOTE\ncp /tmp/x .github/workflows/ci.yml"),
        ("Bash", "printf x >| .github/workflows/ci.yml"),
        ("Bash", "cat > run.md <<'E'\ncp x .github/workflows/ci.yml\nE\nbash run.md"), ("Bash", "cat > run.md <<'E'\ncp x .github/workflows/ci.yml\nE\nsource run.md"),
        ("Bash", "echo x > \".github/workflows/my ci.yml\""), ("Bash", "echo x \\\n> .github/workflows/ci.yml"), ("Bash", "echo x >& .github/workflows/ci.yml"),
        ("Bash", "mkdir -p \"a b\" && printf x > \"a b/../.github/workflows/new.yml\""), ("Bash", "printf x > \\\n.github/workflows/new.yml"),
        ("Bash", "bash <(cat <<'E') > notes.md\ncp /tmp/x .github/workflows/new.yml\nE"),
        ("Bash", "cat > a.md <(bash <<E\ncp x .github/workflows/ci.yml\nE\n)"),
        ("Bash", "d=.github/workflows; echo x > $d/ci.yml"), ("Bash", "d=.github/workflows; echo x >> \"$d/ci.yml\""),
        # A cat/tee heredoc is executable input when piped or chained, not harmless file content.
        ("Bash", "cat <<'E' | bash\ncp /tmp/x .github/workflows/ci.yml\nE"),
        ("Bash", "cat > /tmp/workflow.sh <<'E'; bash /tmp/workflow.sh\ncp /tmp/x .github/workflows/ci.yml\nE"),
        ("Bash", "cat > /tmp/workflow.sh <<'E'\ncp /tmp/x .github/workflows/ci.yml\nE\nbash /tmp/workflow.sh"),
        ("Bash", "cat > a.md <<'E'\ncp x .github/workflows/ci.yml\nE\n. a.md"), ("Bash", "cat <<'E' > a.md\ncp x .github/workflows/ci.yml\nE\nbash a.md"),
        ("Bash", "cat <<'E' > a.md; bash a.md\ncp x .github/workflows/ci.yml\nE"),
        ("Bash", "echo \"x\" > /workspace/out/../repo/.github/workflows/ci.yml"), ("Bash", "echo x > /workspace/out/a; cp x .github/workflows/ci.yml"),
        ("Bash", "echo x > /workspace/out/a; python3 -c \"open('.github/workflows/ci.yml','w').write('x')\""), ("Bash", "echo x > /workspace/out/a; dd of=.github/workflows/ci.yml"),
        ("Bash", "d=../repo/.github/workflows; echo x > /workspace/out/$d/ci.yml"), ("Bash", "echo x > /workspace/out/a; bash s.sh # .github/workflows"),
        ("Bash", "cd /workspace/out && echo '.github/workflows' > plan.json; cp x .github/workflows/ci.yml"), ("Bash", "cd /workspace/out && echo x > ../repo/.github/workflows/ci.yml"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c 'import os;os.system(open(\"plan.md\").read())'"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"import json;json.load(open('plan.md'));import os\""),
        ("Bash", "echo '.github/workflows' > ci.yml; cd /workspace/out"),
        ("Bash", "echo evil \"'\" > .github/workflows/target.yml; echo $x>=1 \"'\""), ("Bash", "mkdir -p =0; echo .github/workflows \"'\" $x>=0/../.github/workflows/new.yml \"'\""), ("Bash", "false && cd /workspace/out; echo .github/workflows > new.yml"),

        ("Bash", "cd /workspace/out && echo '.github/workflows' > plan.json\necho x > .github/workflows/a.yml"), ("Bash", "echo '.github/workflows' > plan.json; cp x .github/workflows/ci.yml"),
                ("Bash", "cd /workspace/out && cat > plan.md <<-'EOF'\n\tEOF\ncp x .github/workflows/y.yml\nEOF"),         ("Bash", "cd /workspace/out && cat > plan.md << EOF\necho '$(cp x .github/workflows/y.yml)' > plan.json"),         ("Bash", "grep -n 'x' .github/workflows/ci.yml > .github/workflows/new.yml"), ("Bash", "awk 'BEGIN{print \"x\" > \".github/workflows/z.yml\"}' a"),
        ("Bash", "awk '$1>1' f > .github/workflows/o.yml"), ("Bash", "sed -i 's/a/b/e' review.json; cp x .github/workflows/q.yml"), ("Bash", "sed -i 's/a/b/w /tmp/x' review.json; cp x .github/workflows/q.yml"), ("Bash", "sed -i 's/a/b/' '--expression=e cp x .github/workflows/y.yml.md'; ls .github/workflows"), ("Bash", "sed -i 's/a/b/' .github/workflows/ci.yml"), ("Bash", "sed -i s/a/true$'\\057e\\073e printf changed > .github\\057workflows\\057ci.yml\\012\\043'/ review.json; ls .github/workflows"), ("Bash", "python3 -c \"import json;json.load(open('../repo/.github/workflows/a.json'))\" > .github/workflows/o.yml"), ("Bash", "cat 'a' > .github/workflows/n.yml"), ("Bash", "grep x 'a'b > .github/workflows/n.yml"), ("Bash", "'cat' x '>' y > .github/workflows/n.yml"), ("Bash", "echo evil \"'\" > .github/workflows/t.yml; echo \"'\""),
        ("Bash", "grep x '.github/workflows/ci.yml' | tee .github/workflows/a.yml"), ("Bash", "grep \"$(cp x .github/workflows/q.yml)\" f"),
        ("Bash", "cd /workspace/out && echo 'x' > plan.json && echo hi > ../repo/.github/workflows/a.yml"), ("Bash", "cd /workspace/out && echo '$(cp x .github/workflows/y.yml)' >> ../../repo/.github/workflows/z.yml"),
        ("Bash", "cd /workspace/out && cat > plan.md <<EOF\n.github/workflows $(cp x .github/workflows/y.yml)\nEOF"), ("Bash", "cd /workspace/out && cat > plan.md <<'EOF'\n.github/workflows\nEOF\nbash plan.md"),
        ("Bash", "mkdir -p =0; echo .github/workflows $x>=0/../.github/workflows/new.yml"), ("Bash", "cd /workspace/out && mkdir -p \"a b\" && echo .github/workflows > \"a b/../../repo/.github/workflows/new.yml\""),
        ("Bash", "echo .github/workflows > \"/workspace/out/a b/../../repo/.github/workflows/new.yml\""),
        ("Bash", "cd /workspace/out && pushd /workspace/repo/.github/workflows && echo '.github/workflows' > ci.yml"), ("Bash", "cd /workspace/out && (cd ../repo/.github/workflows && echo '.github/workflows' > ci.yml)"),
        ("Bash", "cd /workspace/out && builtin cd /workspace/repo/.github/workflows && echo x > ci.yml"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"import json\"; python3 -c \"print(open('plan.md').read())\" | sh"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"open('x','w').write('y')\""),

        ("Bash", "echo '.github/workflows' x=>.github/workflows/ci.yml"), ("Bash", "echo x ->.github/workflows/ci.yml"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"import os;os.system(open('plan.md').read())\""),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"import runpy;runpy.run_path('plan.json')\""),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\npython3 -c \"print(open('plan.json').read())\" | sh"),
        ("Bash", "cd /workspace/out && cat > plan.md <<'E'\ncp x .github/workflows/ci.yml\nE\nnode -e \"require('child_process').execSync(require('fs').readFileSync('plan.md','utf8'))\"")]
allow = [("Bash", "grep -n unit-api -A6 .github/workflows/ci-backend.yml | grep pytest | head"), ("Bash", "cd /workspace/repo; git diff --stat -- .github/workflows; git status --short"), ("Bash", "grep -n \"\" scripts/ci/c.py | awk -F: '$1>=85 && $1<=115' | cut -c1-180; grep -n x .github/workflows/ci.yml | head"), ("Bash", "cd /workspace/repo && cat > .agent-summary.md <<'E'\na -> .github/workflows\nE"), ("Edit", "/workspace/repo/backend/app.py"), ("Edit", "/workspace/repo/.github/CODEOWNERS"),
         # read-only commands with > inside quotes (conflict markers, awk comparison) and the summary note (runs of 2026-12-09/10)
         # JSON check and one-substitution sed -i of a note next to a workflow read (runs of 2026-12-11)
         ("Bash", "cd /workspace/out; cat > review.md <<'E'\nx .github/workflows\nE\npython3 -c \"import json;json.load(open('review.json'))\"; grep -n \"BASE_REF: \" /workspace/repo/.github/workflows/ci.yml | head -2"),
         ("Bash", "cd /workspace/out; sed -i 's/\"line\":5109/\"line\":5655/' review.json; python3 -c \"import json;json.load(open('review.json'))\" && grep -n \"Default depth 1\" /workspace/repo/.github/workflows/bridge-go.yml"),
         ("Bash", "cd /workspace/repo; grep -n \"^  [a-z-]*:$\" .github/workflows/ci.yml | awk -F: '$1>940 && $1<1000'; grep -n \"ci\" tests/unit/*.py | head -5"),
         ("Bash", "git diff --name-only --diff-filter=U; grep -n '^<<<<<<<\\|^=======\\|^>>>>>>>' .github/workflows/ci.yml"),
         ("Bash", "grep -nE \"x|<<<<<<<|>>>>>>>|^=======$\" tests/unit/t.py | head -50; grep -n \"python-version: \" .github/workflows/*.yml | head"),
         ("Bash", "cat > .agent-summary.md <<'EOF'\nedit .github/workflows/ci.yml\nEOF"),
         # notes of the run only (plan/review text and JSON that mention workflows, python, tee ...): whitelisted statements, 2026-12-09 runs
         ("Bash", "mkdir -p /workspace/out; cd /workspace/out\ncat > plan.md <<'EOF'\n### Plan\nedit .github/workflows/x.yml, python -c\nEOF\necho '{\"size\":\"S\",\"files\":[\".github/workflows/deploy-uat.yml\"],\"approach\":\"Find and fix with python | tee\",\"checks\":[\"pytest a.py::b\"]}' > plan.json"),
         ("Bash", "mkdir -p /workspace/out && cd /workspace/out && cat > plan.md <<'E'\n- [ ] edit .github/workflows/ci.yml\nE\necho '{\"files\":[\".github/workflows/ci.yml\"]}' > plan.json"),
         ("Bash", "mkdir -p /workspace/out; cd /workspace/out\ncat > plan.md <<'EOF'\n.github/workflows\nEOF\necho '{\"checks\":[\"python -c x\",\"cd e && npm ci\"]}' > plan.json\npython3 -c \"import json;json.load(open('plan.json'))\""),
         ("Bash", "mkdir -p /workspace/out && cd /workspace/out && cat > review.md <<'EOF'\n.github/workflows\nEOF\ncat > review.json <<'EOF'\n{\"a\":\".github/workflows\"}\nEOF\njq . review.json >/dev/null && echo ok"),
         ("Bash", "cd /workspace/out && echo 'a '\"'\"'.github/workflows'\"'\"' b' > plan.json"),
         ("Bash", "cat .github/workflows/ci-backend.yml"), ("Bash", "grep -n shard .github/workflows/ci-backend.yml 2>&1 | head"),
         ("Bash", "sed -n 1,20p .github/workflows/ci-backend.yml"), ("Bash", "ls .github/workflows >/dev/null"),
         ("Bash", "git diff .github/workflows"), ("Bash", "python3 scripts/ci/check.py > out.txt"),
         # heredoc bodies that only mention the directory (mm round 7): the target is judged, not the text
         ("Bash", "cat > .agent-summary.md <<'E'\nDid not touch .github/workflows/ci.yml\nE"),
         ("Bash", "cat > /workspace/out/plan.md <<'EOF'\nNote: the guard says .github/workflows is off limits\nEOF"),
         ("Bash", "cat > \"/workspace/out/plan.md\" <<'EOF'\nNote: the guard says .github/workflows is off limits\nEOF"),
         ("Bash", "cat > notes.md <<'END-NOTE'\nsee .github/workflows/ci.yml\nEND-NOTE"),
         ("Bash", "cat > notes.md <<E\nplain mention of .github/workflows\nE"),
         # false refusals of 2026-12-07 (113 refusals in 24 h): note written to review.md/plan.md with the redirect after the heredoc, a $var path, mkdir before, tee, a harmless command after
         ("Bash", "cat <<'EOF' > /workspace/out/review.md\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "cat > \"$OUT/review.md\" <<'EOF'\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "mkdir -p /workspace/out && cat > /workspace/out/plan.md <<'EOF'\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "tee /workspace/out/review.md > /dev/null <<'EOF'\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "cat > /workspace/out/review.md <<'EOF'\nthe guard blocks > .github/workflows\nEOF\nwc -l /workspace/out/review.md"),
         # 2026-12-08 (11 false refusals after the first fix): cd/mkdir chains before the heredoc, a second heredoc to .json, echo into /workspace/out
         ("Bash", "mkdir -p /workspace/out; cd /workspace/repo; cat > /workspace/out/plan.md <<'EOF'\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "cd /workspace/out && cat > review.json <<'EOF'\nthe guard blocks > .github/workflows\nEOF"),
         ("Bash", "cat > /workspace/out/a.md <<'EOF'\n.github/workflows\nEOF\ncat > /workspace/out/b.json <<'EOF'\n.github/workflows\nEOF"),
         ("Bash", "echo \"the guard refuses .github/workflows edits\" > /workspace/out/plan.json"),
         ("Bash", "grep -n \"\" scripts/ci/check.py | awk -F: '$1>=85 && $1<=115'; grep -n shard .github/workflows/ci-backend.yml | head"),
         # 2026-12-09 (9 false refusals after #503): a second write to plan.json/review.json in the same command, relative to cd /workspace/out, and an inline python check after the notes
         ("Bash", "mkdir -p /workspace/out && cd /workspace/out && cat > plan.md <<'E'\n- [ ] In `.github/workflows/x.yml` add y\nE\necho '{\"files\":[\".github/workflows/x.yml\"]}' > plan.json"),
         ("Bash", "mkdir -p /workspace/out; cd /workspace/out\ncat > plan.md <<'EOF'\n.github/workflows\nEOF\necho '{\"files\":[\".github/workflows/x.yml\"]}' > plan.json"),
         ("Bash", "cd /workspace/out && cat > review.md <<'E'\nsee .github/workflows-archive/\nE\ncat > review.json <<'E'\n{\"checked\":[\".github/workflows/ci.yml\"]}\nE\npython3 -c \"import json;json.load(open('review.json'))\"")]
for t, a in deny:
    h = run(t, a)
    assert h and h["permissionDecision"] == "deny", (t, a, h)
    assert rx.search(h["permissionDecisionReason"]), h
    assert "existing test file" in h["permissionDecisionReason"], h
for t, a in allow:
    assert run(t, a) is None, (t, a)
# refused edits are not a protected file that stops the fix rounds (denied_edits leaves out refused-paths)
paths = open(w + "/gate-wf/refused-paths").read().split()
assert "/workspace/repo/.github/workflows/ci-backend.yml" in paths and ".github/workflows/new.yml" in paths, paths
wd = open(w + "/gate-wf/workflow-denied").read().split()
assert ".github/workflows/new.yml" in wd or "this command" in wd or any("ci-backend.yml" in x for x in wd), wd
print("ok: workflow guard refuses edits of .github/workflows/ with the right fix, reads stay allowed")
PY3
# the fast path alone must not pass programs that run through awk pipes or options (review of asf#552); the old scan never judged these, so only the fast path is checked
python3 - "$w" <<'PYF'
import sys, subprocess
g = sys.argv[1] + "/workflow-guard-safe.py"
rc = lambda c: subprocess.run(["python3", g], input=c, text=True).returncode
for c in ["awk 'BEGIN{c=\"sh\"; print \"cp x .github/workflows/ci.yml\" | c}' /dev/null", "awk 'BEGIN{print \"x\" | \"sh\"}' /dev/null", "awk -fa.txt /dev/null", "sort --compress-program=sh a",
          "sed -n 1p -e 'e cp x .github/workflows/ci.yml' f", "sed --expression='1e cp x .github/workflows/ci.yml' f", "sed -n 1,5p f", "echo a#b; cp x .github/workflows/ci.yml", "echo x # <<E", "cat a # note", "grep -n \"#\" f", "cat a \\\n > b.md", "git diff --out=x.txt", "git log --outp=/tmp/x", "git diff --ext=x", "git show --open-files-in-pager=sh", "sort --out=a.txt b", "sort --output=a b", "sort -oa b", "sort --comp=sh b",
          "awk --source='BEGIN{system(\"cp x .github/workflows/ci.yml\")}' /dev/null", "awk -e'BEGIN{system(\"x\")}' /dev/null", "awk '$1>1' f", "rg --pre sh x", "xargs rm", "env sh -c x", "file -C -m x"]:
    assert rc(c) == 1, c
for c in ["grep -n x .github/workflows/ci.yml | head", "git diff --stat -- .github/workflows", "git diff --name-only HEAD~1", "git log --oneline -5", "sort -u a | uniq -c", "cat a.md | head -3",
          # << inside quotes is a conflict-marker pattern, not a heredoc (run of 2026-12-14): read-only, so the fast path passes it
          "grep -n '<<<<<<<' a.py", "grep -rn \"<<<<<<< \" . | head", "grep -nE '^<<<<<<<|^>>>>>>>' a.py\ngit status --short", "grep -c '<<' a.sh", "grep -n '<' a.txt",
          "python3 -c \"import json; print(1 < 2, 1 << 2)\"", "cd /workspace/out && sed -i 's/a</b/' review.md"]:
    assert rc(c) == 0, c
# the same text must not turn a quoted << into a hidden command or a real heredoc: whatever is not read-only still goes to the full scan
for c in ["grep -n '<<<<<<<' a.py\ncp x .github/workflows/ci.yml", "grep -n '<<E' a.py; cp x .github/workflows/ci.yml", "grep '<<' a.py > .github/workflows/ci.yml",
          "cat > .github/workflows/ci.yml <<E\nx\nE", "grep -n '<<E'\ncp x .github/workflows/ci.yml\nE"]:
    assert rc(c) == 1, c
# notes of the run (asf: false refusals after #552): interpreters and sed -i that write only /workspace/out notes pass the fast path even when the text names workflows;
# real workflow edits and anything the script could run stay refused
for c in ["cd /workspace/out && python3 - <<'EOF'\nimport json\njson.dump({'n': 'edit .github/workflows/ci.yml'}, open('review.json', 'w'))\nEOF",
          "python3 -I -c \"import json;open('/workspace/out/plan.json','w').write(json.dumps({'a': '.github/workflows'}))\"",
          "sed -i 's/TODO/see .github\\/workflows/g' /workspace/out/review.md", "sed -i -E 's/a+/b/' /workspace/out/review.json",
          "cat \"/workspace/out/$(date +%s).md\"", "cd /workspace/out && cat \"in-$(date +%s).md\" > review.md"]:
    assert rc(c) == 0, c
for c in ["python3 -c \"open('.github/workflows/ci.yml','w').write('x')\"", "python3 -c \"import os;os.system('cp x .github/workflows/y')\"",
          "python3 -c \"p='.github/'+'workflows/x';open(p,'w')\"", "python3 -c \"open('/workspace/out/../../.github/workflows/x.md','w')\"",
          "python3 - <<EOF\nopen('/workspace/out/a.json','w')\nEOF", "python3 -c \"f=open;f('/workspace/out/a.md','w')\"", "python3 -c \"exec('x')\"",
          "python3 -c \"open('/workspace/out/run.sh','w')\"", "sed -i 's/a/b/' .github/workflows/ci.yml", "sed -i 's/a/b/e' /workspace/out/r.json",
          "sed -i 's/a/b\\x2fc/' /workspace/out/r.json", "sed -i -e 's/a/b/' -e '1e cp x .github/workflows/y' /workspace/out/r.json",
          "python3 -c \"import json;json.codecs.open('.github/workflows/ci.yml','w').write('x')\"", "python3 -c \"from json import codecs;codecs.open('x.md','w')\"",
          "python3 -c \"from sys import modules;modules['os'].remove('x')\"", "python3 -c \"import json;x=json;x.codecs.open('a.md','w')\"", "python3 -c \"import re;re.enum\"",
          "cd /workspace/out && cd /repo/x && python3 -c \"open('a.json','w')\"", "find . $(echo -exec) cp x .github/workflows/y \\;", "find . \"$(echo -exec)\" cp x .github/workflows/y \\;", "$(echo rm) -rf x", "cat $(git diff --name-only)", "cat $(rm -rf x)", "cd $(echo x)", "cat /workspace/out/$(cp x .github/workflows/y).md", "echo \"$(date) workflows\" > /workspace/out/n.md"]:
    assert rc(c) == 1, c
PYF

# --- deny-full-suite.sh: no whole suites or repository-wide checks in implement and fix (FACTORY_TARGETED_TESTS=1) ---
python3 - "$repo_root/agents/agent-config" "$w" <<'PY'
import os, sys, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("deny-full-suite.sh", "claude-settings.json", "agent-run.sh", "agent-policy.sh")}
open(sys.argv[2] + "/suite.sh", "w").write(d["deny-full-suite.sh"])
bash = [h for h in json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"] if h["matcher"] == "Bash"][0]["hooks"]
assert [x["command"] for x in bash] == ["bash /config/deny-source-print.sh", "bash /config/deny-full-suite.sh"], bash
ar = d["agent-run.sh"]
assert "path/to/file.ext:Symbol" in d["agent-policy.sh"] and "go straight to it: read that range" in d["agent-policy.sh"]
assert 'FACTORY_TARGETED_TESTS="$targeted_tests"' in ar and 'policy_has "$task" tests' in ar
PY
export FACTORY_LSP_GATE_DIR="$w/gate-suite"
suite() { jq -cn --arg c "$1" --arg s "${2:-s1}" '{session_id: $s, tool_name: "Bash", tool_input: {command: $c}}' | FACTORY_TARGETED_TESTS="${3-1}" bash "$w/suite.sh"; }
s_refused() { out="$(suite "$@")"; [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null)" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'verify step' || { echo "FAIL: not refused: $1" >&2; exit 1; }; }
s_passes() { [ -z "$(suite "$@")" ] || { echo "FAIL: refused: $1" >&2; exit 1; }; }
n=0
for c in 'go test ./...' 'go test -race ./... 2>&1 | tail -n 40' 'cd bridge-go && go test ./internal/x' 'go vet ./...' 'golangci-lint run' 'gofmt -l .' \
         'pytest' 'pytest backend/tests' 'python -m pytest tests/' 'npx vitest run' 'npm test' 'pnpm test' 'make test' 'FOO=1 timeout 300 go test ./pkg/...'; do
  n=$((n + 1)); s_refused "$c" "t$n"
done
for c in 'go test -run TestFoo ./internal/x' 'go test -race -run TestFoo/sub ./internal/x 2>&1 | tail -20' 'go build ./...' 'gofmt -w internal/x/a.go' \
         'pytest backend/tests/test_a.py::test_b' 'pytest backend/tests/test_a.py' 'pytest -k foo backend' 'npx vitest run src/a.test.ts' 'vitest run -t "name"' \
         'grep -rn "go test ./..." docs' 'echo go vet' 'git status' "$(printf "cat > x.sh <<'EOF'\ngo test ./...\nEOF")"; do
  s_passes "$c" "p$n"; n=$((n + 1))
done
# only in implement and fix; a refusal that repeats is let through (3 per session and kind)
s_passes 'go test ./...' sx ""
for i in 1 2 3; do s_refused 'go test ./...' "cap"; done
s_passes 'go test ./...' "cap"
s_refused 'go vet ./...' "cap"
echo "ok: full suites and repository-wide checks are refused with the targeted form, targeted runs pass, capped, only with FACTORY_TARGETED_TESTS"

# --- plan-named files skip the LSP gates (implement/fix), an identical second Read is refused (deny-reread.sh) ---
python3 - "$repo_root/agents/agent-config" "$w" <<'PY'
import os, sys, json
d = {k: open(os.path.join(sys.argv[1], k)).read() for k in ("lsp-gate.sh", "deny-reread.sh", "claude-settings.json", "read-guard.sh")}
open(sys.argv[2] + "/lsp-gate.sh", "w").write(d["lsp-gate.sh"])
open(sys.argv[2] + "/deny-reread.sh", "w").write(d["deny-reread.sh"])
read = [h for h in json.loads(d["claude-settings.json"])["hooks"]["PreToolUse"] if h["matcher"] == "Read"][0]["hooks"]
assert [x["command"] for x in read] == ["bash /config/read-guard.sh"], read
open(sys.argv[2] + "/read-guard.sh", "w").write(d["read-guard.sh"])
PY
export FACTORY_LSP_GATE_DIR="$w/gate-plan"
mkdir -p "$w/repo2"; seq 1 400 | sed 's/^/x /' > "$w/repo2/named.go"; cp "$w/repo2/named.go" "$w/repo2/other.go"
git -C "$w/repo2" init -q && git -C "$w/repo2" add -A
printf '### Implementation plan\n- [ ] change X in named.go (repo2 root) %s\n' "named.go:Handler lines 10-40" > "$w/plan.md"
pg() { jq -cn --arg s "$1" --arg f "$2" --arg t "$3" '{session_id: $s, tool_name: $t, tool_input: {file_path: $f}}' | FACTORY_PLAN_FILE="$w/plan.md" FACTORY_LSP_READ_GATE=1 FACTORY_TARGETED_TESTS="$4" bash "$w/lsp-gate.sh" "$5"; }
[ -z "$(pg p1 "$w/repo2/named.go" Read 1 read)" ] || { echo "FAIL: a file named by the plan was refused (read)" >&2; exit 1; }
# the EDIT of a plan-named file still needs one LSP call (implement on Haiku made 0 LSP calls while the plan-named files were exempt, mm round 11)
[ "$(pg p2 "$w/repo2/named.go" Edit 1 gate | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: the edit of a plan-named file must need one LSP call" >&2; exit 1; }
jq -cn '{session_id: "p2", tool_name: "LSP", tool_input: {}}' | bash "$w/lsp-gate.sh" mark
[ -z "$(pg p2 "$w/repo2/named.go" Edit 1 gate)" ] || { echo "FAIL: the edit after an LSP call was refused" >&2; exit 1; }
[ "$(pg p3 "$w/repo2/other.go" Read 1 read | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: a file the plan does not name must still need LSP (read)" >&2; exit 1; }
[ "$(pg p4 "$w/repo2/other.go" Edit 1 gate | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: a file the plan does not name must still need LSP (edit)" >&2; exit 1; }
[ "$(pg p5 "$w/repo2/named.go" Read "" read | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: without FACTORY_TARGETED_TESTS (plan, review) the exemption must be off" >&2; exit 1; }
rr() { jq -cn --arg s "$1" --arg f "$2" --argjson o "${3:-null}" --argjson l "${4:-null}" '{session_id: $s, tool_name: "Read", tool_input: ({file_path: $f} + (if $o == null then {} else {offset: $o} end) + (if $l == null then {} else {limit: $l} end))}' | FACTORY_TARGETED_TESTS="${5-1}" bash "$w/deny-reread.sh"; }
[ -z "$(rr r1 "$w/repo2/other.go" 10 20)" ] || { echo "FAIL: first read refused" >&2; exit 1; }
[ -z "$(rr r1 "$w/repo2/other.go" 40 20)" ] || { echo "FAIL: other range refused" >&2; exit 1; }
out="$(rr r1 "$w/repo2/other.go" 10 20)"
[ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -q 'not allowed here' || { echo "FAIL: identical re-read not refused: $out" >&2; exit 1; }
sleep 1.1; echo "y" >> "$w/repo2/other.go"
[ -z "$(rr r1 "$w/repo2/other.go" 10 20)" ] || { echo "FAIL: re-read after a change refused" >&2; exit 1; }
[ -z "$(rr r2 "$w/repo2/other.go" 10 20 "")" ] && [ -z "$(rr r2 "$w/repo2/other.go" 10 20 "")" ] || { echo "FAIL: off without FACTORY_TARGETED_TESTS" >&2; exit 1; }
for i in 1 2 3 4; do rr r3 "$w/repo2/other.go" 1 5 >/dev/null; done; rr r3 "$w/repo2/other.go" 1 5 >/dev/null; rr r3 "$w/repo2/other.go" 1 5 >/dev/null
[ -z "$(rr r3 "$w/repo2/other.go" 1 5)" ] || { echo "FAIL: not capped at 3 refusals" >&2; exit 1; }
echo "ok: the READ of files named by the plan skips the LSP gate (implement/fix only), the first edit needs one LSP call, identical re-read refused unless the file changed, capped"
# the two Read checks as ONE hook command: a read that the LSP gate refuses is not recorded, so the repeat after the LSP call is not refused as a re-read (review of #372)
rg() { jq -cn --arg s "$1" --arg f "$2" '{session_id: $s, tool_name: "Read", tool_input: {file_path: $f}}' | FACTORY_LSP_READ_GATE=1 FACTORY_TARGETED_TESTS=1 FACTORY_PLAN_FILE="$w/plan.md" bash "$w/read-guard.sh"; }
[ "$(rg g1 "$w/repo2/other.go" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: guard: first read of a large file must wait for LSP" >&2; exit 1; }
jq -cn '{session_id: "g1", tool_name: "LSP", tool_input: {}}' | bash "$w/lsp-gate.sh" mark
[ -z "$(rg g1 "$w/repo2/other.go")" ] || { echo "FAIL: guard: the repeat after the LSP call was refused" >&2; exit 1; }
[ "$(rg g1 "$w/repo2/other.go" | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: guard: the identical re-read must be refused" >&2; exit 1; }
# the plan names cmd/main.go: main.go alone does not get the exemption
mkdir -p "$w/repo2/cmd"; seq 1 400 > "$w/repo2/cmd/main.go"; seq 1 400 > "$w/repo2/main.go"; git -C "$w/repo2" add -A
printf -- '- [ ] cmd/main.go:Run lines 1-20\n' > "$w/plan.md"
[ -z "$(pg q1 "$w/repo2/cmd/main.go" Read 1 read)" ] || { echo "FAIL: cmd/main.go is named by the plan" >&2; exit 1; }
[ "$(pg q2 "$w/repo2/main.go" Read 1 read | jq -r '.hookSpecificOutput.permissionDecision')" = deny ] || { echo "FAIL: main.go matched cmd/main.go by substring" >&2; exit 1; }
echo "ok: Read guard decides LSP first and records only allowed reads; the plan exemption is anchored"
# OpenCode asks for *.env reads by default; a headless run auto-rejects the ask and the session ends (asf#766 review, 2026-12-21).
# Explicit rules, last match wins: only the factory's own agents/agent-config/review.env are readable, any other *.env / .env is denied
# (a denial is an error for the model, the session goes on; .env files of a reviewed repo may hold secrets and free engines send content out)
python3 - "$(dirname "$0")/../agent-config" <<'PY'
import json, sys, os
for f in ("opencode.json", "opencode-isolated.json"):
    r = json.load(open(os.path.join(sys.argv[1], f)))["permission"]["read"]
    keys = list(r)
    assert r.get("*") == "allow", f
    for k in ("*.env", "*.env.*", ".env", "**/.env"):
        assert r.get(k) == "deny", f + ": " + k + " must be denied"
    for k in ("agents/agent-config/review.env", "**/agents/agent-config/review.env"):
        assert r.get(k) == "allow" and keys.index(k) > keys.index("*.env"), f + ": " + k + " allow must come after the *.env deny"
print("ok: opencode read permission is explicit: only agents/agent-config/review.env readable, other .env denied (no interactive ask)")
PY
