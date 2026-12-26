// Holds ONE approved CDP connection to the operator's Chrome and publishes it as a Playwright bound browser, so each
// agent's @playwright/mcp can attach with --endpoint and open no new Chrome connection (no Allow prompt per dispatch).
// Started (detached) by bin/win-chrome-real-hold; not meant to be run by hand.
// Usage: node holder.mjs <cdp-or-ws-url> <state-dir> <bind-name> <idle-ttl-seconds>
// Env PWTEST_SOCKETS_DIR / PWTEST_SERVER_REGISTRY must point inside <state-dir> (the spawner sets them).
// Exits (and removes its ready/pid files) when: Chrome disconnects, the heartbeat fails, the idle stamp is older than the TTL, or SIGTERM.
import { chromium } from 'playwright-core';
import { connect } from 'node:net';
import { writeFileSync, rmSync, statSync, appendFileSync } from 'node:fs';
const [url, dir, name, ttlArg] = process.argv.slice(2);
const ttl = Number(ttlArg) * 1000;
if (!url || !dir || !name || !(ttl > 0)) { console.error('usage: holder.mjs <url> <dir> <name> <ttl-s>'); process.exit(64); }
const log = (m) => appendFileSync(`${dir}/holder.log`, `${new Date().toISOString()} ${m}\n`);
const cleanup = (code, why) => {
  log(`exit ${code}: ${why}`);
  for (const f of ['ready', 'pid']) rmSync(`${dir}/${f}`, { force: true });
  rmSync(`${dir}/s`, { recursive: true, force: true }); rmSync(`${dir}/r`, { recursive: true, force: true });
  process.exit(code);
};
writeFileSync(`${dir}/pid`, String(process.pid));
for (const s of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(s, () => cleanup(0, s));
// In mirrored mode a closed port hangs instead of refusing, which would read as "awaiting Allow" for the whole connect
// timeout. Chrome accepts TCP before it asks the operator, so no accept means no prompt is coming.
const listening = (target) => new Promise((resolve, reject) => {
  const { protocol, hostname, port } = new URL(target);
  const socket = connect({ host: hostname.replace(/^\[|\]$/g, ''), port: Number(port) || (/^(https|wss):$/.test(protocol) ? 443 : 80) });
  const done = (error) => { clearTimeout(timer); socket.destroy(); if (error) reject(error); else resolve(); };
  const timer = setTimeout(() => done(new Error('nothing accepted the connection within 5 s')), 5000);
  socket.once('connect', () => done()).once('error', done);
});
let browser;
try {
  await listening(url);
  log('connecting (Chrome shows an Allow prompt to the operator if this is the real profile)');
  browser = await chromium.connectOverCDP(url, { timeout: 180000 });
} catch (e) { cleanup(2, `connect failed: ${String(e).split('\n')[0]}`); }
browser.on('disconnected', () => cleanup(3, 'chrome disconnected'));
const ctxs = browser.contexts().length;
if (ctxs < 1) cleanup(4, 'no default context: refusing to bind (an attached MCP would create a cookie-less context)');
const bound = await browser.bind(name);
writeFileSync(`${dir}/ready`, JSON.stringify({ name, endpoint: bound.endpoint, contexts: ctxs, pid: process.pid }));
log(`bound ${name} contexts=${ctxs}`);
setInterval(async () => {
  try { await Promise.race([browser.version(), new Promise((_, r) => setTimeout(() => r(new Error('heartbeat timeout')), 15000))]); }
  catch (e) { return cleanup(5, `heartbeat failed: ${e.message}`); }
  let age; try { age = Date.now() - statSync(`${dir}/stamp`).mtimeMs; } catch { age = Infinity; }
  if (age > ttl) cleanup(0, `idle ${Math.round(age / 1000)}s > ttl`);
}, Number(process.env.HOLDER_TICK_MS) || 30000);
