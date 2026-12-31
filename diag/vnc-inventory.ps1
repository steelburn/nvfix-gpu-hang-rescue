# What is the "VNC driver" and when did it land?
Write-Output "=== Driver store: display-related INF packages, newest first ==="
$drv = Get-CimInstance Win32_PnPSignedDriver | Where-Object { $_.DeviceClass -match 'Display|Monitor' -and $_.DeviceName }
$drv | Sort-Object DriverDate -Descending |
    ForEach-Object { '{0:yyyy-MM-dd}  {1,-45} {2,-25} {3}' -f $_.DriverDate, $_.DeviceName, $_.DriverProviderName, $_.DriverVersion }

Write-Output ""
Write-Output "=== Services matching VNC / virtual display / remote ==="
Get-CimInstance Win32_Service |
    Where-Object { $_.Name -match 'vnc|uvnc|tvn|mirror|idd|virtual|rustdesk|anydesk|teamviewer|parsec|displaylink' -or $_.DisplayName -match 'VNC|Mirror|Virtual Display|DisplayLink' } |
    Select-Object Name, DisplayName, StartMode, State, PathName |
    Format-Table -AutoSize -Wrap | Out-String -Width 200

Write-Output ""
Write-Output "=== Installed programs matching VNC / display / remote ==="
$paths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty $paths -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -match 'VNC|Virtual Display|Mirror|Idd|Parsec|DisplayLink|RustDesk|TightVNC|UltraVNC|RealVNC|Spacedesk' } |
    Select-Object DisplayName, DisplayVersion, Publisher, InstallDate, InstallLocation |
    Format-Table -AutoSize -Wrap | Out-String -Width 200

Write-Output ""
Write-Output "=== pnputil driver store entries matching vnc/idd/mirage/displaylink ==="
$out = & pnputil /enum-drivers 2>$null | Out-String
($out -split "`r?`n") | Where-Object { $_ -match 'vnc|idd|mirage|displaylink|virtual|oem\d+\.inf' } | Select-Object -First 60
