//! Monitor enumeration and rescue-display selection.
//!
//! Windows 11 puts no notification area on secondary taskbars, so the tray icon only
//! ever appears on the primary monitor - which is driven by the RTX and therefore dark
//! during a hang. The rescue window has to sit on a monitor wired to another adapter.

use windows::core::*;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Graphics::Gdi::{EnumDisplayDevicesW, DISPLAY_DEVICEW};

#[derive(Clone, Debug)]
pub struct Mon {
    pub device: String,  // \\.\DISPLAY5
    pub adapter: String, // Intel(R) Graphics / NVIDIA GeForce RTX 5060 Ti
    pub nvidia: bool,
    pub primary: bool,
    pub rect: RECT,
}

struct Raw {
    device: String,
    rect: RECT,
    primary: bool,
}

unsafe extern "system" fn mon_cb(hmon: HMONITOR, _hdc: HDC, _rc: *mut RECT, lp: LPARAM) -> BOOL {
    let out = &mut *(lp.0 as *mut Vec<Raw>);
    let mut mi = MONITORINFOEXW::default();
    mi.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
    if GetMonitorInfoW(hmon, &mut mi.monitorInfo as *mut MONITORINFO).as_bool() {
        out.push(Raw {
            device: crate::util::from_wide(&mi.szDevice),
            rect: mi.monitorInfo.rcMonitor,
            // 0x1 = MONITORINFOF_PRIMARY
            primary: (mi.monitorInfo.dwFlags & 1) != 0,
        });
    }
    true.into()
}

/// Every monitor currently attached, joined with the adapter that drives it.
pub fn list() -> Vec<Mon> {
    unsafe {
        let mut raws: Vec<Raw> = Vec::new();
        let _ = EnumDisplayMonitors(
            HDC::default(),
            None,
            Some(mon_cb),
            LPARAM(&mut raws as *mut Vec<Raw> as isize),
        );

        let mut out = Vec::new();
        for i in 0..16u32 {
            let mut dd = DISPLAY_DEVICEW::default();
            dd.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as u32;
            if !EnumDisplayDevicesW(PCWSTR::null(), i, &mut dd, 0).as_bool() {
                break;
            }
            // 0x1 = DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
            if (dd.StateFlags & 0x1) == 0 {
                continue;
            }
            let dev = crate::util::from_wide(&dd.DeviceName);
            let adapter = crate::util::from_wide(&dd.DeviceString);
            let id = crate::util::from_wide(&dd.DeviceID);
            let nvidia = adapter.to_ascii_lowercase().contains("nvidia") || id.contains("VEN_10DE");
            let (rect, primary) = match raws.iter().find(|r| r.device.eq_ignore_ascii_case(&dev)) {
                Some(r) => (r.rect, r.primary),
                None => continue,
            };
            out.push(Mon { device: dev, adapter, nvidia, primary, rect });
        }
        out
    }
}

/// Why the rescue display was (or was not) found - the single-GPU guard.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RescueWhy {
    Found,
    /// Every enumerated display hangs off the NVIDIA adapter: a single-GPU box.
    NoOtherAdapter,
    /// Monitor enumeration came back empty.
    NoDisplays,
}

/// The monitor driven by a non-NVIDIA adapter: the one that stays lit during a hang.
///
/// Single-GPU guard: there is deliberately **no** fallback to the primary. When every
/// monitor is on the NVIDIA adapter the only place the panel could go is the screen the
/// card takes dark together with itself, so this returns `None` and the caller refuses
/// the placement instead of parking the recovery button on a display it cannot rescue.
pub fn rescue(mons: &[Mon]) -> (Option<Mon>, RescueWhy) {
    if mons.is_empty() {
        return (None, RescueWhy::NoDisplays);
    }
    if let Some(m) = mons.iter().find(|m| !m.nvidia && !m.primary) {
        return (Some(m.clone()), RescueWhy::Found);
    }
    if let Some(m) = mons.iter().find(|m| !m.nvidia) {
        return (Some(m.clone()), RescueWhy::Found);
    }
    (None, RescueWhy::NoOtherAdapter)
}

