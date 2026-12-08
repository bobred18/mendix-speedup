<#
.SYNOPSIS
  Removes the fast-jdk shim and trained AOT/AppCDS runtime caches from %LOCALAPPDATA%\Mendix\.
  Remember to point Studio Pro's JDK directory back to your stock JDK in Edit -> Preferences -> Deployment.
#>
$ErrorActionPreference = "Stop"

$mendixLocal = Join-Path $env:LOCALAPPDATA "Mendix"
$fastJdkRoot = Join-Path $mendixLocal "fast-jdk"
$aotCacheDir = Join-Path $mendixLocal "aot-cache"

if (Test-Path $fastJdkRoot) {
    # Unlink NTFS junctions before removing directory tree
    Get-ChildItem $fastJdkRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        Get-ChildItem $_.FullName -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            ForEach-Object { cmd /c rmdir "`"$($_.FullName)`"" | Out-Null }
    }
    Remove-Item $fastJdkRoot -Recurse -Force
    Write-Host "- Removed $fastJdkRoot" -ForegroundColor Yellow
}

if (Test-Path $aotCacheDir) {
    Remove-Item $aotCacheDir -Recurse -Force
    Write-Host "- Removed $aotCacheDir" -ForegroundColor Yellow
}

Write-Host "Fast-JDK shim and AOT/AppCDS caches removed. Point Studio Pro JDK locations back to your stock JDK." -ForegroundColor Green
