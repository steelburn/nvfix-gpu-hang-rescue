#requires -Version 5.1
<#
.SYNOPSIS
    Capture the evidence WHILE the RTX is still hung (run it from the iGPU display).

.DESCRIPTION
    The kernel stays alive during the hang, but the state is lost the moment you
    reboot: the LiveKernelReports dump is one-shot and WER deletes it. Run this
    first, before any recovery attempt.

    What decides the diagnosis:
      * nvidia-smi            - does it ANSWER? A timeout = the card is wedged in kernel mode.
      * device problem code   - CM_PROB_FAILED_POST_START / 43 / 10, or still 0.
      * dwm/explorer          - Responding? (was the compositor blocked too)
      * powercfg /requests    - what held the GPU awake.
    Everything lands in diag\hang-captures\hang-<timestamp>\ with a summary.txt.
    Use -Label baseline (on a HEALTHY card) to file the same capture as
    baseline-<timestamp> instead and to get the PCIe link width/gen a working card
    trains at. The width fields are why that baseline matters: a re-posted card came
    back at gen5 x8 on 2027-01-01, and only a healthy baseline says whether x8 is this
    card's normal width or the residue of the hang.

.EXAMPLE
    .\on-hang-capture.ps1
#>
[CmdletBinding()]
param(
    [string]$OutRoot,
    # 'baseline' on a healthy card; omit while hung (default files it as hang-<stamp>).
    [string]$Label,
    [int]$CommandTimeoutSeconds = 12
)

# $PSScriptRoot is not reliably populated in a param default under -File, so resolve it here.
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $OutRoot) { $OutRoot = Join-Path $here 'hang-captures' }

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$tag   = if ($Label) { $Label } else { 'hang' }
$out   = Join-Path $OutRoot "$tag-$stamp"
New-Item -ItemType Directory -Force -Path $out | Out-Null
$summary = New-Object System.Collections.Generic.List[string]
function Note($s) { $summary.Add($s); Write-Host $s }

function Save($name, $text) {
    if ($null -eq $text) { return }
    Set-Content -LiteralPath (Join-Path $out $name) -Value $text -Encoding UTF8
}

# Run a command that may block forever on a wedged GPU, with a hard timeout.
function Invoke-WithTimeout {
    param([string]$Exe, [string[]]$ArgList, [int]$Seconds = $CommandTimeoutSeconds)
    # NOTE: pass the arguments as one object - '-ArgumentList $Exe, $ArgList' would flatten
    # the array and silently drop everything after the first switch.
    $job = Start-Job -ScriptBlock {
        param($p)
        $o = & $p.Exe @($p.ArgList) 2>&1 | Out-String
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $o }
    } -ArgumentList ([pscustomobject]@{ Exe = $Exe; ArgList = $ArgList })
    $done = Wait-Job $job -Timeout $Seconds
    if ($null -eq $done) {
        Stop-Job $job -ErrorAction SilentlyContinue
        Remove-Job $job -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Timeout = $true; Output = "TIMEOUT after ${Seconds}s - command never returned"; Code = $null }
    }
    $r = Receive-Job $job
    Remove-Job $job -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Timeout = $false; Output = $r.Output; Code = $r.Code }
}

$title = if ($Label) { "RTX $Label capture" } else { 'RTX hang capture' }
Note "=== ${title}: $stamp ==="
# boot= printed the capture time (Get-Date) - always equal to 'now', never the real
# boot. That is exactly the value you read to prove "this hang was/was not a reboot".
$bootTime = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
Note "user=$env:USERNAME  computer=$env:COMPUTERNAME  now=$(Get-Date -Format 'HH:mm:ss')  boot=$bootTime  out=$out"
Note ''

