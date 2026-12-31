#requires -Version 5.1
<#
.SYNOPSIS
    Prove, per taskbar window, whether the NVFix tray icon is actually painted there.

.DESCRIPTION
    The registry says an icon is "promoted"; it does not say which taskbar drew it. For the
    rescue path what matters is that the icon sits in the notification area of the taskbar on
    the NON-RTX display - the one that stays alive when the card wedges.

    For every Shell_TrayWnd (primary) and Shell_SecondaryTrayWnd (one per additional monitor)
    this walks the UI Automation tree and reports:
      * the monitor the taskbar is on (rect + size)
      * every button/icon name found in it
      * whether the NVFix icon is among them  -> MATCH
      * the tooltip/help text of the match, if any

    Read-only. UIA only sees what Explorer actually exposes, so an icon that is inside the
    overflow chevron (not promoted) will not be listed - that is the point of the check.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File diag\tray-visibility-probe.ps1
#>
[CmdletBinding()]
param(
    [string]$Match = 'NVFix',
    [switch]$All,
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
if ($OutFile) { Start-Transcript -Path $OutFile -Force | Out-Null }
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

if (-not ('NvFix.TaskbarProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace NvFix
{
    public static class TaskbarProbe
    {
        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
        [DllImport("user32.dll")] private static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool GetMonitorInfo(IntPtr hMon, ref MONITORINFO lpmi);

        [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] private struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }

        public class Bar
        {
            public long Handle;
            public string Class;
            public string Monitor;
            public string Rect;
            public bool Primary;
        }

        public static List<Bar> Get(string className)
        {
            List<Bar> list = new List<Bar>();
            EnumWindows(delegate(IntPtr h, IntPtr l)
            {
                StringBuilder sb = new StringBuilder(256);
                GetClassName(h, sb, sb.Capacity);
                if (sb.ToString() == className && IsWindowVisible(h))
                {
                    MONITORINFO mi = new MONITORINFO();
                    mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
                    IntPtr hm = MonitorFromWindow(h, 2);
                    Bar b = new Bar { Handle = h.ToInt64(), Class = sb.ToString(), Monitor = "?", Rect = "?", Primary = false };
                    RECT wr;
                    if (GetWindowRect(h, out wr))
                        b.Rect = string.Format("{0},{1} {2}x{3}", wr.Left, wr.Top, wr.Right - wr.Left, wr.Bottom - wr.Top);
                    if (GetMonitorInfo(hm, ref mi))
                    {
                        b.Monitor = string.Format("{0},{1} {2}x{3}", mi.rcMonitor.Left, mi.rcMonitor.Top,
                                                  mi.rcMonitor.Right - mi.rcMonitor.Left, mi.rcMonitor.Bottom - mi.rcMonitor.Top);
                        b.Primary = (mi.dwFlags & 1) != 0;
                    }
                    list.Add(b);
                }
                return true;
            }, IntPtr.Zero);
            return list;
        }
    }
}
'@
}

$found = 0
$checked = 0

foreach ($cls in @('Shell_TrayWnd', 'Shell_SecondaryTrayWnd')) {
    foreach ($bar in [NvFix.TaskbarProbe]::Get($cls)) {
        $checked++
        $host_ = if ($bar.Primary) { 'primary' } else { 'secondary' }
        Write-Host ''
        Write-Host ("== {0}  ({1})  rect {2}  monitor {3}  hwnd 0x{4:X}" -f $cls, $host_, $bar.Rect, $bar.Monitor, $bar.Handle)

        $root = $null
        try { $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$bar.Handle) } catch { }
        if ($null -eq $root) { Write-Host '   UIA: taskbar window not accessible'; continue }

        # NB: not $all - PowerShell variables are case-insensitive and $All is the switch.
        $elems = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                               [System.Windows.Automation.Condition]::TrueCondition)

        $names = New-Object System.Collections.Generic.List[string]
        $hit = $false
        foreach ($e in $elems) {
            $n = $e.Current.Name
            if ([string]::IsNullOrWhiteSpace($n)) { continue }
            $ct = $e.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''
            $names.Add("$n [$ct]")
            if ($All) {
                Write-Host ("      - '{0}' [{1}] class='{2}' id='{3}'" -f $n, $ct, $e.Current.ClassName, $e.Current.AutomationId)
            }
            if ($n -like "*$Match*") {
                $hit = $true
                $found++
                Write-Host ("   MATCH: '{0}' [{1}]  helptext='{2}'  enabled={3}  offscreen={4}" -f `
                    $n, $ct, $e.Current.HelpText, $e.Current.IsEnabled, $e.Current.IsOffscreen)
            }
        }

        $btns = @($names | Where-Object { $_ -like '*[Button]*' -or $_ -like '*[ListItem]*' })
        Write-Host ("   elements: {0} ({1} buttons/listitems)" -f $names.Count, $btns.Count)
        if ($btns.Count -gt 0) { Write-Host ("   buttons: {0}" -f (($btns | Select-Object -First 16) -join ' | ')) }
        if (-not $hit) { Write-Host ("   no '{0}' element in this taskbar" -f $Match) }
    }
}

Write-Host ''
if ($OutFile) { Stop-Transcript | Out-Null }
if ($found -gt 0) {
    Write-Host ("RESULT: NVFix icon found in {0} of {1} visible taskbar(s)." -f $found, $checked)
    exit 0
}
Write-Host ("RESULT: NVFix icon NOT found in any of the {0} visible taskbar(s)." -f $checked)
exit 1
