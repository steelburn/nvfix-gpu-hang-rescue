//! Glass-UI paint for the rescue panel.
//!
//! Everything here is vector art drawn with GDI+ (antialiased paths, gradients, ClearType text)
//! on top of a backdrop the compositor supplies: the panel window is acrylic-blurred by DWM
//! (see app::apply_glass), so the card itself is painted with an alpha and the blur shows through.
//!
//! Coordinates are logical pixels (96 dpi); every call site multiplies by `s` (dpi/96) so the
//! panel is DPI-native rather than stretched.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;

/// True when there is no compositor backdrop behind the window (NVFIX_NO_GLASS, or a build
/// whose DWM refused the blur). The card then has to be opaque: an alpha card over an
/// unpainted DC would blend with whatever happens to be in it.
static OPAQUE: AtomicBool = AtomicBool::new(false);

pub fn set_opaque(v: bool) {
    OPAQUE.store(v, Ordering::Relaxed);
}

use windows::core::*;
use windows::Win32::Graphics::GdiPlus::*;
use windows::Win32::Graphics::Gdi::HDC;

/// GDI+ colour: 0xAARRGGBB.
pub const fn argb(a: u32, r: u32, g: u32, b: u32) -> u32 {
    ((a & 0xFF) << 24) | ((r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF)
}

// --- palette (dark glass, blue accent) --------------------------------------------------
pub const CARD_TOP: u32 = argb(0xE2, 0x1D, 0x25, 0x35);
pub const CARD_BOT: u32 = argb(0xE2, 0x0D, 0x12, 0x1B);
pub const CARD_EDGE: u32 = argb(0x33, 0xFF, 0xFF, 0xFF);
pub const SHEEN: u32 = argb(0x26, 0xFF, 0xFF, 0xFF);
pub const SHEEN_ZERO: u32 = argb(0x00, 0xFF, 0xFF, 0xFF);

pub const TEXT: u32 = argb(0xFF, 0xEE, 0xF3, 0xFD);
pub const MUTED: u32 = argb(0xFF, 0x93, 0xA0, 0xB8);
pub const DIM: u32 = argb(0xFF, 0x6E, 0x7B, 0x90);

pub const ACCENT_TOP: u32 = argb(0xFF, 0x4C, 0x9A, 0xFF);
pub const ACCENT_TOP_HOT: u32 = argb(0xFF, 0x6A, 0xB0, 0xFF);
pub const ACCENT_TOP_DOWN: u32 = argb(0xFF, 0x3C, 0x84, 0xEE);
pub const ACCENT_BOT: u32 = argb(0xFF, 0x2C, 0x64, 0xEE);
pub const ACCENT_BOT_HOT: u32 = argb(0xFF, 0x3B, 0x76, 0xFA);
pub const ACCENT_BOT_DOWN: u32 = argb(0xFF, 0x24, 0x52, 0xCC);
pub const OFF_TOP: u32 = argb(0xFF, 0x2A, 0x33, 0x42);
pub const OFF_BOT: u32 = argb(0xFF, 0x1C, 0x24, 0x31);

pub const GOOD: u32 = argb(0xFF, 0x3D, 0xDC, 0x97);
pub const BAD: u32 = argb(0xFF, 0xFF, 0x5C, 0x7A);
pub const BUSY: u32 = argb(0xFF, 0x4C, 0x9A, 0xFF);
/// Optimus/D3cold: the adapter is enumerated but powered down - neither healthy nor hung.
pub const AMBER: u32 = argb(0xFF, 0xF5, 0xC2, 0x4B);

pub const CHIP_FILL: u32 = argb(0x14, 0xFF, 0xFF, 0xFF);
pub const CHIP_EDGE: u32 = argb(0x1F, 0xFF, 0xFF, 0xFF);
pub const HOVER_CHIP: u32 = argb(0x1F, 0xFF, 0xFF, 0xFF);

/// GdiplusStartup, once per process.
pub fn init() {
    static ONCE: OnceLock<()> = OnceLock::new();
    ONCE.get_or_init(|| unsafe {
        let mut input = GdiplusStartupInput::default();
        input.GdiplusVersion = 1;
        let mut token: usize = 0;
        let mut output = GdiplusStartupOutput::default();
        let _ = GdiplusStartup(&mut token, &mut input, &mut output);
    });
}

fn family() -> *mut GpFontFamily {
    static FAM: OnceLock<usize> = OnceLock::new();
    *FAM.get_or_init(|| unsafe {
        for name in ["Segoe UI Variable Text", "Segoe UI", "Tahoma"] {
            let n = crate::util::wide(name);
            let mut f: *mut GpFontFamily = std::ptr::null_mut();
            if GdipCreateFontFamilyFromName(PCWSTR(n.as_ptr()), std::ptr::null_mut(), &mut f).0 == 0
                && !f.is_null()
            {
                return f as usize;
            }
        }
        0
    }) as *mut GpFontFamily
}

/// A GDI+ graphics context on a device context, antialiased and pixel-snapped.
pub struct Canvas {
    g: *mut GpGraphics,
}

impl Canvas {
    pub unsafe fn new(hdc: HDC) -> Canvas {
        init();
        let mut g: *mut GpGraphics = std::ptr::null_mut();
        GdipCreateFromHDC(hdc, &mut g);
        if !g.is_null() {
            GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
            GdipSetPixelOffsetMode(g, PixelOffsetMode(2)); // half pixel
            GdipSetTextRenderingHint(g, TextRenderingHintClearTypeGridFit);
        }
        Canvas { g }
    }

    pub fn ok(&self) -> bool {
        !self.g.is_null()
    }

    /// Wipe to transparent - the acrylic backdrop must show through whatever we do not draw.
    pub unsafe fn clear(&self, color: u32) {
        if self.ok() {
            GdipGraphicsClear(self.g, color);
        }
    }

    pub unsafe fn fill_round(&self, x: f32, y: f32, w: f32, h: f32, r: f32, color: u32) {
        if !self.ok() {
            return;
        }
        let p = self.round_path(x, y, w, h, r);
        self.fill_path(p, color);
        GdipDeletePath(p);
    }

    pub unsafe fn fill_round_grad(
        &self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        r: f32,
        top: u32,
        bottom: u32,
    ) {
        if !self.ok() {
            return;
        }
        let p = self.round_path(x, y, w, h, r);
        self.fill_path_grad(x, y, w, h, 90.0, top, bottom, p);
        GdipDeletePath(p);
    }

    pub unsafe fn stroke_round(&self, x: f32, y: f32, w: f32, h: f32, r: f32, width: f32, color: u32) {
        if !self.ok() {
            return;
        }
        let p = self.round_path(x, y, w, h, r);
        let mut pen: *mut GpPen = std::ptr::null_mut();
        if GdipCreatePen1(color, width, UnitPixel, &mut pen).0 == 0 {
            GdipDrawPath(self.g, pen, p);
            GdipDeletePen(pen);
        }
        GdipDeletePath(p);
    }

    pub unsafe fn circle(&self, cx: f32, cy: f32, r: f32, color: u32) {
        if !self.ok() {
            return;
        }
        let mut b: *mut GpSolidFill = std::ptr::null_mut();
        if GdipCreateSolidFill(color, &mut b).0 == 0 {
            GdipFillEllipse(
                self.g,
                b as *mut GpBrush,
                cx - r,
                cy - r,
                r * 2.0,
                r * 2.0,
            );
            GdipDeleteBrush(b as *mut GpBrush);
        }
    }

    /// Soft glow: a few concentric translucent circles - cheaper than a real blur and it reads
    /// as a glow at these sizes.
    pub unsafe fn glow(&self, cx: f32, cy: f32, r: f32, color: u32) {
        for i in 0..4 {
            let k = (i as f32 + 1.0) / 4.0;
            let a = ((color >> 24) & 0xFF) as f32 * (1.0 - k) * 0.5;
            let c = (color & 0x00FF_FFFF) | (((a as u32) & 0xFF) << 24);
            self.circle(cx, cy, r * k, c);
        }
    }

    pub unsafe fn line(&self, x1: f32, y1: f32, x2: f32, y2: f32, width: f32, color: u32) {
        if !self.ok() {
            return;
        }
        let mut pen: *mut GpPen = std::ptr::null_mut();
        if GdipCreatePen1(color, width, UnitPixel, &mut pen).0 == 0 {
            GdipDrawLine(self.g, pen, x1, y1, x2, y2);
            GdipDeletePen(pen);
        }
    }

    /// Antialiased text inside a layout box. `align`: 0 near (left), 1 centre, 2 far (right).
    pub unsafe fn text(
        &self,
        s: &str,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        px: f32,
        bold: bool,
        color: u32,
        align: i32,
    ) {
        if !self.ok() || s.is_empty() {
            return;
        }
        let fam = family();
        if fam.is_null() {
            return;
        }
        let mut font: *mut GpFont = std::ptr::null_mut();
        let style = if bold {
            FontStyleBold.0
        } else {
            FontStyle(0).0
        };
        if GdipCreateFont(fam, px, style, UnitPixel, &mut font).0 != 0 || font.is_null() {
            return;
        }
        let mut fmt: *mut GpStringFormat = std::ptr::null_mut();
        GdipStringFormatGetGenericTypographic(&mut fmt);
        if fmt.is_null() {
            GdipDeleteFont(font);
            return;
        }
        GdipSetStringFormatAlign(fmt, StringAlignment(align));
        GdipSetStringFormatLineAlign(fmt, StringAlignmentCenter);

        let buf: Vec<u16> = s.encode_utf16().collect();
        let mut brush: *mut GpSolidFill = std::ptr::null_mut();
        if GdipCreateSolidFill(color, &mut brush).0 == 0 {
            let rc = RectF {
                X: x,
                Y: y,
                Width: w,
                Height: h,
            };
            GdipDrawString(
                self.g,
                PCWSTR(buf.as_ptr()),
                buf.len() as i32,
                font,
                &rc,
                fmt,
                brush as *mut GpBrush,
            );
            GdipDeleteBrush(brush as *mut GpBrush);
        }
        GdipDeleteStringFormat(fmt);
        GdipDeleteFont(font);
    }

    // --- internals ---------------------------------------------------------------------

    unsafe fn round_path(&self, x: f32, y: f32, w: f32, h: f32, r: f32) -> *mut GpPath {
        let r = r.max(0.0).min(w / 2.0).min(h / 2.0);
        let mut p: *mut GpPath = std::ptr::null_mut();
        GdipCreatePath(FillModeWinding, &mut p);
        if r <= 0.0 {
            GdipAddPathRectangle(p, x, y, w, h);
            GdipClosePathFigure(p);
            return p;
        }
        let d = r * 2.0;
        GdipAddPathArc(p, x, y, d, d, 180.0, 90.0);
        GdipAddPathArc(p, x + w - d, y, d, d, 270.0, 90.0);
        GdipAddPathArc(p, x + w - d, y + h - d, d, d, 0.0, 90.0);
        GdipAddPathArc(p, x, y + h - d, d, d, 90.0, 90.0);
        GdipClosePathFigure(p);
        p
    }

    unsafe fn fill_path(&self, path: *mut GpPath, color: u32) {
        let mut b: *mut GpSolidFill = std::ptr::null_mut();
        if GdipCreateSolidFill(color, &mut b).0 == 0 {
            GdipFillPath(self.g, b as *mut GpBrush, path);
            GdipDeleteBrush(b as *mut GpBrush);
        }
    }

    unsafe fn fill_path_grad(
        &self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        angle: f32,
        from: u32,
        to: u32,
        path: *mut GpPath,
    ) {
        let rc = RectF {
            X: x,
            Y: y,
            Width: w,
            Height: h,
        };
        let mut b: *mut GpLineGradient = std::ptr::null_mut();
        if GdipCreateLineBrushFromRectWithAngle(
            &rc,
            from,
            to,
            angle,
            true,
            WrapModeTile,
            &mut b,
        ).0 == 0
        {
            GdipFillPath(self.g, b as *mut GpBrush, path);
            GdipDeleteBrush(b as *mut GpBrush);
        }
    }

    /// Fill the top `frac` of a rounded card with a fading sheen, clipped to the card itself.
    pub unsafe fn sheen(&self, x: f32, y: f32, w: f32, h: f32, r: f32, frac: f32, top: u32, bottom: u32) {
        if !self.ok() {
            return;
        }
        let clip = self.round_path(x, y, w, h, r);
        GdipSetClipPath(self.g, clip, CombineModeIntersect);
        let sh = h * frac;
        let p = self.round_path(x, y, w, sh, 0.0);
        self.fill_path_grad(x, y, w, sh, 90.0, top, bottom, p);
        GdipDeletePath(p);
        GdipResetClip(self.g);
        GdipDeletePath(clip);
    }
}

impl Drop for Canvas {
    fn drop(&mut self) {
        if !self.g.is_null() {
            unsafe { GdipDeleteGraphics(self.g) };
        }
    }
}

// ---------------------------------------------------------------------------------------
// The panel, the button and the close chip - the whole look lives in these three functions.
// Sizes are logical pixels at 96 dpi; `s` scales them.

/// Logical layout of the panel (see app::W / app::H).
pub const PAD: f32 = 20.0;
pub const CARD_RADIUS: f32 = 14.0;
pub const CHIP_Y: f32 = 56.0;
pub const CHIP_H: f32 = 46.0;
pub const BTN_Y: f32 = 114.0;
pub const BTN2_Y: f32 = 158.0;
pub const BTN_H: f32 = 38.0;

pub struct PanelState<'a> {
    pub ok: bool,
    /// Adapter enumerated but power-gated (D3cold): amber chip, not the red hang state.
    pub amber: bool,
    pub busy: bool,
    pub line1: &'a str,
    pub line2: &'a str,
}

