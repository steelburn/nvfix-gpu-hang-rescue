//! The one window: hidden = tray icon only, shown = the rescue panel.
//!
//! One window for both jobs keeps the message loop trivial and means a second launch can
//! find the running instance with FindWindowW (message-only windows are not enumerable).

use std::cell::Cell;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

use windows::core::*;
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::*;

use windows::Win32::UI::Controls::{DRAWITEMSTRUCT, ODS_DISABLED, ODS_SELECTED, WM_MOUSELEAVE};
use windows::Win32::UI::Input::KeyboardAndMouse::{TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT};

use crate::{gpu, icon, mon, reg, tray, ui, util};

pub const WM_APP_TRAY: u32 = WM_APP + 1;
pub const WM_APP_STATUS: u32 = WM_APP + 2;
pub const WM_APP_RESET: u32 = WM_APP + 3;
pub const WM_APP_SHOW: u32 = WM_APP + 4;

const BTN_RESET: i32 = 101;
const BTN_CLOSE: i32 = 102;
const BTN_SLEEP: i32 = 103;
const TIMER_PROBE: usize = 1;

static CLS: OnceLock<Vec<u16>> = OnceLock::new();
static TITLE: OnceLock<Vec<u16>> = OnceLock::new();
static EXPLICIT_ROOT: OnceLock<String> = OnceLock::new();
static EXITING: AtomicBool = AtomicBool::new(false);

fn cls() -> PCWSTR {
    PCWSTR(CLS.get_or_init(|| util::wide("NvfixPanelWnd")).as_ptr())
}

pub struct Shared {
    pub ok: bool,
    pub kind: gpu::Kind,
    pub line1: String,
    pub line2: String,
    pub probing: bool,
    pub resetting: bool,
    /// The off-bus + sleep action is in flight - the same exclusive window as a reset.
    pub sleeping: bool,
    pub busy: Option<String>,
    pub rescue_monitor: String,
    pub panel_shown: bool,
    /// The icon the notification area is currently showing, so the 5 s probe only touches the
    /// shell when the answer actually changes.
    pub icon: icon::Variant,
}

pub static SHARED: Mutex<Shared> = Mutex::new(Shared {
    ok: false,
    kind: gpu::Kind::Ok,
    line1: String::new(),
    line2: String::new(),
    probing: false,
    resetting: false,
    sleeping: false,
    busy: None,
    rescue_monitor: String::new(),
    panel_shown: false,
    icon: icon::Variant::Normal,
});

thread_local! {
    static F_TITLE: Cell<Option<HFONT>> = Cell::new(None);
    static F_TEXT: Cell<Option<HFONT>> = Cell::new(None);
    static F_BTN: Cell<Option<HFONT>> = Cell::new(None);
}

pub fn set_explicit_root(r: &str) {
    let _ = EXPLICIT_ROOT.set(r.to_string());
}

pub fn root() -> std::path::PathBuf {
    util::root_dir(EXPLICIT_ROOT.get().map(|s| s.as_str()))
}

// --- geometry -------------------------------------------------------------------------

fn px(logical: i32, dpi: u32) -> i32 {
    (logical * dpi as i32 + 48) / 96
}

/// Logical panel size.
pub const W: i32 = 340;
pub const H: i32 = 224;

unsafe fn layout(hwnd: HWND) {
    let mons = mon::list();
    let (rescue, why) = mon::rescue(&mons);
    let dpi = GetDpiForWindow(hwnd).max(96);

    let (w, h) = (px(W, dpi), px(H, dpi));
    // Single-GPU guard: with no display on another adapter every monitor is driven by the
    // card that goes dark, so there is no rescue display to place the panel on. It is
    // parked on the primary and refused at show time (see panel_guard); the geometry here
    // only matters when NVFIX_PANEL_ANYWAY=1 overrides the refusal for widget testing.
    let host = rescue.or_else(|| mons.iter().find(|m| m.primary).cloned());
    if let Some(m) = &host {
        let margin = px(16, dpi);
        let x = m.rect.right - w - margin;
        let y = m.rect.top + margin;
        let _ = MoveWindow(hwnd, x, y, w, h, true);
        SHARED.lock().unwrap().rescue_monitor = format!(
            "{} [{}]{}",
            m.device,
            m.adapter,
            if why == mon::RescueWhy::Found {
                ""
            } else {
                "  (single-GPU guard: placement refused)"
            }
        );
    } else {
        let _ = MoveWindow(hwnd, 40, 40, w, h, true);
    }

    if let Ok(btn) = GetDlgItem(hwnd, BTN_RESET) {
        let _ = MoveWindow(btn, px(20, dpi), px(ui::BTN_Y as i32, dpi), w - px(40, dpi), px(ui::BTN_H as i32, dpi), true);
    }
    // rung 2 sits one row lower: the panel is 48 px taller for it
    if let Ok(btn) = GetDlgItem(hwnd, BTN_SLEEP) {
        let _ = MoveWindow(btn, px(20, dpi), px(ui::BTN2_Y as i32, dpi), w - px(40, dpi), px(ui::BTN_H as i32, dpi), true);
    }
    if let Ok(btn) = GetDlgItem(hwnd, BTN_CLOSE) {
        let _ = MoveWindow(btn, w - px(32, dpi), px(13, dpi), px(22, dpi), px(22, dpi), true);
    }

    // the clip lives in window coordinates, so it is rebuilt whenever the size changes
    clip_round(hwnd);
}

