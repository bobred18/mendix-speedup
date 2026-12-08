#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Applies Windows OS-level optimizations for Mendix Studio Pro, MxBuild, Gradle, and Runtime:
    - Windows Defender path exclusions for Mendix, JDK, .NET, Git, Gradle, and your project folder(s)
    - Windows Defender full-path process exclusions for Mendix executables and installed JDK/Git/bundled tools
    - NTFS DisableLastAccess=1 and Disable8dot3=1 (stops metadata writes on every read)
    - AC-power-only CPU responsiveness (battery/DC settings untouched)

  Saves exact state to %LOCALAPPDATA%\Mendix\mendix-speedup-os-state.json for clean revert via 01-os-defender-revert.ps1.

.PARAMETER ProjectPaths
  One or more folders containing your Mendix apps (default: "$env:USERPROFILE\Mendix").
  Example: -ProjectPaths @("C:\dev\mendix", "$env:USERPROFILE\Mendix")

.PARAMETER SkipDefender
  Skip Windows Defender exclusions (still applies NTFS and AC power tweaks).

.PARAMETER SkipNtfs
  Skip NTFS fsutil changes.

.PARAMETER SkipPower
  Skip AC power plan tuning.
#>
param(
    [string[]]$ProjectPaths = @("$env:USERPROFILE\Mendix"),
    [switch]$SkipDefender,
    [switch]$SkipNtfs,
    [switch]$SkipPower
)

$ErrorActionPreference = "Stop"

$mendixAppData = Join-Path $env:LOCALAPPDATA "Mendix"
New-Item -ItemType Directory -Path $mendixAppData -Force | Out-Null
$stateFile = Join-Path $mendixAppData "mendix-speedup-os-state.json"

$addedPaths = New-Object System.Collections.Generic.List[string]
$addedProcs = New-Object System.Collections.Generic.List[string]

if (-not $SkipDefender) {
    Write-Host "=== 1. Adding Windows Defender Path Exclusions ===" -ForegroundColor Cyan
    $existingPaths = @((Get-MpPreference).ExclusionPath)
    $existingProcs = @((Get-MpPreference).ExclusionProcess)

    $candidatePaths = @(
        "C:\Program Files\Mendix",
        "C:\Program Files\Eclipse Adoptium",
        "C:\Program Files\dotnet",
        "C:\Program Files\Git",
        (Join-Path $env:USERPROFILE ".gradle"),
        $mendixAppData
    ) + $ProjectPaths

    foreach ($p in ($candidatePaths | Select-Object -Unique)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $resolved = $p.TrimEnd('\')
        if (Test-Path $resolved) {
            if ($existingPaths -notcontains $resolved) {
                Add-MpPreference -ExclusionPath $resolved
                $addedPaths.Add($resolved)
                Write-Host "  + Path excluded: $resolved" -ForegroundColor Green
            } else {
                Write-Host "  = Already excluded: $resolved" -ForegroundColor DarkGray
            }
        } else {
            Write-Host "  - Not found (skipped): $resolved" -ForegroundColor DarkYellow
        }
    }

    Write-Host "`n=== 2. Adding Windows Defender Process Exclusions (Scoped to Full Paths) ===" -ForegroundColor Cyan
    # Mendix-specific executables
    $candidateProcs = New-Object System.Collections.Generic.List[string]
    foreach ($mxName in @("studiopro.exe", "mxbuild.exe", "mx.exe", "MprTool.exe")) {
        $candidateProcs.Add($mxName)
    }

    # Resolve full paths for installed JDKs, Git, and Mendix-bundled tools (safer than bare java.exe/node.exe)
    $searchRoots = @(
        @{ Root = "C:\Program Files\Eclipse Adoptium"; Names = @("java.exe", "javaw.exe") },
        @{ Root = (Join-Path $mendixAppData "fast-jdk"); Names = @("java.exe", "javaw.exe") },
        @{ Root = "C:\Program Files\Git"; Names = @("git.exe") },
        @{ Root = "C:\Program Files\Mendix"; Names = @("node.exe", "dart.exe", "sass.exe", "deno.exe") }
    )
    foreach ($entry in $searchRoots) {
        if (Test-Path $entry.Root) {
            Get-ChildItem $entry.Root -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $entry.Names -contains $_.Name.ToLowerInvariant() } |
                ForEach-Object { $candidateProcs.Add($_.FullName) }
        }
    }

    foreach ($pr in ($candidateProcs | Select-Object -Unique)) {
        if ($existingProcs -notcontains $pr) {
            Add-MpPreference -ExclusionProcess $pr
            $addedProcs.Add($pr)
            Write-Host "  + Process excluded: $pr" -ForegroundColor Green
        } else {
            Write-Host "  = Already excluded: $pr" -ForegroundColor DarkGray
        }
    }
}

$ntfsChanged = $false
if (-not $SkipNtfs) {
    Write-Host "`n=== 3. Disabling NTFS LastAccessTime Updates & 8.3 Short Names ===" -ForegroundColor Cyan
    fsutil behavior set disablelastaccess 1
    fsutil behavior set disable8dot3 1
    $ntfsChanged = $true
}

$powerChanged = $false
$schemeGuid = $null
if (-not $SkipPower) {
    Write-Host "`n=== 4. Boosting AC-Power CPU Responsiveness (DC/Battery Untouched) ===" -ForegroundColor Cyan
    $schemeGuid = ((powercfg /getactivescheme) -replace '^.*GUID:\s+([a-f0-9-]+).*$', '$1').Trim()
    powercfg /setacvalueindex $schemeGuid SUB_PROCESSOR PROCTHROTTLEMIN 100
    powercfg /setacvalueindex $schemeGuid SUB_PROCESSOR PERFBOOSTMODE 2
    powercfg /setactive $schemeGuid
    $powerChanged = $true
    Write-Host "  + Updated AC power settings on scheme $schemeGuid (battery/DC unchanged)." -ForegroundColor Green
}

# Persist exact state for clean revert
$state = [PSCustomObject]@{
    AppliedAt    = (Get-Date).ToString("o")
    AddedPaths   = @($addedPaths)
    AddedProcs   = @($addedProcs)
    NtfsChanged  = $ntfsChanged
    PowerChanged = $powerChanged
    SchemeGuid   = $schemeGuid
}
if (Test-Path $stateFile) {
    try {
        $prev = Get-Content $stateFile -Raw | ConvertFrom-Json
        $state.AddedPaths = @((@($prev.AddedPaths) + @($addedPaths)) | Where-Object { $_ } | Select-Object -Unique)
        $state.AddedProcs = @((@($prev.AddedProcs) + @($addedProcs)) | Where-Object { $_ } | Select-Object -Unique)
        $state.NtfsChanged = ($prev.NtfsChanged -or $ntfsChanged)
        $state.PowerChanged = ($prev.PowerChanged -or $powerChanged)
    } catch {}
}
$state | ConvertTo-Json -Depth 5 | Set-Content -Path $stateFile -Encoding UTF8

Write-Host "`nDone! State saved to $stateFile." -ForegroundColor Green
Write-Host "To revert cleanly, run: scripts\01-os-defender-revert.ps1" -ForegroundColor Cyan
