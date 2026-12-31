# Case study: the GPU hang that left no crash dump

What follows is the forensic method that led to the NVFix tooling — sanitized from the investigation of one
machine (RTX 5060 Ti, Z890 + Core Ultra, 64 GB, iGPU + dGPU, Windows 11 26H2) that hung 8+ times over four
months and always "needed a reboot".

It is written to be **reproducible on your machine**, because the hard part is not the fix — it is that the
usual evidence is missing.

## The symptom set

- Monitors driven by the NVIDIA card go black/frozen. Machine still powered.
- `Kernel-Power 41`, **`BugcheckCode = 0`**, `PowerButtonTimestamp = 0`.
- `C:\Windows\Minidump` empty, no `MEMORY.DMP`.
- **Zero TDR (4101) events.**
- Application log: a large pile of `LiveKernelEvent` WER reports.
- After the hang `nvidia-smi` reports the device as present and `Status=OK`.
- Hang always occurred at **idle, display off, or shutdown** — never under load.

## Why the standard forensics finds nothing

`Kernel-Power 41` with `BugcheckCode = 0` means **the kernel did not bugcheck**. The machine was power-cycled
while Windows was still (or partly) running. There is therefore no dump to open in WinDbg, and no TDR event
because the driver never recovers — Windows never attempts a reset it could log.

The trace that *does* exist is the **kernel WATCHDOG live dump** (`C:\Windows\LiveKernelReports\*.dmp`),
one-shot and deleted by WER. Collect it **while still hung** or it is gone.

```powershell
# what actually exists, with codes
Get-WinEvent -FilterHashtable @{LogName='Application'; Id=1001} |
  Where-Object { $_.Message -match 'LiveKernelEvent' } |
  ForEach-Object { ($_.Message -split "`n")[1..3] -join ' ' } |
  Group-Object | Sort-Object Count -Descending
