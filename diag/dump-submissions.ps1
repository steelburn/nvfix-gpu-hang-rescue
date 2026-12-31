# WER retries failed uploads. Group LiveKernelEvent reports by the dump file they attach.
$wer = Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='Windows Error Reporting'; Id=1001} -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'LiveKernelEvent' }

$rows = foreach ($e in $wer) {
    $code = if ($e.Message -match 'P1:\s*(\w+)') { $Matches[1] } else { '?' }
    $dmp  = if ($e.Message -match '(WATCHDOG[^^\\]*?\.dmp)') { $Matches[1] } else { '(no dump)' }
    [pscustomobject]@{ Event = $e.TimeCreated; Code = $code; Dump = $dmp }
}

Write-Output "=== distinct dump files referenced (code | dump | #reports | first | last) ==="
$rows | Group-Object Dump | Sort-Object Name | ForEach-Object {
    $g = $_.Group
    $codes = ($g | Group-Object Code | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ','
    "{0,-34} n={1,4}  {2:MM-dd HH:mm} .. {3:MM-dd HH:mm}  [{4}]" -f $_.Name, $_.Count, ($g | Sort-Object Event)[0].Event, ($g | Sort-Object Event)[-1].Event, $codes
}

Write-Output ""
Write-Output "=== distinct dumps per code ==="
$rows | Group-Object Code | Sort-Object Name | ForEach-Object {
    $d = ($_.Group | Group-Object Dump | Measure-Object).Count
    "code 0x{0}: {1} reports, {2} distinct dumps" -f $_.Name, $_.Count, $d
}
