//! Small helpers: wide strings, paths, logging.

use std::io::Write;
use std::path::{Path, PathBuf};

/// NUL-terminated UTF-16 for Win32 calls.
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub fn from_wide(buf: &[u16]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..end])
}

/// `%LOCALAPPDATA%\nvfix` — per-user, no elevation needed.
pub fn log_dir() -> PathBuf {
    let base = std::env::var("LOCALAPPDATA").unwrap_or_else(|_| ".".to_string());
    let d = Path::new(&base).join("nvfix");
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn log_path() -> PathBuf {
    log_dir().join("tray.log")
}

/// Every reset produced by the SYSTEM task lands here.
pub fn reset_log() -> PathBuf {
    PathBuf::from(r"C:\ProgramData\nvfix\restart-gpu.log")
}

/// Workspace root: `--root`, then %NVFIX_ROOT%, then walk up from the exe
/// looking for the investigation report.
pub fn root_dir(explicit: Option<&str>) -> PathBuf {
    if let Some(r) = explicit {
        return PathBuf::from(r);
    }
    if let Ok(r) = std::env::var("NVFIX_ROOT") {
        if !r.is_empty() {
            return PathBuf::from(r);
        }
    }
    let exe = std::env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    let mut dir = exe.parent().map(|p| p.to_path_buf());
    while let Some(d) = dir {
        if d.join("GPU-HANG-INVESTIGATION.md").exists() {
            return d;
        }
        dir = d.parent().map(|p| p.to_path_buf());
    }
    exe.parent().map(|p| p.to_path_buf()).unwrap_or_else(|| PathBuf::from("."))
}

/// Append a timestamped line to the tray log. Never panics, never blocks the UI.
pub fn log(msg: &str) {
    let stamp = {
        // Local time without pulling in a date crate: ask cmd-free std for unix time
        // and print it raw is useless to a human, so use the Win32-free approach of
        // reading the registry? Simpler: PowerShell-free formatting via SystemTime is
        // UTC. Keep UTC with a 'Z' marker - clear and honest.
        let secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        secs
    };
    let line = format!("[unix {stamp}] {msg}\n");
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(log_path())
    {
        let _ = f.write_all(line.as_bytes());
    }
}

/// Tail of a text file, last `n` lines.
pub fn tail(path: &Path, n: usize) -> String {
    match std::fs::read_to_string(path) {
        Ok(t) => {
            let lines: Vec<&str> = t.lines().collect();
            let start = lines.len().saturating_sub(n);
            lines[start..].join("\n")
        }
        Err(e) => format!("(cannot read {}: {e})", path.display()),
    }
}
