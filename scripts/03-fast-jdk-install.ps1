<#
.SYNOPSIS
  Builds and installs the transparent FastJavaShim launcher under %LOCALAPPDATA%\Mendix\fast-jdk\
  for installed JDK 21 and/or JDK 25 installations.
  Does NOT modify your real JDK installation and does NOT require Administrator privileges.

  Non-runtime invocations (Gradle, javac, java -version) pass straight through untouched.
  Mendix Runtime launches (runtimelauncher.jar) automatically receive:
    - JDK 21: -XX:SharedArchiveFile (AppCDS if trained) + -XX:TieredStopAtLevel=1 + -XX:+UseSerialGC + -Xms384m -XX:NewSize=256m -Xmx1024m
    - JDK 25: -XX:AOTCache (if trained) + -XX:TieredStopAtLevel=1 + -XX:+UseSerialGC + -Xms384m -XX:NewSize=256m -Xmx1024m
    - Windows Kill-On-Close Job Object ONLY for runtimelauncher.jar (never kills Gradle daemons!)
    - Instant bypass via MENDIX_DISABLE_FAST_JVM=1

.PARAMETER Jdk21Home
  Optional explicit path to JDK 21 home directory (auto-detected if omitted).

.PARAMETER Jdk25Home
  Optional explicit path to JDK 25 home directory (auto-detected if omitted).
#>
param(
    [string]$Jdk21Home = "",
    [string]$Jdk25Home = ""
)

$ErrorActionPreference = "Stop"

$repoRoot    = Split-Path $PSScriptRoot -Parent
$shimSrcDir  = Join-Path $repoRoot "fast-jdk-shim"
$mendixLocal = Join-Path $env:LOCALAPPDATA "Mendix"
$fastJdkRoot = Join-Path $mendixLocal "fast-jdk"
$buildOutDir = Join-Path $fastJdkRoot "out"

function Find-JdkHome {
    param([int]$Major)
    $roots = @(
        "C:\Program Files\Eclipse Adoptium",
        "C:\Program Files\Java",
        "C:\Program Files\Microsoft",
        "C:\Program Files\BellSoft",
        "C:\Program Files\Azul",
        "C:\Program Files\Amazon Corretto"
    )
    foreach ($r in $roots) {
        if (-not (Test-Path $r)) { continue }
        $hit = Get-ChildItem $r -Directory -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.Name -match "jdk[-_]?$Major(\.|$|-)" -or $_.Name -match "zulu[-_]?$Major" -or $_.Name -match "liberica.*$Major") -and
                (Test-Path (Join-Path $_.FullName "bin\java.exe"))
            } |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

if (-not $Jdk21Home) { $Jdk21Home = Find-JdkHome -Major 21 }
if (-not $Jdk25Home) { $Jdk25Home = Find-JdkHome -Major 25 }

if (-not $Jdk21Home -and -not $Jdk25Home) {
    throw "Could not auto-detect JDK 21 or JDK 25. Pass -Jdk21Home <path> and/or -Jdk25Home <path>."
}

# Verify dotnet SDK is available to compile the tiny C# shim
$dotnetCmd = Get-Command dotnet -ErrorAction SilentlyContinue
if (-not $dotnetCmd) {
    throw ".NET SDK (dotnet) is required to build FastJavaShim. Install .NET 8/9/10 SDK first."
}
$sdks = & dotnet --list-sdks 2>&1
$maxMajor = 8
foreach ($line in $sdks) {
    if ($line -match '^(\d+)\.') {
        $m = [int]$Matches[1]
        if ($m -gt $maxMajor) { $maxMajor = $m }
    }
}
$tfm = "net$maxMajor.0"
Write-Host "=== 1. Building FastJavaShim ($tfm) ===" -ForegroundColor Cyan
New-Item -ItemType Directory -Path $buildOutDir -Force | Out-Null
& dotnet build (Join-Path $shimSrcDir "FastJavaShim.csproj") -c Release -p:ShimTfm=$tfm -o $buildOutDir --nologo
if ($LASTEXITCODE -ne 0) { throw "dotnet build failed for FastJavaShim." }