# ---------------------------------------------------------------- 1. the card
$smi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
if ($smi) {
    # 2027-01-01: a link-lost card comes back from an S3 re-post at gen5 x8 of a x16 slot, and no
    # capture had recorded the width, so 'is x8 the pre-hang training or a degraded re-train?' could
    # not be answered. Record gen AND width (current + max) every time; a healthy run gives the
    # baseline this incident lacked.
    $r = Invoke-WithTimeout -Exe $smi.Source -ArgList @('--query-gpu=name,pstate,driver_version,temperature.gpu,power.draw,power.limit,utilization.gpu,memory.used,memory.total,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max','--format=csv,noheader')
    Save 'nvidia-smi.txt' $r.Output

    # The same link numbers from Windows, independent of the driver. On 2027-01-01 both agreed
    # exactly (nvidia-smi 8/16, gen 5/5 <-> DEVPKEY_PciDevice_CurrentLinkWidth/MaxLinkWidth), so a
    # capture that shows a re-posted card at x8 can be checked against a second source.
    $nd = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
    if ($nd) {
        $kv = @{}
        foreach ($p in (Get-PnpDeviceProperty -InstanceId $nd.InstanceId -ErrorAction SilentlyContinue)) {
            if ($p.KeyName -match 'PciDevice_(Current|Max)Link(Width|Speed)') { $kv[$p.KeyName] = $p.Data }
        }
        $wl = 'width={0}/{1} gen={2}/{3}' -f $kv['DEVPKEY_PciDevice_CurrentLinkWidth'], $kv['DEVPKEY_PciDevice_MaxLinkWidth'], $kv['DEVPKEY_PciDevice_CurrentLinkSpeed'], $kv['DEVPKEY_PciDevice_MaxLinkSpeed']
        Save 'pci-link-windows.txt' ("Windows PCI properties ({0}): {1}" -f $nd.FriendlyName, $wl)
        Note ("pci link (Windows): {0}   <- independent of nvidia-smi" -f $wl)
    }
    Note ("nvidia-smi: " + $(if ($r.Timeout) { '*** TIMED OUT - GPU wedged in kernel mode ***' } else { "answered (exit $($r.Code))" }))
    if (-not $r.Timeout) { Note ("  " + ($r.Output -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 1)) }

    $r2 = Invoke-WithTimeout -Exe $smi.Source -ArgList @('--query-compute-apps=pid,process_name,used_memory','--format=csv,noheader')
    Save 'nvidia-smi-apps.txt' $r2.Output
    Note ("nvidia-smi apps: " + $(if ($r2.Timeout) { 'TIMEOUT' } else { ($r2.Output -split "`r?`n" | Where-Object { $_ } | Select-Object -Skip 1) -join '; ' }))
} else {
    Note 'nvidia-smi: not on PATH'
}
Note ''

# ---------------------------------------------------------------- 2. device state
$devs = Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue
$lines = foreach ($d in $devs) {
    $pc = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction SilentlyContinue).Data
    $dv = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction SilentlyContinue).Data
    [pscustomobject]@{ Name = $d.FriendlyName; Status = $d.Status; Problem = $d.Problem; ProblemCode = $pc; Driver = $dv; InstanceId = $d.InstanceId }
}
Save 'display-devices.txt' ($lines | Format-List | Out-String)
foreach ($l in $lines) {
    Note ("display: {0}  Status={1}  Problem={2}  ProblemCode={3}  Driver={4}" -f $l.Name, $l.Status, $l.Problem, $l.ProblemCode, $l.Driver)
}
Note ''

# ---------------------------------------------------------------- 3. session health
$proc = 'dwm', 'explorer', 'winlogon'
foreach ($n in $proc) {
    $p = Get-Process -Name $n -ErrorAction SilentlyContinue
    if ($p) { Note ("proc: {0} pid={1} Responding={2} WS={3}MB" -f $n, $p[0].Id, $p[0].Responding, [math]::Round($p[0].WorkingSet64 / 1MB)) }
}
Note ''

# ---------------------------------------------------------------- 4. power / the trigger
$pr = & powercfg /requests 2>&1 | Out-String
Save 'powercfg-requests.txt' $pr
Note ('powercfg /requests: ' + $(if ($pr -match '(?m)^\S') { 'saved' } else { 'empty' }))

