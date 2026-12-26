# Emit JSON: [{L,T,R,B,wL,wT,wR,wB,dpi,primary}] physical px per monitor, rc = full monitor, w* = work area (excludes taskbar). Read-only.
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Collections.Generic;
public class M {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  public delegate bool MonProc(IntPtr m, IntPtr dc, ref RECT r, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr dc, IntPtr clip, MonProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr m, ref MI mi);
  [DllImport("shcore.dll")] public static extern int GetDpiForMonitor(IntPtr m, int t, out uint x, out uint y);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L,T,R,B; }
  [StructLayout(LayoutKind.Sequential)] public struct MI { public int cb; public RECT mon; public RECT work; public uint flags; }
  public static List<string> All() { var o = new List<string>();
    MonProc cb = (IntPtr m, IntPtr dc, ref RECT r, IntPtr l) => { uint x, y; GetDpiForMonitor(m, 0, out x, out y);
      var mi = new MI(); mi.cb = Marshal.SizeOf(typeof(MI)); GetMonitorInfo(m, ref mi);
      o.Add(String.Format("{{\"L\":{0},\"T\":{1},\"R\":{2},\"B\":{3},\"wL\":{4},\"wT\":{5},\"wR\":{6},\"wB\":{7},\"dpi\":{8},\"primary\":{9}}}", r.L, r.T, r.R, r.B, mi.work.L, mi.work.T, mi.work.R, mi.work.B, x, (mi.flags & 1) == 1 ? "true" : "false")); return true; };
    EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero); return o; } }
"@
[void][M]::SetProcessDpiAwarenessContext([IntPtr](-4))
"[" + ([M]::All() -join ",") + "]"
