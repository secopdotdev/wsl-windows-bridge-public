// Slot geometry, shared by the healer (chrome-slot-window.mjs) and by bin/win-chrome-doctor and the launch flags (chrome-doctor.mjs).
// Policy: docs/chrome-window-visibility.md "Placement policy". Monitors are win-monitors.ps1's output (physical px).
// Slot order: portrait monitors (taller than wide) sorted left->right; 3 equal rows each; row-major (top row first, left to right).
const ROWS = 3;
// Chrome's window rect includes a transparent resize frame (measured via DWM extended frame bounds: 8 px left/right/bottom, 0 top at
// 125% DPI). Expand the VISIBLE slot by it so visible edges meet the monitor edges and each row starts exactly where the last ends.
const INSET = { l: 8, r: 8, b: 8 };

export const isPortrait = (m) => m.B - m.T > m.R - m.L;

export function slotList(mons) {
  const portrait = mons.filter(isPortrait).sort((a, b) => a.L - b.L);
  const out = [];
  for (let row = 0; row < ROWS; row++) for (const m of portrait) {
    const h = (m.B - m.T) / ROWS, s = m.dpi / 96;
    const T = Math.round(m.T + row * h);                       // visible top: previous row's visible bottom, no gap or overlap
    const vis = { L: m.L, T, R: m.R, B: Math.round(m.T + (row + 1) * h) };
    const px = { L: vis.L - INSET.l, T: vis.T, W: vis.R - vis.L + INSET.l + INSET.r, H: vis.B - vis.T + INSET.b };
    out.push({ n: out.length + 1, vis, px, scale: s, dip: { left: Math.round(px.L / s), top: Math.round(px.T / s), width: Math.floor(px.W / s), height: Math.floor(px.H / s) - (row === ROWS - 1 ? 1 : 0) } });   // size floors so a window never bleeds past a monitor edge (DIP->px rounding)
  }
  return out;
}
