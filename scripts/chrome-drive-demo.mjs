#!/usr/bin/env node
// Proof script: connects to the shared Windows-side Chrome instance over CDP-over-TCP
// (via bin/win-chrome-ensure, never a local chromium.launch()) and runs a real
// navigate->fill->click->screenshot cycle, then tears the instance down via bin/win-chrome-kill.
//
// The demo page is a small, self-contained inline HTML fixture (via page.setContent()) rather
// than an external URL -- deterministic, no external network dependency, no flaky selector
// timing.
//
// Screenshot bytes travel back to this Node client over the CDP WebSocket and are written via
// this process's own fs module -- a plain WSL path, no wslpath/cross-boundary translation
// needed.
//
// browser.close() on a CDP-connected browser disconnects the client only; it does NOT kill the
// remote Chrome process -- the explicit bin/win-chrome-kill call
// below is the actual, mandatory teardown step, always attempted (even on failure, via the
// outer try/finally) so a mid-script failure never leaves an unreleased ownership marker.

import { chromium } from 'playwright-core';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const repoRoot = path.resolve(__dirname, '..');
const winChromeEnsure = path.join(repoRoot, 'bin', 'win-chrome-ensure');
const winChromeKill = path.join(repoRoot, 'bin', 'win-chrome-kill');

const screenshotPath = process.argv[2] ?? '/tmp/chrome-automation-proof.png';
const ownerPid = String(process.pid);
const RESULT_MARKER = 'automation-proof-confirmed';

const DEMO_HTML = `<!doctype html>
<html>
<body>
<input id="demo-input" />
<button id="demo-submit" onclick="document.getElementById('demo-result').textContent='${RESULT_MARKER}'">Submit</button>
<div id="demo-result"></div>
</body>
</html>`;

async function driveChrome() {
  // stdio explicitly set to keep stdout captured (needed for
  // ensureOut/JSON.parse below) while forwarding stderr directly to this process's own stderr --
  // execFileSync's default stdio otherwise silently discards a successful child's stderr, which
  // would swallow bin/win-chrome-ensure's own diagnostics during a live forensic run.
  const ensureOut = execFileSync(winChromeEnsure, ['--owner-pid', ownerPid], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  const ensureResult = JSON.parse(ensureOut);
  if (ensureResult.ready !== true || !ensureResult.cdp_url) {
    throw new Error(`bin/win-chrome-ensure did not report ready: ${ensureOut}`);
  }

  const browser = await chromium.connectOverCDP(ensureResult.cdp_url);
  try {
    const context = browser.contexts()[0] ?? (await browser.newContext());
    const page = await context.newPage();
    try {
      await page.setContent(DEMO_HTML);
      await page.fill('#demo-input', 'automation-proof');
      await page.click('#demo-submit');

      const resultText = await page.textContent('#demo-result');
      if (resultText !== RESULT_MARKER) {
        throw new Error(`demo-result mismatch: expected "${RESULT_MARKER}", got "${resultText}"`);
      }

      await page.screenshot({ path: screenshotPath });
    } finally {
      await page.close();
    }
  } finally {
    await browser.close();
  }
}

let exitCode = 0;
try {
  await driveChrome();
  console.log(`chrome-drive-demo.mjs: OK, screenshot written to ${screenshotPath}`);
} catch (err) {
  exitCode = 1;
  console.error(`chrome-drive-demo.mjs failed: ${err?.stack ?? err}`);
} finally {
  try {
    // Same teardown diagnostic: stdout+stderr both inherited directly -- this call's return value was
    // already unused, so forwarding both streams to this process's own stdout/stderr surfaces
    // bin/win-chrome-kill's new "diag: resolved kill target ..." line for live forensic capture.
    execFileSync(winChromeKill, ['--owner-pid', ownerPid], {
      encoding: 'utf8',
      stdio: ['ignore', 'inherit', 'inherit'],
    });
  } catch (killErr) {
    console.error(`bin/win-chrome-kill invocation failed: ${killErr?.stack ?? killErr}`);
    exitCode = 1;
  }
}

process.exit(exitCode);
