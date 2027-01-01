# How NVFix works

One Rust process (`nvfix-tray.exe`) plus a set of PowerShell scripts. The design constraint that drives
everything: **when the NVIDIA card wedges, the screen it drives is dark — so the recovery UI must live
somewhere else, and it must not need a UAC prompt.**

## Process model

```
nvfix-tray.exe
├── tray icon            (Shell_NotifyIconW; blue bolt = answering, amber = wedged;
│                         re-added on TaskbarCreated / Explorer restart)
├── rescue panel         (topmost, toolwindow, on the non-NVIDIA monitor)
│    └── probe thread    (nvidia-smi with a timeout)
└── menu → "Restart GPU" ─┐
                          ├──> schtasks /run /tn NVFix-RestartGPU
  Ctrl+Alt+Shift+G ───────┤        (SYSTEM, RunLevel Highest — no UAC)
  desktop shortcut ───────┘            └──> powershell fix\restart-gpu.ps1
                                                 ├── classify
                                                 ├── pnputil /restart-device
                                                 ├── disable/enable device   (fallback)
                                                 └── restart NVDisplay.ContainerLocalSystem

panel → "Force off bus + sleep" ──> schtasks /run /tn NVFix-SleepRepost
                                          (SYSTEM, RunLevel Highest — no UAC)
                                          └──> powershell diag\sleep-repost.ps1 -ForceOffBus
                                                   ├── pnputil /remove-device (the 10DE node)
                                                   ├── confirm it is off the bus
                                                   └── S3 → wake → verify (fresh capture)
```

Both the tray icon and the panel are served by the **same** process. There is no second autostart entry.

## Placement rules

- Monitor rectangles come from `EnumDisplayMonitors` + `GetMonitorInfo` inside a **per-monitor-v2 DPI-aware**
  process (an embedded manifest declares it). `EnumDisplaySettings` was measured to lie here: it reported a
  different origin and size for the same monitor once the caller awareness changed.
- The **rescue monitor** is chosen as: a display on a **non-NVIDIA adapter** that is **not the primary**;
  failing that, any non-NVIDIA display; failing that, **none**.