pub unsafe fn render_panel(hdc: HDC, w: f32, h: f32, s: f32, st: &PanelState, clear: bool) {
    let c = Canvas::new(hdc);
    if !c.ok() {
        return;
    }
    // transparent first: whatever we do not paint is the acrylic backdrop showing through
    if clear {
        c.clear(argb(0x00, 0, 0, 0));
    }

    // the glass card
    let (card_top, card_bot) = if OPAQUE.load(Ordering::Relaxed) {
        (CARD_TOP | 0xFF00_0000, CARD_BOT | 0xFF00_0000)
    } else {
        (CARD_TOP, CARD_BOT)
    };
    c.fill_round_grad(0.5, 0.5, w - 1.0, h - 1.0, CARD_RADIUS * s, card_top, card_bot);
    c.sheen(0.5, 0.5, w - 1.0, h - 1.0, CARD_RADIUS * s, 0.42, SHEEN, SHEEN_ZERO);
    c.stroke_round(0.5, 0.5, w - 1.0, h - 1.0, CARD_RADIUS * s, 1.0, CARD_EDGE);

    // header: accent tick + title + subtitle
    c.fill_round_grad(PAD * s, 15.0 * s, 4.0 * s, 21.0 * s, 2.0 * s, ACCENT_TOP, ACCENT_BOT);
    c.text("NVFix", (PAD + 13.0) * s, 11.0 * s, 220.0 * s, 24.0 * s, 17.0 * s, true, TEXT, 0);
    c.text(
        "GPU watchdog · rescue panel",
        (PAD + 13.0) * s,
        33.0 * s,
        250.0 * s,
        14.0 * s,
        10.0 * s,
        false,
        MUTED,
        0,
    );

    // status chip
    let cx = PAD * s;
    let cy = CHIP_Y * s;
    let cw = w - PAD * 2.0 * s;
    let ch = CHIP_H * s;
    c.fill_round(cx, cy, cw, ch, 10.0 * s, CHIP_FILL);
    c.stroke_round(cx, cy, cw, ch, 10.0 * s, 1.0, CHIP_EDGE);

    let dot = if st.busy {
        BUSY
    } else if st.ok {
        GOOD
    } else if st.amber {
        AMBER
    } else {
        BAD
    };
    let dx = cx + 17.0 * s;
    let dy = cy + ch / 2.0;
    if !st.busy {
        c.glow(dx, dy, 17.0 * s, dot);
    }
    c.circle(dx, dy, 5.0 * s, dot);

    c.text(
        st.line1,
        cx + 34.0 * s,
        cy + 8.0 * s,
        cw - 46.0 * s,
        16.0 * s,
        12.0 * s,
        false,
        TEXT,
        0,
    );
    c.text(
        st.line2,
        cx + 34.0 * s,
        cy + 25.0 * s,
        cw - 46.0 * s,
        14.0 * s,
        10.0 * s,
        false,
        DIM,
        0,
    );

    // footer hint (the hotkey that still works when this window cannot be reached)
    c.text(
        "Ctrl+Alt+Shift+G",
        PAD * s,
        h - 21.0 * s,
        cw,
        13.0 * s,
        9.5 * s,
        false,
        DIM,
        2,
    );
}

