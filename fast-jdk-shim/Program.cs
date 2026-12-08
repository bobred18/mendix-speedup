using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

internal static class Program
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoType, IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    private static IntPtr CreateKillOnCloseJob()
    {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return IntPtr.Zero;
        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int size = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
        IntPtr ptr = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(info, ptr, false);
            SetInformationJobObject(job, 9 /* ExtendedLimitInformation */, ptr, (uint)size);
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
        return job;
    }

    public static int Main(string[] args)
    {
        string exeDir = Path.GetDirectoryName(Environment.ProcessPath) ?? AppContext.BaseDirectory;
        string cfgFile = Path.Combine(exeDir, "real-java.txt");
        if (!File.Exists(cfgFile))
        {
            Console.Error.WriteLine($"FastJavaShim error: missing {cfgFile}");
            return 1;
        }
        string realJava = File.ReadAllText(cfgFile).Trim();

        var finalArgs = new List<string>(args.Length + 8);
        bool disabled = Environment.GetEnvironmentVariable("MENDIX_DISABLE_FAST_JVM") == "1";

        string launcherArg = null;
        if (!disabled)
        {
            foreach (string a in args)
            {
                if (a.IndexOf("runtimelauncher.jar", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    launcherArg = a;
                    break;
                }
            }
        }

        if (launcherArg != null)
        {
            bool hasXmx = false, hasXms = false, hasNewSize = false, hasGc = false,
                 hasTiered = false, hasAgent = false, hasAot = false, hasJfr = false;
            foreach (string a in args)
            {
                if (a.StartsWith("-Xmx", StringComparison.Ordinal)) hasXmx = true;
                else if (a.StartsWith("-Xms", StringComparison.Ordinal)) hasXms = true;
                else if (a.StartsWith("-XX:NewSize", StringComparison.Ordinal) || a.StartsWith("-Xmn", StringComparison.Ordinal)) hasNewSize = true;
                else if (a.StartsWith("-XX:+Use", StringComparison.Ordinal) && a.EndsWith("GC", StringComparison.Ordinal)) hasGc = true;
                else if (a.StartsWith("-XX:TieredStopAtLevel", StringComparison.Ordinal)) hasTiered = true;
                else if (a.StartsWith("-javaagent:", StringComparison.OrdinalIgnoreCase)) hasAgent = true;
                else if (a.StartsWith("-XX:StartFlightRecording", StringComparison.OrdinalIgnoreCase)) hasJfr = true;
                else if (a.StartsWith("-XX:AOTCache", StringComparison.Ordinal)
                      || a.StartsWith("-XX:SharedArchiveFile", StringComparison.Ordinal)
                      || a.StartsWith("-XX:ArchiveClassesAtExit", StringComparison.Ordinal)) hasAot = true;
            }

            bool isJdk25 = realJava.IndexOf("jdk-25", StringComparison.OrdinalIgnoreCase) >= 0
                        || realJava.IndexOf("jdk25", StringComparison.OrdinalIgnoreCase) >= 0
                        || exeDir.IndexOf("jdk-25", StringComparison.OrdinalIgnoreCase) >= 0;
            bool isJdk21 = realJava.IndexOf("jdk-21", StringComparison.OrdinalIgnoreCase) >= 0
                        || realJava.IndexOf("jdk21", StringComparison.OrdinalIgnoreCase) >= 0
                        || exeDir.IndexOf("jdk-21", StringComparison.OrdinalIgnoreCase) >= 0;

            if (!hasAgent && !hasAot && !hasJfr && !hasXmx && !hasGc)
            {
                var m = Regex.Match(launcherArg, @"Mendix[\\/]([0-9]+\.[0-9]+\.[0-9]+)[\\/]", RegexOptions.IgnoreCase);
                if (m.Success)
                {
                    string ver = m.Groups[1].Value;
                    string cacheDir = Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                        "Mendix", "aot-cache");
                    if (isJdk25)
                    {
                        string aotPath = Path.Combine(cacheDir, $"mx{ver}-jdk25.aot");
                        if (File.Exists(aotPath))
                        {
                            finalArgs.Add($"-XX:AOTCache={aotPath}");
                        }
                    }
                    else if (isJdk21)
                    {
                        string jsaPath = Path.Combine(cacheDir, $"mx{ver}-jdk21.jsa");
                        if (File.Exists(jsaPath))
                        {
                            finalArgs.Add($"-XX:SharedArchiveFile={jsaPath}");
                        }
                    }
                }
            }

            if (!hasTiered)
                finalArgs.Add("-XX:TieredStopAtLevel=1");
            if (!hasGc)
                finalArgs.Add("-XX:+UseSerialGC");
            if (!hasXms)
                finalArgs.Add("-Xms384m");
            if (!hasNewSize)
                finalArgs.Add("-XX:NewSize=256m");
            if (!hasXmx)
                finalArgs.Add("-Xmx1024m");
        }

        finalArgs.AddRange(args);

        var psi = new ProcessStartInfo(realJava)
        {
            UseShellExecute = false,
            RedirectStandardInput = false,
            RedirectStandardOutput = false,
            RedirectStandardError = false,
        };
        foreach (string a in finalArgs) psi.ArgumentList.Add(a);

        // Ensure child processes see the real JAVA_HOME rather than the shim directory.
        string realHome = Path.GetDirectoryName(Path.GetDirectoryName(realJava));
        if (!string.IsNullOrEmpty(realHome))
        {
            psi.Environment["JAVA_HOME"] = realHome;
        }

        // Attach Kill-On-Close Job Object ONLY for Mendix Runtime (runtimelauncher.jar).
        // Wrapping Gradle clients in a Kill-On-Close Job kills the background GradleDaemon on exit.
        IntPtr job = launcherArg != null ? CreateKillOnCloseJob() : IntPtr.Zero;
        using var proc = Process.Start(psi);
        if (proc == null) return 1;
        if (job != IntPtr.Zero)
        {
            AssignProcessToJobObject(job, proc.Handle);
        }

        Console.CancelKeyPress += (_, e) => { e.Cancel = true; };
        proc.WaitForExit();
        return proc.ExitCode;
    }
}
