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
#>
param([switch]$NoSleep)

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

function Probe {
    param([string]$tag)
    Say "--- $tag"
    foreach ($d in (Get-PnpDevice -Class Display -ErrorAction SilentlyContinue)) {
        Say ("    {0,-46} Status={1} Problem={2}" -f $d.FriendlyName, $d.Status, $d.Problem)
    }
    $o = & nvidia-smi -L 2>&1 | Out-String
    Say ("    nvidia-smi -L: exit={0} :: {1}" -f $LASTEXITCODE, ($o -replace '\s+', ' ').Trim())
}

Say "sleep-repost $stamp"
$before = (Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
Probe 'before sleep'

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
    }
}

# The re-post is not instant - poll for the card instead of a single probe.
$up = $false
for ($i = 1; $i -le 24; $i++) {
    & nvidia-smi -L *> $null
    if ($LASTEXITCODE -eq 0) { $up = $true; Say ("  card answered after {0}x5 s" -f $i); break }
    Start-Sleep -Seconds 5
}
Probe 'after resume'

$final = & nvidia-smi -L 2>&1 | Out-String
Say ''
Say 'RESULT'
if ($LASTEXITCODE -eq 0) {
    Say '  RECOVERED by the S3 re-post - no reboot needed.'
} else {
    Say ("  NOT recovered :: {0}" -f ($final -replace '\s+', ' ').Trim())
    Say '  a power cycle is now required: Shut down, then cold-boot (or reboot).'
}
Say ("log: {0}" -f $log)
