#requires -Version 5.1
<#
.SYNOPSIS
    Try to reset the NVIDIA GPU in place, without rebooting the PC.

.DESCRIPTION
    Escalation ladder, cheapest first. Intended to be run from a remote shell
    (RDP / SSH / WinRM) while the local desktop is frozen, or ahead of a hang
    as a smoke test that the reset path actually works on this machine.

      1. report current device state
      2. restart the device PnP stack   (pnputil /restart-device)
      3. disable + enable the device    (fallback for step 2)
      4. restart the NVIDIA display container service
      5. verify

    NOTE: if the GPU is wedged in kernel mode (0x141 / 0x193 watchdog live dump)
    none of these will succeed - the device cannot be stopped. Steps 2-4 are for
    the recoverable class of hang (app/context-level, driver reload, dead overlay).

.EXAMPLE
    .\restart-gpu.ps1
    .\restart-gpu.ps1 -Match 'VEN_10DE&DEV_2D04'
#>
[CmdletBinding()]
param(
    [string]$Match = 'VEN_10DE',
    [switch]$SkipService,
    [string]$LogPath
)

function Write-Step($n, $msg) { Write-Host "`n[$n] $msg" -ForegroundColor Cyan }
function Write-Ok($msg)       { Write-Host "    OK   $msg" -ForegroundColor Green }
function Write-Warn($msg)     { Write-Host "    WARN $msg" -ForegroundColor Yellow }
function Write-Err($msg)      { Write-Host "    FAIL $msg" -ForegroundColor Red }

function Get-Gpu {
    Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match $Match }
}

function Show-Gpu($dev) {
    $p = Get-PnpDeviceProperty -InstanceId $dev.InstanceId -ErrorAction SilentlyContinue |
        Where-Object KeyName -in 'DEVPKEY_Device_ProblemCode', 'DEVPKEY_Device_DriverVersion', 'DEVPKEY_Device_LastArrivalDate'
    foreach ($x in $p) { Write-Host ("    {0} = {1}" -f ($x.KeyName -replace 'DEVPKEY_Device_', ''), $x.Data) }
    Write-Host ("    Status  = {0}{1}" -f $dev.Status, $(if ($dev.Problem -and $dev.Problem -ne 'CM_PROB_NONE') { " ($($dev.Problem))" } else { '' }))
}

if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control')) { }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Err 'Run this elevated (Administrator).'; exit 2 }

# optional transcript (used when started from the scheduled task, where no console is visible)
$transcript = $false
if ($LogPath) {
    try {
        $dir = Split-Path -Parent $LogPath
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Start-Transcript -Path $LogPath -Append | Out-Null
        $transcript = $true
    } catch { Write-Warn "transcript unavailable: $($_.Exception.Message)" }
}
function Finish($code) {
    if ($transcript) { try { Stop-Transcript | Out-Null } catch { } }
    exit $code
}

Write-Step 1 'Current GPU device state'
# The card can be present in the tree and still be unreachable (driver wedged), or
# gone altogether (CM_PROB_PHANTOM = it fell off the PCIe bus). The two classes need
# opposite handling, so classify before doing anything.
$any = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
       Where-Object { $_.InstanceId -match $Match } | Select-Object -First 1
if ($any -and $any.Problem -eq 'CM_PROB_PHANTOM') {
    Write-Err 'GPU is off the PCIe bus (CM_PROB_PHANTOM) - a device restart cannot fix that.'
    Write-Warn 'Measured 2026-12-31 18:41: pnputil says success while the device de-enumerates.'
    Write-Warn 'Fix: Sleep (S3) -> resume re-posts the link. Run diag\sleep-repost.ps1.'
    Finish 3
}
$dev = Get-Gpu | Select-Object -First 1
if (-not $dev) { Write-Err "No present display device matching '$Match'."; Finish 1 }
Write-Host "    InstanceId = $($dev.InstanceId)"
Show-Gpu $dev