/// Rescue display, or `None` when the single-GPU guard refuses the placement.
pub fn pick_rescue(mons: &[Mon]) -> Option<Mon> {
    rescue(mons).0
}

// ---------------------------------------------------------------------------------------
// QueryDisplayConfig: the mode the GPU is actually scanning out.
//
// GetMonitorInfo returns a desktop rectangle, and in this project that number was not
// trustworthy: the same monitor answered 1280x600 to a per-monitor-aware thread and
// 1920x900 to a system-aware one, and neither says which pixel count is on the wire.
// The *target video signal* is the signal itself - the pixels the monitor is fed - so that
// is what pins the rescue display's physical mode.

use windows::Win32::Devices::Display::*;

#[derive(Clone, Debug)]
pub struct PathInfo {
    pub gdi_device: String,        // \\.\DISPLAY5 - the source, same name EnumDisplayDevices uses
    pub monitor: String,           // friendly name straight out of the monitor's EDID
    pub output: String,            // HDMI / DisplayPort / internal panel
    pub adapter_luid: i64,
    pub source: (i32, i32, i32, i32), // source mode: x, y, width, height
    pub signal: (u32, u32),        // activeSize: pixels of the video signal
    pub total: (u32, u32),         // totalSize incl. blanking
    pub refresh_hz: f64,
    pub pixel_clock_mhz: f64,
    pub rotation: i32,             // 0/90/180/270 as reported by the target
    pub scaling: i32,              // 0 identity, 1 centered, 2 stretched, 3 aspect
    pub src_idx: u32,              // mode array index behind `source`
    pub tgt_idx: u32,              // mode array index behind `signal`
}

// DISPLAYCONFIG_PATH_MODE_IDX_INVALID, not exported by windows-rs 0.58
const MODE_IDX_INVALID: u32 = 0xffff_ffff;

fn output_name(t: i32) -> &'static str {
    match t {
        -2147483648 => "internal",
        0 => "VGA",
        1 => "S-Video",
        2 => "composite",
        3 => "component",
        4 => "DVI",
        5 => "HDMI",
        6 => "LVDS",
        8 => "D_JPN",
        9 => "SDI",
        10 => "DisplayPort",
        11 => "DisplayPort (embedded)",
        12 => "UDI external",
        13 => "UDI embedded",
        14 => "SDTV dongle",
        15 => "Miracast",
        16 => "indirect wired",
        17 => "indirect virtual",
        _ => "other",
    }
}

unsafe fn source_gdi_name(p: &DISPLAYCONFIG_PATH_INFO) -> String {
    let mut n = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
    n.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
    n.header.size = std::mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
    n.header.adapterId = p.sourceInfo.adapterId;
    n.header.id = p.sourceInfo.id;
    if DisplayConfigGetDeviceInfo(&mut n.header) == 0 {
        crate::util::from_wide(&n.viewGdiDeviceName)
    } else {
        String::new()
    }
}

unsafe fn target_friendly_name(p: &DISPLAYCONFIG_PATH_INFO) -> String {
    let mut n = DISPLAYCONFIG_TARGET_DEVICE_NAME::default();
    n.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
    n.header.size = std::mem::size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() as u32;
    n.header.adapterId = p.targetInfo.adapterId;
    n.header.id = p.targetInfo.id;
    if DisplayConfigGetDeviceInfo(&mut n.header) == 0 {
        crate::util::from_wide(&n.monitorFriendlyDeviceName)
    } else {
        String::new()
    }
}

