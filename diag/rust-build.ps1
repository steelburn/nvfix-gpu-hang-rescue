#requires -Version 5.1
# Build the Rust binary offline, then run the requested console mode.
param([string]$Mode = '--selftest')
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    cargo build --offline --release --manifest-path rust\nvfix-tray\Cargo.toml --message-format short
    if ($LASTEXITCODE -ne 0) { "BUILD FAILED"; exit 1 }
    $exe = Join-Path $root 'rust\nvfix-tray\target\release\nvfix-tray.exe'
    $size = (Get-Item $exe).Length
    "built: $exe ($size bytes)"
    # GUI-subsystem exe: `& $exe` returns at once, so the report read below could show the
    # *previous* run's version (it did: 1.2.0 while the build was 1.2.1). -Wait blocks.
    $p = Start-Process -FilePath $exe -ArgumentList $Mode -Wait -PassThru -NoNewWindow
    "exit code: $($p.ExitCode)"
    # The exe attaches to the parent console, so its stdout can bypass PowerShell's
    # pipeline; it also writes the report to a file - prefer that.
    $rep = Join-Path $env:LOCALAPPDATA 'nvfix\selftest.txt'
    if ($Mode -eq '--selftest' -and (Test-Path -LiteralPath $rep)) {
        '--- selftest.txt ---'
        Get-Content -LiteralPath $rep
    }
} finally { Pop-Location }
