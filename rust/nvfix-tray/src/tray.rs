//! Notification-area icon and its popup menu.

use windows::core::*;
use windows::Win32::Foundation::*;
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;

pub const CMD_RESTART: usize = 1;
pub const CMD_STATUS: usize = 2;
pub const CMD_PANEL: usize = 3;
pub const CMD_LOG: usize = 4;
pub const CMD_CAPTURES: usize = 5;
pub const CMD_REPORT: usize = 6;
pub const CMD_AUTOSTART: usize = 7;
pub const CMD_EXIT: usize = 8;

pub const TIP: &str = "NVFix - click for GPU reset";

/// The NVIDIA shield from the control panel, else a stock icon.
pub fn load_icon() -> HICON {
    unsafe {
        let path = crate::util::wide(r"C:\Program Files\NVIDIA Corporation\Control Panel Client\nvcpl.dll");
        let mut large = HICON::default();
        if ExtractIconExW(PCWSTR(path.as_ptr()), 0, Some(&mut large), None, 1) > 0
            && !large.0.is_null()
        {
            return large;
        }
        LoadIconW(None, IDI_APPLICATION).unwrap_or_default()
    }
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

pub fn add_icon(hwnd: HWND) -> bool {
    unsafe {
        let mut nid = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_ICON | NIF_TIP | NIF_MESSAGE,
            uCallbackMessage: crate::app::WM_APP_TRAY,
            hIcon: load_icon(),
            ..Default::default()
        };
        let tip = crate::util::wide(TIP);
        for (i, c) in tip.iter().take(127).enumerate() {
            nid.szTip[i] = *c;
        }
        Shell_NotifyIconW(NIM_ADD, &nid).as_bool()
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
}
