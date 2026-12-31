//! The NVFix tray icon.
//!
//! Drawn as vector art with GDI+ instead of shipping a bitmap file: the notification area asks
//! for a 16 px icon at 100 % scaling and 20 / 24 / 32 px at 125 / 150 / 200 %, and a fixed .ico
//! gets resampled at three of those four sizes. Rendering the drawing at the size the DPI
//! actually wants keeps the bolt crisp.
//!
//! This replaces the icon that used to be borrowed: NVIDIA's shield, extracted from `nvcpl.dll`.
//! That one disappeared whenever the Control Panel Client was not installed, and it was not ours
//! to ship.
//!
//! Artwork: a bolt (power, reset) in the panel's blue accent, on the panel's dark glass card
//! (see ui::CARD_TOP / ui::CARD_BOT), so tray and panel read as one product.

use std::ptr::null_mut;

use windows::core::*;
use windows::Win32::Graphics::GdiPlus::*;
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, HICON, SM_CXSMICON};

use crate::ui;

/// `PixelFormat32bppPARGB` from gdipluspixelformats.h - the `windows` crate re-exports the
/// GDI+ types but not the pixel-format ids.
const PIXEL_FORMAT_32BPP_PARGB: i32 = 0x000E_200B;

/// The PNG encoder CLSID, for `save_png`.
const PNG_ENCODER: GUID = GUID::from_u128(0x557CF406_1A04_11D3_9A73_0000_F81E_F32E);

/// The artwork is authored on a 16-unit grid and scaled, so every size is the same drawing.
const GRID: f32 = 16.0;

/// Bolt outline, clockwise, in design units. The two arms are ribbons of equal horizontal
/// width (3.4) running down-left, joined by a 4.2-wide step on each side - a logo bolt rather
/// than the literal lightning shape, whose arms taper to nothing and are invisible at 16 px.
const BOLT: [(f32, f32); 8] = [
    (6.60, 0.00),  // top facet, left
    (10.00, 0.00), // top facet, right
    (6.53, 5.60),  // right edge, notch
    (10.73, 5.60), // right wing tip
    (6.76, 12.00), // bottom facet, right
    (3.36, 12.00), // bottom facet, left
    (6.58, 6.80),  // left edge, notch
    (2.38, 6.80),  // left wing tip
];
/// Height the bolt is fitted to, in 16-grid units (~71 % of the tile).
const BOLT_H: f32 = 11.4;

/// Tile gradient: the panel card, lifted slightly so the tile still separates from a dark
/// taskbar (the card's own #0D121B bottom would sit too close to #202020).
const TILE_TOP: u32 = ui::argb(0xFF, 0x27, 0x33, 0x4A);
const TILE_BOT: u32 = ui::argb(0xFF, 0x0E, 0x14, 0x20);
/// Glass hairline around the tile - the panel's CARD_EDGE treatment, a little stronger so it
/// survives at 16 px.
const TILE_EDGE: u32 = ui::argb(0x40, 0xFF, 0xFF, 0xFF);
/// Bolt gradient: the panel's blue accent, lightened at the top so the glyph has depth.
const BOLT_TOP: u32 = ui::argb(0xFF, 0xA8, 0xD8, 0xFF);
const BOLT_BOT: u32 = ui::argb(0xFF, 0x3B, 0x82, 0xF6);

/// The wedged bolt: the same gradient in the panel's warning colour (its dark end is
/// `ui::AMBER` = #F5C24B, so the tray icon, the panel text and the log chips agree on one
/// amber). Same artwork, same tile — at 16 px the colour is the only thing that reads, so it
/// has to be unmistakable.
const BOLT_TOP_WEDGED: u32 = ui::argb(0xFF, 0xFF, 0xE7, 0xB0);
const BOLT_BOT_WEDGED: u32 = ui::AMBER;

/// Which state the tile shows. The notification area has no room for a badge, so the bolt's
/// colour carries it: blue = driver answering, amber = GPU wedged.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Variant {
    /// The probe came back: the driver is answering.
    Normal,
    /// The GPU hung: the probe timed out, or the card left the bus.
    Wedged,
}

