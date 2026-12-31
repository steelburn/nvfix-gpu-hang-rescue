//! HKCU Run key: "Start with Windows" without elevation.

use windows::core::*;
use windows::Win32::Foundation::*;
use windows::Win32::System::Registry::*;

const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const VALUE: &str = "NVFix-Tray";

fn open(write: bool) -> Option<HKEY> {
    unsafe {
        let mut hkey = HKEY::default();
        let access = if write { KEY_READ | KEY_SET_VALUE } else { KEY_READ };
        let rc = RegOpenKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(crate::util::wide(RUN_KEY).as_ptr()),
            0,
            access,
            &mut hkey,
        );
        if rc == ERROR_SUCCESS {
            Some(hkey)
        } else {
            None
        }
    }
}

pub fn autostart_command() -> Option<String> {
    unsafe {
        let hkey = open(false)?;
        let name = crate::util::wide(VALUE);
        let mut size = 0u32;
        let rc = RegQueryValueExW(hkey, PCWSTR(name.as_ptr()), None, None, None, Some(&mut size));
        if rc != ERROR_SUCCESS || size == 0 {
            let _ = RegCloseKey(hkey);
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        let rc = RegQueryValueExW(
            hkey,
            PCWSTR(name.as_ptr()),
            None,
            None,
            Some(buf.as_mut_ptr()),
            Some(&mut size),
        );
        let _ = RegCloseKey(hkey);
        if rc != ERROR_SUCCESS {
            return None;
        }
        let u16s: Vec<u16> = buf
            .chunks_exact(2)
            .map(|c| u16::from_le_bytes([c[0], c[1]]))
            .collect();
        Some(crate::util::from_wide(&u16s))
    }
}

pub fn set_autostart(command: &str) -> std::result::Result<(), String> {
    unsafe {
        let hkey = open(true).ok_or("cannot open HKCU Run key for writing")?;
        let name = crate::util::wide(VALUE);
        let data = crate::util::wide(command);
        let bytes: Vec<u8> = data.iter().flat_map(|c| c.to_le_bytes()).collect();
        let rc = RegSetValueExW(hkey, PCWSTR(name.as_ptr()), 0, REG_SZ, Some(&bytes));
        let _ = RegCloseKey(hkey);
        if rc == ERROR_SUCCESS {
            Ok(())
        } else {
            Err(format!("RegSetValueExW failed: {rc:?}"))
        }
    }
}

pub fn clear_autostart() -> std::result::Result<(), String> {
    unsafe {
        let hkey = open(true).ok_or("cannot open HKCU Run key for writing")?;
        let name = crate::util::wide(VALUE);
        let rc = RegDeleteValueW(hkey, PCWSTR(name.as_ptr()));
        let _ = RegCloseKey(hkey);
        if rc == ERROR_SUCCESS || rc == ERROR_FILE_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("RegDeleteValueW failed: {rc:?}"))
        }
    }
}

pub fn autostart_enabled() -> bool {
    autostart_command().map(|c| !c.is_empty()).unwrap_or(false)
}

/// Full command line used for the Run value: the exe, quoted.
pub fn own_command() -> String {
    match std::env::current_exe() {
        Ok(p) => format!("\"{}\"", p.display()),
        Err(_) => "nvfix-tray.exe".to_string(),
    }
}