// --- single-GPU guard -----------------------------------------------------------------

/// Is there a display the panel can survive on?
///
/// Returns `(allowed, reason)`. With every monitor on the NVIDIA adapter the guard
/// refuses: the tray icon and the panel both live on screens the wedged card blacks out,
/// so the recovery path is the hotkey / scheduled task / RDP instead. `NVFIX_PANEL_ANYWAY=1`
/// overrides it, for looking at the widget while the machine is healthy.
pub fn panel_guard() -> (bool, String) {
    let mons = mon::list();
    let (_, why) = mon::rescue(&mons);
    if why == mon::RescueWhy::Found {
        return (true, String::new());
    }
    if std::env::var("NVFIX_PANEL_ANYWAY").map(|v| v == "1").unwrap_or(false) {
        return (true, "NVFIX_PANEL_ANYWAY=1".to_string());
    }
    let reason = match why {
        mon::RescueWhy::NoOtherAdapter => "every display is driven by the NVIDIA adapter",
        mon::RescueWhy::NoDisplays => "no display was enumerated",
        mon::RescueWhy::Found => "",
    };
    (false, reason.to_string())
}

/// Say why the panel is not being shown. The hotkey stays the blind path, so the message
/// spells out what still works.
unsafe fn refuse_panel(hwnd: HWND, reason: &str) {
    util::log(&format!("panel refused: {reason}"));
    let text = util::wide(&format!(
        "Rescue panel not shown: {reason}.\n\nThere is no display on another adapter, so the panel would be on the screen that goes dark with the card.\n\nStill works: Ctrl+Alt+Shift+G, the NVFix-RestartGPU task, and RDP -> fix\\restart-gpu.ps1.\n\nSet NVFIX_PANEL_ANYWAY=1 to show the panel anyway (healthy-time testing only)."
    ));
    MessageBoxW(
        hwnd,
        PCWSTR(text.as_ptr()),
        w!("NVFix - no rescue display"),
        MB_OK | MB_ICONINFORMATION,
    );
}

unsafe fn make_fonts(dpi: u32) {
    let mk = |pt: i32, weight: i32| -> Option<HFONT> {
        CreateFontW(
            -px(pt, dpi),
            0,
            0,
            0,
            weight,
            0,
            0,
            0,
            1, // DEFAULT_CHARSET
            0,
            0,
            5, // CLEARTYPE_QUALITY
            0,
            w!("Segoe UI"),
        )
        .into()
    };
    F_TITLE.with(|c| c.set(mk(15, 700)));
    F_TEXT.with(|c| c.set(mk(12, 400)));
    F_BTN.with(|c| c.set(mk(15, 600)));
}

// --- background work ------------------------------------------------------------------

/// The icon the current probe result calls for. Timeout is the hang itself (the driver stopped
/// answering); LinkLost is the card leaving the bus - both are "GPU wedged". `PowerGated` is a
/// healthy idle dGPU and `Error` means the probe could not tell, so neither earns the amber.
fn want_icon() -> icon::Variant {
    // `NVFIX_ICON_WEDGED=1` forces the amber icon - healthy-time testing only, the same idea as
    // NVFIX_PANEL_ANYWAY: a real wedge is not something you can schedule.
    if std::env::var("NVFIX_ICON_WEDGED").map(|v| v == "1").unwrap_or(false) {
        return icon::Variant::Wedged;
    }
    let s = SHARED.lock().unwrap();
    match s.kind {
        gpu::Kind::Timeout | gpu::Kind::LinkLost => icon::Variant::Wedged,
        _ => icon::Variant::Normal,
    }
}

