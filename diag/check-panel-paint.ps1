# Pixel-level inspection of a rescue-panel bitmap.
#
# Two sources feed this checker, and together they cover the whole look:
#
#   out-panel-preview.bmp : `nvfix-tray.exe --preview <bmp>` - the paint code paths (ui.rs)
#                           over a stand-in gradient. Proves the vector art.
#   out-panel-live.bmp    : diag\capture-panel-live.ps1 - the composited window off the screen
#                           DC (acrylic blur + DWM rounding included), captured with a margin
#                           of plain desktop around it. Proves the glass.
#
# Layout constants are mirrored from rust/nvfix-tray/src/ui.rs:
#   PAD 20, CARD_RADIUS 14, CHIP_Y 56 / CHIP_H 46, BTN_Y 114 / BTN2_Y 158 / BTN_H 38, panel 340x224
# so the sample column x=8 is on the card but clear of the status chip (x>=20) and the button.
#
# Checks:
#   1. rounded corners  - the four corner pixels must NOT be card colour (the alpha cut-out)
#   2. antialiased arc  - the corner arc must contain intermediate blends, not a 2-colour
#                         staircase (that would mean an aliased, non-GDI+ fill)
#   3. card gradient    - the card must darken top -> bottom
#   4. sheen            - the top strip must be lighter than the gradient extrapolates to
#   5. text ink         - bright ink pixels must exist in the title and status rows
#   6. accent family    - the blue pill + tick must be present
#   7. (not here) whether the compositor paints outside the card is NOT judged in this
#                      script: comparing "the corner" with "the desktop next to it" cannot work
#                      on this display (the wallpaper there is a gradient that darkens ~2 per
#                      2 px, so pixels 7 px apart differ by ~18 by themselves). That question
#                      is answered by diag\panel-alpha-probe.ps1, which diffs the same pixels
#                      with the panel shown and hidden.
#
# Exit code 0 = all checks passed, 1 = at least one failed.

