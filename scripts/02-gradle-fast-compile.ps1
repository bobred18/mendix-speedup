<#
.SYNOPSIS
  Configures global Gradle daemon/caching/parallel settings and installs mendix-fast-compile.gradle
  so Gradle keeps incremental Java compilation intact across Mendix local deploys.
  Does NOT require Administrator privileges.
#>
$ErrorActionPreference = "Stop"

$repoRoot   = Split-Path $PSScriptRoot -Parent
$gradleDir  = Join-Path $env:USERPROFILE ".gradle"
$initDir    = Join-Path $gradleDir "init.d"
$propsFile  = Join-Path $gradleDir "gradle.properties"
$initSrc    = Join-Path $repoRoot "gradle\mendix-fast-compile.gradle"
$snippetSrc = Join-Path $repoRoot "gradle\gradle.properties.snippet"
$initDst    = Join-Path $initDir "mendix-fast-compile.gradle"

New-Item -ItemType Directory -Path $initDir -Force | Out-Null

# 1. Install incremental-compile init script
Copy-Item $initSrc $initDst -Force
Write-Host "+ Installed $initDst" -ForegroundColor Green

# 2. Safely merge gradle.properties with reversible markers
$snippet = (Get-Content $snippetSrc -Raw).Trim()
if (Test-Path $propsFile) {
    $bak = "$propsFile.mendix-speedup.bak"
    if (-not (Test-Path $bak)) {
        Copy-Item $propsFile $bak -Force
        Write-Host "+ Backed up existing gradle.properties -> $bak" -ForegroundColor Yellow
    }
    $content = Get-Content $propsFile -Raw
    # Remove any previous mendix-speedup block before re-inserting
    $content = [regex]::Replace($content, '(?s)\r?\n?# >>> mendix-speedup >>>.*?# <<< mendix-speedup <<<\r?\n?', '')
    $newContent = ($content.TrimEnd() + "`r`n`r`n" + $snippet + "`r`n").TrimStart()
    [System.IO.File]::WriteAllText($propsFile, $newContent, (New-Object System.Text.UTF8Encoding($false)))
} else {
    [System.IO.File]::WriteAllText($propsFile, $snippet + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}
Write-Host "+ Updated $propsFile" -ForegroundColor Green
Write-Host "Note: Bypass incremental compile anytime with: `$env:MENDIX_DISABLE_FAST_COMPILE = '1'" -ForegroundColor Cyan
Write-Host "      Full clean builds still work via Studio Pro -> App -> Clean Deployment Directory." -ForegroundColor Cyan