/// GDI's own view of the current mode for a device: (width, height, Hz, orientation).
/// Orientation 0/1/2/3 = 0/90/180/270 degrees - the piece that explains a swapped w/h.
pub fn gdi_current_mode(device: &str) -> Option<(u32, u32, u32, u32)> {
    unsafe {
        let mut dm = DEVMODEW::default();
        dm.dmSize = std::mem::size_of::<DEVMODEW>() as u16;
        let name = crate::util::wide(device);
        if !EnumDisplaySettingsW(PCWSTR(name.as_ptr()), ENUM_CURRENT_SETTINGS, &mut dm).as_bool() {
            return None;
        }
        Some((
            dm.dmPelsWidth,
            dm.dmPelsHeight,
            dm.dmDisplayFrequency,
            dm.Anonymous1.Anonymous2.dmDisplayOrientation.0 as u32,
        ))
    }
}

/// Every mode the driver offers for a device: (width, height, Hz, orientation).
/// The list is what the adapter can scan out - it settles a mode argument that coordinates alone
/// cannot: a 1080x2160 entry only exists if the GPU can really emit a portrait raster.
pub fn all_modes(device: &str) -> Vec<(u32, u32, u32, u32)> {
    let mut out = Vec::new();
    unsafe {
        let name = crate::util::wide(device);
        for i in 0..400u32 {
            let mut dm = DEVMODEW::default();
            dm.dmSize = std::mem::size_of::<DEVMODEW>() as u16;
            if !EnumDisplaySettingsW(PCWSTR(name.as_ptr()), ENUM_DISPLAY_SETTINGS_MODE(i), &mut dm)
                .as_bool()
            {
                break;
            }
            let row = (
                dm.dmPelsWidth,
                dm.dmPelsHeight,
                dm.dmDisplayFrequency,
                dm.Anonymous1.Anonymous2.dmDisplayOrientation.0 as u32,
            );
            if !out.contains(&row) {
                out.push(row);
            }
        }
    }
    out
}

/// Raw mode array as QueryDisplayConfig returned it - one line per entry. Used to check that a
/// path's mode indices point where we think they do.
pub fn mode_dump() -> Vec<String> {
    let mut out = Vec::new();
    unsafe {
        let flags = QDC_ONLY_ACTIVE_PATHS;
        let mut npath = 0u32;
        let mut nmode = 0u32;
        if GetDisplayConfigBufferSizes(flags, &mut npath, &mut nmode) != ERROR_SUCCESS {
            return out;
        }
        let mut p = vec![DISPLAYCONFIG_PATH_INFO::default(); npath as usize];
        let mut m = vec![DISPLAYCONFIG_MODE_INFO::default(); nmode as usize];
        let (mut np, mut nm) = (npath, nmode);
        if QueryDisplayConfig(
            flags,
            &mut np,
            p.as_mut_ptr(),
            &mut nm,
            m.as_mut_ptr(),
            None,
        ) != ERROR_SUCCESS
        {
            return out;
        }
        for (i, mi) in m.iter().enumerate().take(nm as usize) {
            let line = match mi.infoType.0 {
                1 => {
                    let sm = mi.Anonymous.sourceMode;
                    format!(
                        "[{i}] source id={} {}x{} at {},{} pixelFormat={}",
                        mi.id, sm.width, sm.height, sm.position.x, sm.position.y, sm.pixelFormat.0
                    )
                }
                2 => {
                    let vs = mi.Anonymous.targetMode.targetVideoSignalInfo;
                    format!(
                        "[{i}] target id={} active {}x{} total {}x{} @ {}/{} Hz {:.1} MHz",
                        mi.id,
                        vs.activeSize.cx,
                        vs.activeSize.cy,
                        vs.totalSize.cx,
                        vs.totalSize.cy,
                        vs.vSyncFreq.Numerator,
                        vs.vSyncFreq.Denominator,
                        vs.pixelRate as f64 / 1_000_000.0
                    )
                }
                3 => {
                    let di = mi.Anonymous.desktopImageInfo;
                    format!(
                        "[{i}] desktopImage id={} pathSourceSize {}x{} desktopImageRegion {}x{} at {},{} imagesVirtualSize {}x{}",
                        mi.id,
                        di.PathSourceSize.x,
                        di.PathSourceSize.y,
                        di.DesktopImageRegion.right - di.DesktopImageRegion.left,
                        di.DesktopImageRegion.bottom - di.DesktopImageRegion.top,
                        di.DesktopImageRegion.left,
                        di.DesktopImageRegion.top,
                        di.DesktopImageRegion.right,
                        di.DesktopImageRegion.bottom
                    )
                }
                other => format!("[{i}] unknown infoType={other}"),
            };
            out.push(line);
        }
    }
    out
}

