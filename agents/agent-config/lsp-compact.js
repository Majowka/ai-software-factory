// OpenCode plugin of the factory: a compact answer of the `lsp` tool for `documentSymbol`.
//
// OpenCode answers documentSymbol with the whole symbol list as pretty-printed JSON, about 35 tokens per symbol (name, kind, a
// uri, two positions with line and character, indentation): 8-10k tokens for one file, and the context carries it through every
// later turn. In plans on OpenCode Go it was 32% of the tokens (11% of the calls). This hook rewrites that one answer to one line per
// symbol: `<indent><kind> <name> L<line>:<column>[-<last line>]` (1-based like the Read tool's offset and the lsp tool's input, so the model can
// read exactly that range and call goToDefinition / findReferences from the start), the container of a flat list is shown by indentation, the `detail` of a symbol (a signature for some servers) stays.
// Every other operation and tool is untouched; an answer that is not a symbol list is left as it is (fail-open).
// Off with FACTORY_LSP_COMPACT=0 (agent-run.sh sets it for the "off" arm of the A/B).
const KINDS = {
  1: "file", 2: "module", 3: "namespace", 4: "package", 5: "class", 6: "method", 7: "property", 8: "field", 9: "constructor",
  10: "enum", 11: "interface", 12: "function", 13: "variable", 14: "constant", 15: "string", 16: "number", 17: "boolean",
  18: "array", 19: "object", 20: "key", 21: "null", 22: "enummember", 23: "struct", 24: "event", 25: "operator", 26: "typeparam",
}

// 1-based like the lsp tool's own line/character input: L<line>:<column> and, for a multi-line symbol, -<last line>. The column is
// the start of the symbol's range (what the raw answer also gave), so goToDefinition / findReferences can be called from it.
const range = (s) => {
  const r = s && (s.range || (s.location && s.location.range))
  if (!r || !r.start || !r.end || !Number.isInteger(r.start.line) || !Number.isInteger(r.end.line)) return ""
  const col = Number.isInteger(r.start.character) ? `:${r.start.character + 1}` : ""
  return r.start.line === r.end.line ? ` L${r.start.line + 1}${col}` : ` L${r.start.line + 1}${col}-${r.end.line + 1}`
}

const line = (s, depth) => {
  const kind = KINDS[s.kind] || `kind${s.kind}`
  const detail = typeof s.detail === "string" && s.detail.trim() ? ` ${s.detail.trim().replace(/\s+/g, " ").slice(0, 80)}` : ""
  return `${"  ".repeat(depth)}${kind} ${s.name}${range(s)}${detail}`
}

// DocumentSymbol[] (hierarchical: children) or SymbolInformation[] (flat: containerName); the order of the server is kept
export function compact(text) {
  let data
  try { data = JSON.parse(text) } catch { return undefined }
  if (!Array.isArray(data) || data.length === 0) return undefined
  if (!data.every((s) => s && typeof s === "object" && typeof s.name === "string" && Number.isInteger(s.kind))) return undefined
  const out = []
  const walk = (list, depth) => {
    for (const s of list) {
      out.push(line(s, depth))
      if (Array.isArray(s.children) && s.children.length) walk(s.children, depth + 1)
    }
  }
  if (data.some((s) => Array.isArray(s.children))) walk(data, 0)
  else {
    // flat list: indent by the depth of the container chain (containerName is a name, not a path: nested equal names stay shallow)
    const depthOf = new Map()
    for (const s of data) {
      const parent = s.containerName ? depthOf.get(s.containerName) : undefined
      const depth = parent === undefined ? 0 : parent + 1
      if (!depthOf.has(s.name)) depthOf.set(s.name, depth)
      out.push(line(s, depth))
    }
  }
  return `${out.length} symbols (L<line>:<column>[-<last line>], 1-based like the lsp tool input and the Read offset):\n${out.join("\n")}`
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
