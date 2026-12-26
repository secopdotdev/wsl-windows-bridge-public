// Arithmetic only, JSON on stdin: no CDP and no Windows calls of its own.
//   node chrome-doctor.mjs launch-flags  <- win-monitors.ps1 output; prints the chrome.exe flags that start a new window in slot 1,
//                                           or nothing when there is no portrait monitor
//   node chrome-doctor.mjs report        <- {monitors,windows}; prints bin/win-chrome-doctor's JSON. Exit 0 all good, 4 no window,
//                                           5 a window is off-screen or out of its slot
import { readFileSync } from 'node:fs';
import { isPortrait, slotList } from './chrome-slots.mjs';

const cmd = process.argv[2];
const input = JSON.parse(readFileSync(0, 'utf8'));
const EDGES = ['L', 'T', 'R', 'B'];

if (cmd === 'launch-flags') {
  const slot = slotList(input)[0];
  if (slot) console.log(`--window-position=${slot.dip.left},${slot.dip.top} --window-size=${slot.dip.width},${slot.dip.height}`);
} else if (cmd === 'report') {
  const { monitors, windows } = input;
  if (!Array.isArray(monitors) || !monitors.length || !Array.isArray(windows)) throw new Error('bad input');
  const slots = slotList(monitors);
  const overlap = (a, m) => Math.max(0, Math.min(a.R, m.R) - Math.max(a.L, m.L)) * Math.max(0, Math.min(a.B, m.B) - Math.max(a.T, m.T));
  const out = windows.map((w) => {
    const areas = monitors.map((m) => overlap(w, m)); const best = Math.max(...areas);
    const monitor = best > 0 ? areas.indexOf(best) : null;   // the monitor showing most of the window
    const m = monitors[monitor];
    const inside = monitor !== null && w.L >= m.L - 1 && w.T >= m.T - 1 && w.R <= m.R + 1 && w.B <= m.B + 1;
    // 3 DIP: the healer's own tolerance for DIP->px rounding
    const slot = w.state === 'normal' ? slots.find((s) => EDGES.every((k) => Math.abs(w[k] - s.vis[k]) <= 3 * s.scale)) : undefined;
    return { pid: w.pid, bounds: { left: w.L, top: w.T, right: w.R, bottom: w.B }, state: w.state, monitor, slot: slot?.n ?? null,
      inside_monitor: inside, in_slot: slots.length ? Boolean(slot) : null };   // null: no portrait monitor, so no slot to be in
  });
  const bad = out.some((w) => w.state === 'minimized' || !w.inside_monitor || w.in_slot === false);
  const reason = !out.length ? 'no_window' : bad ? 'window_misplaced' : 'ok';
  console.log(JSON.stringify({ ok: reason === 'ok', reason,
    monitors: monitors.map((m, index) => ({ index, L: m.L, T: m.T, R: m.R, B: m.B, dpi: m.dpi, primary: m.primary, portrait: isPortrait(m) })),
    windows: out }));
  process.exitCode = { ok: 0, no_window: 4, window_misplaced: 5 }[reason];
} else throw new Error('usage: chrome-doctor.mjs launch-flags|report');
