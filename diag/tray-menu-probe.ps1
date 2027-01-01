#requires -Version 5.1
<#
.SYNOPSIS
    Read the LIVE tray popup menu of the running nvfix-tray.exe: open it, list its items, dismiss it.

.DESCRIPTION
    The selftest knows the menu only as an item count from `tray::build_menu`. This proves what
    the RUNNING process really shows: it posts the notification-icon callback the shell would
    send (WM_APP_TRAY with lParam = WM_RBUTTONUP) to the tray's window, so the production
    popup_menu -> build_menu -> TrackPopupMenu path runs, reads the popup's HMENU and dismisses
    it again.

    Two things that do not work, so they are not tried: the Win11 notification area is absent
    from the taskbar's UIA tree (so the icon cannot be located and clicked), and a #32768 menu
    window exposes no UIA children at all (descendant count 0). What does work is
    MN_GETHMENU (0x01E1) on the popup window - the documented way to get a menu's HMENU - then
    GetMenuStringW per position, cross-process.

    Safety: the menu contains an action that SLEEPS the machine ("Force off bus + sleep").
    popup_menu uses TPM_RETURNCMD, so a command runs only if an item is chosen. This script
    never clicks, never sends Enter, never sends a mouse button - it dismisses with a posted
    WM_KEYDOWN/VK_ESCAPE to the popup, which the menu loop turns into "return 0", i.e. no
    command. Verified: nothing is dispatched.

    Keyboard ESC through keybd_event is NOT reliable here - it goes to whatever window has the
    foreground, which is not the menu when the caller is a console script. Hence the posted
    key: it cannot miss.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File diag\tray-menu-probe.ps1
