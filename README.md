# mendix-speedup

Modular, reversible Windows toolkit that cuts Mendix 11 local deploy (`mxbuild`), Runtime startup, Studio Pro launch, project open, and Git times — with lossless backups and 1-click revert for every step.

Tested on **Windows 11**, **Mendix 11.12.4 / 11.12.6 / 11.17.0**, **Intel i7-12700H**, **16 GB RAM**, **NVMe SSD**.

---

## Measured Results

| Workflow | Before | After | Gain | Main Driver |
|---|---:|---:|---:|---|
| **`mxbuild --target=deploy`** (medium 11.17.0 app) | `82.8 s` (`80.5 s` post-AV) | **`15.3 s`** (`18.0 s` cold daemon) | **5.4× faster (-82%)** | Crossgen2 R2R + `TieredComp=0` + `gcServer=1` + persistent Gradle daemon |
| **`mxbuild --serve`** incremental rebuild | — | **`5.8 s`** | — | Warm model in RAM + R2R |
| **Local Runtime boot** (`11.17.0`, JDK 25, single-start) | `7.94 s` (stock JDK 21) | **`3.81 s`** | **2.1× faster (-52%)** | JDK 25 AOTCache + `TieredStopAtLevel=1` + `SerialGC` + `NewSize=256m` |
| **Local Runtime boot** (`11.12.6`, JDK 21, single-start) | `5.68 s` (stock JDK 21) | **`3.37 s`** | **1.7× faster (-41%)** | JDK 21 Dynamic AppCDS + `TieredStopAtLevel=1` + `NewSize=256m` |
| **Studio Pro `11.17.0` startup** (warm) | `28.4 s` | **`21.4 s`** | **1.32× faster (-25%)** | Crossgen2 R2R (`x86-64-v3`) + `TieredCompilation=false` |
| **Studio Pro `11.12.4` startup** (warm) | `30.3 s` | **`22.2 s`** | **1.36× faster (-27%)** | Crossgen2 R2R (`x86-64-v3`) + `TieredCompilation=false` |
| **Project Open** (11.17.0, SP start → UI loaded) | `19.4 s` | **`14.3 s`** | **1.35× faster (-26%)** | R2R cuts model deserialization + `.mpk` sync JIT by ~70% |
| **Gradle Java compile** (unchanged / 1-file edit) | `30–47 s` | **`1–2 s`** / **`5.8 s`** | **up to 20×** | Persistent daemon + incremental `JavaCompile` |
| **`git status -u --porcelain`** (run ~7× on open) | `477 ms` cold / `314 ms` warm | **`126 ms`** | **3.8× faster** | `fsmonitor`, `untrackedCache`, `preloadIndex`, `fscache` |

Why so much headroom existed: Mendix Studio Pro and `mxbuild` ship **0 / 389 managed `.NET 10` DLLs** compiled as ReadyToRun, causing **18–21 s** of CPU JIT on every Studio Pro launch and **55.8 s** of CPU JIT (59,199 methods) on every `mxbuild` run.

---

## Exactly What Each Script Changes on Your Machine

Every script is independent — run all of them or pick only the ones you want.

