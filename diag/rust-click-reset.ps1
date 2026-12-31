#requires -Version 5.1
<#
.SYNOPSIS
    Press the rescue panel's "Restart GPU" button for real and report the outcome.
.DESCRIPTION
    Finds the panel window, presses button id 101 with BM_CLICK (the same WM_COMMAND
    BN_CLICKED the mouse would raise), then watches the tray log and nvidia-smi.
#>
[CmdletBinding()]
param([int]$WaitSeconds = 60)

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class NvfixClick
{
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowW(string cls, IntPtr title);
    [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder sb, int max);

    public static IntPtr Panel() { return FindWindowW("NvfixPanelWnd", IntPtr.Zero); }
    public static IntPtr Button(IntPtr panel, int id) { return GetDlgItem(panel, id); }
    public static string Text(IntPtr h)
    {
        System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
        GetWindowTextW(h, sb, 256);
        return sb.ToString();
    }
    public static bool Click(IntPtr h)
    {
        IntPtr r;
        // BM_CLICK = 0x00F5
        IntPtr p = SendMessageTimeout(h, 0x00F5, IntPtr.Zero, IntPtr.Zero, 2, 5000, out r);
        return p != IntPtr.Zero;
    }
}
'@

$panel = [NvfixClick]::Panel()
if ($panel -eq [IntPtr]::Zero) { 'panel window not found'; exit 1 }
$btn = [NvfixClick]::Button($panel, 101)
if ($btn -eq [IntPtr]::Zero) { 'Restart GPU button (id 101) not found'; exit 1 }
"button label before click: '$([NvfixClick]::Text($btn))'"

$log = Join-Path $env:LOCALAPPDATA 'nvfix\tray.log'
$before = (Get-Content -LiteralPath $log -ErrorAction SilentlyContinue).Count
"clicking button..."
$t0 = Get-Date
if (-not [NvfixClick]::Click($btn)) { 'BM_CLICK failed to be delivered'; exit 1 }

$deadline = (Get-Date).AddSeconds($WaitSeconds)
$done = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 3
    $lines = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
    $new = @()
    if ($lines.Count -gt $before) { $new = $lines[$before..($lines.Count - 1)] }
    if ($new -match 'reset done') { $done = $true; break }
}
"elapsed: $([int]((Get-Date) - $t0).TotalSeconds) s | reset logged: $done"
"button label after: '$([NvfixClick]::Text($btn))'"
"--- new log lines ---"
@(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue) | Select-Object -Last 6 | ForEach-Object { "  $_" }
"--- nvidia-smi now ---"
& nvidia-smi --query-gpu=name,driver_version,temperature.gpu,memory.used --format=csv,noheader
"--- device status ---"
Get-PnpDevice -Class Display -Status OK | Select-Object -First 3 FriendlyName, Status | Format-Table -AutoSize