/// Repaint the tray icon if the probe flipped the state. Runs on every probe result, so it
/// costs one comparison per 5 s tick and a NIM_MODIFY only on the transition.
fn sync_icon(hwnd: HWND) {
    let want = want_icon();
    {
        let mut s = SHARED.lock().unwrap();
        if s.icon == want {
            return;
        }
        s.icon = want;
    }
    let ok = tray::set_icon(hwnd, want);
    let what = match want {
        icon::Variant::Wedged => "amber (GPU wedged)",
        icon::Variant::Normal => "blue (GPU answering)",
    };
    util::log(&format!(
        "tray icon: {what}{}",
        if ok { "" } else { " - NIM_MODIFY FAILED" }
    ));
}

fn spawn_probe(hwnd: HWND) {
    {
        let mut s = SHARED.lock().unwrap();
        if s.probing {
            return;
        }
        s.probing = true;
    }
    // HWND is not Send: hand the raw handle across and rebuild it in the worker.
    let raw = hwnd.0 as isize;
    std::thread::spawn(move || {
        let st = gpu::probe(6);
        {
            let mut s = SHARED.lock().unwrap();
            s.ok = st.ok;
            s.kind = st.kind;
            s.line1 = st.line1;
            s.line2 = st.line2;
            s.probing = false;
        }
        unsafe {
            let _ = PostMessageW(HWND(raw as *mut core::ffi::c_void), WM_APP_STATUS, WPARAM(0), LPARAM(0));
        }
    });
}

fn spawn_reset(hwnd: HWND) {
    {
        let mut s = SHARED.lock().unwrap();
        if s.resetting || s.sleeping {
            return;
        }
        s.resetting = true;
        s.busy = Some("Restarting GPU...".to_string());
    }
    util::log("reset requested from UI");
    let raw = hwnd.0 as isize;
    std::thread::spawn(move || {
        let out = gpu::reset_and_verify(45);
        {
            let mut s = SHARED.lock().unwrap();
            s.resetting = false;
            s.ok = out.status.ok;
            s.kind = out.status.kind;
            s.line1 = out.status.line1.clone();
            s.line2 = out.status.line2.clone();
            s.busy = Some(if out.ok {
                format!("GPU restarted in {} s", out.seconds)
            } else {
                format!("Reset FAILED after {} s - try Force off bus + sleep", out.seconds)
            });
        }
        util::log(&format!(
            "reset done ok={} {}s detail={} status={}",
            out.ok, out.seconds, out.detail, out.status.line2
        ));
        unsafe {
            let _ = PostMessageW(HWND(raw as *mut core::ffi::c_void), WM_APP_RESET, WPARAM(0), LPARAM(0));
        }
    });
}

/// Rung 2 of the recovery ladder: take the 10DE node off the bus, then S3 -> resume.
///
/// Unlike the reset this is not a no-op when it is wrong - the displays on the card go dark
/// and the whole machine sleeps for ~3 minutes - so it asks first. The work itself is the
/// SYSTEM task NVFix-SleepRepost (`diag\sleep-repost.ps1 -ForceOffBus`), because the PnP
/// removal it starts with needs elevation and UAC cannot render on a wedged desktop.
fn spawn_sleep_repost(hwnd: HWND) {
    {
        let s = SHARED.lock().unwrap();
        if s.sleeping || s.resetting {
            return;
        }
    }

    let ask = util::wide(
        "Take the NVIDIA node off the bus and sleep (S3)?\n\n\
         The machine sleeps for about 3 minutes and everything on the RTX goes dark until \
         the resume re-enumerates the card. Use this when Restart GPU left the card \
         \"GPU is lost\" or off the bus (CM_PROB_PHANTOM).\n\n\
         Continue?",
    );
    let answer = unsafe {
        MessageBoxW(
            hwnd,
            PCWSTR(ask.as_ptr()),
            w!("NVFix - force off bus + sleep"),
            MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2,
        )
    };
    if answer != IDYES {
        util::log("sleep-repost cancelled at the confirm");
        return;
    }

    {
        let mut s = SHARED.lock().unwrap();
        s.sleeping = true;
        s.busy = Some("Off the bus, sleeping to re-post...".to_string());
    }
    util::log("sleep-repost requested from UI");
    let raw = hwnd.0 as isize;
    std::thread::spawn(move || {
        // 300 s: the 2027-01-01 recovery spent 163 s in S3 alone. The thread simply stops
        // running while the machine is asleep; the clock keeps counting, which is honest.
        let out = gpu::sleep_repost_and_verify(300);
        {
            let mut s = SHARED.lock().unwrap();
            s.sleeping = false;
            s.ok = out.status.ok;
            s.kind = out.status.kind;
            s.line1 = out.status.line1.clone();
            s.line2 = out.status.line2.clone();
            s.busy = Some(if out.ok {
                format!("Card re-posted in {} s", out.seconds)
            } else if out.detail.is_empty() {
                format!("Still down after {} s - cold power cycle", out.seconds)
            } else {
                out.detail.chars().take(52).collect::<String>()
            });
        }
        util::log(&format!(
            "sleep-repost done ok={} {}s detail={} status={}",
            out.ok, out.seconds, out.detail, out.status.line2
        ));
        unsafe {
            let _ = PostMessageW(HWND(raw as *mut core::ffi::c_void), WM_APP_RESET, WPARAM(0), LPARAM(0));
        }
    });
}

