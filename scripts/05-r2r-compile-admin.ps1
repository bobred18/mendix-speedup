#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Compiles Mendix Studio Pro, MxBuild, and mx.exe managed (.NET) assemblies to native ReadyToRun
  (R2R) images via Microsoft Crossgen2, tunes *.runtimeconfig.json, and trains JVM Runtime caches
  (JDK 21 Dynamic AppCDS + JDK 25 AOTCache).

  Fully future-proof for new Mendix releases (e.g. 11.17.1, 11.18.0, ...):
    - Auto-detects the required .NET runtime version from studiopro.runtimeconfig.json
    - Auto-downloads the exact matching Microsoft.NETCore.App.Crossgen2.win-x64 package from NuGet
    - Auto-detects CPU instruction set (x86-64-v3 on AVX2/BMI2/FMA CPUs, else x86-64-v2)
    - Saves a 100% lossless original IL + runtimeconfig backup to C:\Program Files\Mendix\<ver>\modeler-il-backup\
    - Trains missing JDK 21 AppCDS (.jsa) and JDK 25 AOTCache (.aot) archives under %LOCALAPPDATA%\Mendix\aot-cache\

.EXAMPLE
  # Auto-detect and optimize all un-optimized Mendix 11+ installations
  powershell -ExecutionPolicy Bypass -File scripts\05-r2r-compile-admin.ps1 -AllNew

.EXAMPLE
  # Target specific versions (e.g. after installing 11.18.0)
  powershell -ExecutionPolicy Bypass -File scripts\05-r2r-compile-admin.ps1 -Versions 11.18.0
#>
param(
    [string[]]$Versions,
    [switch]$AllNew,
    [switch]$Force,
    [switch]$SkipAot,
    [string]$InstructionSet = "",
    [string]$Jdk21Home = "",
    [string]$Jdk25Home = "",
    [int]$Concurrency = 4
)

$ErrorActionPreference = "Stop"

$MendixInstallRoot = "C:\Program Files\Mendix"
$MendixAppData     = Join-Path $env:LOCALAPPDATA "Mendix"
$ToolsCacheDir     = Join-Path $MendixAppData "perf-tools"
$AotCacheDir       = Join-Path $MendixAppData "aot-cache"
$StageRoot         = Join-Path $MendixAppData "r2r-stage"
New-Item -ItemType Directory -Path $ToolsCacheDir -Force | Out-Null

# Resolve target versions
if ($AllNew -or (-not $Versions -or $Versions.Count -eq 0)) {
    $discovered = @(Get-ChildItem $MendixInstallRoot -Directory -ErrorAction SilentlyContinue | Where-Object {
        (Test-Path (Join-Path $_.FullName "modeler\studiopro.exe")) -and
        ($Force -or -not (Test-Path (Join-Path $_.FullName "modeler-il-backup")))
    } | Select-Object -ExpandProperty Name)
    if ($discovered.Count -eq 0) {
        Write-Host "All installed Mendix versions already appear optimized. Pass -Versions <ver> -Force to re-run." -ForegroundColor Green
        exit 0
    }
    $Versions = $discovered
    Write-Host "Auto-detected un-optimized Mendix version(s): $($Versions -join ', ')" -ForegroundColor Cyan
}

# Detect best safe CPU instruction set (x86-64-v3 requires AVX2 + BMI1 + BMI2 + FMA + LZCNT + POPCNT)
function Detect-InstructionSet {
    if ($InstructionSet) { return $InstructionSet }
    try {
        # Works natively in PowerShell 7 (.NET Core / .NET 8+)
        $avx2 = [System.Runtime.Intrinsics.X86.Avx2]::IsSupported
        $bmi2 = [System.Runtime.Intrinsics.X86.Bmi2]::IsSupported
        $fma  = [System.Runtime.Intrinsics.X86.Fma]::IsSupported
        if ($avx2 -and $bmi2 -and $fma) { return "x86-64-v3" }
        return "x86-64-v2"
    } catch {
        # Fallback in Windows PowerShell 5.1: check IsProcessorFeaturePresent(PF_AVX2_INSTRUCTIONS_AVAILABLE = 40)
        try {
            Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
public static class CpuFeat {
    [DllImport("kernel32.dll")] public static extern bool IsProcessorFeaturePresent(uint f);
}
"@ -ErrorAction SilentlyContinue
            if ([CpuFeat]::IsProcessorFeaturePresent(40)) { return "x86-64-v3" }
        } catch {}
        return "x86-64-v2"
    }
}

