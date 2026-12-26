#!/usr/bin/env bash
# A Playwright click on the shared automation Chrome still lands with the window minimised (without the
# anti-throttling launch switches, requestAnimationFrame stops and every click hangs). Needs the Windows host.
set -u
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# CLICK_CDP_URL points the same check at another Chrome (negative control); that Chrome is left running.
if [[ -n ${CLICK_CDP_URL-} ]]; then cdp=$CLICK_CDP_URL; else
cdp=$(WIN_CHROME_WATCH=0 "$repo/bin/win-chrome-ensure" --owner-pid $$ </dev/null | jq -er 'select(.ready) | .cdp_url') || { echo "FAIL scrap chrome not ready"; exit 1; }
trap '"$repo/bin/win-chrome-kill" --owner-pid $$ >/dev/null 2>&1' EXIT
fi
cd "$repo" && CDP_URL="$cdp" timeout 90 node --input-type=module <<'JS'
import { chromium } from 'playwright-core';
const browser = await chromium.connectOverCDP(process.env.CDP_URL);
const page = await browser.contexts()[0].newPage();
let rc = 1;
try {
  await page.setContent('<button onclick="document.title=\'clicked\'">go</button>');
  const cdp = await page.context().newCDPSession(page);
  const { windowId } = await cdp.send('Browser.getWindowForTarget');
  await cdp.send('Browser.setWindowBounds', { windowId, bounds: { windowState: 'minimized' } });
  await new Promise(r => setTimeout(r, 5000));
  const { bounds } = await cdp.send('Browser.getWindowBounds', { windowId });
  if (bounds.windowState !== 'minimized') throw new Error(`window not minimised: ${bounds.windowState}`);
  await page.click('button', { timeout: 10000 });
  if ((await page.title()) !== 'clicked') throw new Error('click did not reach the page');
  console.log('PASS click lands with the window minimised');
  rc = 0;
} catch (e) {
  console.log(`FAIL click with minimised window: ${e.message.split('\n')[0]}`);
} finally {
  const s = await page.context().newCDPSession(page);
  const { windowId } = await s.send('Browser.getWindowForTarget');
  await s.send('Browser.setWindowBounds', { windowId, bounds: { windowState: 'normal' } });
  await page.close();
  await browser.close();
}
process.exit(rc);
JS
