# LiveKernelEvent breakdown by day x code, plus context around a periodic baseline event
$wer = Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='Windows Error Reporting'; Id=1001} -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'LiveKernelEvent' }

$rows = $wer | ForEach-Object {
    $code = if ($_.Message -match 'P1:\s*(\w+)') { $Matches[1] } else { '?' }
    [pscustomobject]@{ Day = $_.TimeCreated.ToString('MM-dd'); Code = $code; Time = $_.TimeCreated }
}

Write-Output "=== day x code matrix ==="
$rows | Group-Object Day | Sort-Object Name | ForEach-Object {
    $g = $_.Group | Group-Object Code | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }
    "{0}  total={1,4}   {2}" -f $_.Name, $_.Count, ($g -join '  ')
}

Write-Output ""
Write-Output "=== context around a baseline pair (2026-12-07 00:45:21) +/- 90s ==="
$t = Get-Date '2026-12-07 00:45:21'
foreach ($log in 'System','Application') {
    $e = Get-WinEvent -FilterHashtable @{LogName=$log; StartTime=$t.AddSeconds(-90); EndTime=$t.AddSeconds(90)} -ErrorAction SilentlyContinue | Sort-Object TimeCreated
    foreach ($x in $e) {
        $m = ($x.Message -replace '\s+',' ').Trim(); if ($m.Length -gt 120) { $m = $m.Substring(0,120) }
        "{0:HH:mm:ss} [{1}] {2} [{3}] {4}" -f $x.TimeCreated, $log.Substring(0,3), $x.ProviderName, $x.Id, $m
    }
}

Write-Output ""
Write-Output "=== gaps between consecutive baseline events on 12/07 ==="
$d7 = $rows | Where-Object { $_.Day -eq '12-07' -and $_.Code -eq '1b8' } | Sort-Object Time
for ($i = 1; $i -lt $d7.Count; $i++) {
    "{0:HH:mm:ss}  gap={1}" -f $d7[$i].Time, ($d7[$i].Time - $d7[$i-1].Time).ToString('hh\:mm\:ss')
}