$targetIsa = Detect-InstructionSet
Write-Host "Target CPU instruction set: $targetIsa" -ForegroundColor Cyan

function Find-JdkExe {
    param([int]$Major, [string]$ExplicitHome)
    if ($ExplicitHome) {
        $p = Join-Path $ExplicitHome "bin\java.exe"
        if (Test-Path $p) { return $p }
    }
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
        if ($hit) { return (Join-Path $hit.FullName "bin\java.exe") }
    }
    return $null
}

$Jdk21Exe = Find-JdkExe -Major 21 -ExplicitHome $Jdk21Home
$Jdk25Exe = Find-JdkExe -Major 25 -ExplicitHome $Jdk25Home

function Resolve-DotNetAndCrossgen {
    param([string]$ModelerDir)

    $rcPath = Join-Path $ModelerDir "studiopro.runtimeconfig.json"
    if (-not (Test-Path $rcPath)) { throw "Missing $rcPath" }
    $rc = Get-Content $rcPath -Raw | ConvertFrom-Json
    $tfm = $rc.runtimeOptions.tfm
    $major = if ($tfm -match 'net(\d+)\.') { [int]$Matches[1] } else { 10 }

    $netCoreBase = "C:\Program Files\dotnet\shared\Microsoft.NETCore.App"
    $winDeskBase = "C:\Program Files\dotnet\shared\Microsoft.WindowsDesktop.App"

    $netCoreDir = Get-ChildItem $netCoreBase -Directory -ErrorAction Stop |
        Where-Object { $_.Name -like "$major.*" } |
        Sort-Object { [version]($_.Name -replace '-.*$', '') } -Descending |
        Select-Object -First 1

    $winDeskDir = Get-ChildItem $winDeskBase -Directory -ErrorAction Stop |
        Where-Object { $_.Name -like "$major.*" } |
        Sort-Object { [version]($_.Name -replace '-.*$', '') } -Descending |
        Select-Object -First 1

    if (-not $netCoreDir -or -not $winDeskDir) {
        throw "Could not find .NET $major.x shared runtime under C:\Program Files\dotnet\shared\"
    }

    $dotnetVer = $netCoreDir.Name
    $verCgDir  = Join-Path $ToolsCacheDir "crossgen2-$dotnetVer"
    $verCgExe  = Join-Path $verCgDir "crossgen2.exe"
    $legacyCg  = Join-Path $ToolsCacheDir "crossgen2\crossgen2.exe"

    if (Test-Path $verCgExe) {
        $cgExe = $verCgExe
    } elseif ($dotnetVer -eq "10.0.15" -and (Test-Path $legacyCg)) {
        $cgExe = $legacyCg
    } else {
        Write-Host "  Downloading matching Microsoft.NETCore.App.Crossgen2.win-x64 ($dotnetVer) from NuGet..." -ForegroundColor Yellow
        $pkgLower = "microsoft.netcore.app.crossgen2.win-x64"
        $url = "https://api.nuget.org/v3-flatcontainer/$pkgLower/$dotnetVer/$pkgLower.$dotnetVer.nupkg"
        $zipPath = Join-Path $ToolsCacheDir "$pkgLower.$dotnetVer.zip"
        $tmpExt  = Join-Path $ToolsCacheDir "cg-extract-$dotnetVer"
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
            if (Test-Path $tmpExt) { Remove-Item $tmpExt -Recurse -Force }
            Expand-Archive -Path $zipPath -DestinationPath $tmpExt -Force
            if (Test-Path $verCgDir) { Remove-Item $verCgDir -Recurse -Force }
            Copy-Item (Join-Path $tmpExt "tools") $verCgDir -Recurse -Force
            $cgExe = $verCgExe
            Write-Host "  + Cached Crossgen2 $dotnetVer at $verCgDir" -ForegroundColor Green
        } finally {
            Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
            Remove-Item $tmpExt -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if (-not (Test-Path $cgExe)) { throw "Failed to locate crossgen2.exe for .NET $dotnetVer" }

    return [PSCustomObject]@{
        DotNetVersion = $dotnetVer
        CrossgenExe   = $cgExe
        NetCoreRef    = (Join-Path $netCoreDir.FullName "*.dll")
        WinDeskRef    = (Join-Path $winDeskDir.FullName "*.dll")
    }
}

function Test-ManagedPE {
    param([string]$FilePath)
    try {
        $fs = [System.IO.File]::OpenRead($FilePath)
        try {
            if ($fs.Length -lt 0x200) { return $false }
            $buf = New-Object byte[] ([Math]::Min(4096, [int]$fs.Length))
            [void]$fs.Read($buf, 0, $buf.Length)
            if ($buf[0] -ne 0x4D -or $buf[1] -ne 0x5A) { return $false }
            $peOff = [BitConverter]::ToInt32($buf, 0x3C)
            if ($peOff -lt 0 -or ($peOff + 24) -gt $buf.Length) { return $false }
            if ([BitConverter]::ToInt32($buf, $peOff) -ne 0x00004550) { return $false }
            $optOff = $peOff + 24
            $magic = [BitConverter]::ToUInt16($buf, $optOff)
            $ddOff = $optOff + $(if ($magic -eq 0x20B) { 112 } else { 96 })
            if (($ddOff + 15 * 8) -gt $buf.Length) { return $false }
            $clrRva = [BitConverter]::ToUInt32($buf, $ddOff + 14 * 8)
            return ($clrRva -ne 0)
        } finally {
            $fs.Dispose()
        }
    } catch {
        return $false
    }
}

function Invoke-CrossgenBatch {
    param(
        [string]$CrossgenExe,
        [array]$Jobs,
        [int]$MaxParallel
    )
    $active = New-Object System.Collections.Generic.List[object]
    $idx = 0; $ok = 0; $fail = 0
    $failedNames = New-Object System.Collections.Generic.List[string]
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    while ($idx -lt $Jobs.Count -or $active.Count -gt 0) {
        while ($idx -lt $Jobs.Count -and $active.Count -lt $MaxParallel) {
            $j = $Jobs[$idx]; $idx++
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $CrossgenExe
            $psi.Arguments = $j.Args
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $p = New-Object System.Diagnostics.Process
            $p.StartInfo = $psi
            [void]$p.Start()
            $p.BeginOutputReadLine()
            $p.BeginErrorReadLine()
            $active.Add([PSCustomObject]@{ Proc = $p; Job = $j })
        }

        Start-Sleep -Milliseconds 40
        for ($i = $active.Count - 1; $i -ge 0; $i--) {
            $item = $active[$i]
            if ($item.Proc.HasExited) {
                $code = $item.Proc.ExitCode
                $item.Proc.Dispose()
                $active.RemoveAt($i)
                if ($code -eq 0 -and (Test-Path $item.Job.OutFile) -and (Get-Item $item.Job.OutFile).Length -gt 0) {
                    $ok++
                } else {
                    $fail++
                    $failedNames.Add($item.Job.Label)
                    Remove-Item $item.Job.OutFile -Force -ErrorAction SilentlyContinue
                }
                $done = $ok + $fail
                if (($done % 50 -eq 0) -or ($done -eq $Jobs.Count)) {
                    Write-Host ("    progress: {0}/{1} (ok={2}, skipped={3}) elapsed={4:F1}s" -f $done, $Jobs.Count, $ok, $fail, $sw.Elapsed.TotalSeconds)
                }
            }
        }
    }
    $sw.Stop()
    return [PSCustomObject]@{ Ok = $ok; Fail = $fail; Failed = $failedNames; Elapsed = $sw.Elapsed.TotalSeconds }
}

function Set-RuntimeConfigProperties {
    param([string]$Path, [hashtable]$Props)
    if (-not (Test-Path $Path)) { return }
    $json = Get-Content $Path -Raw | ConvertFrom-Json
    if (-not $json.runtimeOptions.configProperties) {
        $json.runtimeOptions | Add-Member -MemberType NoteProperty -Name configProperties -Value ([PSCustomObject]@{})
    }
    foreach ($k in $Props.Keys) {
        $v = $Props[$k]
        if ($null -ne $json.runtimeOptions.configProperties.PSObject.Properties[$k]) {
            $json.runtimeOptions.configProperties.$k = $v
        } else {
            $json.runtimeOptions.configProperties | Add-Member -MemberType NoteProperty -Name $k -Value $v
        }
    }
    $out = $json | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($Path, $out + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "  + Tuned $(Split-Path $Path -Leaf)" -ForegroundColor Green
}

function Train-RuntimeCache {
    param([string]$Version, [string]$JavaExe, [string]$Mode, [string]$OutFile)
    if (-not $JavaExe -or -not (Test-Path $JavaExe)) { return }
    if ((Test-Path $OutFile) -and (Get-Item $OutFile).Length -gt 5MB -and -not $Force) {
        $mb = [Math]::Round((Get-Item $OutFile).Length / 1MB, 1)
        Write-Host "  + Runtime cache already exists: $(Split-Path $OutFile -Leaf) ($mb MB) - keeping." -ForegroundColor DarkGreen
        return
    }

    $mendixRoot = Join-Path $MendixInstallRoot $Version
    $launcher   = Join-Path $mendixRoot "runtime\launcher\runtimelauncher.jar"
    if (-not (Test-Path $launcher)) { return }

    New-Item -ItemType Directory -Path (Split-Path $OutFile) -Force | Out-Null
    $tmp = Join-Path $env:TEMP ("mx-aot-train-" + [guid]::NewGuid().ToString("N").Substring(0,8))
    New-Item -ItemType Directory -Path (Join-Path $tmp "data\tmp") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $tmp "model\bundles") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $tmp "model\lib\userlib") -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $tmp "model\dependencies.json"), "{}")

    $adminPort = 18960 + (Get-Random -Maximum 200)
    $httpPort  = $adminPort + 1000
    $pass      = "aottrain123"
    $authB64   = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pass))

    $cacheFlag = if ($Mode -eq "jdk25") { "-XX:AOTCacheOutput=`"$OutFile`"" } else { "-XX:ArchiveClassesAtExit=`"$OutFile`"" }
    $jvmArgs = "$cacheFlag -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -Xms384m -Xmx1024m -XX:NewSize=256m -DMX_LOG_LEVEL=INFO -Dfile.encoding=UTF-8 `"-Djava.io.tmpdir=$tmp\data\tmp`" -Dadmin.port=$adminPort -Druntime.http.port=$httpPort -jar `"$launcher`" `"$tmp`""

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $JavaExe
    $psi.Arguments = $jvmArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables["MX_INSTALL_PATH"] = $mendixRoot
    $psi.EnvironmentVariables["M2EE_ADMIN_PASS"] = $pass
    $psi.EnvironmentVariables["M2EE_ADMIN_PORT"] = "$adminPort"
    $psi.EnvironmentVariables["M2EE_ADMIN_LISTEN_ADDRESSES"] = "127.0.0.1"

    Write-Host "  Training $Mode runtime cache -> $(Split-Path $OutFile -Leaf)..." -ForegroundColor Yellow
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $ready = $false
        $deadline = (Get-Date).AddSeconds(25)
        while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
            try {
                $r = Invoke-WebRequest -Uri "http://127.0.0.1:$adminPort/" -Method Post `
                    -Headers @{ "X-M2EE-Authentication" = $authB64; "Content-Type" = "application/json" } `
                    -Body '{"action":"runtime_status","params":{}}' -TimeoutSec 1 -UseBasicParsing -ErrorAction Stop
                if ($r.StatusCode -eq 200) { $ready = $true; break }
            } catch {
                Start-Sleep -Milliseconds 250
            }
        }
        if ($ready) {
            try {
                Invoke-WebRequest -Uri "http://127.0.0.1:$adminPort/" -Method Post `
                    -Headers @{ "X-M2EE-Authentication" = $authB64; "Content-Type" = "application/json" } `
                    -Body '{"action":"shutdown","params":{}}' -TimeoutSec 5 -UseBasicParsing -ErrorAction SilentlyContinue | Out-Null
            } catch {}
            [void]$p.WaitForExit(15000)
        }
        if (-not $p.HasExited) { try { $p.Kill() } catch {} }
        if ((Test-Path $OutFile) -and (Get-Item $OutFile).Length -gt 1MB) {
            $mb = [Math]::Round((Get-Item $OutFile).Length / 1MB, 1)
            Write-Host "  + Trained $(Split-Path $OutFile -Leaf) ($mb MB)" -ForegroundColor Green
        } else {
            Remove-Item $OutFile -Force -ErrorAction SilentlyContinue
            Write-Host "  ! Skipped $Mode cache for $Version." -ForegroundColor DarkYellow
        }
    } finally {
        if ($p) { $p.Dispose() }
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Pre-flight: check disk space
$freeGB = [Math]::Round((Get-PSDrive C).Free / 1GB, 2)
if ($freeGB -lt 2.0) { throw "Insufficient free space on C: ($freeGB GB). Need at least 2.0 GB." }
Write-Host "Free disk space on C:: $freeGB GB" -ForegroundColor Cyan

# Pre-flight: ensure no Mendix executables are running from target installs
foreach ($ver in $Versions) {
    $modelerDir = Join-Path $MendixInstallRoot "$ver\modeler"
    if (-not (Test-Path $modelerDir)) { Write-Warning "Mendix $ver not found at $modelerDir - skipping."; continue }
    $running = Get-Process -Name studiopro, mxbuild, mx, MprTool -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and $_.Path.StartsWith($modelerDir, [StringComparison]::OrdinalIgnoreCase) } catch { $false }
    }
    if ($running) {
        $list = ($running | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ", "
        throw "Close running Mendix $ver processes before running R2R optimization: $list"
    }
}

