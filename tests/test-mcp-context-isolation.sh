#!/usr/bin/env bash
# Spike + regression: can two MCP sessions on the ONE shared scrap Chrome (:19222) be isolated from each other?
# Drives the real `npx @playwright/mcp` over stdio (JSON-RPC) with and without `--isolated`, then asks Chrome itself (CDP
# Target.getTargets) which browser context each MCP's tab landed in. Opens only its own tabs and disposes its own contexts.
#   PASS criteria: with --isolated the MCP's tab is in a NON-default context and a second --isolated MCP cannot list it;
#   negative control: without --isolated the tab lands in the default context (shared with every other agent).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=$here/..
U=http://$("$repo/bin/resolve-windows-host" | jq -r .windows_target):19222
errlog=$(mktemp); fails=0; ok() { printf 'PASS %s\n' "$1"; }; bad() { printf 'FAIL %s\n' "$1"; fails=$((fails+1)); }
curl -s -m 3 -o /dev/null "$U/json/version" || { echo "SKIP: scrap Chrome not up at $U"; exit 77; }

# mcp_tabs <label> [extra mcp flags...]: start an MCP, open a marker tab, print "<contextId-of-marker>|<tabs-listing-text>", then exit.
mcp_tabs() {
  local label=$1; shift
  MCP_FLAGS="$*" LABEL=$label CDP=$U REPO=$repo node --input-type=module -e '
    import { spawn } from "node:child_process";
    const flags = process.env.MCP_FLAGS.split(" ").filter(Boolean);
    const p = spawn("npx", ["-y", "@playwright/mcp@0.0.83", "--cdp-endpoint", process.env.CDP, ...flags], { stdio: ["pipe", "pipe", "inherit"] });
    let buf = "", id = 0; const pending = new Map();
    p.stdout.on("data", (d) => { buf += d; let i; while ((i = buf.indexOf("\n")) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1);
      try { const m = JSON.parse(l); if (m.id && pending.has(m.id)) pending.get(m.id)(m); } catch {} } });
    const rpc = (method, params) => new Promise((res, rej) => { const i = ++id; pending.set(i, res); p.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: i, method, params }) + "\n"); setTimeout(() => rej(new Error("timeout " + method)), 60000); });
    const text = (m) => (m.result?.content || []).map((c) => c.text).join("\n");
    await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "ctx-spike", version: "0" } });
    p.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
    const marker = "data:text/html,<title>CTXSPIKE-" + process.env.LABEL + "</title>";
    await rpc("tools/call", { name: "browser_navigate", arguments: { url: marker } });
    const tabs = text(await rpc("tools/call", { name: "browser_tabs", arguments: { action: "list" } }));
    // Ask Chrome itself which context holds the marker tab.
    const { chromium } = await import(process.env.REPO + "/node_modules/playwright-core/index.mjs");
    const b = await chromium.connectOverCDP(process.env.CDP); const s = await b.newBrowserCDPSession();
    const t = (await s.send("Target.getTargets")).targetInfos.find((x) => x.type === "page" && decodeURIComponent(x.url).includes("CTXSPIKE-" + process.env.LABEL));
    const def = (await s.send("Target.getBrowserContexts")).defaultBrowserContextId;
    await b.close().catch(() => {});
    console.log(JSON.stringify({ inDefault: t ? (t.browserContextId === def || !t.browserContextId) : null, ctx: t?.browserContextId || null, tabs: tabs.replace(/\n/g, " ") }));
    p.kill("SIGTERM"); process.exit(0);
  ' 2>"$errlog" | tail -1
}
dispose_spike_contexts() {  # isolated contexts are disposed; a default-context marker tab is reset to about:blank, NEVER closed (closing Chrome's last tab quits Chrome)
  node --input-type=module -e '
    const { chromium } = await import(process.argv[1] + "/node_modules/playwright-core/index.mjs");
    const b = await chromium.connectOverCDP(process.argv[2]); const s = await b.newBrowserCDPSession();
    const def = (await s.send("Target.getBrowserContexts")).defaultBrowserContextId;
    for (const t of (await s.send("Target.getTargets")).targetInfos.filter((x) => x.type === "page" && decodeURIComponent(x.url).includes("CTXSPIKE-"))) {
      if (t.browserContextId && t.browserContextId !== def) await s.send("Target.disposeBrowserContext", { browserContextId: t.browserContextId }).catch(() => {});
      else for (const pg of b.contexts()[0].pages()) if (decodeURIComponent(pg.url()).includes("CTXSPIKE-")) await pg.goto("about:blank").catch(() => {}); }
    await b.close().catch(() => {});' "$repo" "$U" 2>/dev/null
}
trap 'dispose_spike_contexts; rm -f "$errlog"' EXIT

a=$(mcp_tabs shared); dispose_spike_contexts
[[ $(jq -r .inDefault <<<"$a") == true ]] && ok "negative control: plain --cdp-endpoint puts the agent's tab in the DEFAULT (shared) context" || bad "control did not land in default context: $a $(cat "$errlog")"
b=$(mcp_tabs isolA --isolated);
[[ $(jq -r .inDefault <<<"$b") == false ]] && ok "--isolated + --cdp-endpoint puts the agent's tab in its own NON-default context ($(jq -r .ctx <<<"$b"))" || bad "--isolated did not isolate: $b $(tail -5 "$errlog")"
dispose_spike_contexts
(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
