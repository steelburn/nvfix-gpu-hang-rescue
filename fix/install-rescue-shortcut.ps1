#requires -Version 5.1
<#
.SYNOPSIS
    One-click, no-UAC recovery for a hung RTX: installs an elevated on-demand
    scheduled task plus a desktop shortcut ("Restart GPU (NVFix)") with a hotkey.

.DESCRIPTION
    The RTX hangs while the kernel stays alive (the Intel iGPU display keeps
    working), so the card can be reset from the running session. Resetting a
    device needs Administrators - and a UAC prompt is exactly what cannot be
    relied on while the GPU is wedged, so the task is registered to run as
    SYSTEM (session 0, no prompt, no window) and its DACL is relaxed so a
    normal user can start it.

    Shortcut  ->  schtasks /run /tn NVFix-RestartGPU
    Hotkey    ->  Ctrl+Alt+Shift+G
    Log       ->  %ProgramData%\nvfix\restart-gpu.log

.PARAMETER Uninstall
    Removes the task and the desktop shortcut.

.EXAMPLE
    .\install-rescue-shortcut.ps1
    .\install-rescue-shortcut.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [string]$TaskName  = 'NVFix-RestartGPU',
    [string]$Hotkey    = 'CTRL+ALT+SHIFT+G',
    [string]$ShortcutName = 'Restart GPU (NVFix).lnk'
)

$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Error 'Run this elevated (Administrator).'; exit 2 }

$desktop  = [Environment]::GetFolderPath('Desktop')
$shortcut = Join-Path $desktop $ShortcutName
$logDir   = Join-Path $env:ProgramData 'nvfix'
$logPath  = Join-Path $logDir 'restart-gpu.log'

# The second task: the stronger rung the tray's "Force off bus + sleep" button fires.
$sleepTask = 'NVFix-SleepRepost'

function Remove-Shortcut {
    if (Test-Path -LiteralPath $shortcut) { Remove-Item -LiteralPath $shortcut -Force; "removed shortcut: $shortcut" }
    else { "shortcut not present: $shortcut" }
}

# ------------------------------------------------------------------ uninstall
if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    "removed task: $TaskName"
    Unregister-ScheduledTask -TaskName $sleepTask -Confirm:$false -ErrorAction SilentlyContinue
    "removed task: $sleepTask"
    Remove-Shortcut
    exit 0
}

# ------------------------------------------------------------------ install
$target = Join-Path $PSScriptRoot 'restart-gpu.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "not found: $target"; exit 1 }
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$argLine = @(
    '-NoProfile'
    '-ExecutionPolicy Bypass'
    "-File `"$target`""
    "-LogPath `"$logPath`""
) -join ' '

$action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argLine
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew `
                -Hidden -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings `
    -Description 'Reset the NVIDIA GPU in place (no reboot). Companion to GPU-HANG-INVESTIGATION.md.' `
    -Force | Out-Null
"registered task: $TaskName"

# ------------------------------------------------- the stronger rung, same no-UAC path
# 2027-01-01: a bare sleep only re-posts a card that is already OFF the bus, so this task
# runs the script with -ForceOffBus: pnputil /remove-device on the 10DE node, confirm it
# is gone, then S3 -> resume. Started by the tray's "Force off bus + sleep" button.
$sleepScript = Join-Path $PSScriptRoot '..\diag\sleep-repost.ps1'
if (-not (Test-Path -LiteralPath $sleepScript)) { Write-Error "not found: $sleepScript"; exit 1 }

$sleepArgLine = @(
    '-NoProfile'
    '-ExecutionPolicy Bypass'
    "-File `"$sleepScript`""
    '-ForceOffBus'
) -join ' '

$sleepAction   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $sleepArgLine
$sleepSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                 -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew `
                 -Hidden -StartWhenAvailable
Register-ScheduledTask -TaskName $sleepTask -Action $sleepAction -Principal $principal -Settings $sleepSettings `
    -Description 'Take the NVIDIA node off the bus, then S3 -> resume (no reboot). Companion to GPU-HANG-INVESTIGATION.md.' `
    -Force | Out-Null
"registered task: $sleepTask"

# Relax the task DACLs so a non-elevated user can start them (needed: UAC may not render while the GPU is hung).
# NB: the loop variable must NOT be $taskName - PowerShell variables are case-insensitive, so
# it would overwrite $TaskName and the shortcut built below would fire the sleep task.
foreach ($tName in @($TaskName, $sleepTask)) {
try {
    $sched = New-Object -ComObject Schedule.Service
    $sched.Connect()
    $task = $sched.GetFolder('\').GetTask($tName)
    $sddl = $task.GetSecurityDescriptor(0x7)
    if ($sddl -notmatch ';;;BU\)') {
        $new = $sddl -replace '^(O:[^G]*G:[^D]*D:)', '$1(A;;FA;;;BU)'
        $task.SetSecurityDescriptor($new, 0)
        'DACL: granted BUILTIN\Users the right to run the task'
    } else {
        'DACL: already granted'
    }
} catch {
    Write-Warning "could not relax the DACL of $tName ($($_.Exception.Message)). If the shortcut or the tray button says 'Access is denied', start it from an elevated prompt."
}
}

# ------------------------------------------------------------------ shortcut
if (Test-Path -LiteralPath $shortcut) { Remove-Item -LiteralPath $shortcut -Force }
$sh = New-Object -ComObject WScript.Shell
$sc = $sh.CreateShortcut($shortcut)
$sc.TargetPath       = "$env:SystemRoot\System32\schtasks.exe"
$sc.Arguments        = "/run /tn `"$TaskName`""
$sc.Description      = 'Reset the NVIDIA GPU without rebooting'
$sc.IconLocation     = "$env:SystemRoot\System32\shell32.dll,238"
$sc.WindowStyle      = 7   # minimised: schtasks only flashes a console for a moment
$sc.Hotkey           = $Hotkey
$sc.Save()
"created shortcut: $shortcut  (hotkey $Hotkey)"

@"
Rescue how-to
=============
When the RTX displays (X300 / PHL 328P6V) go dark, the LG TV on the Intel iGPU
normally still works - move the mouse and look at the TV.

  1. Win+Ctrl+Shift+B ................ restart the display driver
  2. Ctrl+Alt+Shift+G ................ or double-click 'Restart GPU (NVFix)'
                                       (runs $TaskName, no UAC prompt)
  3. read the result in $logPath
  4. still dead? Sleep -> resume. Reboot last.

Test it once now, while healthy. Uninstall with:
  .\install-rescue-shortcut.ps1 -Uninstall

The tray icon + rescue panel are a separate per-user install (no elevation):
  powershell -ExecutionPolicy Bypass -File .\install-nvfix-exe.ps1
  powershell -ExecutionPolicy Bypass -File .\install-nvfix-exe.ps1 -Uninstall
"@
