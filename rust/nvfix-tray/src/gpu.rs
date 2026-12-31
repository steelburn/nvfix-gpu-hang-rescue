//! GPU health probe and the elevated reset path.
//!
//! The reset itself is delegated to the SYSTEM scheduled task NVFix-RestartGPU so the
//! tray never needs UAC: the secure desktop it would raise cannot render while the RTX
//! is wedged.

use std::os::windows::process::CommandExt;
use std::process::Command;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use windows::core::PCWSTR;
use windows::Win32::Devices::DeviceAndDriverInstallation::*;
use windows::Win32::Foundation::HWND;

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const TASK_NAME: &str = "NVFix-RestartGPU";

/// What nvidia-smi's silence actually means.
///
/// The Optimus/D3cold guard lives here: `No devices were found` is what a hybrid box
/// reports for a dGPU the driver has powered down, and calling that "GPU lost" would
/// raise a false hang alarm on every idle laptop. Only the PnP tree can tell the two
/// apart, so the classification asks it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    /// nvidia-smi answered.
    Ok,
    /// nvidia-smi did not return in time: the driver is wedged.
    Timeout,
    /// Enumerated adapter that the driver has powered down (D3cold / Optimus). Not a hang.
    PowerGated,
    /// The GPU fell off the PCIe bus or de-enumerated: the 12/31 failure mode.
    LinkLost,
    /// Anything else nvidia-smi had to say.
    Error,
}

#[derive(Clone)]
pub struct Status {
    pub ok: bool,
    pub kind: Kind,
    pub line1: String,
    pub line2: String,
}

/// Run a command with a hard timeout. Returns None on timeout (that IS the hang signature).
fn run_timeout(program: &str, args: &[&str], secs: u64) -> Option<(i32, String)> {
    let (tx, rx) = mpsc::channel();
    let prog = program.to_string();
    let argv: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    std::thread::spawn(move || {
        let out = Command::new(&prog)
            .args(&argv)
            .creation_flags(CREATE_NO_WINDOW)
            .output();
        let v = match out {
            // stderr is kept: nvidia-smi reports "No devices were found" there, which is
            // the only text the Optimus/D3cold guard can key on.
            Ok(o) => (
                o.status.code().unwrap_or(-1),
                format!(
                    "{}{}",
                    String::from_utf8_lossy(&o.stdout),
                    String::from_utf8_lossy(&o.stderr)
                ),
            ),
            Err(e) => (-1, format!("<spawn failed: {e}>")),
        };
        let _ = tx.send(v);
    });
    // If the child wedges, this thread is left behind on purpose: the process is about
    // to be reported as hung and nothing may block the UI thread.
    rx.recv_timeout(Duration::from_secs(secs)).ok()
}

/// Query the card. A timeout means the driver is not answering = the actual failure mode.
pub fn probe(timeout_secs: u64) -> Status {
    let args = [
        "--query-gpu=name,driver_version,temperature.gpu,utilization.gpu,memory.used,memory.total",
        "--format=csv,noheader,nounits",
    ];
    match run_timeout("nvidia-smi", &args, timeout_secs) {
        None => Status {
            ok: false,
            kind: Kind::Timeout,
            line1: "NOT RESPONDING".to_string(),
            line2: format!("nvidia-smi timed out after {timeout_secs}s"),
        },
        Some((code, out)) => {
            let line = out.lines().next().unwrap_or("").trim().to_string();
            if code != 0 || line.is_empty() {
                return classify_failure(code, &out);
            }
            let f: Vec<&str> = line.split(',').map(|s| s.trim()).collect();
            if f.len() < 6 {
                return Status {
                    ok: false,
                    kind: Kind::Error,
                    line1: "unexpected nvidia-smi output".to_string(),
                    line2: line,
                };
            }
            let name = f[0].replace("NVIDIA GeForce ", "");
            Status {
                ok: true,
                kind: Kind::Ok,
                line1: format!("{name} | driver {}", f[1]),
                line2: format!("{} C | util {} % | {}/{} MiB", f[2], f[3], f[4], f[5]),
            }
        }
    }
}

