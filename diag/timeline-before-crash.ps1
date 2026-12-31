# Freeze forensics: Event 6008 carries the real "previous shutdown" time. Look 30 min before THAT.
$noisy = 'Microsoft-Windows-Kernel-Boot','Microsoft-Windows-Kernel-General','Microsoft-Windows-Kernel-PnP',
         'Microsoft-Windows-DeviceSetupManager','Microsoft-Windows-Ntfs','Microsoft-Windows-Kernel-Processor-Power',
         'Microsoft-Windows-HAL','Microsoft-Windows-Winlogon','Microsoft-Windows-Eventlog',
         'Microsoft-Windows-Kernel-EventTracing','Service Control Manager','Microsoft-Windows-DistributedCOM',
         'Microsoft-Windows-WindowsUpdateClient','Microsoft-Windows-Kernel-StoreMgr','Microsoft-Windows-DeviceGuard',
         'Microsoft-Windows-Kernel-LiveDump','Microsoft-Windows-Kernel-Power','Microsoft-Windows-Hyper-V-VmSwitch',
         'VfpExt','Netwaw16','MEIx64','Microsoft-Windows-Time-Service','Microsoft-Windows-DHCP-Client',
         'Microsoft-Windows-IsolatedUserMode','Microsoft-Windows-Kernel-ShimEngine','Microsoft-Windows-FilterManager',
         'Microsoft-Windows-Kernel-Resource','Microsoft-Windows-Hyper-V-Hypervisor','Microsoft-Windows-Hyper-V-Worker',
         'Microsoft-Windows-Hyper-V-VID','Microsoft-Windows-Kernel-Process','Microsoft-Windows-Kernel-IO',
         'Microsoft-Windows-Kernel-File','Microsoft-Windows-Kernel-Registry','Microsoft-Windows-Kernel-Memory'

$all = Get-WinEvent -FilterHashtable @{LogName='System'} -ErrorAction SilentlyContinue | Sort-Object TimeCreated

function Parse-ShutdownTime([string]$msg) {
    if ($msg -match '(\d{1,2}):(\d{2}):(\d{2})\s*([AaPp][Mm])?\D+(\d{1,2})\D+(\d{1,2})\D+(\d{4})') {
        $h = [int]$Matches[1]; $mi = [int]$Matches[2]; $s = [int]$Matches[3]
        if ($Matches[4]) {
            $ap = $Matches[4].ToUpper()
            if ($ap -eq 'PM' -and $h -lt 12) { $h += 12 }
            if ($ap -eq 'AM' -and $h -eq 12) { $h = 0 }
        }
        return Get-Date -Year ([int]$Matches[7]) -Month ([int]$Matches[5]) -Day ([int]$Matches[6]) `
                         -Hour $h -Minute $mi -Second $s
    }
    return $null
}

Write-Output "=== Kernel-Power 41 detail (PowerButtonTimestamp tells us if the user held the power button) ==="
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=41} -ErrorAction SilentlyContinue |
    Sort-Object TimeCreated | ForEach-Object {
        '{0}  BugcheckCode={1}  PowerButtonTs={2}  BootAppStatus={3}' -f $_.TimeCreated, $_.Properties[0].Value, $_.Properties[2].Value, $_.Properties[4].Value
    }
Write-Output ""

$un = Get-WinEvent -FilterHashtable @{LogName='System'; Id=6008} -ErrorAction SilentlyContinue | Sort-Object TimeCreated
Write-Output "=== $($un.Count) unexpected shutdowns: context 30 min before the freeze ==="
Write-Output ""
foreach ($u in $un) {
    $freeze = Parse-ShutdownTime $u.Message
    if (-not $freeze) { Write-Output "!! could not parse: $($u.Message)"; continue }
    Write-Output "===== FREEZE @ $freeze   (log restarted $(($u.TimeCreated - $freeze).TotalMinutes.ToString('0')) min later) ====="
    $before = $all | Where-Object { $_.TimeCreated -lt $freeze.AddSeconds(-1) -and $_.TimeCreated -gt $freeze.AddMinutes(-30) }
    $before = $before | Where-Object { $noisy -notcontains $_.ProviderName }
    if (-not $before) { Write-Output "  (nothing non-boot-noise in the 30 min before - log went silent)" }
    foreach ($e in ($before | Select-Object -Last 18)) {
        $m = ($e.Message -replace '\s+', ' ').Trim(); if ($m.Length -gt 130) { $m = $m.Substring(0,130) }
        Write-Output ("  {0:HH:mm:ss} {1} [{2}] {3}" -f $e.TimeCreated, $e.ProviderName, $e.Id, $m)
    }
    Write-Output ""
}