| # | Script | Admin? | Exact Changes Made | Disk Impact | Revert Script |
|---|---|:-:|---|---|---|
| **01** | [`scripts/01-os-defender-admin.ps1`](scripts/01-os-defender-admin.ps1) | Yes | Adds Windows Defender path exclusions (`Program Files\Mendix`, `Eclipse Adoptium`, `dotnet`, `Git`, `~/.gradle`, `%LOCALAPPDATA%\Mendix`, your `-ProjectPaths`), full-path process exclusions for installed JDK/Git/Mendix tools + Mendix `.exe` names, `fsutil behavior set disablelastaccess 1` and `disable8dot3 1`, and sets AC-only CPU min state to `100%` + boost mode `2` (battery/DC untouched). Logs exact changes to `%LOCALAPPDATA%\Mendix\mendix-speedup-os-state.json`. | Negligible | [`scripts/01-os-defender-revert.ps1`](scripts/01-os-defender-revert.ps1) |
| **02** | [`scripts/02-gradle-fast-compile.ps1`](scripts/02-gradle-fast-compile.ps1) | No | Writes `~/.gradle/init.d/mendix-fast-compile.gradle` (disables Mendix's legacy `clean-custom-classes` task so Gradle incremental `javac` works; Studio Pro's *Clean Deployment Directory* still runs full `gradle clean`) and appends a marked block to `~/.gradle/gradle.properties` (`daemon=true`, `idletimeout=30m`, `caching=true`, `parallel=true`, `vfs.watch=true`, `-Xmx1536m`). Backs up existing `gradle.properties`. | Negligible | [`scripts/02-gradle-revert.ps1`](scripts/02-gradle-revert.ps1) |
| **03** | [`scripts/03-fast-jdk-install.ps1`](scripts/03-fast-jdk-install.ps1) | No | Compiles [`fast-jdk-shim/Program.cs`](fast-jdk-shim/Program.cs) using your local `.NET` SDK and creates `%LOCALAPPDATA%\Mendix\fast-jdk\jdk-{21,25}` (junctions `lib`/`jmods`/`conf` to your real JDK, copies `bin\`, replaces **only** `bin\java.exe` with the shim). Your real JDK under `Program Files` is **never modified**. Non-runtime calls (`javac`, Gradle) pass through untouched; `runtimelauncher.jar` launches receive AOTCache/AppCDS + `-XX:TieredStopAtLevel=1 -XX:+UseSerialGC -Xms384m -XX:NewSize=256m -Xmx1024m` and a Windows Kill-On-Close Job Object (scoped strictly to Runtime so Gradle daemons stay alive). | ~25 MB | [`scripts/03-fast-jdk-revert.ps1`](scripts/03-fast-jdk-revert.ps1) |
| **04** | [`scripts/04-git-tuning.ps1`](scripts/04-git-tuning.ps1) | No | Creates `~/.gitconfig-mendix` (`fsmonitor`, `untrackedCache`, `preloadIndex`, `fscache`, `index.threads`, `gc.auto=0`, `index.version=2`, `index.skipHash=false`) and adds `includeIf.gitdir/i:<projectPath>` entries in `~/.gitconfig` so non-Mendix repos are untouched. | Negligible | [`scripts/04-git-revert.ps1`](scripts/04-git-revert.ps1) |
| **05** | [`scripts/05-r2r-compile-admin.ps1`](scripts/05-r2r-compile-admin.ps1) | Yes | Backs up original IL DLLs, `extensions\`, and `*.runtimeconfig.json` to `C:\Program Files\Mendix\<ver>\modeler-il-backup\`. Auto-detects the `.NET` version from `studiopro.runtimeconfig.json`, downloads the matching official `Microsoft.NETCore.App.Crossgen2.win-x64` package from `api.nuget.org` into `%LOCALAPPDATA%\Mendix\perf-tools\`, compiles managed DLLs in `modeler\` + `extensions\` to native ReadyToRun (`x86-64-v3` or `x86-64-v2`), sets `System.Runtime.TieredCompilation=false` on `studiopro`/`mxbuild`/`mx` (`+ System.GC.Server=true` on `mxbuild`), smoke-tests `mx.exe --help`, and trains missing JDK 21 AppCDS (`.jsa`) and JDK 25 AOTCache (`.aot`) archives under `%LOCALAPPDATA%\Mendix\aot-cache\`. | ~340 MB per Mendix version (R2R delta + full IL backup) + ~40–130 MB per JVM cache | [`scripts/05-r2r-revert-admin.ps1`](scripts/05-r2r-revert-admin.ps1) |
| **06** | [`scripts/06-studiopro-settings.ps1`](scripts/06-studiopro-settings.ps1) | No | Backs up `%LOCALAPPDATA%\Mendix\Settings.sqlite`, points `JdkLocations` to `fast-jdk`, disables `SendAnalyticsEvents`, `RunMendixAssistBestPracticeBotOnAppOpen`, and `EnableAutoGitFetch`, and sets `AutoCheckDelay=500`. Leaves MCP server, Maia, Playwright, Gradle sync, and `RecentProjects` untouched. | ~0.5 MB backup | Copy `.bak` over `Settings.sqlite` |

---

## Security Concerns & Tradeoffs (Read Before Running)

Be explicit about what you trade for speed, especially on a **corporate/managed laptop**:

1. **Windows Defender exclusions (`01-os-defender-admin.ps1`)**
   - **Risk:** Real-time scanning is turned off for files inside the excluded directories and for file I/O done by excluded executables. While generic tools (`java.exe`, `git.exe`, `node.exe`, `dart.exe`) are excluded by **full installed path** (not bare filename, so a rogue `node.exe` in `Downloads` is still scanned), malicious code executed *through* those legitimate binaries (e.g., a compromised npm package, Gradle plugin, or malicious Java dependency inside your excluded project folder) will not be caught by Defender real-time protection.
   - **Mitigation:** Pass `-SkipDefender` if you don't want AV exclusions, or restrict `-ProjectPaths` tightly to trusted repositories only. On corporate laptops, Defender exclusions may be blocked or audited by Intune/GPO.

2. **Authenticode signatures stripped on R2R-compiled Mendix DLLs (`05-r2r-compile-admin.ps1`)**
   - **Risk:** Rewriting DLLs in `C:\Program Files\Mendix\<ver>\modeler\` with Crossgen2 strips Mendix's original Authenticode digital signature from the compiled DLLs.
   - **Impact:** On machines enforcing **WDAC (Windows Defender Application Control), AppLocker, or strict EDR** (CrowdStrike, SentinelOne, Defender for Endpoint), unsigned binaries inside `Program Files` may be blocked or trigger a security alert.
   - **Mitigation:** Skip script `05` on strictly locked-down corporate devices. On machines where you can run it, original signed IL DLLs remain untouched in `C:\Program Files\Mendix\<ver>\modeler-il-backup\` and [`05-r2r-revert-admin.ps1`](scripts/05-r2r-revert-admin.ps1) restores byte-identical signed originals in seconds.

3. **Network download of Crossgen2 (`05-r2r-compile-admin.ps1`)**
   - Fetches `Microsoft.NETCore.App.Crossgen2.win-x64.<dotnetVer>.nupkg` directly over HTTPS from `https://api.nuget.org/v3-flatcontainer/...` (Microsoft's official NuGet package).

4. **Local JVM & `.NET` JIT tradeoffs (`03` & `05`)**
   - `fast-jdk` injects `-XX:TieredStopAtLevel=1` (C1 compiler only) and `-XX:+UseSerialGC` **only** when launching `runtimelauncher.jar`. Startup is 1.6–2.1× faster and memory overhead is lower, at the cost of lower peak steady-state throughput if you run heavy local load/stress tests. Bypass anytime with `$env:MENDIX_DISABLE_FAST_JVM = "1"`. Production/cloud deployments are never affected.
   - `System.Runtime.TieredCompilation = false` on R2R-compiled `studiopro.exe` and `mxbuild.exe` keeps `.NET` executing the AOT native code instead of re-JITting hot loops with Dynamic PGO; this trades a tiny amount of long-running peak throughput for much faster startup and builds.

5. **Gradle incremental compilation edge case (`02-gradle-fast-compile.ps1`)**
   - Skipping `clean-custom-classes` relies on Gradle's own incremental `JavaCompile` tracking. If an external script edits/deletes compiled `.class` files in `deployment\run\bin` manually, run **App → Clean Deployment Directory** in Studio Pro (or set `$env:MENDIX_DISABLE_FAST_COMPILE = "1"`).
   - `org.gradle.configuration-cache=true` is **intentionally omitted** — Mendix's `:copyDeploymentArtifacts` task fails under Gradle configuration cache on both Gradle 8.5 and 9.5.1.

6. **Git `LibGit2Sharp` compatibility (`04-git-tuning.ps1`)**
   - `feature.manyFiles=true` is **intentionally omitted** because Git 2.40+ enables `index.skipHash=true` under it, writing zeroed index checksums that crash Studio Pro's embedded `LibGit2Sharp` (`invalid data in index - calculated checksum does not match expected`). Explicit `index.version=2` + `index.skipHash=false` avoids this completely.

7. **NTFS & AC power plan (`01-os-defender-admin.ps1`)**
   - `disablelastaccess 1` stops Windows from updating file "Date Accessed" timestamps on reads (standard performance tweak; skip with `-SkipNtfs`).
   - `PROCTHROTTLEMIN=100` on AC keeps CPU clocks boosted while plugged in, which increases idle power draw and fan activity on AC (battery/DC profile is untouched; skip with `-SkipPower`).

---

## Quick Start

Close all Mendix Studio Pro instances first.

### Prerequisites
- Windows 10 / 11 (x64)
- Mendix Studio Pro `11.x` installed under `C:\Program Files\Mendix\`
- `.NET` SDK (`8`, `9`, or `10`) for building the tiny `fast-jdk` C# shim (script `03`)
- JDK 21 (and optionally JDK 25 for Mendix `11.15+` AOTCache)

### Step-by-step setup

```powershell
git clone https://github.com/bobred18/mendix-speedup.git
cd mendix-speedup
```

**1. User-level optimizations (no Admin required):**
```powershell
powershell -ExecutionPolicy Bypass -File scripts\02-gradle-fast-compile.ps1
powershell -ExecutionPolicy Bypass -File scripts\03-fast-jdk-install.ps1
powershell -ExecutionPolicy Bypass -File scripts\04-git-tuning.ps1 -ProjectPaths @("$env:USERPROFILE\Mendix", "C:\dev\mendix")
powershell -ExecutionPolicy Bypass -File scripts\06-studiopro-settings.ps1
```

**2. Admin-level optimizations (run in an elevated Administrator PowerShell):**
```powershell
powershell -ExecutionPolicy Bypass -File scripts\01-os-defender-admin.ps1 -ProjectPaths @("$env:USERPROFILE\Mendix", "C:\dev\mendix")
powershell -ExecutionPolicy Bypass -File scripts\05-r2r-compile-admin.ps1 -AllNew
```

---

## Upgrading When a New Mendix Version Is Released (e.g. `11.17.1` / `11.18.0`)

Defender exclusions (`C:\Program Files\Mendix`), Gradle, Git, and Studio Pro settings migration carry over automatically. After installing any new Mendix release, close Studio Pro and run **one command** in an Administrator PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File scripts\05-r2r-compile-admin.ps1 -AllNew
```

Or target a specific version:
```powershell
powershell -ExecutionPolicy Bypass -File scripts\05-r2r-compile-admin.ps1 -Versions 11.18.0
```

It automatically detects if the new Mendix version bumped `.NET` (e.g. `10.0.16+` or `.NET 11`), downloads the matching Crossgen2 binary, backs up original IL DLLs, R2R-compiles the new install, tunes `*.runtimeconfig.json`, and trains the new Runtime AppCDS / AOTCache archives.

---

## Full Rollback

Every change is cleanly reversible:

```powershell
# Admin PowerShell
powershell -ExecutionPolicy Bypass -File scripts\05-r2r-revert-admin.ps1
powershell -ExecutionPolicy Bypass -File scripts\01-os-defender-revert.ps1

# Regular PowerShell
powershell -ExecutionPolicy Bypass -File scripts\02-gradle-revert.ps1
powershell -ExecutionPolicy Bypass -File scripts\03-fast-jdk-revert.ps1
powershell -ExecutionPolicy Bypass -File scripts\04-git-revert.ps1
```
Then restore your `%LOCALAPPDATA%\Mendix\Settings.sqlite.mendix-speedup-*.bak` backup (or point JDK locations back to your stock JDK in *Edit → Preferences → Deployment*).

## License

[MIT](LICENSE)
