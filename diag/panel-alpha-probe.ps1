#requires -Version 5.1
<#
.SYNOPSIS
    What does the rescue panel really composite, pixel by pixel?
.DESCRIPTION
    Comparing the panel's corner against "the desktop next to it" cannot work on this display:
    the wallpaper there is a gradient that darkens ~2 units per 2 px, so two pixels 7 px apart
    differ by ~18 all by themselves - which reads as an acrylic spill that is not there.

    The honest experiment is a controlled one: capture the same screen rectangle twice, once
    with the panel on screen and once with it hidden, and diff. Anything the panel composites
    - card, text, acrylic blur, tint - shows up as a difference; the wallpaper cancels out.

    The pixels are then split by geometry, using the card's own rounded outline (radius 14
    logical px, ui::CARD_RADIUS):
      inside the card    - must differ (that is the card)
      outside the card   - the four corner spandrels: must NOT differ, or the acrylic tint is
                           spilling out of the round as a square halo
      the AA band        - one or two px either side of the outline, reported but not judged
#>
[CmdletBinding()]
param(
    [string]$Class = 'NvfixPanelWnd',
    [int]$CardRadius = 14,
    [int]$SettleMs = 400
)

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }

public static class NvfixAlpha
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")]
    static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")]
    static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")]
    static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")]
    static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("user32.dll")]
    static extern uint GetDpiForWindow(IntPtr h);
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

    [StructLayout(LayoutKind.Sequential)]
    struct BITMAPINFOHEADER {
        public uint biSize; public int biWidth; public int biHeight;
        public ushort biPlanes; public ushort biBitCount;
        public uint biCompression; public uint biSizeImage;
        public int biXPelsPerMeter; public int biYPelsPerMeter;
        public uint biClrUsed; public uint biClrImportant;
    }

    static byte[] Grab(int x, int y, int w, int h)
    {
        IntPtr screen = GetDC(IntPtr.Zero);
        IntPtr mem = CreateCompatibleDC(screen);
        BITMAPINFOHEADER bmi = new BITMAPINFOHEADER();
        bmi.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
        bmi.biWidth = w;
        bmi.biHeight = -h;             // top-down: row 0 is the top
        bmi.biPlanes = 1;
        bmi.biBitCount = 32;
        IntPtr bits;
        IntPtr dib = CreateDIBSection(mem, ref bmi, 0, out bits, IntPtr.Zero, 0);
        IntPtr old = SelectObject(mem, dib);
        BitBlt(mem, 0, 0, w, h, screen, x, y, 0x00CC0020 | 0x40000000);
        SelectObject(mem, old);
        byte[] px = new byte[w * h * 4];
        Marshal.Copy(bits, px, 0, px.Length);
        DeleteObject(dib); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
        return px;
    }

    // signed distance outside the rounded card outline, in window px (<= 0 means inside)
    static double Outside(double x, double y, int w, int h, double r)
    {
        double dx = Math.Min(x, w - 1 - x);
        double dy = Math.Min(y, h - 1 - y);
        if (dx >= r || dy >= r) return -1.0;            // straight part of an edge: inside the card
        double cx = r - dx, cy = r - dy;                 // arc centre offset
        return Math.Sqrt(cx * cx + cy * cy) - r;
    }

    public static string Probe(string cls, int radius, int settleMs)    {
        SetThreadDpiAwarenessContext(new IntPtr(-4));

        IntPtr h = FindWindowW(cls, null);
        if (h == IntPtr.Zero) return "window class '" + cls + "' NOT FOUND";

        RECT r;
        if (!GetWindowRect(h, out r)) return "GetWindowRect failed";
        int w = r.Right - r.Left, ht = r.Bottom - r.Top;
        double dpi = Math.Max(96, (double)GetDpiForWindow(h));
        double rad = radius * dpi / 96.0;

        byte[] on = Grab(r.Left, r.Top, w, ht);

        ShowWindow(h, 0);                 // SW_HIDE
        System.Threading.Thread.Sleep(settleMs);
        byte[] off = Grab(r.Left, r.Top, w, ht);
        ShowWindow(h, 8);                 // SW_SHOWNA - restore without stealing focus

        // diff map of the bottom-left corner: '#' >40, '-' 7..40, '.' <=6
        System.Text.StringBuilder map = new System.Text.StringBuilder();
        for (int y = ht - 22; y < ht; y++)
        {
            map.Append("    ");
            for (int x = 0; x < 24; x++)
            {
                int i = (y * w + x) * 4;
                int d = Math.Max(Math.Abs(on[i] - off[i]),
                        Math.Max(Math.Abs(on[i + 1] - off[i + 1]), Math.Abs(on[i + 2] - off[i + 2])));
                map.Append(d > 40 ? '#' : d > 6 ? '-' : '.');
            }
            map.Append("\n");
        }

        int insideMax = 0, insideN = 0;
        int spandrelMax = 0, spandrelN = 0, spandrelChanged = 0;
        int bandMax = 0, bandN = 0;
        int spX = -1, spY = -1, spOnR = 0, spOnG = 0, spOnB = 0, spOffR = 0, spOffG = 0, spOffB = 0;

        for (int y = 0; y < ht; y++)
        for (int x = 0; x < w; x++)
        {
            int i = (y * w + x) * 4;
            int d = Math.Max(Math.Abs(on[i] - off[i]),
                    Math.Max(Math.Abs(on[i + 1] - off[i + 1]), Math.Abs(on[i + 2] - off[i + 2])));
            double o = Outside(x, y, w, ht, rad);
            if (o <= -2.0)      { insideN++;   if (d > insideMax) insideMax = d; }
            else if (o >= 2.0)  { spandrelN++; if (d > spandrelMax) { spandrelMax = d; spX = x; spY = y;
                                      spOnB = on[i]; spOnG = on[i + 1]; spOnR = on[i + 2];
                                      spOffB = off[i]; spOffG = off[i + 1]; spOffR = off[i + 2]; }
                                  if (d > 6) spandrelChanged++; }
            else                { bandN++;     if (d > bandMax) bandMax = d; }
        }

        return string.Format(
            "window {0}x{1} @ {2},{3} (dpi {4}, card radius {5} px)\n" +
            "  card body   {6,6} px : max diff {7,3}   (must be large - that is the card)\n" +
            "  AA band     {8,6} px : max diff {9,3}\n" +
            "  corner spandrels {10,3} px : max diff {11,3} at {12},{13}   (must be ~0)\n" +
            "      panel on: #{16:X2}{17:X2}{18:X2}   panel hidden: #{19:X2}{20:X2}{21:X2}\n" +
            "  spandrel px differing by >6 : {14}\n" +
            "{15}",
            w, ht, r.Left, r.Top, dpi, rad,
            insideN, insideMax,
            bandN, bandMax,
            spandrelN, spandrelMax, spX, spY,
            spandrelChanged,
            spandrelChanged == 0
                ? "VERDICT: nothing is composited outside the card - the acrylic follows the round"
                : "VERDICT: the panel paints outside the round - square acrylic spill",
            spOnR, spOnG, spOnB, spOffR, spOffG, spOffB) + "\n  bottom-left corner diff map (y " + (ht - 22) + ".." + (ht - 1) + "):\n" + map.ToString();
    }
}
'@

[NvfixAlpha]::Probe($Class, $CardRadius, $SettleMs)
