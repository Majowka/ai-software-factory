// OpenCode plugin of the factory: a compact answer of the `lsp` tool for `documentSymbol`.
//
// OpenCode answers documentSymbol with the whole symbol list as pretty-printed JSON, about 35 tokens per symbol (name, kind, a
// uri, two positions with line and character, indentation): 8-10k tokens for one file, and the context carries it through every
// later turn. In plans on OpenCode Go it was 32% of the tokens (11% of the calls). This hook rewrites that one answer to one line per
// symbol: `<indent><kind> <name> L<first line>[-<last line>] @<line>:<character>`. The numbers are the RAW ones (0-based, as the
// agents' policy and the navigate-code skill already say: "the lines in LSP answers count from 0, add 1"), so nothing in the
// instructions changes whether the arm is on or off. `@line:character` is where the name starts (selectionRange of a hierarchical
// answer, else the start of the range): the position for goToDefinition / findReferences after adding 1. The `detail` of a symbol
// (a signature for some servers) stays whole. Every other operation and tool is untouched; an answer that is not a valid symbol
// list (any entry, any depth) is left as it is (fail-open).
// Off with FACTORY_LSP_COMPACT=0 (agent-run.sh sets it for the "off" arm of the A/B).
const KINDS = {
  1: "file", 2: "module", 3: "namespace", 4: "package", 5: "class", 6: "method", 7: "property", 8: "field", 9: "constructor",
  10: "enum", 11: "interface", 12: "function", 13: "variable", 14: "constant", 15: "string", 16: "number", 17: "boolean",
  18: "array", 19: "object", 20: "key", 21: "null", 22: "enummember", 23: "struct", 24: "event", 25: "operator", 26: "typeparam",
}

// 1-based like the lsp tool's own line/character input: L<line>:<column> and, for a multi-line symbol, -<last line>. The column is
// the start of the symbol's range (what the raw answer also gave), so goToDefinition / findReferences can be called from it.
const pos = (p) => p && Number.isInteger(p.line) && Number.isInteger(p.character)

const span = (s) => {
  const r = s.range || (s.location && s.location.range)
  if (!r || !pos(r.start) || !Number.isInteger(r.end && r.end.line)) return undefined
  const sel = s.selectionRange && pos(s.selectionRange.start) ? s.selectionRange.start : r.start
  const lines = r.start.line === r.end.line ? `L${r.start.line}` : `L${r.start.line}-${r.end.line}`
  return ` ${lines} @${sel.line}:${sel.character}`
}

const valid = (s) =>
  s && typeof s === "object" && typeof s.name === "string" && Number.isInteger(s.kind) && span(s) !== undefined &&
  (s.children === undefined || (Array.isArray(s.children) && s.children.every(valid)))

const line = (s, depth) => {
  const kind = KINDS[s.kind] || `kind${s.kind}`
  const detail = typeof s.detail === "string" && s.detail.trim() ? ` ${s.detail.trim().replace(/\s+/g, " ")}` : ""
  return `${"  ".repeat(depth)}${kind} ${s.name}${span(s)}${detail}`
}

// DocumentSymbol[] (hierarchical: children) or SymbolInformation[] (flat: containerName); the order of the server is kept
export function compact(text) {
  let data
  try { data = JSON.parse(text) } catch { return undefined }
  if (!Array.isArray(data) || data.length === 0 || !data.every(valid)) return undefined
  const out = []
  const walk = (list, depth) => {
    for (const s of list) {
      out.push(line(s, depth))
      if (Array.isArray(s.children) && s.children.length) walk(s.children, depth + 1)
    }
  }
  if (data.some((s) => Array.isArray(s.children))) walk(data, 0)
  else {
    // flat list: indent by the chain of containerName (the first entry of a name counts, as a container may come after its child)
    const byName = new Map()
    for (const s of data) if (!byName.has(s.name)) byName.set(s.name, s)
    const depthOf = (s, seen = new Set()) => {
      const parent = s.containerName ? byName.get(s.containerName) : undefined
      if (!parent || parent === s || seen.has(parent)) return 0
      seen.add(s)
      return 1 + depthOf(parent, seen)
    }
    for (const s of data) out.push(line(s, depthOf(s)))
  }
  return `${out.length} symbols (L<first line>[-<last line>] @<line>:<character>, counted from 0 like the raw LSP answer: add 1 for read offset and lsp input):\n${out.join("\n")}`
}

export default {
  id: "factory-lsp-compact",
  server: async () => ({
    "tool.execute.after": async (input, output) => {
      try {
        if (process.env.FACTORY_LSP_COMPACT === "0") return
        if (input.tool !== "lsp" || !input.args || input.args.operation !== "documentSymbol") return
        if (!output || typeof output.output !== "string") return
        const text = compact(output.output)
        if (text !== undefined && text.length < output.output.length) output.output = text
      } catch {
        // fail-open: the original answer stays
      }
    },
  }),
}
