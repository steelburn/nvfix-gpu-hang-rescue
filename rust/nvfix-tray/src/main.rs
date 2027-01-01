//! NVFix tray + rescue panel.
//!
//! GUI mode (default): tray icon and/or the always-on-top rescue panel.
//! Console modes (--selftest, --status, --testreset, ...) attach to the parent console
//! and print a report, so the binary is testable without a human clicking anything.

#![windows_subsystem = "windows"]

mod app;
mod gpu;
mod icon;
mod mon;
mod reg;
mod tray;
mod ui;
mod util;

use windows::Win32::System::Console::{AttachConsole, ATTACH_PARENT_PROCESS};
use windows::Win32::UI::HiDpi::{
    AreDpiAwarenessContextsEqual, GetThreadDpiAwarenessContext,
    SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::WindowsAndMessaging::{
    DestroyMenu, GetMenuItemCount, GetMenuStringW, MF_BYPOSITION,
};

const VERSION: &str = env!("CARGO_PKG_VERSION");

unsafe fn console() {
    // With the windows subsystem there is no console until we borrow the parent's.
    let _ = AttachConsole(ATTACH_PARENT_PROCESS);
}

/// Per-monitor v2 awareness, declared in the embedded manifest (nvfix-tray.exe.manifest, put
/// there by build.rs). The process is therefore PMv2 before `main` runs: monitor rectangles,
/// window coordinates and GetDpiForWindow are physical pixels, and
/// SetProcessDpiAwarenessContext would be refused by design - the manifest wins.
/// The thread-level call is only a safety net for a build whose manifest went missing: it is
/// the thread context that decides whether monitor rectangles are physical or virtualised.
unsafe fn dpi_aware() -> &'static str {
    use std::sync::OnceLock;
    static NOTE: OnceLock<String> = OnceLock::new();
    NOTE.get_or_init(|| {
        let from_manifest = AreDpiAwarenessContextsEqual(
            GetThreadDpiAwarenessContext(),
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
        )
        .as_bool();
        if from_manifest {
            return "per-monitor-v2 from the embedded manifest (process-wide, no thread override)".to_string();
        }
        let _prev = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let now = AreDpiAwarenessContextsEqual(
            GetThreadDpiAwarenessContext(),
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
        )
        .as_bool();
        format!("NO MANIFEST - thread PMv2 applied={now} (built without nvfix-tray.exe.manifest?)")
    })
}