- **There is no fallback to the primary monitor.** That fallback would place the recovery button on the
  screen that goes dark — see [the single-GPU guard](#guards).

## The probe

`nvidia-smi` is run on a worker thread with a ~6 s timeout, so a wedged card cannot freeze the panel's
message loop. **A timeout is the diagnosis**: the chip goes red (`NOT RESPONDING - nvidia-smi timed out`).

Failure text is classified, not just displayed — and `No devices were found` is settled against the PnP
tree (`SetupDiGetClassDevsW(DIGCF_PRESENT)` + `CM_Get_DevNode_Status`), because on a hybrid laptop that
message means *healthy but power-gated*:

| `nvidia-smi` says | PnP node | Class | Panel |
|---|---|---|---|
| *(answers)* | – | `Ok` | green |
| times out | – | `Timeout` | red |
| `No devices were found` / `Unable to determine …` | present + started | **`PowerGated`** | **amber** |
| same | present, not started | `PowerGated` | amber + problem code |
| same | missing | `LinkLost` | red: GPU de-enumerated |
| `GPU is lost` | started | `LinkLost` | red |
| anything else | – | `Error` | red |

`LinkLost` wins over `PowerGated` when both strings appear — which they did in the real capture of
2026-12-31, so precedence matters.

### The tray icon follows the probe

The notification area has no room for a badge, so the icon itself carries the state: the bolt is
**blue** while the driver answers and turns the panel's **amber** (`#F5C24B`) when a probe returns
`Timeout` or `LinkLost`. `PowerGated` and `Error` stay blue — an idle dGPU is healthy, and a probe
that could not run is not a diagnosis.

The swap is a `NIM_MODIFY` on the existing slot, so the icon keeps its place in the notification
area (and keeps its promoted spot outside the Win11 overflow), and it happens only on the
transition — one comparison per 5 s tick, nothing sent to the shell otherwise. The 5 s probe is
what drives it, so the icon states the current answer whether or not the panel is open.

The tooltip swaps with it, since colour alone is not readable for everyone and a hover should
answer the obvious question: `NVFix - click for GPU reset` while the card answers,
`NVFix - GPU wedged! Click to reset` in the amber state. Both keep the leading `NVFix` that
`diag/tray-visibility-probe.ps1` matches on.

`NVFIX_ICON_WEDGED=1` forces the amber icon at startup — a real wedge cannot be scheduled, so that
is how the state gets eyeballed on a healthy box. A failed swap is logged as
`tray icon: … - NIM_MODIFY FAILED` rather than silently leaving the old colour up.

## The reset path, and why it avoids UAC

`NVFix-RestartGPU` is a **SYSTEM scheduled task** (`schtasks /run` works from a non-elevated session).
This is not convenience: **the UAC secure desktop is rendered by the GPU that is down**, so a
"right-click → Run as administrator" prompt is exactly the thing you cannot see during a hang.

The task runs `fix\restart-gpu.ps1`, which:

1. **Classifies first.** `PHANTOM` / `GPU is lost` → skip the ladder, exit **3**, point at
   `diag\sleep-repost.ps1 -ForceOffBus`. (`pnputil` reports *"Device restarted successfully"* while the
   device de-enumerates; after the restart it requires the device to still be enumerated before calling it
   a win.)
2. `pnputil /restart-device` — enough on a healthy card; observed to complete the reset in ~6 s.
3. Fallback: `Disable-PnpDevice` / `Enable-PnpDevice`.
4. Fallback: restart `NVDisplay.ContainerLocalSystem`.
5. Verifies with `nvidia-smi`.

`schtasks /run` returns before the task finishes, so the panel waits for the task's own transcript
(`C:\ProgramData\nvfix\restart-gpu.log`) to change and then probes — that is how the panel reports a real
"reset took 6 s" instead of a false 0 s success.

`-Match` defaults to `VEN_10DE`; `VEN_1002` (AMD) and `VEN_8086` (Intel) work for the vendor-neutral parts.

## The second rung: force off bus + sleep

Rung 2 is the panel's **Force off bus + sleep** button (id 103), and it exists because the reset path
exits 3 precisely when the card is off the bus. It fires `NVFix-SleepRepost`, a second SYSTEM task with the
same no-UAC shape as the reset task, which runs `diag\sleep-repost.ps1 -ForceOffBus`.

Why the two steps and not just a sleep: measured 2027-01-01, a bare S3 is a **no-op** while the devnode
still reads `Status=OK` — the resume only re-enumerates a device that was already off the bus. So the
script removes the 10DE node with `pnputil /remove-device`, confirms it is gone, and only then sleeps.

The button is the one action in the panel that does something real on a healthy card (the displays on the
RTX go dark and the machine sleeps ~3 min), so it asks first with `MB_DEFBUTTON2`. It reports a result
only when **both** halves arrive: a fresh `diag\hang-captures\sleep-repost-*.txt` (the script writes it
after the wake) *and* a probe that answers. `seconds` is wall clock and therefore includes the sleep.

The tray itself never touches PnP: the off-bus + S3 sequence stays in the one script that has been
field-tested, and needs elevation the tray cannot ask for while the UAC desktop is dark.

## Guards

**Single-GPU guard.** `mon::rescue()` returns `(Option<Mon>, RescueWhy)` with
`RescueWhy::{Found, NoOtherAdapter, NoDisplays}`. When it is not `Found`:

- `app.rs` refuses to place the panel (on startup/autostart this happens **before** `WS_VISIBLE` — logged,
  not a dialog at every logon)
- the tray menu item is greyed: *"Rescue panel unavailable - no display on another adapter"*
- a manual attempt raises a dialog naming what still works: hotkey, SYSTEM task, RDP
- `NVFIX_PANEL_ANYWAY=1` overrides — **for widget testing only**

**Optimus / D3cold guard.** As above: a power-gated dGPU is `PowerGated` (amber), not `LinkLost` (red), and
`fix\restart-gpu.ps1` retries `nvidia-smi` 3× to let the dGPU wake before walking the ladder.

Both are exercised without hardware by `--guardtest` (synthetic topologies) and `--classify "<text>"`.

## The glass UI

The card is painted with GDI into a 32-bit DIB and composited over an **accent acrylic** backdrop
(`DwmSetWindowAttribute`), with a rounded clip (`SetWindowRgn` + `CreateRoundRectRgn`) and a sheen
highlight; the status chip, title and accent bar are painted after. Text drawing is guarded against
zero-length buffers — an early `WM_PAINT` fires before the first probe fills the strings, and `DrawTextW`
on an empty slice faulted inside `user32`.

Known cosmetic limit: **no public Win32 API clips a backdrop to a rounded corner for a plain popup**, so the
acrylic plate is always the window rectangle and a faint square spandrel shows in the corners. Six variants
were tested (tint 0, `DWMWA_SYSTEMBACKDROP_TYPE` + extend-frame, `DwmEnableBlurBehindWindow` + region,
frame styles, `SetWindowRgn`) — all measured, all reverted. `NVFIX_NO_GLASS=1` paints the card opaque and
lets the window region shape the corner (spandrel Δ0), at the cost of the 11 % translucency.

## CLI reference

Console modes attach to the parent console, so the binary is testable without a human clicking.

| Flag | Purpose |
|---|---|
| `--selftest` | monitors mapped, rescue monitor, menu item count, both icon variants (blue + amber) with their handles and preview PNGs (16/20/24/32 px), task state, DPI source |
| `--status` | one-shot health report (name / driver / temp / util / VRAM / device status) |
| `--guardtest` | evaluate the single-GPU guard on synthetic topologies |
| `--classify "<text>"` | run the `nvidia-smi` text through the classifier |
| `--preview [path] [--amber]` | render the card off-screen to a PNG (add `--amber` for the power-gated state) |
| `--testreset` | perform a **real** reset via the task and verify it |
| `--paths` | `QueryDisplayConfig`: signal mode, rotation, desktop mode, target modes per display |
| `--dpitest` | report the same monitor across DPI awareness contexts |

Environment: `NVFIX_NO_GLASS=1` (opaque card), `NVFIX_PANEL_ANYWAY=1` (bypass the single-GPU guard),
`NVFIX_ICON_WEDGED=1` (force the amber tray icon).

State: log at `C:\ProgramData\nvfix\restart-gpu.log`; autostart is `HKCU\...\Run\NVFix-Tray`.
