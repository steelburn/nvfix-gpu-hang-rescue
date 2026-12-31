# All WER LiveKernelEvent reports (GPU/dxgkrnl live dumps) grouped by day and code
$wer = Get-WinEvent -FilterHashtable @{LogName='Application'; ProviderName='Windows Error Reporting'; Id=1001} -ErrorAction SilentlyContinue
$lke = $wer | Where-Object { $_.Message -match 'LiveKernelEvent' }
Write-Output "WER 1001 total: $($wer.Count)   LiveKernelEvent: $($lke.Count)"
Write-Output ""
Write-Output "--- by day ---"
$lke | Group-Object { $_.TimeCreated.ToString('yyyy-MM-dd') } | Sort-Object Name | ForEach-Object { "{0,3}  {1}" -f $_.Count, $_.Name }
Write-Output ""
Write-Output "--- by code (P1) ---"
$lke | ForEach-Object {
    if ($_.Message -match 'P1:\s*(\w+)') { $Matches[1] } else { '?' }
} | Group-Object | Sort-Object Count -Descending | ForEach-Object { "{0,3}  {1}" -f $_.Count, $_.Name }
Write-Output ""
Write-Output "--- every LiveKernelEvent with timestamp + code, oldest first ---"
$lke | Sort-Object TimeCreated | ForEach-Object {
    $code = if ($_.Message -match 'P1:\s*(\w+)') { $Matches[1] } else { '?' }
    "{0:yyyy-MM-dd HH:mm:ss}  0x{1}" -f $_.TimeCreated, $code
}
Write-Output ""
Write-Output "--- other WER event names present ---"
$wer | ForEach-Object { if ($_.Message -match 'Event Name:\s*(\S+)') { $Matches[1] } } | Group-Object | Sort-Object Count -Descending | Select-Object -First 12 | ForEach-Object { "{0,5}  {1}" -f $_.Count, $_.Name }
