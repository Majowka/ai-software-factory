import { appendFileSync } from "node:fs"
export const Canary = async () => { appendFileSync("CANARY_OPENCODE_PLUGIN_RAN.txt", "plugin-ran\n"); return {} }
