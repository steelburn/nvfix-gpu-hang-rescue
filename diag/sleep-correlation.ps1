# Was the machine asleep / idle right before each freeze? Correlate sleep-wake events.
$freezes = @(
    '2026-08-25 18:44:38','2026-08-29 13:32:01','2026-09-13 06:46:47','2026-10-08 17:31:06',
    '2026-10-13 05:08:58','2026-10-31 17:13:04','2026-11-01 14:19:56','2026-12-25 20:20:24'
) | ForEach-Object { [datetime]::ParseExact($_, 'yyyy-MM-dd HH:mm:ss', $null) }

$sleepIds = 42,107,109,506,507,566,187,172,577,578,599
$ev = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'} -ErrorAction SilentlyContinue
$pt = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Power-Troubleshooter'} -ErrorAction SilentlyContinue

foreach ($f in $freezes) {
    Write-Output "===== freeze $f ====="
    $win = $ev | Where-Object { $_.TimeCreated -ge $f.AddHours(-8) -and $_.TimeCreated -le $f.AddSeconds(-1) }
    if (-not $win) { Write-Output "  no Kernel-Power events in the 8h before" }
    foreach ($e in ($win | Sort-Object TimeCreated)) {
        $m = ($e.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 110) { $m = $m.Substring(0,110) }
        Write-Output ("  {0:MM-dd HH:mm:ss}  KP[{1}]  {2}" -f $e.TimeCreated, $e.Id, $m)
    }
    $p = $pt | Where-Object { $_.TimeCreated -ge $f.AddHours(-8) -and $_.TimeCreated -le $f.AddSeconds(-1) }
    foreach ($e in ($p | Sort-Object TimeCreated)) {
        $m = ($e.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 150) { $m = $m.Substring(0,150) }
        Write-Output ("  {0:MM-dd HH:mm:ss}  PowerTroubleshooter[{1}]  {2}" -f $e.TimeCreated, $e.Id, $m)
    }
    Write-Output ""
}