impl Variant {
    /// (top, bottom) of the bolt gradient for this variant.
    fn bolt_colors(self) -> (u32, u32) {
        match self {
            Variant::Normal => (BOLT_TOP, BOLT_BOT),
            Variant::Wedged => (BOLT_TOP_WEDGED, BOLT_BOT_WEDGED),
        }
    }
}

/// The icon size the notification area expects at the current DPI (16 at 100 %, 20 at 125 %,
/// 24 at 150 %, 32 at 200 %).
pub fn tray_size() -> i32 {
    unsafe {
        match GetSystemMetrics(SM_CXSMICON) {
            n if n >= 8 => n,
            _ => 16,
        }
    }
}

/// The tray icon, rendered at `size` x `size` px. Null HICON on failure, so the caller can fall
/// back to a stock icon instead of adding an empty slot to the notification area.
pub fn hicon(size: i32, v: Variant) -> HICON {
    unsafe {
        let bmp = render(size, v);
        if bmp.is_null() {
            return HICON::default();
        }
        let mut h = HICON::default();
        let st = GdipCreateHICONFromBitmap(bmp, &mut h);
        GdipDisposeImage(bmp as *mut GpImage);
        if st.0 == 0 && !h.0.is_null() {
            h
        } else {
            HICON::default()
        }
    }
}

/// Render the icon to `path` as a PNG, for eyeballing the artwork (`--selftest` does this).
pub fn save_png(size: i32, v: Variant, path: &std::path::Path) -> bool {
    unsafe {
        let bmp = render(size, v);
        if bmp.is_null() {
            return false;
        }
        let w = crate::util::wide(&path.to_string_lossy());
        let st = GdipSaveImageToFile(
            bmp as *mut GpImage,
            PCWSTR(w.as_ptr()),
            &PNG_ENCODER,
            std::ptr::null(),
        );
        GdipDisposeImage(bmp as *mut GpImage);
        if st.0 != 0 {
            eprintln!("icon: GdipSaveImageToFile failed: status {}", st.0);
        }
        st.0 == 0
    }
}

/// Draw the icon into a fresh 32bpp premultiplied bitmap; null on failure.
unsafe fn render(size: i32, v: Variant) -> *mut GpBitmap {
    if size < 8 {
        return null_mut();
    }
    // GDI+ has to be up before any Gdip* call; ui::init is once-per-process and idempotent.
    ui::init();
    let mut bmp: *mut GpBitmap = null_mut();
    // `scan0` is an explicit null pointer: the bitmap is allocated zero-filled, with no
    // caller-supplied pixels. (windows 0.58's wrapper declares the parameter as
    // `Option<*const u8>` and forwards `scan0.unwrap_or(std::ptr::null())` to the raw entry
    // point, so a null pointer and `None` are the same call - spelling out the pointer keeps
    // the intent visible without depending on how the binding is shaped.)
    let scan0: Option<*const u8> = Some(std::ptr::null());
    if GdipCreateBitmapFromScan0(size, size, 0, PIXEL_FORMAT_32BPP_PARGB, scan0, &mut bmp).0 != 0
        || bmp.is_null()
    {
        return null_mut();
    }
    let mut g: *mut GpGraphics = null_mut();
    if GdipGetImageGraphicsContext(bmp as *mut GpImage, &mut g).0 != 0 || g.is_null() {
        GdipDisposeImage(bmp as *mut GpImage);
        return null_mut();
    }
    let _ = GdipSetSmoothingMode(g, SmoothingModeAntiAlias);
    let _ = GdipSetPixelOffsetMode(g, PixelOffsetModeHalf);

    let k = size as f32 / GRID;
    tile(g, size as f32, k);
    bolt(g, k, v);

    GdipDeleteGraphics(g);
    bmp
}