function Install-FastJdkMirror {
    param(
        [string]$RealJdkHome,
        [string]$Label
    )
    $realJava = Join-Path $RealJdkHome "bin\java.exe"
    if (-not (Test-Path $realJava)) { throw "Missing $realJava" }

    $dstHome = Join-Path $fastJdkRoot $Label
    Write-Host "`n=== 2. Installing $Label shim -> $dstHome ===" -ForegroundColor Cyan
    if (Test-Path $dstHome) {
        # Remove junctions safely before deleting directory
        Get-ChildItem $dstHome -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | ForEach-Object {
            cmd /c rmdir "`"$($_.FullName)`"" | Out-Null
        }
        Remove-Item $dstHome -Recurse -Force
    }
    New-Item -ItemType Directory -Path $dstHome -Force | Out-Null

    # Junction non-bin subdirectories (zero disk overhead, no Admin required) and copy top-level files (e.g. release)
    foreach ($entry in (Get-ChildItem $RealJdkHome)) {
        $src = $entry.FullName
        $dst = Join-Path $dstHome $entry.Name
        if ($entry.PSIsContainer) {
            if ($entry.Name -ieq "bin") {
                Copy-Item $src $dst -Recurse -Force
            } else {
                cmd /c mklink /J "`"$dst`"" "`"$src`"" | Out-Null
            }
        } else {
            Copy-Item $src $dst -Force
        }
    }

    # Replace ONLY bin\java.exe with FastJavaShim (leaving real java.dll, javac.exe, javaw.exe untouched!)
    $dstBin = Join-Path $dstHome "bin"
    Copy-Item (Join-Path $buildOutDir "FastJavaShim.exe") (Join-Path $dstBin "java.exe") -Force
    Copy-Item (Join-Path $buildOutDir "FastJavaShim.dll") (Join-Path $dstBin "FastJavaShim.dll") -Force
    Copy-Item (Join-Path $buildOutDir "FastJavaShim.runtimeconfig.json") (Join-Path $dstBin "FastJavaShim.runtimeconfig.json") -Force
    Copy-Item (Join-Path $buildOutDir "FastJavaShim.deps.json") (Join-Path $dstBin "FastJavaShim.deps.json") -Force
    [System.IO.File]::WriteAllText((Join-Path $dstBin "real-java.txt"), $realJava, (New-Object System.Text.UTF8Encoding($false)))

    # Smoke test pass-through
    $verOut = (& (Join-Path $dstBin "java.exe") -version 2>&1) -join " "
    if ($LASTEXITCODE -ne 0) { throw "Shim verification failed for $dstBin\java.exe" }
    Write-Host "  + Verified $dstBin\java.exe -> $RealJdkHome" -ForegroundColor Green
    Write-Host "    $($verOut.Split("`n")[0])" -ForegroundColor DarkGray
}

if ($Jdk21Home) { Install-FastJdkMirror -RealJdkHome $Jdk21Home -Label "jdk-21" }
if ($Jdk25Home) { Install-FastJdkMirror -RealJdkHome $Jdk25Home -Label "jdk-25" }

Write-Host "`nDone! Next steps:" -ForegroundColor Green
Write-Host "  1. Point Studio Pro -> Edit -> Preferences -> Deployment -> JDK directory to:" -ForegroundColor Cyan
if ($Jdk21Home) { Write-Host "       Java 21: $fastJdkRoot\jdk-21" -ForegroundColor White }
if ($Jdk25Home) { Write-Host "       Java 25: $fastJdkRoot\jdk-25" -ForegroundColor White }
Write-Host "     (Or run scripts\06-studiopro-settings.ps1 to update Settings.sqlite automatically.)" -ForegroundColor Cyan
Write-Host "  2. Run scripts\05-r2r-compile-admin.ps1 to also train JDK 21 AppCDS and JDK 25 AOTCache archives." -ForegroundColor Cyan