// --- actions --------------------------------------------------------------------------

unsafe fn open_path(path: &std::path::Path) {
    if !path.exists() {
        let msg = util::wide(&format!("Not found:\n{}", path.display()));
        MessageBoxW(
            None,
            PCWSTR(msg.as_ptr()),
            w!("NVFix"),
            MB_OK | MB_ICONWARNING,
        );
        return;
    }
    let op = util::wide("open");
    let file = util::wide(&path.to_string_lossy());
    ShellExecuteW(
        None,
        PCWSTR(op.as_ptr()),
        PCWSTR(file.as_ptr()),
        PCWSTR::null(),
        PCWSTR::null(),
        SW_SHOWNORMAL,
    );
}

unsafe fn show_status_box(hwnd: HWND) {
    let (line1, line2, mon) = {
        let s = SHARED.lock().unwrap();
        (s.line1.clone(), s.line2.clone(), s.rescue_monitor.clone())
    };
    let text = format!(
        "GPU: {line1}\n{line2}\n\nReset task: {}\nStart with Windows: {}\nRescue panel: {}\n\nReset log:\n{}\n\n{}",
        gpu::task_state(),
        if reg::autostart_enabled() { "on" } else { "off" },
        mon,
        util::reset_log().display(),
        util::tail(&util::reset_log(), 3),
    );
    let msg = util::wide(&text);
    MessageBoxW(
        Some(&hwnd),
        PCWSTR(msg.as_ptr()),
        w!("NVFix - GPU status"),
        MB_OK | MB_ICONINFORMATION,
    );
}

pub unsafe fn on_command(hwnd: HWND, id: usize) {
    match id {
        tray::CMD_RESTART => spawn_reset(hwnd),
        tray::CMD_SLEEP => spawn_sleep_repost(hwnd),
        tray::CMD_STATUS => show_status_box(hwnd),
        tray::CMD_PANEL => {
            let shown = SHARED.lock().unwrap().panel_shown;
            if shown {
                let _ = ShowWindow(hwnd, SW_HIDE);
                SHARED.lock().unwrap().panel_shown = false;
            } else {
                let (allowed, reason) = panel_guard();
                if !allowed {
                    refuse_panel(hwnd, &reason);
                    return;
                }
                layout(hwnd);
                let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
                SHARED.lock().unwrap().panel_shown = true;
                let _ = InvalidateRect(hwnd, None, true);
            }
        }
        tray::CMD_LOG => open_path(&util::reset_log()),
        tray::CMD_CAPTURES => open_path(&root().join("diag").join("hang-captures")),
        tray::CMD_REPORT => open_path(&root().join("GPU-HANG-INVESTIGATION.md")),
        tray::CMD_AUTOSTART => {
            let r = if reg::autostart_enabled() {
                reg::clear_autostart()
            } else {
                reg::set_autostart(&reg::own_command())
            };
            if let Err(e) = r {
                util::log(&format!("autostart toggle failed: {e}"));
            }
        }
        tray::CMD_EXIT => {
            EXITING.store(true, Ordering::SeqCst);
            let _ = DestroyWindow(hwnd);
        }
        _ => {}
    }
}

