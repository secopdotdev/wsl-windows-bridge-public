// Proves how two concurrent CDP clients (as two agents' MCP servers would be) share one Chrome. Usage: node chrome-isolation-probe.mjs <http-cdp-url>
import { chromium } from 'playwright-core';
const url = process.argv[2];
const A = await chromium.connectOverCDP(url), B = await chromium.connectOverCDP(url);
const ctxA = A.contexts()[0], ctxB = B.contexts()[0];
const pa = await ctxA.newPage(); await pa.goto('data:text/html,<title>agentA</title>A');
await new Promise((r) => setTimeout(r, 500));
const bSees = ctxB.pages().map((p) => p.url().slice(0, 30));
const sameDefaultCtx = (await ctxA.cookies()).length === (await ctxB.cookies()).length;
// B can navigate A's page?
const target = ctxB.pages().find((p) => p.url().includes('agentA'));
let bCanNavigate = false, bCanClose = false;
if (target) { await target.goto('data:text/html,<title>hijacked</title>'); bCanNavigate = (await pa.title()) === 'hijacked'; await target.close(); bCanClose = pa.isClosed(); }
// per-agent window via new context + window
const iso = await A.newContext(); const pi = await iso.newPage();
const s = await A.newBrowserCDPSession(); const { targetInfos } = await s.send('Target.getTargets');
const wins = []; for (const t of targetInfos.filter((t) => t.type === 'page')) wins.push((await s.send('Browser.getWindowForTarget', { targetId: t.targetId })).windowId);
const bSeesIso = ctxB.pages().length + B.contexts().flatMap((c) => c.pages()).length;
console.log(JSON.stringify({ bSeesAPage: bSees, bCanNavigateAgentA: bCanNavigate, bCanCloseAgentA: bCanClose, newContextPageWindowIds: wins, distinctWindows: new Set(wins).size, bContexts: B.contexts().length }));
await pi.close(); await iso.close(); await A.close(); await B.close();
