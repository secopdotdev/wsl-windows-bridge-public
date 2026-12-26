# Emit JSON: [{pid,state,L,T,R,B}] per top-level window of the Chrome using one profile; visible (DWM extended-frame) rect, physical px.
# Read-only. bin/win-chrome-doctor replaces __PROFILE__ with a path it has validated.
$ErrorActionPreference = 'Stop'
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;
public class W {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  public delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint c);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out R r, int sz);
  [StructLayout(LayoutKind.Sequential)] public struct R { public int L,T,R2,B; }
  public static List<string> Of(List<uint> pids) { var o = new List<string>();
    EnumWindows((h, l) => { uint p; GetWindowThreadProcessId(h, out p); var c = new StringBuilder(64); GetClassName(h, c, 64);
      // GetWindow(h, 4) is the owner: menus, tooltips and other popups have one
      if (pids.Contains(p) && IsWindowVisible(h) && GetWindow(h, 4) == IntPtr.Zero && c.ToString() == "Chrome_WidgetWin_1") {
        R r; DwmGetWindowAttribute(h, 9, out r, 16);
        o.Add(String.Format("{{\"pid\":{0},\"state\":\"{1}\",\"L\":{2},\"T\":{3},\"R\":{4},\"B\":{5}}}", p, IsIconic(h) ? "minimized" : IsZoomed(h) ? "maximized" : "normal", r.L, r.T, r.R2, r.B)); }
      return true; }, IntPtr.Zero);
    return o; } }
"@
[void][W]::SetProcessDpiAwarenessContext([IntPtr](-4))
$want = '--user-data-dir=__PROFILE__'
$pids = New-Object 'System.Collections.Generic.List[uint32]'
foreach ($p in Get-CimInstance Win32_Process -Filter "Name='chrome.exe'") {
  $cmd = (("$($p.CommandLine)" -replace '"', '') -replace '/', '\') + ' '
  if ($cmd -like '*--type=*') { continue }
  # exact profile: a folder whose name only starts the same does not count
  if ($cmd.IndexOf("$want ", [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $cmd.IndexOf("$want\ ", [StringComparison]::OrdinalIgnoreCase) -ge 0) {
    $pids.Add([uint32]$p.ProcessId)
  }
}
"[" + ([W]::Of($pids) -join ",") + "]"