unsafe fn popup_menu(hwnd: HWND) {
    let autostart = reg::autostart_enabled();
    let shown = SHARED.lock().unwrap().panel_shown;
    let (panel_ok, _) = panel_guard();
    let Ok(menu) = tray::build_menu(autostart, shown, panel_ok) else {
        return;
    };
    let mut pt = POINT::default();
    let _ = GetCursorPos(&mut pt);
    // Required by the shell: foreground first, and a WM_NULL afterwards, otherwise the
    // menu stays up when the user clicks elsewhere.
    let _ = SetForegroundWindow(hwnd);
    let cmd = TrackPopupMenu(
        menu,
        TPM_RETURNCMD | TPM_RIGHTBUTTON,
        pt.x,
        pt.y,
        0,
        hwnd,
        None,
    );
    let _ = PostMessageW(hwnd, WM_NULL, WPARAM(0), LPARAM(0));
    let _ = DestroyMenu(menu);
    let id = cmd.0 as usize;
    if id != 0 {
        on_command(hwnd, id);
    }
}

// --- painting -------------------------------------------------------------------------

/// DrawTextW on a zero-length buffer faults inside user32: the slice's pointer is dangling
/// and a dangling pointer with cchText = 0 is still touched (seen as 0xc0000005 during
/// WM_PAINT on the very first paint, before the first probe has filled the strings in).
/// The card is vector art on an acrylic backdrop - all of it in ui.rs.
unsafe fn paint(hwnd: HWND) {
    let mut ps = PAINTSTRUCT::default();
    let hdc = BeginPaint(hwnd, &mut ps);
    let mut rc = RECT::default();
    let _ = GetClientRect(hwnd, &mut rc);
    let dpi = GetDpiForWindow(hwnd).max(96);
    let s = dpi as f32 / 96.0;

    let (ok, amber, busy, line1, line2) = {
        let sh = SHARED.lock().unwrap();
        (
            sh.ok,
            sh.kind == gpu::Kind::PowerGated,
            sh.resetting || sh.sleeping || sh.probing || sh.busy.is_some(),
            sh.line1.clone(),
            sh.line2.clone(),
        )
    };
    let line1 = if line1.is_empty() {
        "probing the GPU ...".to_string()
    } else {
        line1
    };
    let line2 = if line2.is_empty() {
        "rescue panel".to_string()
    } else {
        line2
    };

    let st = ui::PanelState {
        ok,
        amber,
        busy,
        line1: &line1,
        line2: &line2,
    };
    ui::render_panel(hdc, rc.right as f32, rc.bottom as f32, s, &st, true);
    let _ = EndPaint(hwnd, &ps);
}

// --- glass ----------------------------------------------------------------------------

#[repr(C)]
struct AccentPolicy {
    state: u32,
    flags: u32,
    gradient_color: u32,
    animation_id: u32,
}

#[repr(C)]
struct WinCompAttrData {
    attribute: i32,
    data: *mut core::ffi::c_void,
    size_of_data: usize,
}

/// Rounded corners (DWM), dark-mode frame, and the acrylic blur behind the client area.
///
/// The blur comes from user32!SetWindowCompositionAttribute: undocumented, but it is the only
/// way to ask for real acrylic on a plain Win32 window. It is best-effort - if the call is
/// refused the panel still paints, just over an opaque dark card.
unsafe fn apply_glass(hwnd: HWND) {
    use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWINDOWATTRIBUTE};

    // NVFIX_NO_GLASS=1 switches the compositor backdrop off. Every backdrop API on this
    // build paints a *rectangular* plate (see clip_round), so with it on the rounded card
    // always sits on a faint square ghost in its four corners; with it off the card is
    // painted opaque and the window region alone shapes the corners.
    let no_glass = std::env::var("NVFIX_NO_GLASS").map(|v| v == "1").unwrap_or(false);
    ui::set_opaque(no_glass);
    if no_glass {
        util::log("glass: off (NVFIX_NO_GLASS), card painted opaque");
        clip_round(hwnd);
        return;
    }

    // DWMWA_USE_IMMERSIVE_DARK_MODE = 20, DWMWA_WINDOW_CORNER_PREFERENCE = 33 (DWMWCP_ROUND)
    for (attr, val) in [(20u32, 1u32), (33u32, 2u32)] {
        let v = val;
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWINDOWATTRIBUTE(attr as i32),
            &v as *const u32 as *const core::ffi::c_void,
            core::mem::size_of::<u32>() as u32,
        );
    }

    let user32 = windows::Win32::System::LibraryLoader::GetModuleHandleW(w!("user32.dll"))
        .unwrap_or_default();
    if user32.0.is_null() {
        return;
    }
    let proc = windows::Win32::System::LibraryLoader::GetProcAddress(
        user32,
        windows::core::s!("SetWindowCompositionAttribute"),
    );
    let Some(addr) = proc else {
        util::log("acrylic: SetWindowCompositionAttribute not found");
        return;
    };
    let set: unsafe extern "system" fn(HWND, *mut WinCompAttrData) -> i32 =
        core::mem::transmute(addr);

    // ACCENT_ENABLE_ACRYLICBLURBEHIND = 4, flags 2 = blur the whole window rect.
    // GradientColor is 0xAABBGGRR: a cool dark tint at ~33% so the card keeps its own colour.
    // Preferred: the documented system backdrop. DWMWA_SYSTEMBACKDROP_TYPE (38) with
    // DWMSBT_TRANSIENTWINDOW (4) is the acrylic material, and DWM draws it inside the
    // window's own shape - so it follows the rounded corner. Measured against the legacy
    // accent below: the accent is composited over the window's *rectangle* and ignores both
    // the corner preference and the window region (panel-alpha-probe: corner spandrel pixels
    // differing by 104 where the desktop should be showing through untouched).
    let mut policy = AccentPolicy {
        state: 4,
        flags: 2,
        gradient_color: 0x5516_1410,
        animation_id: 0,
    };
    let mut data = WinCompAttrData {
        attribute: 19, // WCA_ACCENT_POLICY
        data: &mut policy as *mut AccentPolicy as *mut core::ffi::c_void,
        size_of_data: core::mem::size_of::<AccentPolicy>(),
    };
    let r = set(hwnd, &mut data);
    util::log(&format!("acrylic applied={r}"));

    clip_round(hwnd);
}

