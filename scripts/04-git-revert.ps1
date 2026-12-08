<#
.SYNOPSIS
  Reverts Git optimizations applied by 04-git-tuning.ps1.
#>
$ErrorActionPreference = "Stop"

$gitCfgMendix = Join-Path $env:USERPROFILE ".gitconfig-mendix"
$lines = git config --global --get-regexp '^includeif\.gitdir/i:.*\.path$' 2>$null
foreach ($line in $lines) {
    if ($line -match '^(\S+)\s+(.+)$' -and $Matches[2].Trim() -eq "~/.gitconfig-mendix") {
        git config --global --unset-all $Matches[1]
        Write-Host "- Removed global git config key: $($Matches[1])" -ForegroundColor Yellow
    }
}

if (Test-Path $gitCfgMendix) {
    Remove-Item $gitCfgMendix -Force
    Write-Host "- Removed $gitCfgMendix" -ForegroundColor Yellow
}
Write-Host "Git optimizations reverted." -ForegroundColor Green