# nvidia-smi says 'GPU is lost' while the device still reads OK -> the LINK is down,
# not the driver. Walking the ladder here strips the device off the bus.
$smiExe = (Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue).Source
if ($smiExe) {
    $smiOut = (& $smiExe -L 2>&1 | Out-String)
    if ($smiOut -match 'GPU is lost') {
        Write-Err 'nvidia-smi: GPU is lost (link down - the driver cannot reach the card).'
        Write-Warn 'Skipping the restart ladder: restart-device would de-enumerate the device.'
        Write-Warn 'Fix: Sleep (S3) -> resume re-posts the link. Run diag\sleep-repost.ps1.'
        Finish 3
    }
    if ($smiOut -match 'No devices were found|Unable to determine the device handle') {
        # Optimus / D3cold guard: a hybrid machine answers exactly this for a dGPU the
        # driver has powered down, and step 1 just proved the adapter is enumerated.
        # That is not a broken link - wake it instead of bailing out to a sleep.
        Write-Warn 'nvidia-smi sees no devices but the adapter is enumerated: power-gated (D3cold / Optimus), not a link loss.'
        for ($i = 1; $i -le 3; $i++) {
            Start-Sleep -Seconds 2
            $smiOut = (& $smiExe -L 2>&1 | Out-String)
            if ($smiOut -notmatch 'No devices were found|Unable to determine the device handle|GPU is lost') {
                Write-Ok ("woke up on attempt {0}: {1}" -f $i, ($smiOut.Trim() -replace '\s+', ' '))
                Finish 0
            }
            Write-Warn ("still powered down (attempt {0}/3)" -f $i)
        }
        Write-Warn 'Continuing down the ladder: restart-device re-powers an enumerated adapter.'
    }
}

# ---------------------------------------------------------------- step 2
Write-Step 2 'Restart the device stack (pnputil /restart-device)'
& pnputil.exe /restart-device "$($dev.InstanceId)" 2>&1 | ForEach-Object { Write-Host "    $_" }
$rc = $LASTEXITCODE
if ($rc -eq 0) {
    # 'Device restarted successfully' is NOT evidence the card came back: measured
    # 18:41, pnputil printed exactly that while the device was de-enumerating, and
    # the next step then died on a null InstanceId.
    $after = Get-Gpu | Select-Object -First 1
    if ($after) { Write-Ok 'device restarted and still enumerated' }
    else {
        Write-Err 'pnputil reported success but the device is gone from the tree.'
        Write-Warn 'The card fell off the PCIe bus. Only Sleep (S3) -> resume brings it back:'
        Write-Warn '  diag\sleep-repost.ps1'
        Finish 3
    }
} else { Write-Warn "pnputil returned $rc (device likely cannot be stopped)" }

Start-Sleep -Seconds 5
$dev = Get-Gpu | Select-Object -First 1
if ($dev.Status -eq 'OK') {
    Write-Ok 'device reports Status=OK after restart'
} else {
    # ------------------------------------------------------------ step 3
    Write-Step 3 'Disable + Enable (fallback)'
    try {
        Disable-PnpDevice -InstanceId $dev.InstanceId -Confirm:$false -ErrorAction Stop
        Write-Ok 'disabled'
        Start-Sleep -Seconds 3
        Enable-PnpDevice -InstanceId $dev.InstanceId -Confirm:$false -ErrorAction Stop
        Write-Ok 're-enabled'
    } catch {
        Write-Err "disable/enable failed: $($_.Exception.Message)"
        Write-Warn 'This is the signature of a kernel-wedged GPU. Only a power cycle (or a sleep/resume if the kernel still responds) will clear it.'
        Write-Warn 'Next time: enable CrashOnCtrlScroll + Kernel memory dump so the freeze produces a dump instead of nothing.'
    }
}

# ---------------------------------------------------------------- step 4
if (-not $SkipService) {
    Write-Step 4 'NVIDIA display container service'
    $svc = Get-Service -Name 'NVDisplay.ContainerLocalSystem' -ErrorAction SilentlyContinue
    if ($svc) {
        try { Restart-Service -Name $svc.Name -Force -ErrorAction Stop; Write-Ok 'restarted' }
        catch { Write-Warn "restart failed: $($_.Exception.Message)" }
    } else { Write-Warn 'service not found - nothing to do' }
}

# ---------------------------------------------------------------- step 5
Write-Step 5 'Verify'
$dev = Get-Gpu | Select-Object -First 1
Show-Gpu $dev
$smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
if ($smi) {
    & $smi.Source --query-gpu=name,driver_version,temperature.gpu,utilization.gpu,memory.used --format=csv,noheader 2>&1 |
        ForEach-Object { Write-Host "    nvidia-smi: $_" }
}
Write-Host ''
if ($dev.Status -eq 'OK') { Write-Ok 'GPU is healthy - no reboot needed.'; Finish 0 }
Write-Err 'GPU did not come back. Try Sleep -> resume (re-post) before rebooting; a reboot is the last resort.'
Finish 1