/// Cut the window to the card's rounded outline.
///
/// The acrylic accent blurs the whole *rectangular* window and ignores the DWM corner
/// preference (that only rounds windows that carry a frame), so the tint spills into the
/// four corners as a square halo behind the rounded card - measured on the live window:
/// corner #88A9C0 against a desktop of #94B8D2. Clipping the window to the same rounded
/// rect ui.rs paints removes it completely: outside the region nothing is composited.
unsafe fn clip_round(hwnd: HWND) {
    let dpi = GetDpiForWindow(hwnd).max(96);
    let (w, h) = (px(W, dpi), px(H, dpi));
    let r = px(ui::CARD_RADIUS as i32, dpi).max(1);
    let rgn = CreateRoundRectRgn(0, 0, w + 1, h + 1, r * 2, r * 2);
    if rgn.0.is_null() {
        return;
    }
    // SetWindowRgn takes ownership of the region only when it succeeds.
    if SetWindowRgn(hwnd, rgn, true) == 0 {
        let _ = DeleteObject(HGDIOBJ(rgn.0));
    }
}

// --- hover tracking on the two owner-drawn buttons ------------------------------------

static HOVER_RESET: AtomicBool = AtomicBool::new(false);
static HOVER_CLOSE: AtomicBool = AtomicBool::new(false);
static HOVER_SLEEP: AtomicBool = AtomicBool::new(false);

unsafe extern "system" fn hover_proc(
    hwnd: HWND,
    msg: u32,
    wp: WPARAM,
    lp: LPARAM,
    id: usize,
    _data: usize,
) -> LRESULT {
    let flag = match id {
        1 => &HOVER_RESET,
        3 => &HOVER_SLEEP,
        _ => &HOVER_CLOSE,
    };
    match msg {
        WM_MOUSEMOVE => {
            if !flag.load(Ordering::Relaxed) {
                flag.store(true, Ordering::Relaxed);
                let mut tme = TRACKMOUSEEVENT {
                    cbSize: core::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                    dwFlags: TME_LEAVE,
                    hwndTrack: hwnd,
                    dwHoverTime: 0,
                };
                let _ = TrackMouseEvent(&mut tme);
                let _ = InvalidateRect(hwnd, None, false);
            }
        }
        WM_MOUSELEAVE => {
            flag.store(false, Ordering::Relaxed);
            let _ = InvalidateRect(hwnd, None, false);
        }
        _ => {}
    }
    windows::Win32::UI::Shell::DefSubclassProc(hwnd, msg, wp, lp)
}

unsafe fn hook_hover(hwnd: HWND, id: usize) {
    let _ = windows::Win32::UI::Shell::SetWindowSubclass(hwnd, Some(hover_proc), id, 0);
}

