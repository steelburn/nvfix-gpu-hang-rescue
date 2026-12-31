#requires -Version 5.1
<#
.SYNOPSIS
    Map every active display to the GPU adapter that drives it, with the monitor's EDID identity.

.DESCRIPTION
    For each attached display device (\\.\DISPLAYn) EnumDisplayDevices gives
      * the adapter: friendly string + PnP device id (PCI\VEN_10DE = NVIDIA, VEN_8086 = Intel)
      * the monitor: friendly string + PnP device id (MONITOR\PHL0873 = Philips, GSM... = LG)
    and EnumDisplayMonitors gives the rectangle in window coordinates; EnumDisplaySettings adds
    the refresh rate. Read-only. This is the mapping the rescue design rests on: whichever
    display sits on a non-NVIDIA adapter keeps working when the RTX wedges, so that is where a
    rescue UI has to go.

    NB QueryDisplayConfig is deliberately not used: on this box it answers with the pseudo device
    "WinDisc" and 0 Hz for every path, so its answer is useless.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File diag\display-map.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

if (-not ('NvFix.DisplayMap' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace NvFix
{
    public static class DisplayMap
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct DISPLAY_DEVICE
        {
            public int cb;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
            public int StateFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum,
                                                      ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct DEVMODE
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
            public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
            public int dmFields;
            public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
            public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
            public short dmLogPixels;
            public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
            public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);

        [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left, Top, Right, Bottom; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct MONITORINFOEX
        {
            public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
        }

        private delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdc, ref RECT lprcMonitor, IntPtr dwData);

        [DllImport("user32.dll")]
        private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr dwData);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX mi);

        // Rectangles in the coordinate space windows use. EnumDisplaySettings is NOT usable for
        // this: on this box it answers in pre-DPI-virtualization units (e.g. 1280x600 where the
        // monitor really is 1920x900), so its position/size are 1.5x off for a DPI-aware caller.
        private static Dictionary<string, int[]> MonitorRects()
        {
            Dictionary<string, int[]> map = new Dictionary<string, int[]>();
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate(IntPtr hMon, IntPtr hdc, ref RECT r, IntPtr data)
            {
                MONITORINFOEX mi = new MONITORINFOEX();
                mi.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
                if (GetMonitorInfo(hMon, ref mi))
                {
                    RECT m = mi.rcMonitor;
                    map[mi.szDevice] = new int[] { m.Left, m.Top, m.Right - m.Left, m.Bottom - m.Top };
                }
                return true;
            }, IntPtr.Zero);
            return map;
        }

        public class Display
        {
            public string Device;        // \\.\DISPLAY25
            public string Adapter;       // NVIDIA GeForce RTX 5060 Ti
            public string AdapterId;     // PCI\VEN_10DE&DEV_2D04...
            public string MonitorName;   // Generic PnP Monitor / ltm tv
            public string MonitorId;     // MONITOR\PHL0873\{...}
            public bool Primary;
            public int X, Y, Width, Height, Hz;

            public string Vendor
            {
                get
                {
                    string p = (AdapterId ?? "").ToUpperInvariant();
                    if (p.Contains("VEN_10DE")) return "NVIDIA";
                    if (p.Contains("VEN_8086")) return "Intel";
                    if (p.Contains("VEN_1002")) return "AMD";
                    return "other";
                }
            }

            // EDID 3-letter manufacturer code out of MONITOR\PHL0873\...
            public string MonitorCode
            {
                get
                {
                    if (string.IsNullOrEmpty(MonitorId)) return "";
                    string[] parts = MonitorId.Split('\\');
                    if (parts.Length < 2) return "";
                    string m = parts[1];
                    return m.Length >= 3 ? m.Substring(0, 3) : m;
                }
            }

            public string Mode
            {
                get { return string.Format("{0},{1} {2}x{3} @{4}Hz", X, Y, Width, Height, Hz); }
            }
        }

        public static void MakeDpiAware() { try { SetProcessDPIAware(); } catch { } }

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        public static List<Display> Get()
        {
            List<Display> list = new List<Display>();
            Dictionary<string, int[]> rects = MonitorRects();
            for (uint i = 0; i < 32; i++)
            {
                DISPLAY_DEVICE dd = new DISPLAY_DEVICE();
                dd.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                if (!EnumDisplayDevices(null, i, ref dd, 0)) break;

                int flags = dd.StateFlags;
                bool attached = (flags & 0x1) != 0;   // DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
                if (!attached) continue;

                Display d = new Display();
                d.Device = dd.DeviceName;
                d.Adapter = dd.DeviceString;
                d.AdapterId = dd.DeviceID;
                d.Primary = (flags & 0x4) != 0;       // DISPLAY_DEVICE_PRIMARY_DEVICE

                DISPLAY_DEVICE mon = new DISPLAY_DEVICE();
                mon.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
                if (EnumDisplayDevices(dd.DeviceName, 0, ref mon, 0))
                {
                    d.MonitorName = mon.DeviceString;
                    d.MonitorId = mon.DeviceID;
                }

                DEVMODE dm = new DEVMODE();
                dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
                if (EnumDisplaySettings(dd.DeviceName, -1, ref dm)) d.Hz = dm.dmDisplayFrequency;
                int[] r;
                if (rects.TryGetValue(dd.DeviceName, out r))
                {
                    d.X = r[0]; d.Y = r[1]; d.Width = r[2]; d.Height = r[3];
                }
                list.Add(d);
            }
            return list;
        }
    }
}
'@
}

