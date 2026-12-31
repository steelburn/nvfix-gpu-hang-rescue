#requires -Version 5.1
<#
.SYNOPSIS
    Does the rescue panel window actually carry the rounded clip region?
.DESCRIPTION
    app::clip_round hides the window to the card's rounded outline so the acrylic tint cannot
    spill into the corners. GetWindowRgn reports what the window manager really holds:
      0 ERROR, 1 NULLREGION, 2 SIMPLEREGION, 3 COMPLEXREGION
    A rounded rect is a COMPLEXREGION (SIMPLEREGION would mean the region collapsed to a
    rectangle). The bounding box is reported next to it, so a wrong size is visible too.
#>
[CmdletBinding()]
param([string]$Class = 'NvfixPanelWnd')

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }

public static class NvfixRegion
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindowW(string cls, string title);
    [DllImport("user32.dll")]
    public static extern int GetWindowRgn(IntPtr h, IntPtr rgn);
    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("gdi32.dll")]
    public static extern IntPtr CreateRectRgn(int l, int t, int r, int b);
    [DllImport("gdi32.dll")]
    public static extern int GetRgnBox(IntPtr rgn, out RECT box);
    [DllImport("gdi32.dll")]
    public static extern bool DeleteObject(IntPtr o);
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);

    public static string Probe(string cls)
    {
        SetThreadDpiAwarenessContext(new IntPtr(-4));

        IntPtr h = FindWindowW(cls, null);
        if (h == IntPtr.Zero) return "window class '" + cls + "' NOT FOUND";

        RECT wr;
        GetWindowRect(h, out wr);
        int ww = wr.Right - wr.Left, wh = wr.Bottom - wr.Top;

        IntPtr rgn = CreateRectRgn(0, 0, 0, 0);
        int type = GetWindowRgn(h, rgn);          // copies the window's region into rgn
        string name = type == 0 ? "ERROR" : type == 1 ? "NULLREGION" :
                      type == 2 ? "SIMPLEREGION" : type == 3 ? "COMPLEXREGION" : "?" + type;

        RECT box;
        GetRgnBox(rgn, out box);
        DeleteObject(rgn);

        return string.Format(
            "window {0}x{1} | region {2} | rgn box {3}x{4}\n{5}",
            ww, wh, name, box.Right - box.Left, box.Bottom - box.Top,
            type == 3 ? "rounded clip is in force" :
            type == 2 ? "clip is a plain rectangle - the rounding was lost" :
            "no clip region on the window");
    }
}
'@

[NvfixRegion]::Probe($Class)