foreach ($ver in $Versions) {
    $verRoot    = Join-Path $MendixInstallRoot $ver
    $modelerDir = Join-Path $verRoot "modeler"
    $backupDir  = Join-Path $verRoot "modeler-il-backup"
    $stageDir   = Join-Path $StageRoot $ver

    if (-not (Test-Path $modelerDir)) { continue }

    Write-Host "`n================================================================" -ForegroundColor Cyan
    Write-Host "  Mendix $ver — ReadyToRun ($targetIsa) + Runtime Cache Optimizer" -ForegroundColor Cyan
    Write-Host "================================================================" -ForegroundColor Cyan

    $rcCheckPath  = Join-Path $modelerDir "mxbuild.runtimeconfig.json"
    $alreadyTuned = (Test-Path $backupDir) -and (Test-Path $rcCheckPath) -and ((Get-Content $rcCheckPath -Raw) -match 'TieredCompilation')

    if ($alreadyTuned -and -not $Force) {
        Write-Host "[R2R] Mendix $ver is already R2R-optimized (use -Force to recompile)." -ForegroundColor Green
    } else {
        $cg = Resolve-DotNetAndCrossgen -ModelerDir $modelerDir
        Write-Host "  Detected .NET $($cg.DotNetVersion) | Crossgen2: $($cg.CrossgenExe)" -ForegroundColor Cyan

        # 1. Lossless backup of original IL DLLs & runtimeconfig.json
        if (-not (Test-Path $backupDir)) {
            Write-Host "[1/5] Creating lossless IL backup -> $backupDir" -ForegroundColor Yellow
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
            Get-ChildItem $modelerDir -File -Filter *.dll | Copy-Item -Destination $backupDir -Force
            Get-ChildItem $modelerDir -File -Filter *.runtimeconfig.json | Copy-Item -Destination $backupDir -Force
            $extSrc = Join-Path $modelerDir "extensions"
            if (Test-Path $extSrc) { Copy-Item $extSrc (Join-Path $backupDir "extensions") -Recurse -Force }
            Write-Host "  + Backed up $((Get-ChildItem $backupDir -Recurse -File).Count) original files."
        } else {
            Write-Host "[1/5] Using existing original IL backup at $backupDir." -ForegroundColor Yellow
        }

        # 2. Compile managed DLLs from backupDir
        if (Test-Path $stageDir) { Remove-Item $stageDir -Recurse -Force }
        New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

        $topDlls   = Get-ChildItem $backupDir -File -Filter *.dll | Where-Object { Test-ManagedPE $_.FullName }
        $localRefs = Join-Path $backupDir "*.dll"
        $jobs      = New-Object System.Collections.Generic.List[object]

        foreach ($dll in $topDlls) {
            $outFile = Join-Path $stageDir $dll.Name
            $argStr  = "`"$($dll.FullName)`" -o `"$outFile`" -r `"$($cg.NetCoreRef)`" -r `"$($cg.WinDeskRef)`" -r `"$localRefs`" --targetarch x64 --targetos windows --instruction-set $targetIsa -O --resilient --compilebubblegenerics --parallelism 2"
            $jobs.Add([PSCustomObject]@{ Label = $dll.Name; InFile = $dll.FullName; OutFile = $outFile; DstFile = (Join-Path $modelerDir $dll.Name); Args = $argStr })
        }

        $extBackup = Join-Path $backupDir "extensions"
        if (Test-Path $extBackup) {
            $extDlls = Get-ChildItem $extBackup -Recurse -File -Filter *.dll | Where-Object { Test-ManagedPE $_.FullName }
            $extIdx = 0
            foreach ($dll in $extDlls) {
                $rel        = $dll.FullName.Substring($backupDir.Length + 1)
                $outFile    = Join-Path $stageDir ("ext_{0}_{1}" -f $extIdx, $dll.Name)
                $extIdx++
                $extDirRefs = Join-Path $dll.DirectoryName "*.dll"
                $argStr     = "`"$($dll.FullName)`" -o `"$outFile`" -r `"$($cg.NetCoreRef)`" -r `"$($cg.WinDeskRef)`" -r `"$localRefs`" -r `"$extDirRefs`" --targetarch x64 --targetos windows --instruction-set $targetIsa -O --resilient --compilebubblegenerics --parallelism 2"
                $jobs.Add([PSCustomObject]@{ Label = $rel; InFile = $dll.FullName; OutFile = $outFile; DstFile = (Join-Path $modelerDir $rel); Args = $argStr })
            }
        }

        Write-Host "[2/5] Compiling $($jobs.Count) managed assemblies to $targetIsa ReadyToRun (concurrency=$Concurrency)..." -ForegroundColor Yellow
        $res = Invoke-CrossgenBatch -CrossgenExe $cg.CrossgenExe -Jobs $jobs -MaxParallel $Concurrency

        # 3. Install R2R outputs
        Write-Host "[3/5] Installing $($res.Ok)/$($jobs.Count) R2R assemblies into $modelerDir..." -ForegroundColor Yellow
        $origBytes = [long]0; $r2rBytes = [long]0; $installed = 0
        foreach ($j in $jobs) {
            if (Test-Path $j.OutFile) {
                $origBytes += (Get-Item $j.InFile).Length
                $r2rBytes  += (Get-Item $j.OutFile).Length
                Copy-Item $j.OutFile $j.DstFile -Force
                $installed++
            }
        }
        Remove-Item $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host ("  + Installed {0} R2R DLLs in {1:F1}s ({2:F1} MB -> {3:F1} MB, +{4:F1} MB disk)" -f $installed, $res.Elapsed, ($origBytes/1MB), ($r2rBytes/1MB), (($r2rBytes - $origBytes)/1MB)) -ForegroundColor Green
        if ($res.Fail -gt 0) {
            Write-Host ("  ! Skipped {0} assembly(ies) (kept original IL): {1}" -f $res.Fail, ($res.Failed -join ", ")) -ForegroundColor DarkYellow
        }

        # 4. Tune *.runtimeconfig.json
        Write-Host "[4/5] Tuning runtimeconfig.json & verifying..." -ForegroundColor Yellow
        Set-RuntimeConfigProperties -Path (Join-Path $modelerDir "studiopro.runtimeconfig.json") -Props @{
            "System.Runtime.TieredCompilation" = $false
        }
        Set-RuntimeConfigProperties -Path (Join-Path $modelerDir "mxbuild.runtimeconfig.json") -Props @{
            "System.Runtime.TieredCompilation" = $false
            "System.GC.Server"                 = $true
        }
        Set-RuntimeConfigProperties -Path (Join-Path $modelerDir "mx.runtimeconfig.json") -Props @{
            "System.Runtime.TieredCompilation" = $false
        }
    }

    # Smoke test mx.exe --help
    $mxExe = Join-Path $modelerDir "mx.exe"
    if (Test-Path $mxExe) {
        $helpOut = (& $mxExe --help 2>&1) -join "`n"
        if (($LASTEXITCODE -notin @(0, 1)) -or ($helpOut -notmatch "List of available commands") -or ($helpOut -match "Fatal error|Unhandled exception")) {
            throw "Smoke check failed for $mxExe (exit=$LASTEXITCODE). Run scripts\05-r2r-revert-admin.ps1 to restore!"
        }
        Write-Host "  + Smoke test PASSED: mx.exe --help booted cleanly in R2R native code" -ForegroundColor Green
    }

    # 5. Train Runtime JVM startup caches if missing
    if (-not $SkipAot) {
        Write-Host "[5/5] Checking/training Runtime JVM startup caches..." -ForegroundColor Yellow
        Train-RuntimeCache -Version $ver -JavaExe $Jdk21Exe -Mode "jdk21" -OutFile (Join-Path $AotCacheDir "mx$ver-jdk21.jsa")
        $verObj = $null
        if ([version]::TryParse(($ver -replace '-.*$', ''), [ref]$verObj) -and ($verObj -ge [version]"11.15.0")) {
            Train-RuntimeCache -Version $ver -JavaExe $Jdk25Exe -Mode "jdk25" -OutFile (Join-Path $AotCacheDir "mx$ver-jdk25.aot")
        }
    }
}

Remove-Item $StageRoot -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "`nAll done! To revert any version, run: scripts\05-r2r-revert-admin.ps1" -ForegroundColor Green
