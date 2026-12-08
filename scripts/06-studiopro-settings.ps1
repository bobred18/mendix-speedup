<#
.SYNOPSIS
  Applies safe Studio Pro preference tweaks in %LOCALAPPDATA%\Mendix\Settings.sqlite (with automatic backup):
    - Points JdkLocations (Java21 / Java25) to %LOCALAPPDATA%\Mendix\fast-jdk\ (if installed)
    - Sets SendAnalyticsEvents = false
    - Sets RunMendixAssistBestPracticeBotOnAppOpen = false
    - Sets EnableAutoGitFetch = false
    - Sets AutoCheckDelay = 500 (ms)
  Leaves MCP server, Maia, Playwright, Gradle sync, and RecentProjects untouched.
  Close Studio Pro before running. Does NOT require Administrator privileges.
#>
param(
    [string[]]$Versions
)

$ErrorActionPreference = "Stop"

$running = Get-Process -Name studiopro -ErrorAction SilentlyContinue
if ($running) {
    throw "Close Mendix Studio Pro before modifying Settings.sqlite."
}

$mendixLocal = Join-Path $env:LOCALAPPDATA "Mendix"
$dbPath      = Join-Path $mendixLocal "Settings.sqlite"
if (-not (Test-Path $dbPath)) {
    throw "Settings.sqlite not found at $dbPath (launch Studio Pro at least once first)."
}

$pythonCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $pythonCmd) { $pythonCmd = Get-Command py -ErrorAction SilentlyContinue }
if (-not $pythonCmd) {
    Write-Warning "Python not found on PATH. You can apply these 5 settings manually in Studio Pro -> Edit -> Preferences:"
    Write-Host "  1. Deployment -> JDK directory: point Java 21 / 25 to $mendixLocal\fast-jdk\jdk-21 (and jdk-25)"
    Write-Host "  2. General -> Send analytics events: Off"
    Write-Host "  3. Maia / Mendix Assist -> Run Best Practice Bot on app open: Off"
    Write-Host "  4. Version Control -> Enable automatic Git fetch: Off"
    Write-Host "  5. Advanced -> Auto-check delay: 500 ms"
    exit 0
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$bakPath = "$dbPath.mendix-speedup-$stamp.bak"
Copy-Item $dbPath $bakPath -Force
Write-Host "+ Backed up Settings.sqlite -> $bakPath" -ForegroundColor Yellow

$verCsv = if ($Versions -and $Versions.Count -gt 0) { $Versions -join "," } else { "" }
$pyScript = @'
import sqlite3, json, os, sys

db_path = sys.argv[1]
fast_jdk_root = sys.argv[2]
filter_vers = [v.strip() for v in sys.argv[3].split(",") if v.strip()]

jdk21 = os.path.join(fast_jdk_root, "jdk-21")
jdk25 = os.path.join(fast_jdk_root, "jdk-25")
has21 = os.path.isfile(os.path.join(jdk21, "bin", "java.exe"))
has25 = os.path.isfile(os.path.join(jdk25, "bin", "java.exe"))

con = sqlite3.connect(db_path)
rows = con.execute("SELECT Version, Settings FROM ModelerSettings").fetchall()
updated = 0
for ver, raw in rows:
    if filter_vers and ver not in filter_vers:
        continue
    if not ver.startswith("11."):
        continue
    try:
        d = json.loads(raw)
    except Exception:
        continue
    d["SendAnalyticsEvents"] = False
    d["RunMendixAssistBestPracticeBotOnAppOpen"] = False
    d["EnableAutoGitFetch"] = False
    d["AutoCheckDelay"] = 500
    jdks = d.get("JdkLocations")
    if isinstance(jdks, dict):
        if has21 and "Java21" in jdks:
            jdks["Java21"] = jdk21
        if has25 and "Java25" in jdks:
            jdks["Java25"] = jdk25
        d["JdkLocations"] = jdks
    con.execute("UPDATE ModelerSettings SET Settings=? WHERE Version=?", (json.dumps(d), ver))
    print(f"  + Updated Mendix {ver} settings (JdkLocations={d.get('JdkLocations')})")
    updated += 1

con.commit()
con.close()
print(f"Updated {updated} Mendix 11.x profile(s) in Settings.sqlite.")
'@

$pyScript | & $pythonCmd.Source - $dbPath (Join-Path $mendixLocal "fast-jdk") $verCsv
Write-Host "To revert Settings.sqlite, copy $bakPath back over $dbPath." -ForegroundColor Cyan