/// Render the panel (plus its two owner-drawn children) into a 24-bit BMP.
///
/// The live window has an acrylic backdrop supplied by the compositor, which cannot be
/// captured from inside the process - so this paints a stand-in gradient behind the card and
/// composites the same code paths the window uses. Good enough to review the design.
fn preview(path: &str, amber: bool) -> i32 {
    use windows::Win32::Foundation::HWND;
    use windows::Win32::Graphics::Gdi::*;

    unsafe {
        let (w, h) = (app::W, app::H);
        let mk_bmi = |bw: i32, bh: i32| BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: bw,
                biHeight: -bh,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };

        let screen = GetDC(HWND::default());
        let dc = CreateCompatibleDC(screen);
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let dib = CreateDIBSection(dc, &mk_bmi(w, h), DIB_RGB_COLORS, &mut bits, None, 0)
            .unwrap_or_default();
        if dib.0.is_null() || bits.is_null() {
            println!("preview: CreateDIBSection failed");
            return 1;
        }
        let old = SelectObject(dc, HGDIOBJ(dib.0));

        // stand-in desktop: cool vertical gradient, opaque pixels
        let px = std::slice::from_raw_parts_mut(bits as *mut u8, (w * h * 4) as usize);
        for y in 0..h {
            let t = y as f32 / (h - 1).max(1) as f32;
            let r = (0x2Cu32 as f32 * (1.0 - t) + 0x0Cu32 as f32 * t) as u8;
            let g = (0x3Au32 as f32 * (1.0 - t) + 0x10u32 as f32 * t) as u8;
            let b = (0x54u32 as f32 * (1.0 - t) + 0x18u32 as f32 * t) as u8;
            for x in 0..w {
                let i = ((y * w + x) * 4) as usize;
                px[i] = b;
                px[i + 1] = g;
                px[i + 2] = r;
                px[i + 3] = 0xFF;
            }
        }

        // --amber renders the Optimus/D3cold state (enumerated, powered down): the chip dot
        // must come out amber, not red, so the panel does not cry hang on a healthy hybrid.
        let (l1, l2) = if amber {
            (
                "dGPU powered down (D3cold)".to_string(),
                "enumerated, driver idle-powers it".to_string(),
            )
        } else {
            (
                "RTX 5060 Ti · 49 °C · 6 %".to_string(),
                "driver 621.47 · 1349 / 16311 MiB".to_string(),
            )
        };
        let st = ui::PanelState {
            ok: !amber,
            amber,
            busy: false,
            line1: &l1,
            line2: &l2,
        };
        ui::render_panel(dc, w as f32, h as f32, 1.0, &st, false);

        // the children: render each into its own DIB that already holds the panel pixels
        // behind it, then blit it back - the same composite the window manager does.
        let child = |x0: i32, y0: i32, cw: i32, ch: i32, f: &dyn Fn(windows::Win32::Graphics::Gdi::HDC, f32, f32)| {
            let cdc = CreateCompatibleDC(screen);
            let mut cbits: *mut core::ffi::c_void = std::ptr::null_mut();
            let cdib = CreateDIBSection(cdc, &mk_bmi(cw, ch), DIB_RGB_COLORS, &mut cbits, None, 0)
                .unwrap_or_default();
            if cdib.0.is_null() {
                return;
            }
            let cold = SelectObject(cdc, HGDIOBJ(cdib.0));
            let _ = BitBlt(cdc, 0, 0, cw, ch, dc, x0, y0, SRCCOPY);
            f(cdc, cw as f32, ch as f32);
            let _ = BitBlt(dc, x0, y0, cw, ch, cdc, 0, 0, SRCCOPY);
            let _ = SelectObject(cdc, cold);
            let _ = DeleteObject(HGDIOBJ(cdib.0));
            let _ = DeleteDC(cdc);
        };

        let (bx, by) = (ui::PAD as i32, ui::BTN_Y as i32);
        let (bw, bh) = (w - 2 * ui::PAD as i32, ui::BTN_H as i32);
        child(bx, by, bw, bh, &|hdc, cw, ch| {
            ui::render_button(hdc, cw, ch, 1.0, "Restart GPU", false, false, true, false)
        });
        let by2 = ui::BTN2_Y as i32;
        child(bx, by2, bw, bh, &|hdc, cw, ch| {
            ui::render_button(hdc, cw, ch, 1.0, "Force off bus + sleep", false, false, true, false)
        });
        child(w - 32, 13, 22, 22, &|hdc, cw, ch| {
            ui::render_close(hdc, cw, ch, 1.0, false, false)
        });

        // 24-bit BMP, bottom-up
        let row = ((w * 3 + 3) / 4) * 4;
        let mut out = Vec::with_capacity(54 + (row * h) as usize);
        out.extend_from_slice(b"BM");
        out.extend_from_slice(&((54 + row * h) as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&54u32.to_le_bytes());
        out.extend_from_slice(&40u32.to_le_bytes());
        out.extend_from_slice(&w.to_le_bytes());
        out.extend_from_slice(&h.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&24u16.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&(row * h).to_le_bytes());
        out.extend_from_slice(&2835u32.to_le_bytes());
        out.extend_from_slice(&2835u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        for y in (0..h).rev() {
            let mut n = 0usize;
            for x in 0..w {
                let i = ((y * w + x) * 4) as usize;
                out.push(px[i]);
                out.push(px[i + 1]);
                out.push(px[i + 2]);
                n += 3;
            }
            while n < row as usize {
                out.push(0);
                n += 1;
            }
        }

        let _ = SelectObject(dc, old);
        let _ = DeleteObject(HGDIOBJ(dib.0));
        let _ = DeleteDC(dc);
        let _ = ReleaseDC(HWND::default(), screen);

        match std::fs::write(path, &out) {
            Ok(()) => {
                println!("preview written: {path} ({w}x{h}, {} bytes)", out.len());
                0
            }
            Err(e) => {
                println!("preview write failed: {e}");
                1
            }
        }
    }
}

fn dump_paths() -> i32 {
    println!("QueryDisplayConfig (QDC_ONLY_ACTIVE_PATHS)");
    let ps = mon::paths();
    if ps.is_empty() {
        println!("  (no active paths - QueryDisplayConfig failed)");
    }
    for pi in &ps {
        println!(
            "  {} | {} | {} | desktop {}x{} at {},{} | signal {}x{} (total {}x{}) @ {:.2} Hz {:.1} MHz | rot {} scaling {} | idx src={} tgt={} | luid {:#x}",
            pi.gdi_device,
            pi.monitor,
            pi.output,
            pi.source.2,
            pi.source.3,
            pi.source.0,
            pi.source.1,
            pi.signal.0,
            pi.signal.1,
            pi.total.0,
            pi.total.1,
            pi.refresh_hz,
            pi.pixel_clock_mhz,
            pi.rotation,
            pi.scaling,
            pi.src_idx,
            pi.tgt_idx,
            pi.adapter_luid
        );
        match mon::gdi_current_mode(&pi.gdi_device) {
            Some((w, h, hz, orient)) => println!(
                "      GDI current mode {}x{} @ {} Hz, orientation {}",
                w, h, hz, orient
            ),
            None => println!("      GDI current mode: unavailable"),
        }
    }
    println!("mode array:");
    for l in mon::mode_dump() {
        println!("  {l}");
    }

    // The driver's own mode list for the rescue monitor: a raster it does not offer cannot
    // be on the wire, whatever the coordinates say.
    let mons = mon::list();
    if let Some(m) = mon::pick_rescue(&mons) {
        let modes = mon::all_modes(&m.device);
        println!("driver modes for rescue monitor {} ({} unique):", m.device, modes.len());
        for (w, h, hz, orient) in modes {
            println!("  {w}x{h} @ {hz} Hz, orientation {orient}");
        }
    }
    0
}

fn selftest() -> i32 {
    let mut out = String::new();
    let mut p = |s: String| {
        println!("{s}");
        out.push_str(&s);
        out.push('\n');
    };

    p(format!("nvfix-tray {VERSION} (Rust, windows-rs 0.58)"));
    p(format!("dpi: {}", unsafe { dpi_aware() }));    p(format!("root: {}", app::root().display()));
    p(format!("tray log: {}", util::log_path().display()));
    p(format!("reset log: {}", util::reset_log().display()));
    p(format!(
        "autostart: {} -> {}",
        reg::autostart_enabled(),
        reg::autostart_command().unwrap_or_else(|| "(not set)".to_string())
    ));
    p(format!("reset task NVFix-RestartGPU: {}", gpu::task_state()));
    p(format!(
        "sleep task NVFix-SleepRepost: {}",
        gpu::sleep_task_state()
    ));

    p("monitors:".to_string());
    let mons = mon::list();
    for m in &mons {
        p(format!(
            "  {} | {} | nvidia={} primary={} | {}x{} at {},{}",
            m.device,
            m.adapter,
            m.nvidia,
            m.primary,
            m.rect.right - m.rect.left,
            m.rect.bottom - m.rect.top,
            m.rect.left,
            m.rect.top
        ));
    }
    match mon::rescue(&mons) {
        (Some(m), _) => p(format!("rescue monitor: {} [{}]", m.device, m.adapter)),
        (None, why) => p(format!("rescue monitor: NONE ({why:?}) - single-GPU guard")),
    }
    // The guard is what a hang depends on: without a display on another adapter the panel
    // has nowhere to live, and the recovery path is the hotkey / task / RDP instead.
    {
        let (allowed, reason) = app::panel_guard();
        p(if allowed {
            format!("panel guard: placement allowed{}", if reason.is_empty() { String::new() } else { format!(" ({reason})") })
        } else {
            format!("panel guard: placement REFUSED - {reason}")
        });
    }

    // QueryDisplayConfig: the pixels the monitor is actually fed, not a desktop rectangle
    let paths = mon::paths();
    for pi in &paths {
        p(format!(
            "  path {} | {} | {} | desktop {}x{} at {},{} | signal {}x{} @ {:.2} Hz {:.1} MHz",
            pi.gdi_device,
            pi.monitor,
            pi.output,
            pi.source.2,
            pi.source.3,
            pi.source.0,
            pi.source.1,
            pi.signal.0,
            pi.signal.1,
            pi.refresh_hz,
            pi.pixel_clock_mhz
        ));
    }
    if let Some(m) = mon::pick_rescue(&mons) {
        match paths.iter().find(|p| p.gdi_device == m.device) {
            Some(pi) => p(format!(
                "rescue physical mode: {}x{} @ {:.2} Hz on {} ({}) - QueryDisplayConfig signal",
                pi.signal.0, pi.signal.1, pi.refresh_hz, pi.output, pi.monitor
            )),
            None => p(format!("rescue physical mode: NO ACTIVE PATH for {}", m.device)),
        }
    }

    let st = gpu::probe(6);
    p(format!("gpu probe: ok={} kind={:?} | {} | {}", st.ok, st.kind, st.line1, st.line2));

    unsafe {
        match tray::build_menu(reg::autostart_enabled(), false, app::panel_guard().0) {
            Ok(menu) => {
                let n = GetMenuItemCount(menu);
                p(format!("tray menu items: {n}"));
                let mut labels: Vec<String> = Vec::new();
                for i in 0..n {
                    let mut buf = [0u16; 128];
                    let len = GetMenuStringW(menu, i as u32, Some(&mut buf), MF_BYPOSITION);
                    if len > 0 {
                        labels.push(String::from_utf16_lossy(&buf[..len as usize]));
                    }
                }
                p(format!("tray menu: {}", labels.join(" | ")));
                let _ = DestroyMenu(menu);
            }
            Err(e) => p(format!("tray menu: FAILED {e}")),
        }
        let size = icon::tray_size();
        for v in [icon::Variant::Normal, icon::Variant::Wedged] {
            let hicon = tray::load_icon(v);
            p(format!("icon {v:?}: handle {:#x} ({}px), tooltip {:?}", hicon.0 as usize, size, tray::tip(v)));
            let stem = match v {
                icon::Variant::Normal => "tray-icon",
                icon::Variant::Wedged => "tray-icon-wedged",
            };
            for s in [16, 20, 24, 32] {
                let path = util::log_dir().join(format!("{stem}-{s}.png"));
                let ok = icon::save_png(s, v, &path);
                p(format!("icon preview {s}x{s}: {} ({})", ok, path.display()));
            }
        }
    }

    let _ = std::fs::write(util::log_dir().join("selftest.txt"), &out);
    0
}

fn testreset() -> i32 {
    println!("triggering NVFix-RestartGPU and verifying the card answers...");
    let out = gpu::reset_and_verify(45);
    println!(
        "result: ok={} seconds={} detail={}",
        out.ok, out.seconds, out.detail
    );
    println!("status: {} | {}", out.status.line1, out.status.line2);
    if out.ok {
        0
    } else {
        1
    }
}

fn dpitest() -> i32 {
    // Same monitor, each awareness context: shows exactly how the coordinates are
    // virtualised on the 150%-scaled rescue display.
    use windows::Win32::UI::HiDpi::{
        SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE,
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, DPI_AWARENESS_CONTEXT_SYSTEM_AWARE,
        DPI_AWARENESS_CONTEXT_UNAWARE,
    };
    let cases: [(&str, windows::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT); 4] = [
        ("unaware", DPI_AWARENESS_CONTEXT_UNAWARE),
        ("system", DPI_AWARENESS_CONTEXT_SYSTEM_AWARE),
        ("per-monitor", DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE),
        ("per-monitor-v2", DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2),
    ];
    for (name, ctx) in cases {
        unsafe {
            SetThreadDpiAwarenessContext(ctx);
        }
        for m in mon::list() {
            if m.nvidia {
                continue;
            }
            println!(
                "{name:16} {} -> {},{} {}x{}",
                m.device,
                m.rect.left,
                m.rect.top,
                m.rect.right - m.rect.left,
                m.rect.bottom - m.rect.top
            );
        }
    }
    0
}

/// Single-GPU guard test hook: run the placement decision on synthetic topologies, so the
/// refusal can be proven on a machine that happens to have an iGPU-driven display.
fn guardtest() -> i32 {
    use windows::Win32::Foundation::RECT;
    let mk = |dev: &str, nvidia: bool, primary: bool| mon::Mon {
        device: dev.to_string(),
        adapter: if nvidia {
            "NVIDIA GeForce RTX 5060 Ti".to_string()
        } else {
            "Intel(R) Graphics".to_string()
        },
        nvidia,
        primary,
        rect: RECT { left: 0, top: 0, right: 1920, bottom: 1080 },
    };
    let cases: [(&str, Vec<mon::Mon>, bool); 3] = [
        ("one display, on the NVIDIA adapter", vec![mk("\\\\.\\DISPLAY1", true, true)], false),
        (
            "two displays, both on NVIDIA",
            vec![mk("\\\\.\\DISPLAY1", true, true), mk("\\\\.\\DISPLAY2", true, false)],
            false,
        ),
        (
            "hybrid: NVIDIA + Intel",
            vec![mk("\\\\.\\DISPLAY1", true, true), mk("\\\\.\\DISPLAY5", false, false)],
            true,
        ),
    ];
    let mut bad = 0;
    for (name, mons, expect) in &cases {
        let (found, why) = mon::rescue(mons);
        let allowed = found.is_some();
        let ok = allowed == *expect;
        if !ok {
            bad += 1;
        }
        println!(
            "{:<36} panel_allowed={:<6} why={:<14?} expect={:<6} {}",
            name,
            allowed,
            why,
            expect,
            if ok { "PASS" } else { "FAIL" }
        );
    }
    println!("live topology: {:?}", mon::rescue(&mon::list()).1);
    if bad == 0 { 0 } else { 1 }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let flag = |f: &str| args.iter().any(|a| a == f);
    let value = |f: &str| -> Option<String> {
        args.iter().position(|a| a == f).and_then(|i| args.get(i + 1)).cloned()
    };

    unsafe {
        let _ = dpi_aware();
    }
    if let Some(r) = value("--root") {
        app::set_explicit_root(&r);
    }

    let code = if flag("--version") {
        unsafe { console() };
        println!("nvfix-tray {VERSION}");
        0
    } else if flag("--selftest") {
        unsafe { console() };
        selftest()
    } else if flag("--dpitest") {
        unsafe { console() };
        dpitest()
    } else if flag("--paths") {
        unsafe { console() };
        dump_paths()
    } else if flag("--preview") {
        unsafe { console() };
        let out = value("--preview")
            .unwrap_or_else(|| app::root().join("diag").join("out-panel-preview.bmp").display().to_string());
        preview(&out, flag("--amber"))
    } else if flag("--status") {
        unsafe { console() };
        let st = gpu::probe(6);
        println!("ok={} kind={:?} | {} | {}", st.ok, st.kind, st.line1, st.line2);
        if st.ok { 0 } else { 1 }
    } else if flag("--testreset") {
        unsafe { console() };
        testreset()
    } else if flag("--guardtest") {
        unsafe { console() };
        guardtest()
    } else if let Some(text) = value("--classify") {
        // Optimus/D3cold guard test hook: run nvidia-smi error text through the classifier
        // and report what the PnP tree says, so a non-hybrid box can be used to check that
        // "No devices were found" is NOT reported as a link loss when the adapter is there.
        unsafe { console() };
        let st = gpu::classify_text(&text);
        println!("pnp node: {}", gpu::node_note());
        println!("kind={:?} ok={} | {} | {}", st.kind, st.ok, st.line1, st.line2);
        0
    } else if flag("--install-autostart") {
        unsafe { console() };
        match reg::set_autostart(&reg::own_command()) {
            Ok(()) => {
                println!("autostart set: {}", reg::own_command());
                0
            }
            Err(e) => {
                println!("autostart failed: {e}");
                1
            }
        }
    } else if flag("--remove-autostart") {
        unsafe { console() };
        match reg::clear_autostart() {
            Ok(()) => {
                println!("autostart removed");
                0
            }
            Err(e) => {
                println!("autostart removal failed: {e}");
                1
            }
        }
    } else {
        let show_panel = !flag("--no-panel");
        let no_tray = flag("--no-tray");
        unsafe {
            let _ = dpi_aware();
            app::run(show_panel, no_tray)
        }
    };

    if code != 0 {
        std::process::exit(code);
    }
}
