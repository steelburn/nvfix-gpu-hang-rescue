#requires -Version 5.1
<#
.SYNOPSIS
    Screen-capture the live rescue panel, acrylic backdrop included.
.DESCRIPTION
    `nvfix-tray.exe --preview` proves the *paint* (GDI+ paths) but composites over a
    stand-in gradient, because the real acrylic backdrop belongs to the compositor. This
    script takes the other half: it BitBlts the panel's rectangle straight off the screen
    DC, so what is measured is the composited result - DWM rounding, acrylic blur, the
    card, the text, all of it - plus an 8 px margin of plain desktop around the window
    (so "is the blur clipped to the rounded corner" can be answered).

    The thread is switched to per-monitor-v2 before any coordinate is read, otherwise the
    rectangles are virtualised.

    Window class: NvfixPanelWnd. Output: diag\out-panel-live.bmp (32-bit, margin included).
#>
[CmdletBinding()]
param(
    [string]$Class = 'NvfixPanelWnd',
    [string]$Path,
    [int]$Margin = 8
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is empty when this is a param default under -File, so resolve it here.
if (-not $Path) { $Path = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'out-panel-live.bmp' }

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }

[StructLayout(LayoutKind.Sequential)]
public struct BITMAPINFOHEADER {
    public uint biSize;
    public int  biWidth;
    public int  biHeight;
    public ushort biPlanes;
    public ushort biBitCount;
    public uint biCompression;
    public uint biSizeImage;
    public int  biXPelsPerMeter;
    public int  biYPelsPerMeter;
    public uint biClrUsed;
    public uint biClrImportant;
}

public static class NvfixShot
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")]
    static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")]
    static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")]
    static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr h);
    [DllImport("gdi32.dll")]
    static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")]
    static extern IntPtr CreateDIBSection(IntPtr dc, ref BITMAPINFOHEADER bmi, uint usage,
                                          out IntPtr bits, IntPtr hSection, uint offset);
    [DllImport("gdi32.dll")]
    static extern IntPtr SelectObject(IntPtr dc, IntPtr o);
    [DllImport("gdi32.dll")]
    static extern bool BitBlt(IntPtr dst, int x, int y, int w, int h,
                              IntPtr src, int sx, int sy, uint rop);
    [DllImport("gdi32.dll")]
    static extern bool DeleteObject(IntPtr o);
    [DllImport("gdi32.dll")]
    static extern bool DeleteDC(IntPtr dc);

    public static string ShotMenu(string cls, string path, int margin)
    {
        // -4 == DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        SetThreadDpiAwarenessContext(new IntPtr(-4));

        IntPtr h = FindWindowW(cls, null);
        if (h == IntPtr.Zero) return "window class '" + cls + "' NOT FOUND";
        if (!IsWindowVisible(h)) return "window '" + cls + "' is not visible";

        RECT r;
        if (!GetWindowRect(h, out r)) return "GetWindowRect failed";

        int w = r.Right - r.Left, ht = r.Bottom - r.Top;
        int bw = w + margin * 2, bh = ht + margin * 2;

        IntPtr screen = GetDC(IntPtr.Zero);
        IntPtr mem = CreateCompatibleDC(screen);

        BITMAPINFOHEADER bmi = new BITMAPINFOHEADER();
        bmi.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
        bmi.biWidth = bw;
        bmi.biHeight = bh;          // positive: rows stored bottom-up, so a plain BMP file
        bmi.biPlanes = 1;
        bmi.biBitCount = 32;
        bmi.biCompression = 0;      // BI_RGB

        IntPtr bits;
        IntPtr dib = CreateDIBSection(mem, ref bmi, 0, out bits, IntPtr.Zero, 0);
        if (dib == IntPtr.Zero) return "CreateDIBSection failed";

        IntPtr old = SelectObject(mem, dib);
        // SRCCOPY | CAPTUREBLT
        bool ok = BitBlt(mem, 0, 0, bw, bh, screen, r.Left - margin, r.Top - margin,
                         0x00CC0020 | 0x40000000);
        SelectObject(mem, old);

        if (!ok) { DeleteObject(dib); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
                   return "BitBlt failed"; }

        int stride = bw * 4;
        byte[] px = new byte[stride * bh];
        Marshal.Copy(bits, px, 0, px.Length);

        using (System.IO.FileStream fs = new System.IO.FileStream(path, System.IO.FileMode.Create))
        using (System.IO.BinaryWriter bwtr = new System.IO.BinaryWriter(fs))
        {
            fs.Write(new byte[] { (byte)'B', (byte)'M' }, 0, 2);
            bwtr.Write((uint)(14 + 40 + px.Length));
            bwtr.Write((uint)0);
            bwtr.Write((uint)(14 + 40));   // pixel data offset

            bwtr.Write((uint)40);
            bwtr.Write((int)bw);
            bwtr.Write((int)bh);
            bwtr.Write((ushort)1);
            bwtr.Write((ushort)32);
            bwtr.Write((uint)0);
            bwtr.Write((uint)px.Length);
            bwtr.Write((int)2835);
            bwtr.Write((int)2835);
            bwtr.Write((uint)0);
            bwtr.Write((uint)0);
            bwtr.Write(px);
        }

        DeleteObject(dib);
        DeleteDC(mem);
        ReleaseDC(IntPtr.Zero, screen);

        return string.Format("captured {0}x{1} at {2},{3} (panel {4}x{5}, margin {6}) -> {7}",
                             bw, bh, r.Left - margin, r.Top - margin, w, ht, margin, path);
    }
}
'@

[NvfixShot]::ShotMenu($Class, $Path, $Margin)