```

## The trap: WER inflated 24 dumps into 1,746 reports

The Application log looked catastrophic — **1,746 `LiveKernelEvent` reports**. They were **WER re-upload
retries of 24 distinct dumps** (roughly every 4 h). Counting event records instead of distinct dumps turns a
1-per-month problem, a burst, and a one-off into "it is getting worse every day".

> **Count distinct dumps, not reports.** `diag\applog-forensics.ps1` does exactly this.

Real fault history once deduplicated:

| Period | Event | Codes |
|---|---|---|
| Aug 25 | first hang | `0x1a8` / `0x1b8` |
| Dec 24 08:17–08:45 | 5 hangs in 28 minutes | **`0x193`** |
| Dec 25 20:33 / 20:45 | 2 hangs | **`0x141` — video hardware error** |
| Dec 26 | 3 hangs | `0x1b0` |
| Dec 27 19:39 / 19:42 | 2 hangs + 6 black-screen diagnostics | |
| Dec 28, Dec 30 | 1 + 2 hangs | |

Separately, **216 `nvlddmkm` Graphics Exception events** clustered on one day (Sep 24) — a display-path
warning, not the hang itself.

## Ranking the causes

1. **GPU power-state / PCIe link transition.** The pattern — idle, display off, shutdown, never load — plus
   **PCIe ASPM at "Moderate power savings"**, plus the observation that the card downshifts **Gen5 ×8 → Gen2
   ×8 at idle**, points at a link power transition the GPU never comes out of. Cheapest fix, highest yield:
   **ASPM Off**.
2. **Kernel-mode drivers injected into the GPU stack since the first hang.** NVIDIA **FrameView SDK**,
   **HWiNFO**'s kernel driver, **Cloudflare WARP**'s filter, Hyper-V's `vpcivsp` virtual PCI server. These
   explained the step change from ~1/month to several/day — not the original Aug start.
3. **Fast Startup on** (`HiberbootEnabled=1`). One hang happened *during a restart*; another 3 minutes after
   a reboot.
4. Stale Intel iGPU driver (Aug 2024) and BIOS (Aug 2025) on a current-generation board; **asymmetric RAM
   population** (32 GB + 16 GB + 16 GB, one channel empty) — rule out with MemTest86.
5. Hardware: single dedicated 8-pin cable, seating, PSU.

### The red herring: the VNC driver

TightVNC had been installed 43 minutes *after* the first dump that morning — and the hangs began four
months earlier. Its drivers (`screenhooks64.dll`, `hookldr.exe`) are **user-mode**, so they can freeze the
desktop but **cannot produce a kernel watchdog dump**. Remove it while testing; do not blame it.

The generalisable lesson: **timestamp the suspect against the first fault, and check the privilege level of
its code.** A user-mode hook cannot cause a kernel live dump.

## The caught incident (2026-12-31, 18:41) — a third failure class

The first hang with the tooling installed and a capture taken *in the act*, with Dota 2 running. It was
recovered **without a reboot**; `LastBootUpTime` never changed.

| Time | What happened | Evidence |
|---|---|---|
| 18:41:20 | in-hang capture | `nvidia-smi`: **`GPU is lost. Reboot the system to recover this GPU`** (exit 6) — while the device still read **`Status=OK`, `ProblemCode=0`** |
| 18:41:45 | SYSTEM task fired | |
| 18:41:5x | `pnputil /restart-device` → *"Device restarted successfully"* | **and the card vanished** — `NVML: Not Found`, then **`CM_PROB_PHANTOM`** |
| 18:43:19 | S3 sleep cycle attempted | **`\Driver\vpcivsp` (Hyper-V PCI Server) stalled the transition 24 s**; the first script probed before the machine slept → false "power cycle required" |
| **18:45:04** | **real resume** (Kernel-Boot 27, boot type 0x2, 105 s asleep) | **GPU back**, `Status=OK`, driver responsive |
| 18:47–18:50 | re-captures | healthy |

Three findings, all of which changed the tooling:

1. **"GPU is lost" is PCIe link-down, not a watchdog timeout.** `nvidia-smi`'s *"reboot to recover"* advice
   was wrong — no reboot, no power cycle was needed.
2. **Never run the reset ladder on a link-lost card.** `pnputil` reports success while the device
   de-enumerates (`OK` → gone → `PHANTOM`). **S3 → resume is the fix.**
3. **A recovery script must wait for proof the machine actually slept** (a *new* `Kernel-Power 107` resume
   event), not just issue the sleep.

Also: **Hyper-V was in the host GPU power path** (`vpcivsp`), with WSL2 + Docker Desktop running. Worth
testing with `wsl --shutdown`. And this hang happened **under load**, unlike every previous one — a
different trigger set from what Phase 0 targets.

## Method that transfers

1. Read `Kernel-Power 41` for `BugcheckCode`. `0` + `PowerButtonTimestamp = 0` ⇒ no bugcheck ⇒ look for
   **live kernel dumps**, not minidumps.
2. **Count distinct dumps**, never WER reports.
3. Check TDR 4101 presence: absent means the driver never recovered (a different disease from a TDR
   timeout).
4. Sweep **unfiltered** System + Application around the hang (`diag\posthang-sweep.ps1`) — the Kernel-Boot
   and Power-Troubleshooter records that explained the 18:41 incident only showed up unfiltered.
5. Capture **during** the hang: a probe **timeout is itself a finding**, and a live dump is one-shot.
6. Timestamp every suspect against the first fault and check its privilege level.
7. Compare a hang capture against a **healthy baseline** taken with the same script.

## What was never settled

- **The exact faulting component of the Aug–Dec hangs.** The class (power-state/link transition) is well
  supported; the specific driver or device behaviour was never isolated.
- **Whether the 12/31 link-loss hang shares a root cause** with the watchdog class. Different signature,
  possibly different cause (load-triggered, Hyper-V in the path).

Both are stated as open rather than papered over.
