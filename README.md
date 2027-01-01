# NVFix — recover a hung NVIDIA GPU without rebooting

Windows toolkit for the failure where **the NVIDIA display goes black, the card stops answering, and every
forum answer says "just reboot"** — even though the rest of the machine is still alive on another display.

Built and field-tested on an **RTX 5060 Ti** (Z890 / Core Ultra, iGPU + dGPU) that hung 8+ times over four
months — recovered **in place, with no reboot**, and both times from a full `GPU is lost` link-down.

> **In a hang right now?** Run `diag\on-hang-capture.ps1` first, then **`diag\sleep-repost.ps1 -ForceOffBus`**
> (elevated). A bare sleep → resume only re-posts a card that is *already* off the bus, so the script strips
> the PnP node first. That combination recovered the 2027-01-01 hang in place — `GPU is lost` → S3 → resume
> → link retrained at gen5 **×8** (this card's normal width — a healthy baseline reads ×8 too), both
> panels back, **no reboot**. Details:
> [Recovery order](#recovery-order).

---

## Does this match what you are seeing?

| Symptom | What it actually means |
|---|---|
| Monitors on the NVIDIA card go **black / freeze**, machine still powered | The display path is wedged; **Windows is still running** |
| `Kernel-Power 41` in the event log with **`BugcheckCode = 0`** and `PowerButtonTimestamp = 0` | Not a bugcheck — the kernel was alive when you hit the power button |
| **`C:\Windows\Minidump` is empty**, no `MEMORY.DMP` | The driver never crashed; Windows produced no dump at all |
| **No TDR events (4101)** | The driver never recovers, so Windows never even tries |
| `LiveKernelEvent` **`0x141`** / `0x193` / `0x1a8` / `0x1b8` / `0x1b0` in WER | Kernel *watchdog* live dumps — the only trace such hangs leave |
| `nvidia-smi` says **`GPU is lost. Reboot the system to recover this GPU`** | PCIe link-down — and the advice is wrong, see below |
| `nvidia-smi` says `No devices were found`, card is fine after a moment | **Power-gated (D3cold / Optimus)**, not broken. NVFix tells these apart |

If the top two rows describe your event log, the usual advice cannot work for you: there is no crash dump
to read, because nothing crashed. That is what this repo is about.

---

## What you get

| Piece | What it does |
|---|---|
| **`bin\nvfix-tray.exe`** (Rust, Win32, ~355 KB, no runtime deps) | Tray icon + a **glass rescue panel placed on the display that is NOT driven by the wedged GPU**, with a live status chip and two buttons: **Restart GPU** and **Force off bus + sleep**. The tray icon's right-click menu carries the same two recovery commands as its first two items |
| `fix\restart-gpu.ps1` | The reset ladder: `pnputil /restart-device` → disable/enable → restart the display service → verify. **Classifies the failure first** and refuses to run the wrong step |
| `fix\install-rescue-shortcut.ps1` | Registers **`NVFix-RestartGPU`** (and **`NVFix-SleepRepost`**, the task behind the panel's second button) as SYSTEM scheduled tasks + a desktop shortcut on **`Ctrl+Alt+Shift+G`** — so recovery needs **no UAC prompt** (the secure desktop would render on the dead screen) |
| `fix\apply-safe-fixes.ps1` | Phase 0: PCIe **ASPM → Off** and **Fast Startup → off**. Reversible (`-Revert`) |
| `diag\*.ps1` | Capture, classification and verification probes (see [docs/toolbox.md](docs/toolbox.md)) |

The single most useful idea: **keep the recovery UI on a display served by a different adapter** (iGPU,
second GPU, USB adapter). Then a hang on the NVIDIA card no longer takes your screen with it.

![The NVFix rescue panel](docs/panel-preview.png)

*The rescue panel — a 340×224 always-on-top card with the status chip and the two recovery buttons.
Rendered off-screen by `nvfix-tray.exe --preview`; the live window composites over Windows accent acrylic.*

The tray icon's right-click menu starts with the same two recovery commands - **Restart GPU now** and **Force off bus + sleep** - so the ladder is reachable with the panel hidden or closed. Both ask the same question the panel does, and the sleep item is the one that takes the node off the bus first.

The panel runs the `nvidia-smi` probe on a worker thread with a timeout, so a wedged card cannot freeze
the panel itself — **a timeout is itself the diagnosis** (the chip goes red: *NOT RESPONDING*).

---

## Quick start

```powershell
git clone https://github.com/steelburn/nvfix-gpu-hang-rescue.git
cd nvfix-gpu-hang-rescue

# 1. Phase 0 — reversible power settings (elevated, once)
powershell -ExecutionPolicy Bypass -File fix\apply-safe-fixes.ps1

# 2. SYSTEM tasks (NVFix-RestartGPU + NVFix-SleepRepost) and the Ctrl+Alt+Shift+G
#    hotkey (elevated, once)
powershell -ExecutionPolicy Bypass -File fix\install-rescue-shortcut.ps1

# 3. Tray icon + rescue panel, starts with Windows (no elevation needed)
#    Needs bin\nvfix-tray.exe — take it from the Releases page or build it (below)
powershell -ExecutionPolicy Bypass -File fix\install-nvfix-exe.ps1
```

Undo everything:

```powershell
powershell -ExecutionPolicy Bypass -File fix\install-rescue-shortcut.ps1 -Uninstall
powershell -ExecutionPolicy Bypass -File fix\install-nvfix-exe.ps1 -Uninstall
powershell -ExecutionPolicy Bypass -File fix\apply-safe-fixes.ps1 -Revert
```

**Then, during a hang:** look at the other display → click **Restart GPU** (or press `Ctrl+Alt+Shift+G`).
If `nvidia-smi` says `GPU is lost`, click **Force off bus + sleep** — same no-UAC path, one rung down the
ladder: it strips the 10DE node off the bus, puts the machine into S3 and reports the card back after the
resume (~3 minutes, everything on the card dark in between). The button asks first, because unlike the
reset it does something real on a healthy card.
If the panel is dark too, run `diag\sleep-repost.ps1 -ForceOffBus` — that is the same script the button's
task calls.

---

## Recovery order

Three different failure classes behave differently. NVFix classifies before acting, because **running the
reset ladder on a link-lost card makes things worse** — `pnputil` prints *"Device restarted successfully"*
while the device silently de-enumerates (`OK` → gone → `CM_PROB_PHANTOM`).

| Class | Signature | Correct action | Does the ladder work? |
|---|---|---|---|
| **Watchdog timeout** | `0x141` / `0x193` / `0x1a8` live dump; `nvidia-smi` may still answer | Panel → **Restart GPU** (`pnputil /restart-device`) | **Yes** |
| **Link lost** | `nvidia-smi`: `GPU is lost` (9 times out of 9, device still read *`Status=OK`* — PnP lies) | Panel → **Force off bus + sleep** (or `diag\sleep-repost.ps1 -ForceOffBus`, elevated): strips the PnP node, sleeps, resumes. The wake only re-posts a card that is off the bus **before** the sleep, and while the node still reads `Status=OK` the bare sleep is a measured no-op — **confirmed in place 2027-01-01**: `GPU is lost` → S3 → resume → link retrained gen5 ×8, both panels back, no reboot. That ×8 is the card's healthy width, not a degraded re-train — record a baseline with `diag\on-hang-capture.ps1 -Label baseline` while the card is well. Still down after that → cold power cycle | **No — skip it.** Exit code 3 + a pointer to sleep-repost |
| **Power-gated** (Optimus / D3cold) | `nvidia-smi`: `No devices were found`, but the PnP node is **present and started** | Wait, then retry; the guard lets the ladder proceed | Yes |

Decision tree:

```
Screen on the NVIDIA card is dead / frozen
        │
        ├─ nvidia-smi answers ........................ reset ladder (panel or hotkey)
        ├─ nvidia-smi times out ...................... reset ladder; timeout = wedged chip
        ├─ "GPU is lost" ............................. panel: Force off bus + sleep (= diag\sleep-repost.ps1 -ForceOffBus)
        │        └─ bare sleep is a no-op while the node reads Status=OK — the button's task strips the node
        │           first, the confirmed in-place fix (2027-01-01); still down after that → cold power cycle
        ├─ "No devices were found" + PnP node up ..... NOT automatically power-gated: a card that fell off the
        │                                               bus keeps its node (link lost, 2027-01-01). Cross-check with
        │                                               `nvidia-smi -L`, monitors still mapped to the card, >1 min
        └─ "No devices were found" + PnP node gone ... link lost: sleep → resume
```

If **Force off bus + sleep** also fails, **only then** power-cycle. Capture first — the evidence is one-shot.

---

## The two guards (added after review)

**Single-GPU guard.** With no display on another adapter there is no safe place for the panel — it would be
drawn by the very GPU that is down. So NVFix **refuses to place it** instead of falling back to the primary
monitor. The tray menu greys the item out, and the hotkey / SYSTEM task / RDP remain the recovery paths.
Override for widget testing only: `NVFIX_PANEL_ANYWAY=1`.

**Optimus / D3cold guard.** On a hybrid laptop `nvidia-smi` answers `No devices were found` for a perfectly
healthy *sleeping* dGPU. NVFix classifies that against the PnP tree so a power-gated card is **amber
"power-gated"**, not a red "GPU lost" false alarm — and so the ladder is not skipped needlessly.

```powershell
# both are testable without breaking anything
bin\nvfix-tray.exe --guardtest
bin\nvfix-tray.exe --classify "No devices were found"
```

---

## The other half: why did it hang?

The rescue tool is the escape hatch. The **fix** is Phase 0 plus removing things from the GPU stack. On the
author's machine the ranking was:

1. **GPU power-state / PCIe link transition** — every hang was idle/display-off/shutdown, never load; ASPM
   was *Moderate power savings*; and the card demonstrably downshifts **Gen5 ×8 → Gen2 ×8 at idle**. → ASPM Off.
2. **Kernel-mode drivers injected into the GPU stack** (NVIDIA FrameView SDK, HWiNFO's kernel driver,
   Cloudflare WARP's filter driver, Hyper-V `vpcivsp`). These explained a jump from ~1/month to several/day.
3. **Fast Startup on** — one hang happened *during a restart*.
4. Stale iGPU driver / BIOS; asymmetric RAM population.
5. **TightVNC was a red herring.** It was installed *after* the first dump, its hooks are user-mode, and it
   cannot produce a kernel watchdog dump. Worth removing while testing — not the cause.

And the most valuable trap in the whole write-up: **the WER log lied by a factor of 73**. 1,746
`LiveKernelEvent` reports were retries of just **24 distinct dumps**. Count distinct dumps, not reports, or
you will chase a phantom escalation. Method: [docs/case-study.md](docs/case-study.md).

---

## Documentation

| Doc | Contents |
|---|---|
| [docs/how-it-works.md](docs/how-it-works.md) | Architecture, placement rules, the guards, the exe's CLI, how the reset task avoids UAC |
| [docs/case-study.md](docs/case-study.md) | The full forensic method and findings — 0-dump hangs, WER inflation, three failure classes |
| [docs/toolbox.md](docs/toolbox.md) | Every script in `diag\` with what it answers |

## Build from source

Rust 1.7x + MSVC (VS Build Tools). Offline-friendly: 19 crates, `windows-rs` 0.58, no network at runtime.

```powershell
cd rust\nvfix-tray
cargo build --release        # → target\release\nvfix-tray.exe
powershell -ExecutionPolicy Bypass -File ..\..\diag\rust-build.ps1   # build + deploy to bin\ + selftest
```

`build.rs` also generates the exe's **VERSIONINFO** resource from that same version — Explorer's Details
tab, sigcheck and crash reports read it (v1.2.0 and earlier shipped with none, so only `--version` knew
the build). It needs the Windows SDK's `rc.exe` (found by search, or set `RC=`); no extra crate, the
offline build stays offline. The manifest's `assemblyIdentity` version is patched to match at build time.

When releasing: bump `version` in `rust\nvfix-tray\Cargo.toml` **in the same commit as the tag** —
`--version` and `--selftest` read it, so a binary that still says `0.1.0` cannot be tied to its tag. Then
`diag\release-check.ps1 -Release` proves tag == `Cargo.toml` == `bin\` exe == published asset digest.

Single process, `#![windows_subsystem = "windows"]`, per-monitor-v2 DPI via an embedded manifest,
`opt-level = "s"` + LTO → ~355 KB, ~20 MB resident, ~0.4 % of one core idle.

## Compatibility and honest limits

- **Windows 10/11**, PowerShell 5.1+ (for the scripts).
- The **reset ladder, task, hotkey and Phase 0 are vendor-neutral** — they are PnP operations. Use
  `fix\restart-gpu.ps1 -Match VEN_1002` for AMD, `VEN_8086` for Intel.
- The **probe is NVIDIA-only** (`nvidia-smi` parsing). On an AMD/Intel card the panel would sit permanently
  red; the classifier's link-loss strings have no AMD equivalent yet.
- **A second display path is what makes the UI usable.** On a single-GPU, single-display machine you still
  get the task, the probe, and sleep-repost — but no visible panel, which is the whole point.
- The guards and classifiers were verified on **synthetic topologies and injected `nvidia-smi` output** — not
  on a real hybrid laptop or a second machine. Everything else in the tables above was measured on the
  author's box. Treat "verified" as "verified there".
- The panel's backdrop is Windows accent acrylic. No public Win32 API clips a backdrop to a rounded corner
  for a plain popup window, so there is a faint square spandrel in the corners; `NVFIX_NO_GLASS=1` trades
  the 11 % translucency for a clean silhouette.

## Safety

These scripts change device state and power settings on your machine. They are reversible (`-Revert`,
`-Uninstall`) and were tested on the author's hardware, but **you run them at your own risk**: a device
restart drops every GPU allocation on that card, so do not fire it during a render or a game you care about.
No warranty — see [LICENSE](LICENSE).

## License

MIT.
