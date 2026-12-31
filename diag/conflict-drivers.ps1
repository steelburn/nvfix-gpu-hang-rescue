# Which third-party kernel drivers are actually resident, and are VNC screen hooks injected?
Write-Output "=== ASRock / ENE RGB services ==="
Get-CimInstance Win32_Service |
    Where-Object { $_.Name -match '^(Asr|ENE|RGB|Polychrome|AppShop)' -or $_.PathName -match 'ASRRGBLED|Polychrome|ENE_DRAM|AppShop' } |
    Select-Object Name, State, StartMode, PathName | Format-Table -AutoSize -Wrap | Out-String -Width 200

Write-Output "=== Third-party kernel drivers loaded (non-Microsoft) ==="
$mods = Get-CimInstance Win32_SystemDriver | Where-Object { $_.State -eq 'Running' }
$sig = @{}
foreach ($m in $mods) {
    $p = Join-Path 'C:\Windows\System32\drivers' $m.PathName
    if (Test-Path $p) {
        $g = (Get-AuthenticodeSignature $p -ErrorAction SilentlyContinue).SignerCertificate.Subject
        if ($g -and $g -notmatch 'Microsoft') {
            "{0,-28} {1}" -f $m.Name, ($g -replace '^CN=([^,]+).*', '$1')
        }
    }
}

Write-Output ""
Write-Output "=== VNC screen hooks injected into display path? ==="
foreach ($n in 'dwm','explorer','tvnserver','hookldr','LogonUI') {
    Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
        $hits = @()
        try   { $hits = $_.Modules | Where-Object { $_.ModuleName -match 'screenhooks|hookldr|vnchooks' } | ForEach-Object { $_.ModuleName } } catch { }
        "{0,-10} pid={1,-7} hooks={2}" -f $_.ProcessName, $_.Id, ($hits -join ',')
    }
}
