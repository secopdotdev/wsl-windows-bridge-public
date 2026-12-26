# Ground truth for tests: visible (DWM extended-frame) and raw rects, physical px, of the scrap Chrome (:19222) windows. Read-only.
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Text;
public class D { [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
 public delegate bool EP(IntPtr h, IntPtr l); [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
 [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h); [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
 [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
 [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out R r, int sz);
 [StructLayout(LayoutKind.Sequential)] public struct R { public int L,T,R2,B; } }
"@
[void][D]::SetProcessDpiAwarenessContext([IntPtr](-4))
$pids=@((Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | ? { $_.CommandLine -like '*19222*' -and $_.CommandLine -notmatch '--type=' }).ProcessId); $script:o=@()
$cb=[D+EP]{ param($h,$l) $p=0;[void][D]::GetWindowThreadProcessId($h,[ref]$p); $sb=New-Object Text.StringBuilder 64;[void][D]::GetClassName($h,$sb,64)
 if(($pids -contains [int]$p) -and [D]::IsWindowVisible($h) -and $sb.ToString() -eq 'Chrome_WidgetWin_1'){ $a=New-Object D+R;$b=New-Object D+R;[void][D]::GetWindowRect($h,[ref]$a);[void][D]::DwmGetWindowAttribute($h,9,[ref]$b,16)
  $script:o += "WINDOW rect=$($a.L),$($a.T),$($a.R2),$($a.B) visible=$($b.L),$($b.T),$($b.R2),$($b.B) inset(L,T,R,B)=$($b.L-$a.L),$($b.T-$a.T),$($a.R2-$b.R2),$($a.B-$b.B)" }; $true }
[void][D]::EnumWindows($cb,[IntPtr]::Zero); $script:o
