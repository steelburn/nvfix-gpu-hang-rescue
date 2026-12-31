#requires -Version 5.1
<#
.SYNOPSIS
    Install the native NVFix tray + rescue panel (Rust build).

.DESCRIPTION
    Copies rust\nvfix-tray\target\release\nvfix-tray.exe to bin\nvfix-tray.exe, stops any
    running instance, points the per-user Run entry at the exe and starts it. No elevation:
    it writes HKCU only. This is the only tray/panel installer - the PowerShell pair
    (nvfix-tray.ps1, gpu-rescue-panel.ps1, install-tray.ps1) has been deleted.

    The exe shows both the tray icon and the always-on-top rescue panel on the display that
    is not driven by the RTX. The actual GPU reset still goes through the SYSTEM task
    NVFix-RestartGPU (fix\install-rescue-shortcut.ps1), so nothing here needs admin.

.PARAMETER Uninstall
    Stop the tray and remove the Run entry (the SYSTEM reset task is left alone).

.PARAMETER NoStart
    Install the Run entry but do not launch it now.

.PARAMETER NoBuild
    Fail instead of building when the exe is missing or older than the sources.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File fix\install-nvfix-exe.ps1
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [switch]$NoStart,
    [switch]$NoBuild
)

$ErrorActionPreference = 'Stop'
$root    = Split-Path -Parent $PSScriptRoot
$runKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$value   = 'NVFix-Tray'
$legacy  = 'NVFix-RescuePanel'
$srcExe  = Join-Path $root 'rust\nvfix-tray\target\release\nvfix-tray.exe'
$dstDir  = Join-Path $root 'bin'
$dstExe  = Join-Path $dstDir 'nvfix-tray.exe'

function Stop-Instances {
    Get-Process -Name 'nvfix-tray' -ErrorAction SilentlyContinue | ForEach-Object {
        "stopping nvfix-tray pid $($_.Id)"
        $_ | Stop-Process -Force -ErrorAction SilentlyContinue
    }
}

if ($Uninstall) {
    Stop-Instances
    if (Test-Path $runKey) {
        Remove-ItemProperty -Path $runKey -Name $value -ErrorAction SilentlyContinue
    }
    "removed Run entry '$value'"
    "note: the SYSTEM reset task NVFix-RestartGPU is untouched; remove it with fix\install-rescue-shortcut.ps1 -Uninstall"
    return
}

# --- make sure the exe is current -----------------------------------------------------
$needBuild = $true
if (Test-Path $srcExe) {
    $exeTime = (Get-Item $srcExe).LastWriteTime
    $newest  = (Get-ChildItem (Join-Path $root 'rust\nvfix-tray\src') -Filter *.rs |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
    $cargo   = (Get-Item (Join-Path $root 'rust\nvfix-tray\Cargo.toml')).LastWriteTime
    if ($newest) { $newest = @($newest, $cargo) | Sort-Object -Descending | Select-Object -First 1 }
    $needBuild = $exeTime -lt $newest
}
if ($needBuild) {
    if ($NoBuild) { throw "exe missing or stale: $srcExe (run cargo build --release)" }
    "building (cargo build --offline --release)..."
    Push-Location $root
    try {
        cargo build --offline --release --manifest-path rust\nvfix-tray\Cargo.toml --message-format short
        if ($LASTEXITCODE -ne 0) { throw 'cargo build failed' }
    } finally { Pop-Location }
}

if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Path $dstDir | Out-Null }
Stop-Instances
Start-Sleep -Milliseconds 500
Copy-Item -LiteralPath $srcExe -Destination $dstExe -Force
"installed: $dstExe ($((Get-Item $dstExe).Length) bytes, $((Get-Item $dstExe).VersionInfo.FileVersion))"

# --- autostart -------------------------------------------------------------------------
if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
Set-ItemProperty -Path $runKey -Name $value -Value ('"{0}"' -f $dstExe)
"Run\$value = `"$dstExe`""
if (Get-ItemProperty -Path $runKey -Name $legacy -ErrorAction SilentlyContinue) {
    Remove-ItemProperty -Path $runKey -Name $legacy -ErrorAction SilentlyContinue
    "removed legacy Run\$legacy (the exe shows the panel itself)"
}

if (-not $NoStart) {
    Start-Process -FilePath $dstExe
    Start-Sleep -Seconds 3
    $p = Get-Process -Name 'nvfix-tray' -ErrorAction SilentlyContinue
    if ($p) { "started: pid $($p.Id -join ', ')" } else { throw 'the exe exited immediately - check %LOCALAPPDATA%\nvfix\tray.log' }
    "verify with: powershell -ExecutionPolicy Bypass -File diag\rust-panel-probe.ps1"
}
