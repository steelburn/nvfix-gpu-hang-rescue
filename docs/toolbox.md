# Toolbox

Every script is PowerShell 5.1+, parse-clean, and safe to read before running. `fix\` changes state and is
reversible; `diag\` is read-only unless noted.

## fix\ — changes state, all reversible

| Script | What it does | Undo |
|---|---|---|
| `apply-safe-fixes.ps1` | Phase 0: PCIe **ASPM → Off** (AC + DC), **Fast Startup → off** (`HiberbootEnabled=0`). Takes effect immediately (`powercfg /setactive`) | `-Revert` |
| `restart-gpu.ps1` | Reset ladder: classify → `pnputil /restart-device` → disable/enable → restart display service → verify. **Exits 3 without touching the device on a link-lost card** and points at sleep-repost | – |
| `install-rescue-shortcut.ps1` | Registers the `NVFix-RestartGPU` SYSTEM task + desktop shortcut on `Ctrl+Alt+Shift+G` | `-Uninstall` |
| `install-nvfix-exe.ps1` | Deploys `nvfix-tray.exe` to `bin\`, sets `HKCU\...\Run\NVFix-Tray`, starts it, promotes the tray icon out of the Win11 overflow | `-Uninstall` |

`restart-gpu.ps1` options: `-Match` (default `VEN_10DE`; use `VEN_1002` AMD / `VEN_8086` Intel),
`-LogPath`, `-Verify`.

## diag\ — capture and analysis

Run `on-hang-capture.ps1` **during** a hang, `posthang-sweep.ps1` after it.

| Script | Answers |
|---|---|
| `on-hang-capture.ps1` | run **while hung**: `nvidia-smi` (with a timeout — the timeout is the finding), device problem code, dwm/explorer responsiveness, `powercfg /requests`, dxgkrnl/nvlddmkm events, and copies the one-shot `LiveKernelReports` dump before WER deletes it |
| `sleep-repost.ps1` | `-ForceOffBus`: strip the PnP node first, then S3 sleep → resume, waiting for a **new** `Kernel-Power 107` resume event (≤300 s) then polling `nvidia-smi` 24×5 s. **The fix for a link-lost card** — a bare sleep is a measured no-op while the node still reads `Status=OK` |
| `recover-after-loss.ps1` | recovery after link loss (`CM_PROB_PHANTOM`, root-port restart) |
| `posthang-sweep.ps1` | unfiltered System + Application window around the hang — how the Kernel-Boot / Power-Troubleshooter evidence was found |
| `display-map.ps1` | which **adapter drives which monitor**, EDID-verified, DPI-aware — pick your rescue display with this |
| `conflict-drivers.ps1` | non-Microsoft kernel drivers loaded (candidate injections into the GPU stack) |
| `applog-forensics.ps1` | the WER-inflation check: distinct dumps vs report count |
| `livekernelfind.ps1`, `lke-detail.ps1` | locate live kernel dumps; decode the `LiveKernelEvent` details |
| `nvlddmkm-events.ps1` | NVIDIA driver events (Graphics Exception / `0x141` history) |
| `dump-submissions.ps1` | WER submission records |
| `timeline-before-crash.ps1`, `whatchanged.ps1` | what changed just before a hang (installs, drivers, services) |
| `sleep-correlation.ps1` | correlate hangs with sleep/display-off |
| `vnc-inventory.ps1` | inspect remote-control / hook drivers (used to clear the VNC red herring) |
| `rust-build.ps1` | `cargo build --release` → deploy to `bin\` → `--selftest` |

## diag\ — verification probes (were the fixes actually applied?)

| Script | Checks |
|---|---|
| `rust-panel-probe.ps1` | panel window geometry, topmost, which monitor `MonitorFromWindow` names |
| `release-check.ps1` | the release version chain: `Cargo.toml` version == HEAD/latest tag == `bin\nvfix-tray.exe --version` == the exe's VERSIONINFO `FileVersion`/`ProductVersion` == `target\release` hash, and with `-Release` the published GitHub asset digest. A version ahead of the newest tag reports `pending`, not a mismatch |
| `rust-window-list.ps1` | enumerate windows / panel visibility (used to confirm the panel is on the iGPU display) |
| `rust-click-reset.ps1` | real `BM_CLICK` on the shipped exe → verify the reset actually happened + VRAM released |
| `check-panel-paint.ps1` | glass paint: corner arc distinct colours (antialiasing), gradient, sheen, ink, accent |
| `capture-panel-live.ps1` | composite the live window off the screen DC |
| `panel-alpha-probe.ps1` | show/hide pixel diff, split by card geometry (is acrylic actually compositing?) |
| `panel-region-probe.ps1` | window region shape (rounded clip present?) |
| `tray-visibility-probe.ps1` | UIA walk of every taskbar for the tray icon (Win11 secondary taskbars have **no** notification area — this is how that was established) |
| `tray-menu-probe.ps1` | the **live** tray menu: posts the icon callback, reads the popup's HMENU (`MN_GETHMENU`), then dismisses with a posted ESC — never a click, so no command can fire |

> On Windows 11 26H2 a secondary taskbar carries Start, Search, app buttons, clock — **but no third-party
> tray icons**. "Show my taskbar on all displays" therefore cannot put a tray icon on a second monitor;
> that is why the rescue panel is a real window rather than a tray icon.
