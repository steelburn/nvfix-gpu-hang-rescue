# Application-log forensics around each freeze + what landed around the 8/25 onset
$freezes = @(
    '2026-08-25 18:44:38','2026-08-29 13:32:01','2026-09-13 06:46:47','2026-10-08 17:31:06',
    '2026-10-13 05:08:58','2026-10-31 17:13:04','2026-11-01 14:19:56','2026-12-25 20:20:24'
) | ForEach-Object { [datetime]::ParseExact($_, 'yyyy-MM-dd HH:mm:ss', $null) }

$app = Get-WinEvent -FilterHashtable @{LogName='Application'} -ErrorAction SilentlyContinue | Sort-Object TimeCreated
Write-Output "Application log spans $($app[0].TimeCreated) .. $($app[-1].TimeCreated) ($($app.Count) events)"
Write-Output ""

foreach ($f in $freezes) {
    Write-Output "===== freeze $f : Application log in the 20 min before ====="
    $w = $app | Where-Object { $_.TimeCreated -ge $f.AddMinutes(-20) -and $_.TimeCreated -le $f.AddSeconds(-1) }
    if (-not $w) { Write-Output "  (silent)" }
    foreach ($e in $w) {
        $m = ($e.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 140) { $m = $m.Substring(0,140) }
        Write-Output ("  {0:HH:mm:ss} {1} [{2}] {3}" -f $e.TimeCreated, $e.ProviderName, $e.Id, $m)
    }
    Write-Output ""
}

Write-Output "===== Application errors/hangs in the whole period (aggregated) ====="
$app | Where-Object { $_.LevelDisplayName -in 'Error','Critical' -or $_.Id -in 1000,1001,1002 } |
    Group-Object ProviderName,Id | Sort-Object Count -Descending | Select-Object -First 15 |
    ForEach-Object { "{0,4}  {1}" -f $_.Count, $_.Name }