# ASPM is a power-plan setting, not a value under Services\pci - the old read was
# always empty (every capture printed 'ASPM='). Index: 0=off 1=moderate 2=maximum.
$aspmRaw = (& powercfg /q SCHEME_CURRENT SUB_PCIEXPRESS ASPM 2>&1 | Out-String)
Save 'aspm.txt' $aspmRaw
$acIdx = $null; $dcIdx = $null
if ($aspmRaw -match 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)') { $acIdx = [Convert]::ToInt32($Matches[1], 16) }
if ($aspmRaw -match 'Current DC Power Setting Index:\s*0x([0-9a-fA-F]+)') { $dcIdx = [Convert]::ToInt32($Matches[1], 16) }
$aspmTxt = if ($null -ne $acIdx) { "AC=$acIdx DC=$dcIdx (0=off 1=moderate 2=maximum)" } else { 'unreadable' }
Note ("pci ASPM: $aspmTxt  HiberbootEnabled=" + (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -ErrorAction SilentlyContinue).HiberbootEnabled + "  hiberfil=" + (Test-Path 'C:\hiberfil.sys'))
Note ''

# ---------------------------------------------------------------- 5. events: last 2h
$since = (Get-Date).AddHours(-2)
$queries = @(
    @{ Name = 'dxgkrnl.txt';     Provider = 'Microsoft-Windows-DxgKrnl' }
    @{ Name = 'nvlddmkm.txt';    Provider = 'nvlddmkm' }
    @{ Name = 'livekernel.txt';  Provider = 'Microsoft-Windows-WER-Diag' }
    @{ Name = 'kernelpower.txt'; Provider = 'Microsoft-Windows-Kernel-Power' }
)
foreach ($q in $queries) {
    $ev = Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since; ProviderName = $q.Provider } -ErrorAction SilentlyContinue
    Save $q.Name (($ev | Select-Object TimeCreated, Id, LevelDisplayName, Message | Format-List | Out-String))
    Note ("events {0,-16} {1}" -f ($q.Provider), $(if ($ev) { "$($ev.Count) in last 2h" } else { '0' }))
}
Note ''

# ---------------------------------------------------------------- 6. the dumps (one-shot!)
$lke = Join-Path $env:SystemRoot 'LiveKernelReports'
$dumps = Get-ChildItem -Path $lke -Recurse -Filter *.dmp -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 5
$dumpDir = Join-Path $out 'dumps'
if ($dumps) {
    New-Item -ItemType Directory -Force -Path $dumpDir | Out-Null
    foreach ($d in $dumps) {
        try { Copy-Item -LiteralPath $d.FullName -Destination $dumpDir -Force; Note ("copied dump: {0}  {1:yyyy-MM-dd HH:mm}  {2} MB" -f $d.Name, $d.LastWriteTime, [math]::Round($d.Length / 1MB)) }
        catch { Note "could not copy $($d.Name): $($_.Exception.Message)" }
    }
} else { Note 'no LiveKernelReports dumps found' }
Note ''

# ---------------------------------------------------------------- 7. topology
$mon = Get-PnpDevice -Class Monitor -PresentOnly -ErrorAction SilentlyContinue | ForEach-Object {
    $parent = (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue).Data
    [pscustomobject]@{ Monitor = $_.FriendlyName; OnAdapter = (Get-PnpDevice -InstanceId $parent -ErrorAction SilentlyContinue).FriendlyName }
}
Save 'topology.txt' ($mon | Format-Table -AutoSize | Out-String)
foreach ($m in $mon) { Note ("display path: {0}  <-  {1}" -f $m.Monitor, $m.OnAdapter) }

Save 'summary.txt' ($summary -join "`r`n")
Write-Host ''
Write-Host "captured -> $out" -ForegroundColor Cyan
if ($Label) {
    Write-Host "$Label capture - the PCIe link width/gen in nvidia-smi.txt is the baseline to compare a post-hang width against." -ForegroundColor Yellow
} else {
    Write-Host 'Now run fix\restart-gpu.ps1 (or Ctrl+Alt+Shift+G). Do not reboot before the dump is copied off.' -ForegroundColor Yellow
}