/// WM_DRAWITEM for the button (id 101) and the close chip (id 102).
unsafe fn draw_item(lparam: LPARAM) -> LRESULT {
    let dis = &*(lparam.0 as *const DRAWITEMSTRUCT);
    let dpi = GetDpiForWindow(dis.hwndItem).max(96);
    let s = dpi as f32 / 96.0;
    let r = dis.rcItem;
    let (w, h) = ((r.right - r.left) as f32, (r.bottom - r.top) as f32);
    if dis.CtlID == BTN_RESET as u32 || dis.CtlID == BTN_SLEEP as u32 {
        let pressed = (dis.itemState.0 & ODS_SELECTED.0) != 0;
        let enabled = (dis.itemState.0 & ODS_DISABLED.0) == 0;
        let mut buf = [0u16; 64];
        let n = GetWindowTextW(dis.hwndItem, &mut buf);
        let label = String::from_utf16_lossy(&buf[..n.max(0) as usize]);
        ui::render_button(
            dis.hDC,
            w,
            h,
            s,
            &label,
            if dis.CtlID == BTN_SLEEP as u32 { &HOVER_SLEEP } else { &HOVER_RESET }.load(Ordering::Relaxed),
            pressed,
            enabled,
            true,
        );
    } else {
        ui::render_close(dis.hDC, w, h, s, HOVER_CLOSE.load(Ordering::Relaxed), true);
    }
    LRESULT(1)
}

