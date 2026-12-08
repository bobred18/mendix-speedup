#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Reverts exact OS-level changes recorded by 01-os-defender-admin.ps1.
#>
$ErrorActionPreference = "Stop"

$stateFile = Join-Path $env:LOCALAPPDATA "Mendix\mendix-speedup-os-state.json"
if (-not (Test-Path $stateFile)) {
    Write-Warning "State file not found at $stateFile. Nothing recorded to revert."
    exit 0
}

$state = Get-Content $stateFile -Raw | ConvertFrom-Json

Write-Host "=== 1. Removing Windows Defender Exclusions Added by mendix-speedup ===" -ForegroundColor Cyan
foreach ($p in @($state.AddedPaths)) {
    if ($p) {
        Remove-MpPreference -ExclusionPath $p -ErrorAction SilentlyContinue
        Write-Host "  - Removed path exclusion: $p"
    }
}
foreach ($pr in @($state.AddedProcs)) {
    if ($pr) {
        Remove-MpPreference -ExclusionProcess $pr -ErrorAction SilentlyContinue
        Write-Host "  - Removed process exclusion: $pr"
    }
}

if ($state.NtfsChanged) {
    Write-Host "`n=== 2. Restoring NTFS Defaults ===" -ForegroundColor Cyan
    fsutil behavior set disablelastaccess 2
    fsutil behavior set disable8dot3 2
}

if ($state.PowerChanged) {
    Write-Host "`n=== 3. Restoring AC Power Defaults ===" -ForegroundColor Cyan
    $active = if ($state.SchemeGuid) { $state.SchemeGuid } else { ((powercfg /getactivescheme) -replace '^.*GUID:\s+([a-f0-9-]+).*$', '$1').Trim() }
    powercfg /setacvalueindex $active SUB_PROCESSOR PROCTHROTTLEMIN 5
    powercfg /setactive $active
}

Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
Write-Host "`nReverted all OS-level mendix-speedup changes." -ForegroundColor Green