/// Every active display path: which source (GDI name) feeds which monitor at which signal.
pub fn paths() -> Vec<PathInfo> {
    let mut out = Vec::new();
    unsafe {
        let flags = QDC_ONLY_ACTIVE_PATHS;
        let mut npath = 0u32;
        let mut nmode = 0u32;
        if GetDisplayConfigBufferSizes(flags, &mut npath, &mut nmode) != ERROR_SUCCESS {
            return out;
        }
        // one retry: the topology can change between the size query and the real call
        for _attempt in 0..2 {
            let mut p = vec![DISPLAYCONFIG_PATH_INFO::default(); npath as usize];
            let mut m = vec![DISPLAYCONFIG_MODE_INFO::default(); nmode as usize];
            let (mut np, mut nm) = (npath, nmode);
            let err = QueryDisplayConfig(
                flags,
                &mut np,
                p.as_mut_ptr(),
                &mut nm,
                m.as_mut_ptr(),
                None,
            );
            if err == ERROR_INSUFFICIENT_BUFFER {
                if GetDisplayConfigBufferSizes(flags, &mut npath, &mut nmode) != ERROR_SUCCESS {
                    break;
                }
                continue;
            }
            if err != ERROR_SUCCESS {
                break;
            }

            for i in 0..np as usize {
                let path = &p[i];
                // the two mode indices point into the mode array; either can be invalid
                let sidx = path.sourceInfo.Anonymous.modeInfoIdx;
                let tidx = path.targetInfo.Anonymous.modeInfoIdx;

                let source = if sidx != MODE_IDX_INVALID && (sidx as usize) < m.len() {
                    let sm = m[sidx as usize].Anonymous.sourceMode;
                    (sm.position.x, sm.position.y, sm.width as i32, sm.height as i32)
                } else {
                    (0, 0, 0, 0)
                };

                let mut signal = (0u32, 0u32);
                let mut total = (0u32, 0u32);
                let mut refresh = 0f64;
                let mut clock = 0f64;
                if tidx != MODE_IDX_INVALID && (tidx as usize) < m.len() {
                    let vs = m[tidx as usize]
                        .Anonymous
                        .targetMode
                        .targetVideoSignalInfo;
                    signal = (vs.activeSize.cx, vs.activeSize.cy);
                    total = (vs.totalSize.cx, vs.totalSize.cy);
                    if vs.vSyncFreq.Denominator != 0 {
                        refresh = vs.vSyncFreq.Numerator as f64 / vs.vSyncFreq.Denominator as f64;
                    }
                    clock = vs.pixelRate as f64 / 1_000_000.0;
                }

                // DISPLAYCONFIG_ROTATION is an enum: 1=identity, 2=90, 3=180, 4=270
                let rotation = match path.targetInfo.rotation.0 {
                    1 => 0,
                    2 => 90,
                    3 => 180,
                    4 => 270,
                    other => other,
                };

                let luid = path.sourceInfo.adapterId;
                out.push(PathInfo {
                    gdi_device: source_gdi_name(path),
                    monitor: target_friendly_name(path),
                    output: output_name(path.targetInfo.outputTechnology.0).to_string(),
                    adapter_luid: ((luid.HighPart as i64) << 32) | luid.LowPart as i64,
                    source,
                    signal,
                    total,
                    refresh_hz: refresh,
                    pixel_clock_mhz: clock,
                    rotation,
                    scaling: path.targetInfo.scaling.0,
                    src_idx: sidx,
                    tgt_idx: tidx,
                });
            }
            break;
        }
    }
    out
}
