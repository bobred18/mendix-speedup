<#
.SYNOPSIS
  Reverts Gradle optimizations applied by 02-gradle-fast-compile.ps1.
#>
$ErrorActionPreference = "Stop"

$gradleDir = Join-Path $env:USERPROFILE ".gradle"
$propsFile = Join-Path $gradleDir "gradle.properties"
$initDst   = Join-Path $gradleDir "init.d\mendix-fast-compile.gradle"

if (Test-Path $initDst) {
    Remove-Item $initDst -Force
    Write-Host "- Removed $initDst" -ForegroundColor Yellow
}

if (Test-Path $propsFile) {
    $content = Get-Content $propsFile -Raw
    $cleaned = [regex]::Replace($content, '(?s)\r?\n?# >>> mendix-speedup >>>.*?# <<< mendix-speedup <<<\r?\n?', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        Remove-Item $propsFile -Force
        Write-Host "- Removed empty $propsFile" -ForegroundColor Yellow
    } else {
        [System.IO.File]::WriteAllText($propsFile, $cleaned + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "- Stripped mendix-speedup block from $propsFile" -ForegroundColor Yellow
    }
}
Write-Host "Gradle optimizations reverted." -ForegroundColor Green