/// How the NVIDIA adapter currently appears in the PnP tree.
enum Node {
    /// Not enumerated at all: it fell off the bus.
    Missing,
    /// Enumerated and started (an idle D3cold dGPU still is).
    Started,
    /// Enumerated but not started, with its problem code.
    Degraded(u32),
}

/// Ask SetupAPI whether an NVIDIA display adapter is enumerated *right now*.
///
/// `DIGCF_PRESENT` answers exactly the question the guard needs: a dGPU that the driver
/// has powered down is still in the tree, a GPU that fell off the PCIe bus is not.
/// `None` means the API itself failed - callers then stay with what nvidia-smi said.
fn nvidia_node() -> Option<Node> {
    unsafe {
        let set = SetupDiGetClassDevsW(
            Some(&GUID_DEVCLASS_DISPLAY),
            PCWSTR::null(),
            HWND::default(),
            DIGCF_PRESENT,
        )
        .ok()?;
        let mut found = Some(Node::Missing);
        let mut idx = 0u32;
        loop {
            let mut did = SP_DEVINFO_DATA {
                cbSize: std::mem::size_of::<SP_DEVINFO_DATA>() as u32,
                ..Default::default()
            };
            if SetupDiEnumDeviceInfo(set, idx, &mut did).is_err() {
                break;
            }
            idx += 1;
            let mut buf = [0u16; 260];
            if SetupDiGetDeviceInstanceIdW(set, &did, Some(&mut buf), None).is_err() {
                continue;
            }
            let id: String = buf
                .iter()
                .take_while(|c| **c != 0)
                .map(|c| *c as u8 as char)
                .collect();
            if !id.to_ascii_uppercase().contains("VEN_10DE") {
                continue;
            }
            let mut status = CM_DEVNODE_STATUS_FLAGS::default();
            let mut problem = CM_PROB::default();
            let cr = CM_Get_DevNode_Status(&mut status, &mut problem, did.DevInst, 0);
            // 0x8 = DN_STARTED (cfg.h). CR_SUCCESS is 0.
            let started = cr.0 == 0 && (status.0 & 0x0000_0008) != 0;
            found = Some(if started {
                Node::Started
            } else {
                Node::Degraded(problem.0)
            });
            break;
        }
        let _ = SetupDiDestroyDeviceInfoList(set);
        found
    }
}

/// Public for the `--classify` console mode: the guard's decision on arbitrary
/// nvidia-smi error text can then be tested on a desktop that is not a hybrid laptop.
pub fn classify_text(out: &str) -> Status {
    classify_failure(6, out)
}

/// Decide whether a failed probe is a hang, a power-gated adapter, or something else.
///
/// `GPU is lost` is unambiguous: the adapter is there and unreachable, which is exactly
/// what the RTX did on 12/31. `No devices were found` is not - an Optimus dGPU the
/// driver has put into D3cold says the same thing - so that one is settled against the
/// PnP tree before it is allowed to raise an alarm.
/// What the PnP tree says about the NVIDIA adapter, for diagnostics.
pub fn node_note() -> String {
    match nvidia_node() {
        Some(Node::Started) => "started".to_string(),
        Some(Node::Degraded(p)) => format!("degraded (problem {p})"),
        Some(Node::Missing) => "missing (de-enumerated)".to_string(),
        None => "unavailable (SetupAPI failed)".to_string(),
    }
}