/// The one big action: a gradient pill, brighter under the cursor, darker while held.
pub unsafe fn render_button(
    hdc: HDC,
    w: f32,
    h: f32,
    s: f32,
    label: &str,
    hover: bool,
    pressed: bool,
    enabled: bool,
    clear: bool,
) {
    let c = Canvas::new(hdc);
    if !c.ok() {
        return;
    }
    if clear {
        c.clear(argb(0x00, 0, 0, 0));
    }

    let (top, bot) = if !enabled {
        (OFF_TOP, OFF_BOT)
    } else if pressed {
        (ACCENT_TOP_DOWN, ACCENT_BOT_DOWN)
    } else if hover {
        (ACCENT_TOP_HOT, ACCENT_BOT_HOT)
    } else {
        (ACCENT_TOP, ACCENT_BOT)
    };
    let r = 11.0 * s;
    c.fill_round_grad(0.5, 0.5, w - 1.0, h - 1.0, r, top, bot);
    c.sheen(0.5, 0.5, w - 1.0, h - 1.0, r, 0.5, argb(0x30, 0xFF, 0xFF, 0xFF), SHEEN_ZERO);
    c.stroke_round(
        0.5,
        0.5,
        w - 1.0,
        h - 1.0,
        r,
        1.0,
        if enabled {
            argb(0x52, 0xFF, 0xFF, 0xFF)
        } else {
            CARD_EDGE
        },
    );

    let ink = if enabled {
        argb(0xFF, 0xFF, 0xFF, 0xFF)
    } else {
        DIM
    };
    c.text(
        label,
        0.0,
        (h - 21.0 * s) / 2.0,
        w,
        21.0 * s,
        13.0 * s,
        true,
        ink,
        1,
    );
}

/// The close chip: a rounded hover pad with a drawn cross (no font glyph to go missing).
pub unsafe fn render_close(hdc: HDC, w: f32, h: f32, s: f32, hover: bool, clear: bool) {
    let c = Canvas::new(hdc);
    if !c.ok() {
        return;
    }
    if clear {
        c.clear(argb(0x00, 0, 0, 0));
    }
    if hover {
        c.fill_round(0.0, 0.0, w, h, 7.0 * s, HOVER_CHIP);
    }
    let ink = if hover { TEXT } else { MUTED };
    let (a, b) = (7.0 * s, 0.9 * s);
    let m = w - 7.0 * s;
    let n = h - 7.0 * s;
    c.line(a, 7.0 * s, m, n, 1.5 * s, ink);
    c.line(m, 7.0 * s, a, n, 1.5 * s, ink);
    let _ = b;
}
