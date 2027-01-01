#requires -Version 5.1
<#
.SYNOPSIS
    Sleep (S3) -> resume to force a PCIe re-post of a fallen-off-the-bus GPU, then verify.

.DESCRIPTION
    A GPU that reports 'GPU is lost' and shows CM_PROB_PHANTOM is gone from the bus: a device
    rescan and even a restart of its PCIe root port do not bring it back, because the link is
    down. S3 removes the slot power rails, so the resume path re-enumerates the card from
    scratch. This script initiates S3, and after the machine wakes it probes the GPU and writes
    the result to diag\hang-captures\sleep-repost-<stamp>.txt.

    The machine has to be woken by hand (mouse / keyboard on the iGPU screen).

    -NoSleep runs only the post-wake probe (use it if you woke the box yourself).

    -ForceOffBus (elevated) strips the 10DE node off the bus first (pnputil restart-device, then
    remove-device) so the wake really has to enumerate the card. Use it when the pre-sleep probe
    says the node is still Status=OK - a resume will not re-post a node it never lost.

    2027-01-01: S3 only re-posts a card that is OFF the bus when the sleep starts. With the node
    still present (Status=OK, CM_PROB_NONE) while nvidia-smi says 'GPU is lost', the wake path does
    D3 -> D0 and nothing else - LastArrivalDate never moves and the card stays lost. Get the node to
    CM_PROB_PHANTOM first, or go straight to a cold power cycle (PSU off / AC unplugged).
#>
param([switch]$NoSleep, [switch]$ForceOffBus)

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$outDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'diag\hang-captures'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$log = Join-Path $outDir ("sleep-repost-$stamp.txt")
$lines = New-Object System.Collections.Generic.List[string]

function Say {
    param([string]$m = '')
    $lines.Add($m)
    Write-Host $m
    Set-Content -LiteralPath $log -Value $lines -Encoding UTF8
}

# 2027-01-01: the question that decides everything is whether the resume re-enumerated the card.
# LastArrivalDate only moves if Windows really took the node off the bus and put it back.
function ArrivalOf {
    $d = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VEN_10DE' } | Select-Object -First 1
    if (-not $d) { return $null }
    (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_LastArrivalDate' -ErrorAction SilentlyContinue).Data
}

function Probe {
    param([string]$tag)
    Say "--- $tag"
    foreach ($d in (Get-PnpDevice -Class Display -ErrorAction SilentlyContinue)) {
        Say ("    {0,-46} Status={1} Problem={2}" -f $d.FriendlyName, $d.Status, $d.Problem)
    }
    $o = & nvidia-smi -L 2>&1 | Out-String
    Say ("    nvidia-smi -L: exit={0} :: {1}" -f $LASTEXITCODE, ($o -replace '\s+', ' ').Trim())
    $a = ArrivalOf
    if ($a) { Say ("    10DE node last arrival: {0}" -f $a) }
}

Say "sleep-repost $stamp"
$before = (Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
$arrivalBefore = ArrivalOf
Probe 'before sleep'

# 2027-01-01: with the node still Status=OK the wake is only a D3 -> D0 no-op. The resume
# re-enumerates a device that is OFF the bus - so put it there first.
if ($ForceOffBus) {
    Say ''
    Say '-ForceOffBus: take the 10DE node off the bus before the sleep'
    $elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $elevated) {
        Say '  NOT ELEVATED - pnputil needs an administrator shell. Re-run this script as admin.'
        Say ("log: {0}" -f $log)
        exit 2
    }
    $node = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VEN_10DE' -and $_.Class -eq 'Display' } | Select-Object -First 1
    if (-not $node) {
        Say '  no 10DE display node found - already off the bus, nothing to strip'
    } else {
        Say ("  pnputil /restart-device {0}" -f $node.InstanceId)
        & pnputil.exe /restart-device "$($node.InstanceId)" 2>&1 | ForEach-Object { Say ("    {0}" -f $_) }
        Start-Sleep -Seconds 6
        $back = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VEN_10DE' -and $_.Class -eq 'Display' } | Select-Object -First 1
        if ($back) {
            Say '  the node came straight back (restart-device does not strip it) - removing it'
            Say ("  pnputil /remove-device {0}" -f $back.InstanceId)
            & pnputil.exe /remove-device "$($back.InstanceId)" 2>&1 | ForEach-Object { Say ("    {0}" -f $_) }
            Start-Sleep -Seconds 3
        }
    }
    Say '  pnputil /scan-devices'
    & pnputil.exe /scan-devices 2>&1 | ForEach-Object { Say ("    {0}" -f $_) }
    Start-Sleep -Seconds 4
    Probe 'after off-bus, before sleep'
}

function ResumeCount {
    @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 107 } -MaxEvents 20 -ErrorAction SilentlyContinue).Count
}
$resumesBefore = ResumeCount

if (-not $NoSleep) {
    Say ''
    Say 'initiating S3 sleep - WAKE THE MACHINE (mouse / keyboard) to continue'
    # Hibernate=0 -> S3. rundll32 returns as soon as the suspend starts.
    & rundll32.exe powrprof.dll,SetSuspendState 0,1,0
    # 2026-12-31 18:43: \Driver\vpcivsp stalled the transition for ~24 s, so this
    # process kept running BEFORE the machine suspended and probed a still-hung GPU
    # -> false 'power cycle required' verdict. Wait for a NEW resume event instead.
    Say 'waiting for a real resume (Kernel-Power 107)...'
    $deadline = (Get-Date).AddSeconds(300)
    while ((Get-Date) -lt $deadline -and (ResumeCount) -le $resumesBefore) { Start-Sleep -Seconds 3 }
    if ((ResumeCount) -le $resumesBefore) {
        Say '  no resume observed - the suspend did not complete (machine still awake?)'
    } else {
        Say ("resumed at {0}" -f (Get-Date -Format 'HH:mm:ss'))
        $pt = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 } -MaxEvents 1 -ErrorAction SilentlyContinue
        if ($pt) { Say ("  sleep window: {0}" -f (($pt.Message -replace '\s+', ' ').Trim())) }
    }
}

# The re-post is not instant - poll for the card instead of a single probe.
$up = $false
for ($i = 1; $i -le 24; $i++) {
    & nvidia-smi -L *> $null
    if ($LASTEXITCODE -eq 0) { $up = $true; Say ("  card answered after {0}x5 s" -f $i); break }
    # log every tick: the 2027-01-01 run was killed mid-poll and its verdict was lost
    Say ("  still down after {0}x5 s (nvidia-smi exit={1})" -f $i, $LASTEXITCODE)
    Start-Sleep -Seconds 5
}
Probe 'after resume'

$final = & nvidia-smi -L 2>&1 | Out-String
$arrivalAfter = ArrivalOf
Say ''
Say 'RESULT'
if ($LASTEXITCODE -eq 0) {
    Say '  RECOVERED by the S3 re-post - no reboot needed.'
} else {
    Say ("  NOT recovered :: {0}" -f ($final -replace '\s+', ' ').Trim())
    if ($arrivalBefore -and $arrivalAfter -and ($arrivalBefore -eq $arrivalAfter)) {
        Say ("  the resume did NOT re-enumerate the card (LastArrivalDate still {0})." -f $arrivalAfter)
        Say '  Windows still had the node, so the wake only did D3 -> D0: no link training happened.'
        Say '  next: force the node off the bus (restart/remove the device, elevated) until it is'
        Say '        CM_PROB_PHANTOM, then run this script again - that is the state 12/31 recovered from.'
    }
    Say '  a power cycle is now required: Shut down, then cold-boot (or reboot).'
}
Say ("log: {0}" -f $log)