#>
[CmdletBinding()]
param(
    [string]$ClassName = 'NvfixPanelWnd',
    [string]$OutDir,
    [int]$MenuAtX = 600,
    [int]$MenuAtY = 400
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

if (-not ('NvFix.MenuProbe' -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace NvFix
{
    public static class MenuProbe
    {
        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] private static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
        [DllImport("user32.dll")] private static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] private static extern bool GetCursorPos(out POINT p);
        [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr w, IntPtr l);
        [DllImport("user32.dll")] private static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr w, IntPtr l);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetMenuStringW(IntPtr h, uint id, StringBuilder sb, int max, uint flags);
        [DllImport("user32.dll")] private static extern int GetMenuItemCount(IntPtr h);
        [DllImport("user32.dll")] private static extern uint GetMenuState(IntPtr h, uint id, uint flags);
        [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] private static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
        [DllImport("user32.dll")] private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
        [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr h);
        [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr h, IntPtr dc);
        [DllImport("gdi32.dll")] private static extern IntPtr CreateCompatibleDC(IntPtr dc);
        [DllImport("gdi32.dll")] private static extern IntPtr CreateCompatibleBitmap(IntPtr dc, int w, int h);
        [DllImport("gdi32.dll")] private static extern IntPtr SelectObject(IntPtr dc, IntPtr o);
        [DllImport("gdi32.dll")] private static extern bool BitBlt(IntPtr dst, int x, int y, int w, int h, IntPtr src, int sx, int sy, uint rop);
        [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr o);
        [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr dc);

        [StructLayout(LayoutKind.Sequential)] private struct RECT { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)] private struct POINT { public int X, Y; }

        public class Rect { public int Left, Top, Right, Bottom; public int Width { get { return Right - Left; } } public int Height { get { return Bottom - Top; } } }
        public class Item { public string Text; public bool Separator; public bool Enabled; }

        public const uint WM_APP_TRAY = 0x8001;  // WM_APP + 1
        public const int WM_RBUTTONUP = 0x0205;
        private const uint MN_GETHMENU = 0x01E1;
        private const uint MF_BYPOSITION = 0x0400;
        private const uint MF_GRAYED = 0x00000001;
        private const uint MF_DISABLED = 0x00000002;

        /// The shell's own notification-icon callback: WM_APP_TRAY with lParam = WM_RBUTTONUP.
        public static bool OpenMenu(long hwnd)
        {
            return PostMessage(new IntPtr(hwnd), WM_APP_TRAY, IntPtr.Zero, new IntPtr(WM_RBUTTONUP));
        }

        /// Every visible popup menu window (#32768) on the desktop.
        public static List<long> MenuWindows()
        {
            List<long> list = new List<long>();
            EnumWindows(delegate(IntPtr h, IntPtr l)
            {
                StringBuilder sb = new StringBuilder(64);
                GetClassName(h, sb, sb.Capacity);
                if (sb.ToString() == "#32768" && IsWindowVisible(h)) list.Add(h.ToInt64());
                return true;
            }, IntPtr.Zero);
            return list;
        }

        public static Rect WindowRect(long h)
        {
            RECT r;
            if (!GetWindowRect(new IntPtr(h), out r)) return null;
            Rect o = new Rect();
            o.Left = r.Left; o.Top = r.Top; o.Right = r.Right; o.Bottom = r.Bottom;
            return o;
        }

        /// The popup's HMENU (MN_GETHMENU) and its items, in menu order.
        public static List<Item> Items(long h)
        {
            List<Item> list = new List<Item>();
            IntPtr hm = SendMessage(new IntPtr(h), MN_GETHMENU, IntPtr.Zero, IntPtr.Zero);
            if (hm == IntPtr.Zero) return list;
            int n = GetMenuItemCount(hm);
            for (int i = 0; i < n; i++)
            {
                StringBuilder sb = new StringBuilder(256);
                int len = GetMenuStringW(hm, (uint)i, sb, sb.Capacity, MF_BYPOSITION);
                uint st = GetMenuState(hm, (uint)i, MF_BYPOSITION);
                Item it = new Item();
                it.Text = len > 0 ? sb.ToString() : "";
                it.Separator = len <= 0;
                it.Enabled = (st & (MF_GRAYED | MF_DISABLED)) == 0;
                list.Add(it);
            }
            return list;
        }

        /// Dismiss: a posted VK_ESCAPE to the popup itself. TrackPopupMenu returns 0 -> no command.
        public static bool Dismiss(long h)
        {
            return PostMessage(new IntPtr(h), 0x0100 /*WM_KEYDOWN*/, new IntPtr(0x1B), new IntPtr(0x00010001));
        }

        /// Fallback: real ESC key, once the panel is the foreground window.
        public static void EscapeToForeground(long owner)
        {
            SetForegroundWindow(new IntPtr(owner));
            keybd_event(0x1B, 1, 0, UIntPtr.Zero);
            keybd_event(0x1B, 1, 2, UIntPtr.Zero);
        }

        /// BitBlt the window off the screen DC. Graphics.CopyFromScreen returns a flat colour from
        /// this process (DPI virtualisation), the BitBlt path is what capture-panel-live.ps1 uses.
        public static System.Drawing.Bitmap Capture(long h)
        {
            SetThreadDpiAwarenessContext(new IntPtr(-4)); // per-monitor-v2
            RECT r;
            if (!GetWindowRect(new IntPtr(h), out r)) return null;
            int w = r.Right - r.Left, ht = r.Bottom - r.Top;
            if (w <= 0 || ht <= 0) return null;
            IntPtr screen = GetDC(IntPtr.Zero);
            IntPtr mem = CreateCompatibleDC(screen);
            IntPtr bmp = CreateCompatibleBitmap(screen, w, ht);
            IntPtr old = SelectObject(mem, bmp);
            BitBlt(mem, 0, 0, w, ht, screen, r.Left, r.Top, 0x00CC0020);
            SelectObject(mem, old);
            System.Drawing.Bitmap shot = System.Drawing.Image.FromHbitmap(bmp);
            DeleteObject(bmp); DeleteDC(mem); ReleaseDC(IntPtr.Zero, screen);
            return shot;
        }

        public static int[] CursorPos()
        {
            POINT p;
            GetCursorPos(out p);
            return new int[] { p.X, p.Y };
        }

        public static void MoveCursor(int x, int y) { SetCursorPos(x, y); }
    }
}
'@
}

# --- 1. the tray's window ----------------------------------------------------------------
$hwnd = [NvFix.MenuProbe]::FindWindow($ClassName, [NullString]::Value)
if ($hwnd -eq [IntPtr]::Zero) { "window class '$ClassName' not found - is nvfix-tray running?"; exit 2 }
"tray window: 0x{0:X}" -f $hwnd.ToInt64()

