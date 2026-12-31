#requires -Version 5.1
<#
.SYNOPSIS
    Where does the Rust rescue panel actually land?
.DESCRIPTION
    Finds the nvfix-tray window and reports its rectangle in PHYSICAL pixels, the monitor
    it sits on, and the DPI Windows reports for it.

    The caller must be per-monitor aware or every rectangle it reads is virtualised (a
    1920x900 monitor on 150% scaling reads as 1280x600) - which is exactly the trap this
    script exists to check, so it sets the thread awareness context before asking.
#>
[CmdletBinding()]
param([string]$Class = 'NvfixPanelWnd')

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class NvfixProbe
{
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct MONITORINFOEX
    {
        public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
    }

    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowW(string cls, IntPtr title);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfoW(IntPtr m, ref MONITORINFOEX mi);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int idx);

    public static IntPtr MakePerMonitorAware()
    {
        // -4 = DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        return SetThreadDpiAwarenessContext(new IntPtr(-4));
    }

    public static IntPtr Find(string cls) { return FindWindowW(cls, IntPtr.Zero); }

    public static string Describe(IntPtr h)
    {
        RECT r; GetWindowRect(h, out r);
        IntPtr mon = MonitorFromWindow(h, 2);
        MONITORINFOEX mi = new MONITORINFOEX();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
        string dev = "(unknown)", mrect = "";
        if (GetMonitorInfoW(mon, ref mi))
        {
            dev = mi.szDevice;
            mrect = string.Format("{0},{1} {2}x{3}", mi.rcMonitor.Left, mi.rcMonitor.Top,
                                  mi.rcMonitor.Right - mi.rcMonitor.Left, mi.rcMonitor.Bottom - mi.rcMonitor.Top);
        }
        int ex = GetWindowLong(h, -20);
        bool topmost = (ex & 0x8) != 0, tool = (ex & 0x80) != 0;
        return string.Format(
            "window {0},{1} {2}x{3} | visible={4} | on monitor {5} [{6}] | window dpi {7} | topmost={8} toolwindow={9}",
            r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top,
            IsWindowVisible(h), dev, mrect, GetDpiForWindow(h), topmost, tool);
    }
}
'@

[NvfixProbe]::MakePerMonitorAware() | Out-Null
$h = [NvfixProbe]::Find($Class)
if ($h -eq [IntPtr]::Zero) { "window class '$Class' NOT FOUND"; exit 1 }
[NvfixProbe]::Describe($h)
