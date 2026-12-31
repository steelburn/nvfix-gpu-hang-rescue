# nvlddmkm event summary: which days, which IDs, and the raw content of one sample
$evts = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='nvlddmkm'} -ErrorAction SilentlyContinue
Write-Output "total nvlddmkm events: $($evts.Count)"
Write-Output "--- events per day / id ---"
$evts | Group-Object { $_.TimeCreated.ToString('yyyy-MM-dd') + ' id=' + $_.Id } | Sort-Object Name |
    ForEach-Object { "{0,4}  {1}" -f $_.Count, $_.Name }
Write-Output ""
Write-Output "--- distinct IDs ---"
$evts | Group-Object Id | ForEach-Object { "id=$($_.Name) count=$($_.Count)" }
Write-Output ""
Write-Output "--- raw XML of newest event ---"
($evts | Select-Object -First 1).ToXml()
Write-Output ""
Write-Output "--- Display provider (TDR) events ---"
$d = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Display'} -ErrorAction SilentlyContinue
if ($d) { $d | ForEach-Object { '{0} id={1} {2}' -f $_.TimeCreated, $_.Id, (($_.Message -replace '\s+',' ')) } } else { Write-Output "(none)" }
