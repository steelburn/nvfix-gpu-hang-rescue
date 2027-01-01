# Version guard: the git tag, Cargo.toml, the built exe and (with -Release) the published asset must
# all report the same version. Written after v1.2.0 nearly shipped with Cargo.toml still at 0.1.0 -
# every release before it self-identified as `nvfix-tray 0.1.0` in --version / --selftest, so a hang
# report could not tell you which build produced it. Also checks the VERSIONINFO resource that
# build.rs generates from Cargo.toml (Explorer's Details tab reads it, not --version).
# Read-only: runs the exe with --version only.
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
    # A version ahead of the newest tag is normal between "bump + implement" and the tag itself
    # (that is how v1.2.1 is prepared), so it reports pending instead of MISMATCH.
    $ahead = $false
    if ($lastTag -and $lastTag -ne $toml) {
        $pa = $toml -split '\.'; $pb = $lastTag -split '\.'
        for ($i = 0; $i -lt 3; $i++) {
            $x = [int]$pa[$i]; $y = [int]$pb[$i]
            if ($x -ne $y) { $ahead = $x -gt $y; break }
        }
    }
    if ($lastTag -eq $toml) { Row 'latest tag' "v$lastTag" $true }
    elseif ($ahead) { Row 'latest tag' "v$lastTag -> v$toml pending" $true }
    else { Row 'latest tag' "v$lastTag" $false }
    Row 'bin exe --version' $binVer ($binVer -eq $toml)

    # The VERSIONINFO resource (Explorer Details / crash reports) is generated from Cargo.toml by
    # build.rs; until v1.2.1 the exe carried none, so these rows read (none).
    $vi = (Get-Item -LiteralPath $bin).VersionInfo
    Row 'exe FileVersion' $(if ($vi.FileVersion) { $vi.FileVersion } else { '(none)' }) ($vi.FileVersion -eq $toml)
    Row 'exe ProductVersion' $(if ($vi.ProductVersion) { $vi.ProductVersion } else { '(none)' }) ($vi.ProductVersion -eq $toml)
    Row 'target\release == bin' $(if ($relHash) { $relHash.Substring(0, 12) } else { '(missing)' }) ($relHash -and $relHash -eq $binHash)

    if ($Release) {
        $j = gh release view "v$toml" --json tagName,isDraft,assets 2>$null | ConvertFrom-Json
        $asset = $j.assets | Where-Object { $_.name -eq 'nvfix-tray.exe' }
        $digest = if ($asset -and $asset.digest) { $asset.digest -replace '^sha256:', '' } else { '' }
        Row 'gh release tag' "$($j.tagName) draft=$($j.isDraft)" ($j.tagName -eq "v$toml" -and -not $j.isDraft)
        Row 'release asset == bin' $(if ($digest) { $digest.Substring(0, 12) } else { '(no asset)' }) ($digest -and $digest -eq $binHash.ToLower())
    }

    if ($fail) { "FAILED: $fail check(s) - bump Cargo.toml (and the tag) before releasing"; exit 1 }
    if ($ahead) { "release version chain OK: $toml (not tagged yet; newest tag v$lastTag - tag + release when ready)" }
    else { "release version chain OK: $toml" }
} finally { Pop-Location }
