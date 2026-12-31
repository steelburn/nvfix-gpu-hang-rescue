<#
.SYNOPSIS
    Phase 0 fixes for the NVIDIA RTX 5060 Ti hangs. Reversible.

.DESCRIPTION
    Two changes, both reversible with -Revert:
      1. PCI Express link state power management (ASPM): Moderate -> Off
         (the freeze pattern - idle/display-off, GPU unrecoverable, 0x141 hardware error -
          is consistent with a link power-transition hang)
      2. Fast Startup (HiberbootEnabled): 1 -> 0
         (freeze #1 happened during a restart; hiberboot is left off, hibernation itself is untouched)

    Needs an elevated PowerShell. Does NOT change the NVIDIA control-panel power mode -
    that one you have to set by hand (Manage 3D settings -> Power management mode ->
    Prefer maximum performance).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File fix\apply-safe-fixes.ps1
    powershell -ExecutionPolicy Bypass -File fix\apply-safe-fixes.ps1 -Revert
#>
[CmdletBinding()]
param([switch]$Revert)

$ErrorActionPreference = 'Stop'

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
        throw 'Run this from an elevated PowerShell (Run as administrator).'
    }
}

function Get-AspmCurrent {
    (powercfg /q SCHEME_CURRENT SUB_PCIEXPRESS ASPM | Select-String 'Current AC Power Setting Index').ToString().Trim()
}

Assert-Admin

$powerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
$before = Get-ItemProperty $powerKey -Name HiberbootEnabled -ErrorAction SilentlyContinue

Write-Output "== before =="
Write-Output ("  ASPM (AC):        " + (Get-AspmCurrent))
Write-Output ("  HiberbootEnabled: " + $(if ($null -ne $before.HiberbootEnabled) { $before.HiberbootEnabled } else { '(not set)' }))

if ($Revert) {
    Write-Output "`n== reverting =="
    powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 1   # 1 = Moderate power savings (the value found)
    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 2   # 2 = Maximum power savings (the value found)
    powercfg /setactive SCHEME_CURRENT
    Set-ItemProperty $powerKey -Name HiberbootEnabled -Value 1 -Type DWord
} else {
    Write-Output "`n== applying =="
    powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0   # 0 = Off
    powercfg /setdcvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0
    powercfg /setactive SCHEME_CURRENT
    Set-ItemProperty $powerKey -Name HiberbootEnabled -Value 0 -Type DWord
}

Write-Output "`n== after =="
Write-Output ("  ASPM (AC):        " + (Get-AspmCurrent))
Write-Output ("  HiberbootEnabled: " + (Get-ItemProperty $powerKey -Name HiberbootEnabled).HiberbootEnabled)
Write-Output "`nStill manual: NVIDIA Control Panel -> Manage 3D settings -> Power management mode -> Prefer maximum performance."
Write-Output "Then watch 7 days for new watchdog dumps:"
Write-Output "  Get-WinEvent -FilterHashtable @{LogName='Application';ProviderName='Windows Error Reporting';Id=1001} |"
Write-Output "    Where-Object { `$_.Message -match 'LiveKernelEvent' } |"
Write-Output "    ForEach-Object { if (`$_.Message -match 'P1:\s*(\w+)') { '{0} 0x{1}' -f `$_.TimeCreated, `$Matches[1] } } |"
Write-Output "    Sort-Object -Unique"