param(
    [string]$Path,
    [int]$Margin = 0,
    [switch]$Raw
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is empty when this is a param default under -File, so resolve it here.
if (-not $Path) { $Path = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'out-panel-preview.bmp' }
if (-not (Test-Path -LiteralPath $Path)) { throw "no such bitmap: $Path" }

$bytes = [IO.File]::ReadAllBytes($Path)
$off   = [BitConverter]::ToInt32($bytes, 10)
$w     = [BitConverter]::ToInt32($bytes, 18)
$h     = [BitConverter]::ToInt32($bytes, 22)
$bpp   = [BitConverter]::ToInt16($bytes, 28)

if ($bpp -ne 24 -and $bpp -ne 32) { throw "expected a 24- or 32-bit BMP, got ${bpp}-bit" }
$bpx    = [int]($bpp / 8)
$stride = [int]([Math]::Floor(($w * $bpx + 3) / 4) * 4)

# panel geometry inside the bitmap (the live capture carries a margin of plain desktop)
$pw = $w - 2 * $Margin
$ph = $h - 2 * $Margin
if ($pw -le 0 -or $ph -le 0) { throw "margin $Margin does not fit a ${w}x${h} bitmap" }

# BMP rows are bottom-up.
function Get-Raw([int]$bx, [int]$by) {
    $row = $h - 1 - $by
    $i = $off + $row * $stride + $bx * $bpx
    $b = $bytes[$i]; $g = $bytes[$i + 1]; $r = $bytes[$i + 2]
    [pscustomobject]@{ R = $r; G = $g; B = $b; Hex = ('#{0:X2}{1:X2}{2:X2}' -f $r, $g, $b) }
}
function Get-Px([int]$x, [int]$y) { Get-Raw ($x + $Margin) ($y + $Margin) }
function Get-Lum($p) { 0.2126 * $p.R + 0.7152 * $p.G + 0.0722 * $p.B }
function MaxDiff($a, $b) {
    [Math]::Max([Math]::Abs($a.R - $b.R), [Math]::Max([Math]::Abs($a.G - $b.G), [Math]::Abs($a.B - $b.B)))
}

$rows = New-Object System.Collections.Generic.List[object]
function Add-Check([string]$name, [string]$value, [bool]$pass, [string]$verdict) {
    $rows.Add([pscustomobject]@{ Check = $name; Value = $value; Verdict = $verdict; Pass = $pass })
}
$rows.Add([pscustomobject]@{ Check = 'bitmap'; Value = "${w}x${h} ${bpp}-bit, panel ${pw}x${ph} (margin $Margin)"; Verdict = 'ok'; Pass = $true })

# --- 1. rounded corners ------------------------------------------------------
# A hard rectangle would make the extreme corners card-coloured. In the glass card they must
# be the backdrop, i.e. measurably different from the card interior.
$centre = Get-Px ([int]($pw / 2)) ([int]($ph / 2))
$corners = @(
    @{ Name = 'top-left';     X = 0;       Y = 0 },
    @{ Name = 'top-right';    X = $pw - 1; Y = 0 },
    @{ Name = 'bottom-left';  X = 0;       Y = $ph - 1 },
    @{ Name = 'bottom-right'; X = $pw - 1; Y = $ph - 1 }
)
foreach ($c in $corners) {
    $p = Get-Px $c.X $c.Y
    $max = MaxDiff $p $centre
    $ok = $max -gt 6
    Add-Check "corner $($c.Name)" "$($p.Hex) vs card $($centre.Hex) (diff $max)" $ok `
        $(if ($ok) { 'backdrop shows' } else { 'card reaches the corner' })
}

# --- 2. antialiased arc ------------------------------------------------------
# Walk the top-left corner arc and count distinct colours between backdrop and card.
# An aliased fill gives 2; a GDI+ antialiased one gives a graded ramp.
$arc = New-Object System.Collections.Generic.List[string]
$seen = @{}
for ($i = 0; $i -lt 26; $i++) {
    $hex = (Get-Px $i $i).Hex
    $arc.Add($hex)
    $seen[$hex] = 1
}
$arcDistinct = $seen.Count
Add-Check 'corner arc' "$arcDistinct distinct colours over 26 px" ($arcDistinct -ge 4) `
    $(if ($arcDistinct -ge 4) { 'antialiased ramp' } else { 'aliased staircase' })

# --- 3. card gradient --------------------------------------------------------
# x=8 is on the card but outside the chip (x>=20) and the button; both samples sit below the
# sheen band (42% of the height = 74 px) so they measure the gradient alone.
$gA = Get-Px 8 82
$gB = Get-Px 8 168
$gradDelta = (Get-Lum $gA) - (Get-Lum $gB)
Add-Check 'card gradient' ('{0:N1} lum over y 82->168 ({1} -> {2})' -f $gradDelta, $gA.Hex, $gB.Hex) `
    ($gradDelta -gt 3) $(if ($gradDelta -gt 3) { 'darkens downward' } else { 'flat or inverted' })

# --- 4. sheen ----------------------------------------------------------------
# The sheen is a white overlay fading out at 42% height, so the top strip must be *lighter*
# than the card gradient alone predicts. Extrapolate the gradient line fitted at y=82/y=168
# back up to y=6 and compare.
$top = Get-Px 8 6
$slope = ($gradDelta) / (168 - 82)
$predict = (Get-Lum $gA) + $slope * (82 - 6)
$sheenLift = (Get-Lum $top) - $predict
Add-Check 'sheen' ('{0:N1} lum above the gradient line at y=6 ({1})' -f $sheenLift, $top.Hex) `
    ($sheenLift -gt 4) $(if ($sheenLift -gt 4) { 'highlight present' } else { 'no highlight' })

# --- 5. text ink -------------------------------------------------------------
# bright pixels = text ink; scan the header band and the status chip band
function Count-Bright([double]$y0, [double]$y1, [double]$threshold) {
    $n = 0
    for ($y = [int]($ph * $y0); $y -lt [int]($ph * $y1); $y++) {
        for ($x = 40; $x -lt $pw - 40; $x++) {
            if ((Get-Lum (Get-Px $x $y)) -gt $threshold) { $n++ }
        }
    }
    $n
}
$inkTitle = Count-Bright 0.10 0.26 150
$inkChip  = Count-Bright 0.44 0.68 120
Add-Check 'title ink' "$inkTitle bright px" ($inkTitle -gt 200) `
    $(if ($inkTitle -gt 200) { 'painted' } else { 'missing' })
Add-Check 'chip ink' "$inkChip bright px" ($inkChip -gt 150) `
    $(if ($inkChip -gt 150) { 'painted' } else { 'missing' })

# --- 6. accent family (blue pill + tick) ------------------------------------
$accent = 0
for ($y = 0; $y -lt $ph; $y++) {
    for ($x = 0; $x -lt $pw; $x++) {
        $p = Get-Px $x $y
        if ($p.B -gt 140 -and $p.B -gt ($p.R + 25) -and $p.B -ge $p.G) { $accent++ }
    }
}
Add-Check 'accent pixels' "$accent px" ($accent -gt 500) `
    $(if ($accent -gt 500) { 'present' } else { 'missing' })

# --- report ------------------------------------------------------------------
$rows | Select-Object Check, Value, Verdict | Format-Table -AutoSize | Out-String -Width 200 | Write-Host

if ($Raw) {
    Write-Host 'corner arc samples (0,0) -> (25,25):'
    Write-Host ("  " + ($arc -join ' '))
}

$fail = @($rows | Where-Object { -not $_.Pass })
if ($fail.Count -gt 0) {
    Write-Host ("FAILED: " + (($fail | ForEach-Object { $_.Check }) -join ', ')) -ForegroundColor Red
    exit 1
}
Write-Host 'all checks passed' -ForegroundColor Green
exit 0
