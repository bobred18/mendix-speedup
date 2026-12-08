<#
.SYNOPSIS
  Applies LibGit2Sharp-safe Git performance tuning scoped ONLY to your Mendix project root(s)
  via conditional includeIf in ~/.gitconfig.
  Uses index.version=2 and index.skipHash=false (avoids feature.manyFiles=true which breaks Studio Pro's LibGit2Sharp!).
  Does NOT require Administrator privileges.

.PARAMETER ProjectPaths
  One or more folders containing Mendix Git repositories (default: "$env:USERPROFILE\Mendix").
#>
param(
    [string[]]$ProjectPaths = @("$env:USERPROFILE\Mendix")
)

$ErrorActionPreference = "Stop"

$gitCfgMendix = Join-Path $env:USERPROFILE ".gitconfig-mendix"
$cfgContent = @"
[core]
	fsmonitor = true
	untrackedCache = true
	preloadIndex = true
	fscache = true
[index]
	threads = true
	skipHash = false
	version = 2
[gc]
	auto = 0
"@
[System.IO.File]::WriteAllText($gitCfgMendix, $cfgContent + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
Write-Host "+ Wrote $gitCfgMendix" -ForegroundColor Green

foreach ($p in ($ProjectPaths | Select-Object -Unique)) {
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    $norm = ($p -replace '\\', '/').TrimEnd('/') + '/'
    $key = "includeIf.gitdir/i:$norm.path"
    git config --global $key "~/.gitconfig-mendix"
    Write-Host "+ Linked conditional Git config: $key -> ~/.gitconfig-mendix" -ForegroundColor Green
}

Write-Host "Done! Tip: inside large Mendix repos, also run: git commit-graph write --reachable --changed-paths" -ForegroundColor Cyan
