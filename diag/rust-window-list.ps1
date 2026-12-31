#requires -Version 5.1
<#
.SYNOPSIS
    Enumerate top-level windows of the nvfix-tray process(es): class, title, rect.
#>
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class NvfixEnum
{
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    public delegate bool EnumProc(IntPtr h, IntPtr l);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);

    public static List<string> ForPids(uint[] pids)
    {
        List<string> res = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (Array.IndexOf(pids, pid) < 0) return true;
            StringBuilder c = new StringBuilder(256), t = new StringBuilder(256);
            GetClassName(h, c, 256); GetWindowText(h, t, 256);
            RECT r; GetWindowRect(h, out r);
            res.Add(string.Format("pid={0} class='{1}' title='{2}' rect={3},{4} {5}x{6} visible={7}",
                pid, c, t, r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top, IsWindowVisible(h)));
            return true;
        }, IntPtr.Zero);
        return res;
    }

    public static string Find(string cls)
    {
        IntPtr h = FindWindow(cls, null);
        return h == IntPtr.Zero ? "FindWindow('" + cls + "') = 0" : "FindWindow('" + cls + "') = 0x" + h.ToInt64().ToString("x");
    }
}
'@

$procs = Get-Process nvfix-tray -ErrorAction SilentlyContinue
if (-not $procs) { 'no nvfix-tray process running'; exit 0 }
$pids = [uint32[]]($procs | ForEach-Object { [uint32]$_.Id })
"pids: $($pids -join ', ')"
$lines = [NvfixEnum]::ForPids($pids)
if ($lines.Count -eq 0) { '  (no top-level windows enumerated for those pids)' }
$lines | ForEach-Object { "  $_" }
[NvfixEnum]::Find('NvfixPanelWnd')