# A menu left open by a previous run blocks the app's UI thread: clear it before starting.
$stale = [NvFix.MenuProbe]::MenuWindows()
if ($stale.Count -gt 0) {
    "clearing {0} menu window(s) left over from an earlier run" -f $stale.Count
    foreach ($h in $stale) { [NvFix.MenuProbe]::Dismiss($h) | Out-Null }
    Start-Sleep -Milliseconds 500
    if (([NvFix.MenuProbe]::MenuWindows()).Count -gt 0) { "could not clear the stale menu"; exit 3 }
}

# The popup opens at the cursor. Park it at a known point first.
$before = [NvFix.MenuProbe]::CursorPos()
[NvFix.MenuProbe]::MoveCursor($MenuAtX, $MenuAtY)
Start-Sleep -Milliseconds 150

# --- 2. open the real menu ---------------------------------------------------------------
if (-not [NvFix.MenuProbe]::OpenMenu($hwnd.ToInt64())) { "PostMessage(WM_APP_TRAY) failed"; exit 4 }
Start-Sleep -Milliseconds 900

$menus = [NvFix.MenuProbe]::MenuWindows()
if ($menus.Count -eq 0) { "no popup menu window appeared"; exit 5 }
"popup windows: {0}" -f $menus.Count

# --- 3. read the items -------------------------------------------------------------------
$menuHwnd = $menus[0]
$rect = [NvFix.MenuProbe]::WindowRect($menuHwnd)
$items = [NvFix.MenuProbe]::Items($menuHwnd)
if ($items.Count -eq 0) { "popup found but MN_GETHMENU returned no items"; [NvFix.MenuProbe]::Dismiss($menuHwnd) | Out-Null; exit 6 }

"menu rect: {0},{1} {2}x{3}   (opens at the cursor {4},{5})" -f $rect.Left, $rect.Top, $rect.Width, $rect.Height, $MenuAtX, $MenuAtY
"menu items: {0} ({1} commands + {2} separators)" -f $items.Count, ($items | Where-Object { -not $_.Separator }).Count, ($items | Where-Object { $_.Separator }).Count
$i = 0
foreach ($it in $items) {
    $i++
    if ($it.Separator) { "  [{0}] --- separator" -f $i }
    else { "  [{0}] {1}{2}" -f $i, $it.Text, $(if ($it.Enabled) { '' } else { '  (greyed)' }) }
}

# --- 4. capture the open menu -------------------------------------------------------------
if (-not $OutDir) {
    $repo = Split-Path -Parent $PSScriptRoot
    $OutDir = Join-Path $repo 'docs'
}
$png = Join-Path $OutDir 'tray-menu-live.png'
try {
    $bmp = [NvFix.MenuProbe]::Capture($menuHwnd)
    if (-not $bmp) { throw 'BitBlt returned nothing' }
    $colors = @{}
    for ($y = 0; $y -lt $bmp.Height; $y += 3) {
        for ($x = 0; $x -lt $bmp.Width; $x += 3) { $c = $bmp.GetPixel($x, $y); $colors["$($c.R),$($c.G),$($c.B)"] = 1 }
    }
    $distinct = $colors.Count
    $bmp.Save($png, [System.Drawing.Imaging.ImageFormat]::Png)
    "screenshot: $png ({0} x {1}, {2} distinct colours) - a flat one means the capture failed" -f $bmp.Width, $bmp.Height, $distinct
    $bmp.Dispose()
} catch { "screenshot FAILED: $_" }

# --- 5. dismiss, and prove it is gone -----------------------------------------------------
[NvFix.MenuProbe]::Dismiss($menuHwnd) | Out-Null
Start-Sleep -Milliseconds 500
$left = [NvFix.MenuProbe]::MenuWindows()
if ($left.Count -gt 0) {
    [NvFix.MenuProbe]::EscapeToForeground($hwnd.ToInt64())
    Start-Sleep -Milliseconds 600
    $left = [NvFix.MenuProbe]::MenuWindows()
}
"dismissed: {0}" -f ($left.Count -eq 0)
[NvFix.MenuProbe]::MoveCursor($before[0], $before[1])
if ($left.Count -gt 0) { "WARNING: a popup menu is still open - the app's UI thread is inside TrackPopupMenu"; exit 7 }