/// The rounded dark tile: diagonal card gradient plus a hairline edge.
unsafe fn tile(g: *mut GpGraphics, size: f32, k: f32) {
    // Inset by half a unit so the antialiased edge is not clipped by the bitmap bounds.
    let (x, y) = (k * 0.5, k * 0.5);
    let (w, h) = (size - k, size - k);
    let mut p: *mut GpPath = null_mut();
    if GdipCreatePath(FillModeWinding, &mut p).0 != 0 || p.is_null() {
        return;
    }
    round_rect(p, x, y, w, h, k * 3.6);

    let rect = RectF { X: x, Y: y, Width: w, Height: h };
    let mut brush: *mut GpLineGradient = null_mut();
    if GdipCreateLineBrushFromRect(
        &rect,
        TILE_TOP,
        TILE_BOT,
        LinearGradientModeForwardDiagonal,
        WrapModeTile,
        &mut brush,
    )
    .0 == 0
        && !brush.is_null()
    {
        let _ = GdipFillPath(g, brush as *mut GpBrush, p);
        GdipDeleteBrush(brush as *mut GpBrush);
    }

    let mut pen: *mut GpPen = null_mut();
    if GdipCreatePen1(TILE_EDGE, k * 0.75, UnitPixel, &mut pen).0 == 0 && !pen.is_null() {
        let _ = GdipDrawPath(g, pen, p);
        GdipDeletePen(pen);
    }
    GdipDeletePath(p);
}

/// The bolt glyph, fitted to the grid and centred on it.
unsafe fn bolt(g: *mut GpGraphics, k: f32, v: Variant) {
    let (mut x0, mut y0) = (f32::MAX, f32::MAX);
    let (mut x1, mut y1) = (f32::MIN, f32::MIN);
    for (x, y) in BOLT {
        x0 = x0.min(x);
        y0 = y0.min(y);
        x1 = x1.max(x);
        y1 = y1.max(y);
    }
    let s = BOLT_H / (y1 - y0);
    // Map the bolt's bounding box onto the centre of the grid.
    let map = |x: f32, y: f32| PointF {
        X: ((GRID / 2.0) + (x - (x0 + x1) / 2.0) * s) * k,
        Y: ((GRID / 2.0) + (y - (y0 + y1) / 2.0) * s) * k,
    };
    let mut pts = [PointF::default(); 8];
    for (i, (x, y)) in BOLT.iter().enumerate() {
        pts[i] = map(*x, *y);
    }

    let tl = map(x0, y0);
    let rect = RectF {
        X: tl.X,
        Y: tl.Y,
        Width: (x1 - x0) * s * k,
        Height: (y1 - y0) * s * k,
    };
    let mut brush: *mut GpLineGradient = null_mut();
    let (bolt_top, bolt_bot) = v.bolt_colors();
    if GdipCreateLineBrushFromRect(
        &rect,
        bolt_top,
        bolt_bot,
        LinearGradientModeForwardDiagonal,
        WrapModeTile,
        &mut brush,
    )
    .0 != 0
        || brush.is_null()
    {
        return;
    }
    let _ = GdipFillPolygon(g, brush as *mut GpBrush, pts.as_ptr(), pts.len() as i32, FillModeWinding);
    GdipDeleteBrush(brush as *mut GpBrush);
}

/// Rounded rectangle: four quarter arcs, connected by the lines GDI+ inserts between
/// consecutive arcs of the same figure.
unsafe fn round_rect(p: *mut GpPath, x: f32, y: f32, w: f32, h: f32, r: f32) {
    let r = r.min(w / 2.0).min(h / 2.0);
    let d = r * 2.0;
    let _ = GdipAddPathArc(p, x, y, d, d, 180.0, 90.0);
    let _ = GdipAddPathArc(p, x + w - d, y, d, d, 270.0, 90.0);
    let _ = GdipAddPathArc(p, x + w - d, y + h - d, d, d, 0.0, 90.0);
    let _ = GdipAddPathArc(p, x, y + h - d, d, d, 90.0, 90.0);
    let _ = GdipClosePathFigure(p);
}
