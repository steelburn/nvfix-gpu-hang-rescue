#requires -Version 5.1
<#
.SYNOPSIS
    Try to bring a "GPU is lost" (fallen off the PCIe bus) card back without a reboot.

.DESCRIPTION
    Run elevated AFTER a hang where nvidia-smi says 'GPU is lost' / the display device shows
    CM_PROB_PHANTOM. Order of attempts:
      1. pnputil /scan-devices        - ask PnP to re-enumerate the whole bus
      2. pnputil /restart-device on the PCIe root port the card sits behind
      3. report what the device looks like now, and whether nvidia-smi answers

    Everything is appended to diag\hang-captures\recover-<stamp>.txt so the result is evidence,
    not just a console scroll.
#>
param([string]$OutDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'diag\hang-captures'))

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$log = Join-Path $OutDir ("recover-$stamp.txt")
$script:lines = New-Object System.Collections.Generic.List[string]

function Say {
    param([string]$m = '')
    $script:lines.Add($m)
    Write-Host $m
    Set-Content -LiteralPath $log -Value $script:lines -Encoding UTF8
}

function Probe {
    param([string]$tag)
    Say "--- $tag"
    $dev = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue
    foreach ($d in $dev) {
        Say ("    {0,-46} Status={1} Problem={2}" -f $d.FriendlyName, $d.Status, $d.Problem)
    }
    $o = & nvidia-smi -L 2>&1 | Out-String
    Say ("    nvidia-smi -L: exit={0} :: {1}" -f $LASTEXITCODE, ($o -replace '\s+', ' ').Trim())
}

Say "recover-after-loss $stamp"
Say ("user={0} computer={1}" -f $env:USERNAME, $env:COMPUTERNAME)
Probe 'before'

# --- 1. rescan the bus ---------------------------------------------------------------
Say ''
Say '[1] pnputil /scan-devices'
$o = & pnputil.exe /scan-devices 2>&1 | Out-String
Say (($o -replace '\r', '') -replace '\n', "`n    ")
Start-Sleep -Seconds 6
Probe 'after scan-devices'

# is the card back as a live device?
$live = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
    Where-Object { $_.FriendlyName -match 'NVIDIA' -and $_.Status -ne 'Unknown' }
if ($live) {
    Say ''
    Say 'CARD IS BACK on the bus.'
    $o = & nvidia-smi 2>&1 | Select-Object -First 8 | Out-String
    Say (($o -replace '\r', '') -replace '\n', "`n    ")
    exit 0
}

# --- 2. restart the PCIe root port carrying the card ---------------------------------
Say ''
Say '[2] PCIe root port of the NVIDIA device'
$nv = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue |
    Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
if (-not $nv) {
    Say '    no NVIDIA display device present at all - nothing to restart behind'
} else {
    Say ("    card instance: {0}  Status={1}" -f $nv.InstanceId, $nv.Status)
    # The parent is a PCI Express Root Port. Asked of the phantom device itself via
    # DEVPKEY_Device_Parent - a Win32 substring match never resolves this.
    $parentId = $null
    $pp = Get-PnpDeviceProperty -InstanceId $nv.InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue
    if ($pp -and $pp.Data) { $parentId = [string]$pp.Data }
    if (-not $parentId) {
        Say '    DEVPKEY_Device_Parent unavailable on the phantom device'
    } else {
        Say ("    root port: {0}" -f $parentId)
        $o = & pnputil.exe /restart-device "$parentId" 2>&1 | Out-String
        Say (($o -replace '\r', '') -replace '\n', "`n    ")
        Start-Sleep -Seconds 8
        Probe 'after root-port restart'
    }
}

Say ''
Say 'RESULT'
$final = & nvidia-smi -L 2>&1 | Out-String
if ($LASTEXITCODE -eq 0) {
    Say '  RECOVERED without a reboot.'
} else {
    Say ("  NOT recovered :: {0}" -f ($final -replace '\s+', ' ').Trim())
    Say '  next: Sleep -> resume (re-post the link), then reboot as the last resort.'
}
Say ("log: {0}" -f $log)
