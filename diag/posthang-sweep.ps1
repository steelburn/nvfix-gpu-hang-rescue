#requires -Version 5.1
<#
.SYNOPSIS
    Dump every System/Application event in a time window, unfiltered.

.DESCRIPTION
    on-hang-capture.ps1 greps only DxgKrnl / nvlddmkm / WER-Diag / Kernel-Power.
    A "GPU is lost" (device de-enumerated) hang leaves its evidence in OTHER
    providers - Kernel-PnP re-enumeration, WHEA-Ledger PCIe errors, Service
    Control Manager driver loads, power / session transitions. This prints the
    whole window so the recovery path is visible instead of inferred.

.EXAMPLE
    powershell -NoProfile -File diag\posthang-sweep.ps1 -Start '2026-12-31 18:39:00' -End '2026-12-31 18:47:00'
    powershell -NoProfile -File diag\posthang-sweep.ps1 -Start -20 -Max 400
#>
param(
    [string]$Start = '-12 minutes',   # an absolute time, or a negative minute offset
    [string]$End   = 'now',
    [int]$Max      = 250,
    [string]$Out
)
$ErrorActionPreference = 'SilentlyContinue'

function Resolve-When([string]$v) {
    if ($v -eq 'now') { return (Get-Date) }
    if ($v -match '^\s*-\d+\s*$') { return (Get-Date).AddMinutes([int]$v) }
    return [datetime]::Parse($v, [Globalization.CultureInfo]::InvariantCulture)
}

$s = Resolve-When $Start
$e = Resolve-When $End

# NB: not $out - that is the -Out path parameter and would shadow as [string]
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("posthang sweep  $($s.ToString('yyyy-MM-dd HH:mm:ss')) -> $($e.ToString('yyyy-MM-dd HH:mm:ss'))")

foreach ($log in 'System','Application') {
    $lines.Add("")
    $lines.Add("=== $log ===")
    $ev = Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $s; EndTime = $e } |
          Sort-Object TimeCreated | Select-Object -First $Max
    if (-not $ev) { $lines.Add("  (no events)"); continue }
    foreach ($x in $ev) {
        $m = ($x.Message -replace '\s+', ' ').Trim()
        if ($m.Length -gt 150) { $m = $m.Substring(0, 150) + '...' }
        $lines.Add(('{0:HH:mm:ss} {1,-11} {2} {3} :: {4}' -f $x.TimeCreated, $x.LevelDisplayName, $x.ProviderName, $x.Id, $m))
    }
    $lines.Add("  ($($ev.Count) events)")
}

$text = $lines -join "`r`n"
if ($Out) { $text | Set-Content -Path $Out -Encoding UTF8 }
Write-Output $text