[NvFix.DisplayMap]::MakeDpiAware()
$all = [NvFix.DisplayMap]::Get()
if ($all.Count -eq 0) { throw 'no attached display devices' }
Write-Host ''
Write-Host ("{0,-14} {1,-7} {2,-30} {3,-22} {4,-8} {5}" -f 'device', 'vendor', 'adapter', 'monitor', 'code', 'mode')
foreach ($d in $all) {
    Write-Host ("{0,-14} {1,-7} {2,-30} {3,-22} {4,-8} {5}{6}" -f `
        $d.Device, $d.Vendor, $d.Adapter, $d.MonitorName, $d.MonitorCode, $d.Mode, $(if ($d.Primary) { '  PRIMARY' } else { '' }))
}

Write-Host ''
foreach ($d in $all) {
    Write-Host ("{0,-14} adapterId={1}" -f $d.Device, $d.AdapterId)
    Write-Host ("{0,-14} monitorId={1}" -f '', $d.MonitorId)
}

# EDID monitor name (descriptor tag 0xFC) straight out of the registry - Windows reports
# "Generic PnP Monitor" for all three here, which tells you nothing.
function Get-EdidInfo {
    param([string]$Code)
    $enum = 'HKLM:\SYSTEM\CurrentControlSet\Enum\DISPLAY'
    $key = Get-ChildItem $enum -ErrorAction SilentlyContinue |
           Where-Object { $_.PSChildName -like ($Code + '*') } | Select-Object -First 1
    if (-not $key) { return $null }
    foreach ($inst in @(Get-ChildItem $key.PSPath -ErrorAction SilentlyContinue)) {
        $p = Join-Path $inst.PSPath 'Device Parameters'
        $edid = $null
        try { $edid = (Get-ItemProperty -Path $p -Name EDID -ErrorAction Stop).EDID } catch { }
        if (-not $edid) { continue }
        $name = ''
        for ($o = 54; $o -le 108; $o += 18) {
            if ($edid[$o] -eq 0 -and $edid[$o + 1] -eq 0 -and $edid[$o + 3] -eq 0xFC) {
                $name = -join ($edid[($o + 5)..($o + 17)] |
                               Where-Object { $_ -ge 32 -and $_ -lt 127 } |
                               ForEach-Object { [char]$_ })
                break
            }
        }
        return [pscustomobject]@{
            Name = $name.Trim()
            Cm = ('{0}x{1}' -f [int]$edid[21], [int]$edid[22])
        }
    }
    return $null
}

Write-Host ''
Write-Host 'EDID identity (registry):'
foreach ($d in $all) {
    $ed = Get-EdidInfo -Code $d.MonitorCode
    if ($ed) {
        Write-Host ("{0,-14} {1,-4} name='{2}'  screen size {3} cm" -f $d.Device, $d.MonitorCode, $ed.Name, $ed.Cm)
    } else {
        Write-Host ("{0,-14} {1,-4} EDID not readable" -f $d.Device, $d.MonitorCode)
    }
}

Write-Host ''
$nvidia = @($all | Where-Object { $_.Vendor -eq 'NVIDIA' })
$rescue = @($all | Where-Object { $_.Vendor -ne 'NVIDIA' })
Write-Host ("on NVIDIA: {0}   on other adapters: {1}" -f $nvidia.Count, $rescue.Count)
foreach ($d in $rescue) {
    Write-Host ("  SURVIVES an RTX hang: {0}  monitor '{1}' [{2}]  {3}" -f $d.Device, $d.MonitorName, $d.MonitorCode, $d.Mode)
}
if ($rescue.Count -eq 0) { Write-Host '  none - a hang takes every display'; exit 1 }
exit 0
