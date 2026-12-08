#Requires -RunAsAdministrator
<#
.SYNOPSIS
  1-click revert for 05-r2r-compile-admin.ps1.
  Restores all original IL DLLs, extension DLLs, and *.runtimeconfig.json files from modeler-il-backup\.
  With no -Versions specified, auto-detects and reverts every version that has a modeler-il-backup\ folder.
#>
param(
    [string[]]$Versions,
    [switch]$KeepBackup
)

$ErrorActionPreference = "Stop"

$MendixInstallRoot = "C:\Program Files\Mendix"
if (-not $Versions -or $Versions.Count -eq 0) {
    $Versions = @(Get-ChildItem $MendixInstallRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName "modeler-il-backup") } |
        Select-Object -ExpandProperty Name)
    if ($Versions.Count -eq 0) {
        Write-Host "No modeler-il-backup folders found under $MendixInstallRoot. Nothing to revert." -ForegroundColor Yellow
        exit 0
    }
}

foreach ($ver in $Versions) {
    $verRoot    = Join-Path $MendixInstallRoot $ver
    $modelerDir = Join-Path $verRoot "modeler"
    $backupDir  = Join-Path $verRoot "modeler-il-backup"

    if (-not (Test-Path $backupDir)) {
        Write-Host "No backup found for Mendix $ver - skipping."
        continue
    }

    $running = Get-Process -Name studiopro, mxbuild, mx, MprTool -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path.StartsWith($modelerDir, [StringComparison]::OrdinalIgnoreCase) } catch { $false }
    }
    if ($running) {
        $list = ($running | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ", "
        throw "Close running Mendix $ver processes before reverting: $list"
    }

    Write-Host "=== Reverting Mendix $ver from $backupDir ===" -ForegroundColor Cyan
    Get-ChildItem $backupDir -File | Copy-Item -Destination $modelerDir -Force
    $extBak = Join-Path $backupDir "extensions"
    if (Test-Path $extBak) {
        Copy-Item (Join-Path $extBak "*") (Join-Path $modelerDir "extensions") -Recurse -Force
    }
    Write-Host "  + Restored $((Get-ChildItem $backupDir -Recurse -File).Count) original files." -ForegroundColor Green

    $mxExe = Join-Path $modelerDir "mx.exe"
    if (Test-Path $mxExe) {
        $helpOut = (& $mxExe --help 2>&1) -join "`n"
        Write-Host "  + Smoke test: mx.exe --help ok=$($helpOut -match 'List of available commands')" -ForegroundColor Green
    }

    if (-not $KeepBackup) {
        Remove-Item $backupDir -Recurse -Force
        Write-Host "  + Removed backup folder $backupDir."
    }
}

Write-Host "`nRevert complete." -ForegroundColor Green
