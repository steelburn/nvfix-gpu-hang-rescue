# What changed between 2026-08-20 and 2026-12-28? OS build, updates, drivers.
Write-Output "=== OS build history (Kernel-General / Setup) ==="
Get-WinEvent -FilterHashtable @{LogName='Setup'; StartTime='2026-08-01'} -ErrorAction SilentlyContinue |
    Sort-Object TimeCreated | ForEach-Object {
        $m = ($_.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 120) { $m = $m.Substring(0,120) }
        "{0:yyyy-MM-dd HH:mm}  [{1}] {2}  {3}" -f $_.TimeCreated, $_.Id, $_.ProviderName, $m
    } | Select-Object -Last 25

Write-Output ""
Write-Output "=== Windows Update installs (System log, WindowsUpdateClient 19/20/43) ==="
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WindowsUpdateClient'; StartTime='2026-08-01'} -ErrorAction SilentlyContinue |
    Sort-Object TimeCreated | ForEach-Object {
        $m = ($_.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 130) { $m = $m.Substring(0,130) }
        "{0:yyyy-MM-dd HH:mm}  [{1}] {2}" -f $_.TimeCreated, $_.Id, $m
    } | Select-Object -Last 40

Write-Output ""
Write-Output "=== Programs installed since 2026-11-01 (registry InstallDate) ==="
$paths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty $paths -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -and $_.InstallDate -and $_.InstallDate -ge '20261101' } |
    Sort-Object InstallDate | ForEach-Object { "{0}  {1,-45} {2}" -f $_.InstallDate, $_.DisplayName, $_.DisplayVersion }
