// Move/resize a Chrome window via CDP Browser.setWindowBounds. Usage: node chrome-set-window.mjs <http-cdp-url> <windowId> <left> <top> <width> <height>
import { chromium } from 'playwright-core';
const [url, windowId, left, top, width, height] = process.argv.slice(2);
const b = await chromium.connectOverCDP(url);
const s = await b.newBrowserCDPSession();
await s.send('Browser.setWindowBounds', { windowId: +windowId, bounds: { left: +left, top: +top, width: +width, height: +height, windowState: 'normal' } });
console.log(JSON.stringify((await s.send('Browser.getWindowBounds', { windowId: +windowId })).bounds));
await b.close();
