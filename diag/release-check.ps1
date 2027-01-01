# Version guard: the git tag, Cargo.toml, the built exe and (with -Release) the published asset must
# all report the same version. Written after v1.2.0 nearly shipped with Cargo.toml still at 0.1.0 -
# every release before it self-identified as `nvfix-tray 0.1.0` in --version / --selftest, so a hang
# report could not tell you which build produced it. Read-only: runs the exe with --version only.
# An untagged HEAD is fine (docs commits follow a release); a *tagged* HEAD must agree with Cargo.toml.
param([switch]$Release)

$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $fail = 0
    function Row($name, $value, $ok) {
        if (-not $ok) { $script:fail++ }
        '{0,-26} {1,-24} {2}' -f $name, $value, $(if ($ok) { 'ok' } else { 'MISMATCH' })
    }

    # The exe is GUI-subsystem: `& $bin --version` does not reliably capture its stdout from
    # PowerShell, so read it through a redirected handle instead.
    function Get-ExeVersion($path) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Resolve-Path -LiteralPath $path).Path
        $psi.Arguments = '--version'
        $psi.RedirectStandardOutput = $true
        $psi.UseShellExecute = $false
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit(15000) | Out-Null
        ($out -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -First 1) -replace '^nvfix-tray\s+', ''
    }

    $toml = (Select-String -LiteralPath 'rust\nvfix-tray\Cargo.toml' -Pattern '^version\s*=\s*"([^"]+)"').Matches[0].Groups[1].Value
    $bin = 'bin\nvfix-tray.exe'
    $binVer = Get-ExeVersion $bin
    $headTag = (git tag --points-at HEAD | Where-Object { $_ -match '^v\d' }) -join ','
    $lastTag = (git describe --tags --abbrev=0) -replace '^v', ''
    $binHash = (Get-FileHash -LiteralPath $bin -Algorithm SHA256).Hash
    $rel = 'rust\nvfix-tray\target\release\nvfix-tray.exe'
    $relHash = if (Test-Path -LiteralPath $rel) { (Get-FileHash -LiteralPath $rel -Algorithm SHA256).Hash } else { '' }

    Row 'Cargo.toml version' $toml ($toml -match '^\d+\.\d+\.\d+$')
    Row 'HEAD tag' $(if ($headTag) { $headTag } else { '(untagged)' }) ($headTag -eq '' -or $headTag -eq "v$toml")
    Row 'latest tag' "v$lastTag" ($lastTag -eq $toml)
    Row 'bin exe --version' $binVer ($binVer -eq $toml)
    Row 'target\release == bin' $(if ($relHash) { $relHash.Substring(0, 12) } else { '(missing)' }) ($relHash -and $relHash -eq $binHash)

    if ($Release) {
        $j = gh release view "v$toml" --json tagName,isDraft,assets 2>$null | ConvertFrom-Json
        $asset = $j.assets | Where-Object { $_.name -eq 'nvfix-tray.exe' }
        $digest = if ($asset -and $asset.digest) { $asset.digest -replace '^sha256:', '' } else { '' }
        Row 'gh release tag' "$($j.tagName) draft=$($j.isDraft)" ($j.tagName -eq "v$toml" -and -not $j.isDraft)
        Row 'release asset == bin' $(if ($digest) { $digest.Substring(0, 12) } else { '(no asset)' }) ($digest -and $digest -eq $binHash.ToLower())
    }

    if ($fail) { "FAILED: $fail check(s) - bump Cargo.toml (and the tag) before releasing"; exit 1 }
    "release version chain OK: $toml"
} finally { Pop-Location }
