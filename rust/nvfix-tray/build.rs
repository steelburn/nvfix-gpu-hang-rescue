//! Embeds nvfix-tray.exe.manifest and a VERSIONINFO resource into the binary.
//!
//! rustc does not give an MSVC binary a manifest (checked: the pre-manifest exe contained no
//! `dpiAware` / `Common-Controls` string at all), so DPI awareness had to be forced per thread
//! at runtime. Embedding the manifest makes the process PerMonitorV2 from the start.
//!
//! /MANIFESTUAC:NO keeps the linker from adding a requestedExecutionLevel: the tray runs as the
//! logged-on user and the elevated work is the SYSTEM task NVFix-RestartGPU.
//!
//! The VERSIONINFO resource is what Explorer's Details tab, sigcheck and any crash report read.
//! Until v1.2.1 the exe carried none at all, so only `--version` knew which build it was. It is
//! generated here from CARGO_PKG_VERSION, i.e. from Cargo.toml [package] version, so it cannot
//! drift from the tag. No crate is pulled in (`cargo build --offline` must keep working): the
//! .rc is compiled by the Windows SDK's rc.exe, which is located by search below.
//!
//! The manifest's assemblyIdentity version is patched to the same number while copying it into
//! OUT_DIR, so the checked-in 0.1.0.0 stamp never reaches the binary.

use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    let pkg_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let version = var("CARGO_PKG_VERSION");
    println!("cargo:rerun-if-changed=Cargo.toml");
    println!("cargo:rerun-if-env-changed=CARGO_PKG_VERSION");

    let manifest = pkg_dir.join("nvfix-tray.exe.manifest");
    println!("cargo:rerun-if-changed={}", manifest.display());

    // cargo hands the argument to link.exe verbatim (no shell), so quoting the path would make
    // the quotes part of the file name: LNK1104 cannot open file '"...manifest"'.
    // /Brepro: without it link.exe stamps the PE header and the resource directory with the
    // build time, so two clean builds of identical sources differed in 20 bytes and "the asset
    // hash equals my rebuild" could not be checked. The source path is stripped from the debug
    // directory too, so the output depends only on the inputs.
    println!("cargo:rustc-link-arg-bins=/Brepro");
    println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
    println!("cargo:rustc-link-arg-bins=/MANIFESTINPUT:{}", manifest_to_embed(&manifest, &version).display());
    println!("cargo:rustc-link-arg-bins=/MANIFESTUAC:NO");

    embed_version_info(&version);
}

fn var(key: &str) -> String {
    std::env::var(key).unwrap_or_default()
}

/// A copy of `src` whose assemblyIdentity version is the package version, so the SxS identity
/// in the shipped exe matches its FILEVERSION.
fn manifest_to_embed(src: &Path, version: &str) -> PathBuf {
    let out = PathBuf::from(var("OUT_DIR")).join("nvfix-tray.manifest");
    let text = std::fs::read_to_string(src).expect("read nvfix-tray.exe.manifest");
    // Match our own identity, not the Common-Controls dependency (version 6.0.0.0).
    let patched = match text.find("name=\"NVFix.Tray\"") {
        Some(at) => {
            let tail = &text[at..];
            match tail.find("version=\"") {
                Some(v) => {
                    let start = at + v + "version=\"".len();
                    let end = start + text[start..].find('"').unwrap_or(0);
                    if end > start {
                        format!("{}{}{}", &text[..start], numeric_version(version, "."), &text[end..])
                    } else {
                        text.clone()
                    }
                }
                None => text.clone(),
            }
        }
        None => text.clone(),
    };
    std::fs::write(&out, patched).expect("write patched manifest");
    out
}

fn embed_version_info(version: &str) {
    let name = var("CARGO_PKG_NAME");
    let desc = var("CARGO_PKG_DESCRIPTION");
    let comma = numeric_version(version, ",");
    let rc = format!(
        r#"1 VERSIONINFO
FILEVERSION {comma}
PRODUCTVERSION {comma}
FILEFLAGSMASK 0x3fL
FILEFLAGS 0x0L
FILEOS 0x40004L
FILETYPE 0x1L
FILESUBTYPE 0x0L
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904b0"
    BEGIN
      VALUE "CompanyName", "NVFix contributors"
      VALUE "FileDescription", "{desc}"
      VALUE "FileVersion", "{version}"
      VALUE "InternalName", "{name}"
      VALUE "LegalCopyright", "Copyright (c) 2026 NVFix contributors (MIT)"
      VALUE "OriginalFilename", "{name}.exe"
      VALUE "ProductName", "NVFix"
      VALUE "ProductVersion", "{version}"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200
  END
END
"#
    );

    let out = PathBuf::from(var("OUT_DIR"));
    let rc_path = out.join("version.rc");
    let res_path = out.join("version.res");
    std::fs::write(&rc_path, rc).expect("write version.rc");

    let rc_exe = find_rc().expect(
        "rc.exe not found (Windows SDK 10) - needed for the VERSIONINFO resource; \
         set RC=<full path to rc.exe> to override",
    );
    let result = Command::new(&rc_exe)
        .arg("/nologo")
        .arg("/fo")
        .arg(&res_path)
        .arg(&rc_path)
        .output()
        .unwrap_or_else(|e| panic!("could not run {}: {e}", rc_exe.display()));
    if !result.status.success() {
        panic!(
            "{} failed ({}):\n{}{}",
            rc_exe.display(),
            result.status,
            String::from_utf8_lossy(&result.stdout),
            String::from_utf8_lossy(&result.stderr)
        );
    }
    println!("cargo:rustc-link-arg-bins={}", res_path.display());
}

/// 1.2.1 -> "1,2,1,0" (or "1.2.1.0" with sep='.'): FILEVERSION always needs four numbers.
fn numeric_version(version: &str, sep: &str) -> String {
    let mut parts: Vec<String> = version
        .split(|c: char| !c.is_ascii_digit())
        .filter(|s| !s.is_empty())
        .take(4)
        .map(|s| s.trim_start_matches('0').to_string())
        .map(|s| if s.is_empty() { "0".to_string() } else { s })
        .collect();
    while parts.len() < 4 {
        parts.push("0".to_string());
    }
    parts.join(sep)
}

/// Locate the SDK's rc.exe: $RC first, then the newest Windows Kits 10 SDK for the target arch.
fn find_rc() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("RC") {
        let p = PathBuf::from(p);
        if p.is_file() {
            return Some(p);
        }
    }
    let arch = match var("CARGO_CFG_TARGET_ARCH").as_str() {
        "aarch64" => "arm64",
        "x86" => "x86",
        _ => "x64",
    };
    for pf in ["ProgramFiles(x86)", "ProgramFiles"] {
        let root = PathBuf::from(var(pf)).join("Windows Kits").join("10").join("bin");
        let mut found: Vec<(String, PathBuf)> = Vec::new();
        if let Ok(rd) = std::fs::read_dir(&root) {
            for e in rd.flatten() {
                let cand = e.path().join(arch).join("rc.exe");
                if cand.is_file() {
                    found.push((e.file_name().to_string_lossy().into_owned(), cand));
                }
            }
        }
        found.sort(); // 10.0.26100.0 sorts after 10.0.22000.0
        if let Some((_, p)) = found.pop() {
            return Some(p);
        }
    }
    None
}