pub unsafe extern "system" fn wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_CREATE => {
            let hinst = GetModuleHandleW(None).unwrap_or_default();
            make_fonts(96);
            layout(hwnd);
            make_fonts(GetDpiForWindow(hwnd).max(96));

            let mkbtn = |text: PCWSTR, id: i32, style: WINDOW_STYLE| -> HWND {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    w!("BUTTON"),
                    text,
                    WS_CHILD | WS_VISIBLE | WS_TABSTOP | style,
                    0,
                    0,
                    10,
                    10,
                    hwnd,
                    HMENU(id as *mut core::ffi::c_void),
                    HINSTANCE::from(hinst),
                    None,
                )
                .unwrap_or_default()
            };
            let reset = mkbtn(w!("Restart GPU"), BTN_RESET, WINDOW_STYLE(BS_OWNERDRAW as u32));
            let sleep = mkbtn(w!("Force off bus + sleep"), BTN_SLEEP, WINDOW_STYLE(BS_OWNERDRAW as u32));
            let close = mkbtn(w!("X"), BTN_CLOSE, WINDOW_STYLE(BS_OWNERDRAW as u32));

            F_BTN.with(|c| {
                if let Some(f) = c.get() {
                    let _ = SendMessageW(reset, WM_SETFONT, WPARAM(f.0 as usize), LPARAM(1));
                    let _ = SendMessageW(sleep, WM_SETFONT, WPARAM(f.0 as usize), LPARAM(1));
                    let _ = SendMessageW(close, WM_SETFONT, WPARAM(f.0 as usize), LPARAM(1));
                }
            });

            apply_glass(hwnd);
            hook_hover(reset, 1);
            hook_hover(close, 2);
            hook_hover(sleep, 3);
            layout(hwnd);
            let _ = SetTimer(hwnd, TIMER_PROBE, 5000, None);
            let added = tray::add_icon(hwnd, want_icon());
            util::log(&format!("tray icon added={added}"));
            spawn_probe(hwnd);
            LRESULT(0)
        }
        // no background erase: the client area stays transparent so the acrylic shows through
        WM_ERASEBKGND => LRESULT(1),
        WM_DRAWITEM => draw_item(lparam),
        WM_PAINT => {
            paint(hwnd);
            LRESULT(0)
        }
        WM_TIMER => {
            spawn_probe(hwnd);
            LRESULT(0)
        }
        WM_APP_STATUS | WM_APP_RESET => {
            if msg == WM_APP_RESET {
                if let Ok(btn) = GetDlgItem(hwnd, BTN_RESET) {
                    let _ = SetWindowTextW(btn, w!("Restart GPU"));
                }
            }
            // The probe just landed: the icon is what the taskbar shows while the panel is
            // hidden, so it has to reflect the new answer.
            sync_icon(hwnd);
            let _ = InvalidateRect(hwnd, None, true);
            LRESULT(0)
        }
        WM_APP_SHOW => {
            // A second launch asking for the panel goes through the same single-GPU guard.
            let (allowed, reason) = panel_guard();
            if !allowed {
                refuse_panel(hwnd, &reason);
                return LRESULT(0);
            }
            layout(hwnd);
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            SHARED.lock().unwrap().panel_shown = true;
            let _ = InvalidateRect(hwnd, None, true);
            LRESULT(0)
        }
        WM_APP_TRAY => {
            let ev = (lparam.0 & 0xFFFF) as u32;
            if ev == WM_LBUTTONUP || ev == WM_RBUTTONUP {
                popup_menu(hwnd);
            }
            LRESULT(0)
        }
        WM_COMMAND => {
            let id = (wparam.0 & 0xFFFF) as i32;
            let code = ((wparam.0 >> 16) & 0xFFFF) as u32;
            if id == BTN_SLEEP && code == BN_CLICKED as u32 {
                spawn_sleep_repost(hwnd);
            } else if id == BTN_RESET && code == BN_CLICKED as u32 {
                spawn_reset(hwnd);
            } else if id == BTN_CLOSE && code == BN_CLICKED as u32 {
                let _ = ShowWindow(hwnd, SW_HIDE);
                SHARED.lock().unwrap().panel_shown = false;
            } else if id > 0 && id < 100 {
                on_command(hwnd, id as usize);
            }
            LRESULT(0)
        }
        WM_DPICHANGED => {
            make_fonts(GetDpiForWindow(hwnd).max(96));
            layout(hwnd);
            let _ = InvalidateRect(hwnd, None, true);
            LRESULT(0)
        }
        WM_CLOSE => {
            if EXITING.load(Ordering::SeqCst) {
                let _ = DestroyWindow(hwnd);
            } else {
                // The X only hides the panel: the tray icon must survive it.
                let _ = ShowWindow(hwnd, SW_HIDE);
                SHARED.lock().unwrap().panel_shown = false;
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            tray::remove_icon(hwnd);
            util::log("window destroyed");
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => {
            // Explorer restart: the icon has to be re-added.
            let taskbar_created = GETMSG_TASKBAR_CREATED.with(|c| c.get());
            if taskbar_created != 0 && msg == taskbar_created {
                tray::add_icon(hwnd, want_icon());
                layout(hwnd);
                return LRESULT(0);
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
    }
}

thread_local! {
    static GETMSG_TASKBAR_CREATED: Cell<u32> = Cell::new(0);
}

// --- entry ----------------------------------------------------------------------------

pub unsafe fn run(show_panel: bool, tray_only_no_icon: bool) -> i32 {
    // Single-GPU guard: a panel requested at startup is refused before the window is even
    // created WS_VISIBLE, so an autostart on a one-GPU box does not park the button on the
    // screen that goes dark with the card. Logged, not a dialog: this runs at logon.
    let mut show_panel = show_panel;
    if show_panel {
        let (allowed, reason) = panel_guard();
        if !allowed {
            util::log(&format!("startup panel refused: {reason}"));
            show_panel = false;
        }
    }
    let hinst = GetModuleHandleW(None).unwrap_or_default();
    let _ = TITLE.set(util::wide("NVFix"));

    // Single instance: a second launch just brings the panel up.
    if let Ok(existing) = FindWindowW(cls(), PCWSTR::null()) {
        let _ = PostMessageW(existing, WM_APP_SHOW, WPARAM(0), LPARAM(0));
        return 0;
    }

    GETMSG_TASKBAR_CREATED.with(|c| {
        let m = RegisterWindowMessageW(w!("TaskbarCreated"));
        c.set(m);
    });

    let wc = WNDCLASSW {
        lpfnWndProc: Some(wndproc),
        hInstance: HINSTANCE::from(hinst),
        hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
        lpszClassName: cls(),
        ..Default::default()
    };
    RegisterClassW(&wc);

    let style = if show_panel {
        WS_POPUP | WS_VISIBLE
    } else {
        WS_POPUP
    };
    let hwnd = match CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        cls(),
        w!("NVFix - GPU rescue"),
        style,
        0,
        0,
        px(W, 96),
        px(H, 96),
        None,
        None,
        HINSTANCE::from(hinst),
        None,
    ) {
        Ok(h) => h,
        Err(e) => {
            util::log(&format!("CreateWindowExW failed: {e}"));
            return 2;
        }
    };

    SHARED.lock().unwrap().panel_shown = show_panel;
    if show_panel {
        let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    }
    if !tray_only_no_icon {
        tray::add_icon(hwnd, want_icon());
    }
    util::log(&format!("started pid={} panel={show_panel}", std::process::id()));

    let mut msg = MSG::default();
    while GetMessageW(&mut msg, HWND::default(), 0, 0).as_bool() {
        let _ = TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    util::log("exit");
    0
}
