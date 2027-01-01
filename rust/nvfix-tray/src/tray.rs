//! Notification-area icon and its popup menu.

use std::sync::atomic::{AtomicUsize, Ordering};

use windows::core::*;
use windows::Win32::Foundation::*;
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::icon;

pub const CMD_RESTART: usize = 1;
pub const CMD_STATUS: usize = 2;
pub const CMD_PANEL: usize = 3;
pub const CMD_LOG: usize = 4;
pub const CMD_CAPTURES: usize = 5;
pub const CMD_REPORT: usize = 6;
pub const CMD_AUTOSTART: usize = 7;
pub const CMD_EXIT: usize = 8;
pub const CMD_SLEEP: usize = 9;

/// Tooltip text, per icon state. The amber state says the problem in words as well, so the state
/// does not rest on reading colour — and it shows up in a UIA dump of the notification area.
///
/// Both strings keep the leading `NVFix` that `diag/tray-visibility-probe.ps1` matches on.
pub fn tip(v: icon::Variant) -> &'static str {
    match v {
        icon::Variant::Normal => "NVFix - click for GPU reset",
        icon::Variant::Wedged => "NVFix - GPU wedged! Click to reset",
    }
}

/// The HICON we last handed to the notification area, kept so a swap can destroy the handle it
/// replaced. Only icons we drew are recorded: the stock fallback is shared and must not be
/// destroyed.
static SHOWN: AtomicUsize = AtomicUsize::new(0);

/// NVFix's own icon (icon.rs), rendered at the size the notification area wants at this DPI.
/// Falls back to the stock application icon if GDI+ cannot draw it.
pub fn load_icon(v: icon::Variant) -> HICON {
    let h = icon::hicon(icon::tray_size(), v);
    if !h.0.is_null() {
        return h;
    }
    unsafe { LoadIconW(None, IDI_APPLICATION).unwrap_or_default() }
}

/// Hand an icon to the notification area, adding the slot (`add`) or replacing the icon inside
/// an existing one. Returns whether the shell took it.
///
/// The shell keeps its own copy of what it displays, so once a handover succeeds the previous
/// handle is dead weight and is destroyed here. A failed handover destroys the new handle and
/// leaves the old icon showing, rather than blanking the slot.
fn hand_over(hwnd: HWND, v: icon::Variant, add: bool) -> bool {
    let drawn = icon::hicon(icon::tray_size(), v);
    let ours = !drawn.0.is_null();
    let h_icon = if ours { drawn } else { load_icon(v) };
    unsafe {
        let mut nid = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_ICON | NIF_TIP | NIF_MESSAGE,
            uCallbackMessage: crate::app::WM_APP_TRAY,
            hIcon: h_icon,
            ..Default::default()
        };
        let tipw = crate::util::wide(tip(v));
        for (i, c) in tipw.iter().take(127).enumerate() {
            nid.szTip[i] = *c;
        }
        let ok = Shell_NotifyIconW(if add { NIM_ADD } else { NIM_MODIFY }, &nid).as_bool();
        if ok {
            let old = SHOWN.swap(if ours { drawn.0 as usize } else { 0 }, Ordering::Relaxed);
            if old != 0 {
                let _ = DestroyIcon(HICON(old as *mut core::ffi::c_void));
            }
        } else if ours {
            let _ = DestroyIcon(drawn);
        }
        ok
    }
}

/// Add the icon to the notification area in the given state.
pub fn add_icon(hwnd: HWND, v: icon::Variant) -> bool {
    hand_over(hwnd, v, true)
}

/// Swap the icon inside the existing slot, so its position in the notification area (and a
/// promoted place outside the Win11 overflow) survives. Callers only invoke this on an actual
/// state change.
pub fn set_icon(hwnd: HWND, v: icon::Variant) -> bool {
    hand_over(hwnd, v, false)
}

/// Build the popup menu fresh each time so the check marks are never stale.
///
/// `panel_ok` is the single-GPU guard: with no display on another adapter the item is
/// greyed out and says so, instead of silently placing the recovery button on the screen
/// that goes dark with the card.
pub fn build_menu(autostart: bool, panel_shown: bool, panel_ok: bool) -> Result<HMENU> {
    unsafe {
        let menu = CreatePopupMenu()?;
        AppendMenuW(menu, MF_STRING, CMD_RESTART, w!("Restart GPU now"))?;
        // Rung 2, the same action as the panel's second button - it sleeps the machine, so it
        // sits right under the reset (not buried at the bottom) and asks for confirmation.
        AppendMenuW(menu, MF_STRING, CMD_SLEEP, w!("Force off bus + sleep"))?;
        AppendMenuW(menu, MF_STRING, CMD_STATUS, w!("Show GPU status"))?;
        let (panel_flags, panel_label) = if panel_ok {
            (
                if panel_shown { MF_STRING | MF_CHECKED } else { MF_STRING },
                w!("Rescue panel on the TV display"),
            )
        } else {
            (
                MF_STRING | MF_GRAYED,
                w!("Rescue panel unavailable - no display on another adapter"),
            )
        };
        AppendMenuW(menu, panel_flags, CMD_PANEL, panel_label)?;
        AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null())?;
        AppendMenuW(menu, MF_STRING, CMD_LOG, w!("Open reset log"))?;
        AppendMenuW(menu, MF_STRING, CMD_CAPTURES, w!("Open hang captures"))?;
        AppendMenuW(menu, MF_STRING, CMD_REPORT, w!("Open investigation report"))?;
        AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null())?;
        AppendMenuW(
            menu,
            if autostart { MF_STRING | MF_CHECKED } else { MF_STRING },
            CMD_AUTOSTART,
            w!("Start with Windows"),
        )?;
        AppendMenuW(menu, MF_STRING, CMD_EXIT, w!("Exit"))?;
        let _ = SetMenuDefaultItem(menu, CMD_RESTART as u32, 0);
        Ok(menu)
    }
}

pub fn remove_icon(hwnd: HWND) {
    unsafe {
        let nid = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            ..Default::default()
        };
        let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
    }
    // Nothing on the taskbar points at our handle any more.
    let old = SHOWN.swap(0, Ordering::Relaxed);
    if old != 0 {
        unsafe { let _ = DestroyIcon(HICON(old as *mut core::ffi::c_void)); }
    }
}