fn classify_failure(code: i32, out: &str) -> Status {
    let low = out.to_ascii_lowercase();
    if low.contains("gpu is lost") || low.contains("unknown error") {
        return Status {
            ok: false,
            kind: Kind::LinkLost,
            line1: "GPU lost (PCIe link down)".to_string(),
            line2: format!("nvidia-smi exit {code}: adapter unreachable, sleep/resume re-posts it"),
        };
    }
    if low.contains("no devices were found") || low.contains("unable to determine the device handle") {
        let guarded = match nvidia_node() {
            // D3cold / Optimus: the adapter is enumerated, the driver has it powered down.
            Some(Node::Started) => Some(Status {
                ok: false,
                kind: Kind::PowerGated,
                line1: "dGPU powered down (D3cold)".to_string(),
                line2: "adapter enumerated, driver idle-powers it: Optimus, not a hang".to_string(),
            }),
            Some(Node::Degraded(p)) => Some(Status {
                ok: false,
                kind: Kind::PowerGated,
                line1: format!("dGPU present but not started (problem {p})"),
                line2: "device manager problem, not a link loss".to_string(),
            }),
            // Gone from the tree: this is the real thing.
            Some(Node::Missing) => Some(Status {
                ok: false,
                kind: Kind::LinkLost,
                line1: "GPU de-enumerated".to_string(),
                line2: "no NVIDIA adapter in the PnP tree: PCIe link down".to_string(),
            }),
            // SetupAPI itself failed: do not invent a diagnosis.
            None => None,
        };
        if let Some(st) = guarded {
            return st;
        }
    }
    Status {
        ok: false,
        kind: Kind::Error,
        line1: "nvidia-smi failed".to_string(),
        line2: format!("exit code {code}"),
    }
}

/// State of the SYSTEM task: "Ready" / "Running" / "Missing".
pub fn task_state() -> String {
    match run_timeout("schtasks", &["/query", "/tn", TASK_NAME, "/fo", "list"], 8) {
        None => "Missing (query timed out)".to_string(),
        Some((code, out)) => {
            if code != 0 {
                return "Missing".to_string();
            }
            for l in out.lines() {
                let t = l.trim();
                if let Some(rest) = t.strip_prefix("Status:") {
                    return rest.trim().to_string();
                }
            }
            "Present".to_string()
        }
    }
}

/// Fire the SYSTEM task. No elevation prompt, no console window.
pub fn trigger_reset() -> Result<String, String> {
    match run_timeout("schtasks", &["/run", "/tn", TASK_NAME], 10) {
        None => Err("schtasks /run timed out".to_string()),
        Some((0, out)) => Ok(out.trim().to_string()),
        Some((code, out)) => Err(format!("schtasks exited {code}: {}", out.trim())),
    }
}

/// Trigger the reset, then poll until the card answers again (or give up).
pub struct ResetOutcome {
    pub ok: bool,
    pub seconds: u64,
    pub detail: String,
    pub status: Status,
}

pub fn reset_and_verify(max_wait_secs: u64) -> ResetOutcome {
    let t0 = Instant::now();
    let log = crate::util::reset_log();
    let before = std::fs::metadata(&log).ok().and_then(|m| m.modified().ok());
    let mut detail = String::new();
    if let Err(e) = trigger_reset() {
        detail = e;
    }

    // `schtasks /run` returns as soon as the task is started, so probing straight away
    // reports success in 0 s against a card that has not been reset yet. The task appends
    // to its own log when the device restart is done - wait for that first.
    let mut task_finished = false;
    let mut last = probe(4);
    while t0.elapsed().as_secs() < max_wait_secs {
        let now = std::fs::metadata(&log).ok().and_then(|m| m.modified().ok());
        if !task_finished && now.is_some() && now != before {
            task_finished = true;
        }
        if task_finished {
            std::thread::sleep(Duration::from_secs(1));
            last = probe(4);
            if last.ok {
                break;
            }
        } else {
            std::thread::sleep(Duration::from_millis(500));
        }
    }
    ResetOutcome {
        ok: task_finished && last.ok,
        seconds: t0.elapsed().as_secs(),
        detail,
        status: last,
    }
}
