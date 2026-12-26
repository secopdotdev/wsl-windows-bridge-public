#!/usr/bin/env node
// Measure MCP server cost over stdio. Usage:
//   mcp-measure.mjs list <label> <cdp-url> <npx-pkg> [flags...]        -> schema stats JSON
//   mcp-measure.mjs run  <scenario.json> <label> <cdp-url> <npx-pkg> [flags...]  -> per-call result sizes
// scenario.json: [{name, tool, args, [dropTab]}] ; args may use "$ref:<regex>" resolved from last text (first match group 1)
import { spawn } from "node:child_process"; import fs from "node:fs";
const [mode, ...rest] = process.argv.slice(2);
let scen = null; if (mode === "run") scen = JSON.parse(fs.readFileSync(rest.shift(), "utf8"));
const [label, cdp, pkg, ...flags] = rest;
const isPw = pkg.includes("playwright");
const argv = ["-y", pkg, ...(isPw ? ["--cdp-endpoint", cdp] : ["--browserUrl", cdp]), ...flags];
const p = spawn("npx", argv, { stdio: ["pipe", "pipe", "ignore"] });
let buf = "", id = 0; const pend = new Map();
p.stdout.on("data", d => { buf += d; let i; while ((i = buf.indexOf("\n")) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); try { const m = JSON.parse(l); if (m.id && pend.has(m.id)) pend.get(m.id)(m); } catch {} } });
const rpc = (method, params, to = 90000) => new Promise((res, rej) => { const i = ++id; pend.set(i, res); p.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: i, method, params }) + "\n"); setTimeout(() => rej(new Error("timeout " + method)), to); });
const init = await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: { roots: {} }, clientInfo: { name: "measure", version: "0" } });
p.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
const est = s => Math.ceil(s.length / 3.5);
const tl = await rpc("tools/list", {});
const tools = tl.result.tools;
if (mode === "list") {
  const raw = JSON.stringify(tools);
  console.log(JSON.stringify({ label, flags, version: init.result.serverInfo, tool_count: tools.length, tools_bytes: Buffer.byteLength(raw), tools_est_tokens: est(raw), instructions_bytes: Buffer.byteLength(init.result.instructions || ""), instructions_est_tokens: est(init.result.instructions || ""), names: tools.map(t => t.name) }));
} else {
  const out = []; let last = ""; const hist = [];
  for (const s of scen) {
    let args = JSON.parse(JSON.stringify(s.args || {}), (k, v) => v);
    const sub = o => { for (const k in o) { if (typeof o[k] === "string" && o[k].startsWith("$ref:")) { let m = null; for (let h = hist.length - 1; h >= 0 && !m; h--) m = hist[h].match(new RegExp(o[k].slice(o[k].startsWith("$ref:#") ? 6 : 5))); o[k] = m ? (isNaN(m[1]) || m[1] === "" ? m[1] : (o[k].startsWith("$ref:#") ? m[1] : Number(m[1]))) : "NOREF"; } else if (o[k] && typeof o[k] === "object") sub(o[k]); } }; sub(args);
    let r; try { r = await rpc("tools/call", { name: s.tool, arguments: args }); } catch (e) { out.push({ name: s.name, tool: s.tool, error: String(e) }); continue; }
    const c = r.result?.content || []; const text = c.filter(x => x.type === "text").map(x => x.text).join("\n"); const imgs = c.filter(x => x.type === "image");
    const err = r.error ? JSON.stringify(r.error) : (r.result?.isError ? "isError" : "");
    last = text; hist.push(text);
    out.push({ name: s.name, tool: s.tool, text_bytes: Buffer.byteLength(text), text_est_tokens: est(text), images: imgs.length, image_b64_bytes: imgs.reduce((a, x) => a + x.data.length, 0), err, preview: text.slice(0, s.preview ?? 0) });
  }
  console.log(JSON.stringify({ label, flags, results: out }));
}
p.kill("SIGTERM"); process.exit(0);
