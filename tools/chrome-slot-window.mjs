// Prototype of the designed placement process (docs/chrome-window-visibility.md "Placement policy").
//   node chrome-slot-window.mjs open  <http-cdp-url> <owner>   -> own browser context + window in the lowest free slot
//   node chrome-slot-window.mjs close <http-cdp-url> <owner>   -> dispose that owner's context, free its slot
//   node chrome-slot-window.mjs list  <http-cdp-url>
//   node chrome-slot-window.mjs heal  <http-cdp-url>            -> one self-heal pass (JSON report)
//   node chrome-slot-window.mjs watch <http-cdp-url> [seconds]  -> heal every N s (default 2) until killed
// Self-heal: every managed window is compared with its slot; drift (moved/resized/minimized/maximized, or Chrome re-applying a saved
// placement) is corrected and re-verified. Windows in the DEFAULT context (what the MCP wrappers drive today) are adopted into free slots
// as owner "default-<windowId>" (or "ctx-<windowId>" for a non-default context, e.g. @playwright/mcp --isolated). Max 6 slots; a 7th window is refused (unmanaged windows past 6 are left alone and reported).
// Slot order and geometry: chrome-slots.mjs.
// State: $SLOTS_DIR (default /tmp/wsl-windows-bridge-chrome-slots)/<owner>.json; slots whose context vanished are reclaimed.
import { execFileSync } from 'node:child_process';
import { mkdirSync, readdirSync, readFileSync, writeFileSync, rmSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { slotList } from './chrome-slots.mjs';
const here = dirname(fileURLToPath(import.meta.url));
const dir = process.env.SLOTS_DIR || '/tmp/wsl-windows-bridge-chrome-slots';
const [cmd, url, owner] = process.argv.slice(2);

function monitors() {
  const env = JSON.parse(execFileSync(join(here, '../bin/win-pwsh'), ['-Command', readFileSync(join(here, 'win-monitors.ps1'), 'utf8')]));
  return JSON.parse(env.stdout);
}
function withLock(fn) {  // mkdir lock: atomic, spin up to 10 s
  mkdirSync(dir, { recursive: true });
  const lock = join(dir, '.lock'); const end = Date.now() + 10000;
  for (;;) { try { mkdirSync(lock); break; } catch (e) {
    if (e.code !== 'EEXIST' || Date.now() > end) throw e;
    try { if (Date.now() - statSync(lock).mtimeMs > 30000) rmSync(lock, { recursive: true, force: true }); } catch {}   // holder killed mid-pass: recover a stale lock
    execFileSync('sleep', ['0.1']); } }
  return fn().finally(() => rmSync(lock, { recursive: true, force: true }));
}
// Chrome overwrites bounds set during window init and may re-apply a saved placement (observed: 2nd window reverted to profile
// placement while the call reported success), so set -> settle -> read back, and succeed only after two consecutive matching reads.
const near = (g, d) => ['left', 'top'].every((k) => Math.abs(g[k] - d[k]) <= 3) && g.windowState === 'normal';
async function place(s, windowId, dip) {
  let held = 0;
  for (let i = 0; i < 25 && held < 2; i++) {
    await s.send('Browser.setWindowBounds', { windowId, bounds: { ...dip, windowState: 'normal' } });
    await new Promise((r) => setTimeout(r, 200));
    held = near((await s.send('Browser.getWindowBounds', { windowId })).bounds, dip) ? held + 1 : 0;
  }
  return held >= 2;
}
const entries = () => readdirSync(dir).filter((f) => f.endsWith('.json')).map((f) => JSON.parse(readFileSync(join(dir, f), 'utf8')));

// Browser-level CDP over a raw WebSocket, not Playwright: a Playwright client attached to a browser auto-dismisses every JS dialog in
// contexts it sees (no 'dialog' listener), which broke handle_dialog for @playwright/mcp --isolated and chrome-devtools-mcp. Raw
// browser-level calls never send Page.enable, so this process cannot touch a page's dialog. No Origin header; no reconnect (the caller restarts).
async function connectBrowser(httpUrl) {
  if (typeof WebSocket !== 'function') throw new Error('global WebSocket missing (Node 22+ required)');
  const wsUrl = (await (await fetch(`${httpUrl.replace(/\/$/, '')}/json/version`)).json()).webSocketDebuggerUrl;
  const ws = new WebSocket(wsUrl); let id = 0; const pend = new Map();
  const failAll = (why) => { for (const { rej, timer } of pend.values()) { clearTimeout(timer); rej(new Error(why)); } pend.clear(); };
  ws.onmessage = (m) => { const d = JSON.parse(m.data); const p = d.id && pend.get(d.id); if (!p) return; pend.delete(d.id); clearTimeout(p.timer); d.error ? p.rej(new Error(`${d.error.message} (${d.error.code})`)) : p.res(d.result); };
  ws.onclose = () => failAll('CDP socket closed'); ws.onerror = () => failAll('CDP socket error');
  await new Promise((res, rej) => { ws.onopen = res; setTimeout(() => rej(new Error('CDP connect timeout')), 10000); });
  return { send: (method, params = {}) => new Promise((res, rej) => { const i = ++id; const timer = setTimeout(() => { pend.delete(i); rej(new Error(`CDP ${method} timed out`)); }, 15000); pend.set(i, { res, rej, timer }); ws.send(JSON.stringify({ id: i, method, params })); }), close: () => ws.close() };
}
const s = await connectBrowser(url); const b = s;
try {
  if (cmd === 'list') { mkdirSync(dir, { recursive: true }); console.log(JSON.stringify(entries())); }
  else if (cmd === 'heal' || cmd === 'watch') {
    const every = Number(process.argv[4] || 2) * 1000;
    for (;;) {
      const report = await withLock(async () => {
        const { browserContextIds } = await s.send('Target.getBrowserContexts');
        for (const e of entries()) if (!browserContextIds.includes(e.contextId) && !e.contextId.startsWith('default')) rmSync(join(dir, `${e.owner}.json`));
        const { targetInfos } = await s.send('Target.getTargets'); const slots = slotList(monitors()); const rep = [];
        const winOf = async (t) => (await s.send('Browser.getWindowForTarget', { targetId: t })).windowId;
        const pages = targetInfos.filter((t) => t.type === 'page'); const wins = new Map();
        for (const t of pages) wins.set(await winOf(t.targetId), t);
        for (const e of entries()) {   // retire records whose window is gone; otherwise verify/heal the managed window
          if (!wins.has(e.windowId)) { rmSync(join(dir, `${e.owner}.json`)); rep.push({ owner: e.owner, action: 'retired' }); continue; }
          const slot = slots.find((x) => x.n === e.slot); const g = (await s.send('Browser.getWindowBounds', { windowId: e.windowId })).bounds;
          if (near(g, slot.dip)) { rep.push({ owner: e.owner, slot: e.slot, action: 'ok' }); continue; }
          const healed = await place(s, e.windowId, slot.dip); rep.push({ owner: e.owner, slot: e.slot, action: healed ? 'healed' : 'FAILED', was: g });
        }
        const managed = new Set(entries().map((e) => e.windowId));
        for (const [windowId, t] of wins) {   // adopt unmanaged default-context windows into the lowest free slot
          if (managed.has(windowId)) continue;   // windows in non-default contexts (e.g. @playwright/mcp --isolated) are adopted too
          const used = entries().map((e) => e.slot); const slot = slots.find((x) => !used.includes(x.n));
          if (!slot) { rep.push({ windowId, action: 'unmanaged-no-free-slot' }); continue; }
          const okp = await place(s, windowId, slot.dip); const inCtx = t.browserContextId && browserContextIds.includes(t.browserContextId);
          const owner = `${inCtx ? 'ctx' : 'default'}-${windowId}`;
          if (okp) writeFileSync(join(dir, `${owner}.json`), JSON.stringify({ owner, slot: slot.n, contextId: inCtx ? t.browserContextId : 'default', targetId: t.targetId, windowId, dip: slot.dip, px: slot.px }));
          rep.push({ owner, slot: slot.n, action: okp ? 'adopted' : 'FAILED' });
        }
        return rep;
      });
      console.log(JSON.stringify({ t: new Date().toISOString(), report }));
      if (cmd === 'heal') { if (report.some((r) => r.action === 'FAILED')) process.exitCode = 1; break; }
      await new Promise((r) => setTimeout(r, every));
    }
  }
  else if (cmd === 'open') await withLock(async () => {
    const { browserContextIds } = await s.send('Target.getBrowserContexts');
    for (const e of entries()) if (e.contextId !== 'default' && !browserContextIds.includes(e.contextId)) rmSync(join(dir, `${e.owner}.json`));   // reclaim dead owners
    const live = entries();
    if (live.some((e) => String(e.owner) === owner)) throw new Error(`owner ${owner} already has a window`);
    const slot = slotList(monitors()).find((sl) => !live.some((e) => e.slot === sl.n));
    if (!slot) throw new Error('no free portrait slot (max 6)');
    const { browserContextId } = await s.send('Target.createBrowserContext', { disposeOnDetach: false });
    const { targetId } = await s.send('Target.createTarget', { url: 'about:blank', newWindow: true, browserContextId });
    const { windowId } = await s.send('Browser.getWindowForTarget', { targetId });
    if (!(await place(s, windowId, slot.dip))) { await s.send('Target.disposeBrowserContext', { browserContextId }); throw new Error(`window did not hold slot ${slot.n} bounds`); }
    const rec = { owner, slot: slot.n, contextId: browserContextId, targetId, windowId, dip: slot.dip, px: slot.px };
    writeFileSync(join(dir, `${owner}.json`), JSON.stringify(rec)); console.log(JSON.stringify(rec));
  });
  else if (cmd === 'close') await withLock(async () => {
    const f = join(dir, `${owner}.json`); const e = JSON.parse(readFileSync(f, 'utf8'));
    await s.send('Target.disposeBrowserContext', { browserContextId: e.contextId }).catch(() => {});
    rmSync(f); console.log(JSON.stringify({ closed: owner, freedSlot: e.slot }));
  });
  else throw new Error('usage: open|close|list <cdp-url> [owner]');
} finally { try { b.close(); } catch {} }
