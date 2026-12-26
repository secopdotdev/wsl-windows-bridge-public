// Read-only: print every Chrome top-level window's CDP bounds. Usage: node chrome-window-bounds.mjs <http-cdp-url>
import { chromium } from 'playwright-core';
const b = await chromium.connectOverCDP(process.argv[2]);
const s = await b.newBrowserCDPSession();
const { targetInfos } = await s.send('Target.getTargets');
const out = [];
for (const t of targetInfos.filter((t) => t.type === 'page')) {
  const { windowId, bounds } = await s.send('Browser.getWindowForTarget', { targetId: t.targetId });
  out.push({ targetId: t.targetId, url: t.url, windowId, bounds });
}
console.log(JSON.stringify(out));
await b.close();
