#!/usr/bin/env bash
# lsp-compact.js (OpenCode plugin: one line per symbol for the lsp tool's documentSymbol; FACTORY_LSP_COMPACT=0 turns it off).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
plugin="$repo_root/agents/agent-config/lsp-compact.js"
# the hook (as OpenCode calls it): flat list (typescript-language-server), hierarchy (gopls, pyright), foreign answers
cat > "$w/hook.mjs" <<JS
import plugin, { compact } from "file://$plugin"
const flat = JSON.stringify([
  { name: "Foo", kind: 5, location: { uri: "file:///a.ts", range: { start: { line: 1, character: 0 }, end: { line: 6, character: 1 } } } },
  { name: "bar", kind: 6, containerName: "Foo", location: { uri: "file:///a.ts", range: { start: { line: 4, character: 2 }, end: { line: 4, character: 62 } } } },
], null, 2)
const tree = JSON.stringify([{ name: "A", kind: 12, detail: "func()", range: { start: { line: 0, character: 0 }, end: { line: 9, character: 1 } },
  children: [{ name: "b", kind: 13, range: { start: { line: 2, character: 4 }, end: { line: 2, character: 9 } } }] }])
const hooks = await plugin.server()
const run = async (tool, operation, text, _n) => { const out = { output: text }; await hooks["tool.execute.after"]({ tool, args: { operation } }, out); return out.output }
const r = {}
r.id = plugin.id
r.flat = await run("lsp", "documentSymbol", flat)
r.tree = await run("lsp", "documentSymbol", tree)
r.refs = await run("lsp", "findReferences", flat)
r.other = await run("read", "documentSymbol", flat)
r.none = await run("lsp", "documentSymbol", "No results found for documentSymbol")
r.bad = await run("lsp", "documentSymbol", "[1,2]")
r.short = flat.length
r.sel = await run("lsp", "documentSymbol", JSON.stringify([{ name: "Foo", kind: 5, range: { start: { line: 2, character: 0 }, end: { line: 8, character: 1 } }, selectionRange: { start: { line: 3, character: 13 }, end: { line: 3, character: 16 } }, detail: "x".repeat(200) }]))
r.order = await run("lsp", "documentSymbol", JSON.stringify([
  { name: "m", kind: 6, containerName: "C", location: { uri: "u", range: { start: { line: 4, character: 2 }, end: { line: 4, character: 9 } } } },
  { name: "C", kind: 5, location: { uri: "u", range: { start: { line: 1, character: 0 }, end: { line: 9, character: 1 } } } }]), 2)
const badChild = JSON.stringify([{ name: "A", kind: 12, range: { start: { line: 0, character: 0 }, end: { line: 1, character: 0 } }, children: [{}] }])
r.badchild = await run("lsp", "documentSymbol", badChild)
r.badchildSame = r.badchild === badChild
process.env.FACTORY_LSP_COMPACT = "0"
r.off = await run("lsp", "documentSymbol", flat)
console.log(JSON.stringify(r))
JS
command -v node >/dev/null || { echo "skip: no node"; exit 0; }
res="$(node "$w/hook.mjs")"
j() { printf '%s' "$res" | jq -r "$1"; }
[ "$(j .id)" = factory-lsp-compact ] || fail "plugin id"
j .flat | grep -q '^class Foo L1-6 @1:0$' && j .flat | grep -q '^  method bar L4 @4:2$' || fail "flat list not compacted: $(j .flat)"
j .tree | grep -q '^function A L0-9 @0:0 func()$' && j .tree | grep -q '^  variable b L2 @2:4$' || fail "hierarchy not compacted: $(j .tree)"
[ "$(j '.flat|length')" -lt "$(j .short)" ] || fail "answer not shorter"
j .sel | grep -q '^class Foo L2-8 @3:13 x\{200\}$' || fail "selection position or full detail missing: $(j .sel)"
j .order | grep -q '^  method m L4 @4:2$' || fail "a child before its container is not indented: $(j .order)"
[ "$(j .badchildSame)" = true ] || fail "an invalid child must keep the original answer"
ok "name position from selectionRange, whole detail, child before container, invalid child fails open"
ok "documentSymbol: flat list and hierarchy become one line per symbol (kind, name, raw 0-based lines and name position)"
[ "$(j .refs | head -c1)" = '[' ] && [ "$(j .other | head -c1)" = '[' ] || fail "another operation or tool was changed"
[ "$(j .none)" = "No results found for documentSymbol" ] && [ "$(j .bad)" = "[1,2]" ] || fail "a foreign answer was changed"
ok "other operations, other tools and foreign answers stay as they are"
[ "$(j .off | head -c1)" = '[' ] || fail "FACTORY_LSP_COMPACT=0 did not turn it off"
ok "FACTORY_LSP_COMPACT=0 turns it off"
