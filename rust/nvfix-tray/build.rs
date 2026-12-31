//! Embeds nvfix-tray.exe.manifest into the binary.
//!
//! rustc does not give an MSVC binary a manifest (checked: the pre-manifest exe contained no
//! `dpiAware` / `Common-Controls` string at all), so DPI awareness had to be forced per thread
//! at runtime. Embedding the manifest makes the process PerMonitorV2 from the start.
//!
//! /MANIFESTUAC:NO keeps the linker from adding a requestedExecutionLevel: the tray runs as the
//! logged-on user and the elevated work is the SYSTEM task NVFix-RestartGPU.

use std::path::PathBuf;

fn main() {
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("nvfix-tray.exe.manifest");
    println!("cargo:rerun-if-changed={}", manifest.display());

    // cargo hands the argument to link.exe verbatim (no shell), so quoting the path would
    // make the quotes part of the file name: LNK1104 cannot open file '"...manifest"'.
    println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
    println!("cargo:rustc-link-arg-bins=/MANIFESTINPUT:{}", manifest.display());
    println!("cargo:rustc-link-arg-bins=/MANIFESTUAC:NO");
}
