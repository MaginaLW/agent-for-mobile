#Requires -Version 7

$script:DispatchBrainRepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:DispatchOpenAiSignerSubject = 'CN="OpenAI OpCo, LLC", O="OpenAI OpCo, LLC", L=San Francisco, S=California, C=US'

function ConvertTo-DispatchTomlString([AllowEmptyString()][string]$Value) {
    return '"' + ($Value -replace '\\', '\\' -replace '"', '\"') + '"'
}

function Get-DispatchProp {
    param([AllowNull()]$Obj, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return ,$p.Value
}

function Test-DispatchJsonObject([AllowNull()]$Value) {
    return $Value -is [Management.Automation.PSCustomObject] -or $Value -is [Collections.IDictionary]
}

function Get-DispatchReqJsonObj([AllowNull()]$Obj, [string]$Name, [string]$Err) {
    $p = if ($null -eq $Obj) { $null } else { $Obj.PSObject.Properties[$Name] }
    if ($null -eq $p -or -not (Test-DispatchJsonObject $p.Value)) { throw $Err }
    return $p.Value
}

function Get-DispatchReqJsonStr([AllowNull()]$Obj, [string]$Name, [string]$Err) {
    $p = if ($null -eq $Obj) { $null } else { $Obj.PSObject.Properties[$Name] }
    if ($null -eq $p -or $p.Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$p.Value)) { throw $Err }
    return [string]$p.Value
}

function Test-DispatchNonNegInt64([AllowNull()]$V) {
    if ($null -eq $V -or $V -is [bool]) { return $false }
    if ($V -isnot [sbyte] -and $V -isnot [byte] -and $V -isnot [int16] -and $V -isnot [uint16] -and
        $V -isnot [int32] -and $V -isnot [uint32] -and $V -isnot [int64] -and $V -isnot [uint64]) { return $false }
    try { return [Convert]::ToInt64($V, [Globalization.CultureInfo]::InvariantCulture) -ge 0 } catch { return $false }
}

function Test-DispatchNonNegNum([AllowNull()]$V) {
    if ($null -eq $V -or $V -is [bool]) { return $false }
    if ($V -isnot [sbyte] -and $V -isnot [byte] -and $V -isnot [int16] -and $V -isnot [uint16] -and
        $V -isnot [int32] -and $V -isnot [uint32] -and $V -isnot [int64] -and $V -isnot [uint64] -and
        $V -isnot [single] -and $V -isnot [double] -and $V -isnot [decimal]) { return $false }
    try {
        $n = [Convert]::ToDouble($V, [Globalization.CultureInfo]::InvariantCulture)
        return -not [double]::IsNaN($n) -and -not [double]::IsInfinity($n) -and $n -ge 0
    } catch { return $false }
}

function Get-DispatchCodexVersionContract {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$VersionOutput)
    switch -CaseSensitive ($VersionOutput) {
        'codex-cli 0.147.0' { return '0.147' }
        'codex-cli 0.149.0' { return '0.149' }
        'codex-cli 0.149.0-alpha.4.1' { return '0.149' }
        'codex-cli 0.167.0-alpha.4.1' { return '0.167' }
        'codex-cli 0.171.0' { return '0.171' }
        default { return $null }
    }
}

function Test-DispatchSupportedCodexVersion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$VersionOutput)
    return $null -ne (Get-DispatchCodexVersionContract -VersionOutput $VersionOutput)
}

function Select-DispatchCodexExecutableCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Candidates)
    $order = @('codex-cli 0.171.0','codex-cli 0.149.0','codex-cli 0.167.0-alpha.4.1','codex-cli 0.149.0-alpha.4.1','codex-cli 0.147.0')
    $norm = [Collections.Generic.List[object]]::new()
    foreach ($c in @($Candidates)) {
        if ($null -eq $c) { throw 'Codex 候选记录不能为空。' }
        $p = [string](Get-DispatchProp $c 'Path'); $v = [string](Get-DispatchProp $c 'VersionOutput'); $h = [string](Get-DispatchProp $c 'Sha256')
        if ([string]::IsNullOrWhiteSpace($p) -or [string]::IsNullOrWhiteSpace($h)) { throw 'Codex 候选缺少规范化路径或 SHA-256。' }
        $norm.Add([pscustomobject]@{ Path=[IO.Path]::GetFullPath($p); VersionOutput=$v; Sha256=$h.ToUpperInvariant(); Contract=(Get-DispatchCodexVersionContract -VersionOutput $v) })
    }
    $unknown = @($norm | Where-Object { $null -eq $_.Contract })
    foreach ($ver in $order) {
        $hits = @($norm | Where-Object { $_.VersionOutput -ceq $ver })
        if ($hits.Count -eq 0) { continue }
        $hashes = @($hits | Select-Object -ExpandProperty Sha256 -Unique)
        if ($hashes.Count -ne 1) { throw "同一最高优先级 Codex 契约存在不同二进制哈希，拒绝任意选择：$ver" }
        $paths = [string[]]@($hits | Select-Object -ExpandProperty Path)
        [Array]::Sort($paths, [StringComparer]::OrdinalIgnoreCase)
        return [pscustomobject]@{
            SelectedPath=$paths[0]; VersionOutput=$ver; Contract=(Get-DispatchCodexVersionContract -VersionOutput $ver)
            Sha256=$hashes[0]; UnknownVersions=[string[]]@($unknown | ForEach-Object VersionOutput | Sort-Object -Unique)
        }
    }
    $diag = @($unknown | ForEach-Object { if ([string]::IsNullOrWhiteSpace($_.VersionOutput)) { '<empty-or-probe-failed>' } else { $_.VersionOutput } } | Sort-Object -Unique) -join ', '
    throw "找不到已验证的 Codex CLI；探测到的未知版本：$(if ($diag) { $diag } else { '<none>' })"
}

function Initialize-DispatchNativeRunner {
    if (-not ('AgentMobileDispatchRunner' -as [type])) {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class AgentMobileDispatchRunResult {
    public bool TimedOut { get; set; }
    public int ExitCode { get; set; }
    public bool StdoutLimitReached { get; set; }
    public bool StderrLimitReached { get; set; }
    public string PumpFailure { get; set; }
}

public static class AgentMobileDispatchRunner {
    [StructLayout(LayoutKind.Sequential)] private struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; [MarshalAs(UnmanagedType.Bool)] public bool bInheritHandle; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] private struct STARTUPINFO {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute;
        public uint dwFlags; public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)] private struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] private struct IO_COUNTERS { public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount, ReadTransferCount, WriteTransferCount, OtherTransferCount; }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation; public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    [StructLayout(LayoutKind.Sequential)] private struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION {
        public long TotalUserTime, TotalKernelTime, ThisPeriodTotalUserTime, ThisPeriodTotalKernelTime;
        public uint TotalPageFaultCount, TotalProcesses, ActiveProcesses, TotalTerminatedProcesses;
    }
    private sealed class PumpRes { public bool Limit; public string Failure = ""; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateJobObject(IntPtr a, string n);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(IntPtr j, int c, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION i, uint l);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(IntPtr j, IntPtr p);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateJobObject(IntPtr j, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool QueryInformationJobObject(IntPtr j, int c, out JOBOBJECT_BASIC_ACCOUNTING_INFORMATION i, uint l, IntPtr r);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr CreateFile(string n, uint a, uint s, ref SECURITY_ATTRIBUTES sa, uint cr, uint f, IntPtr t);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inh, uint fl, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint ResumeThread(IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool TerminateProcess(IntPtr p, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetExitCodeProcess(IntPtr p, out uint code);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr h);

    private static string Quote(string v) {
        if (v.Length > 0 && v.IndexOfAny(new[] { ' ', '\t', '\n', '\v', '"' }) < 0) return v;
        var sb = new StringBuilder("\""); int sl = 0;
        foreach (char c in v) {
            if (c == '\\') { sl++; continue; }
            if (c == '"') { sb.Append('\\', sl * 2 + 1).Append('"'); sl = 0; continue; }
            sb.Append('\\', sl).Append(c); sl = 0;
        }
        return sb.Append('\\', sl * 2).Append('"').ToString();
    }

    private static IntPtr BuildEnv(string[] entries, out int byteLen) {
        Array.Sort(entries, StringComparer.OrdinalIgnoreCase);
        byte[] bytes = Encoding.Unicode.GetBytes(string.Join("\0", entries) + "\0\0");
        byteLen = bytes.Length;
        IntPtr ptr = Marshal.AllocHGlobal(byteLen);
        Marshal.Copy(bytes, 0, ptr, byteLen);
        Array.Clear(bytes, 0, byteLen);
        return ptr;
    }

    private static Task<PumpRes> StartPump(Stream src, string dst, long cap, IntPtr job, uint capExit, uint errExit) {
        if (cap <= 0) throw new ArgumentOutOfRangeException("cap");
        return Task.Run(() => {
            byte[] buf = new byte[Math.Min(65536, (int)Math.Max(4096L, cap))];
            long written = 0;
            try {
                using (var fs = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.Read, buf.Length, FileOptions.SequentialScan)) {
                    while (true) {
                        int n = src.Read(buf, 0, buf.Length);
                        if (n == 0) break;
                        int take = (int)Math.Min((long)n, Math.Max(0L, cap - written));
                        if (take > 0) { fs.Write(buf, 0, take); written += take; }
                        if (written >= cap) {
                            fs.Flush();
                            if (!TerminateJobObject(job, capExit)) return new PumpRes { Limit = true, Failure = "job-terminate-" + Marshal.GetLastWin32Error() };
                            return new PumpRes { Limit = true };
                        }
                    }
                    fs.Flush();
                }
                return new PumpRes();
            } catch (Exception ex) {
                TerminateJobObject(job, errExit);
                return new PumpRes { Failure = ex.GetType().Name };
            } finally { Array.Clear(buf, 0, buf.Length); }
        });
    }

    private static bool WaitJobEmpty(IntPtr job, int ms) {
        long deadline = Environment.TickCount64 + ms;
        while (true) {
            JOBOBJECT_BASIC_ACCOUNTING_INFORMATION info;
            if (!QueryInformationJobObject(job, 1, out info, (uint)Marshal.SizeOf<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>(), IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (info.ActiveProcesses == 0) return true;
            if (Environment.TickCount64 >= deadline) return false;
            Thread.Sleep(20);
        }
    }

    private static void DrainJob(IntPtr job, uint code) {
        if (!TerminateJobObject(job, code)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (WaitJobEmpty(job, 10000)) return;
        if (!TerminateJobObject(job, code)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (!WaitJobEmpty(job, 10000)) throw new TimeoutException("Dispatch Job did not drain");
    }

    private static void TerminateUnassigned(IntPtr proc) {
        if (!TerminateProcess(proc, 1)) {
            int err = Marshal.GetLastWin32Error();
            if (WaitForSingleObject(proc, 0) != 0) throw new Win32Exception(err);
        }
        uint w = WaitForSingleObject(proc, 5000);
        if (w == 0x102) throw new TimeoutException("Unassigned process did not terminate");
        if (w != 0) throw new Win32Exception(Marshal.GetLastWin32Error());
        uint ec;
        if (!GetExitCodeProcess(proc, out ec)) throw new Win32Exception(Marshal.GetLastWin32Error());
        if (ec == 259) throw new InvalidOperationException("Unassigned process is still active");
    }

    public static AgentMobileDispatchRunResult Run(
        string executable, string[] arguments, string workingDirectory, string stdinPath,
        string stdoutPath, string stderrPath, string[] environment, long stdoutLimitBytes,
        long stderrLimitBytes, uint timeoutMilliseconds, uint outputLimitExitCode,
        uint pumpFailureExitCode, bool forceAssignFailureForTest) {
        IntPtr job = IntPtr.Zero, input = IntPtr.Zero, envBlock = IntPtr.Zero;
        int envLen = 0;
        AnonymousPipeServerStream outPipe = null, errPipe = null;
        Task<PumpRes> outPump = null, errPump = null;
        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        bool assigned = false, drained = false;
        try {
            job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            var lim = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            lim.BasicLimitInformation.LimitFlags = 0x2000; // KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(job, 9, ref lim, (uint)Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            var sa = new SECURITY_ATTRIBUTES { nLength = Marshal.SizeOf<SECURITY_ATTRIBUTES>(), bInheritHandle = true };
            input = CreateFile(stdinPath, 0x80000000u, 3u, ref sa, 3u, 0u, IntPtr.Zero);
            if (input == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
            outPipe = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);
            errPipe = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable);

            var si = new STARTUPINFO {
                cb = Marshal.SizeOf<STARTUPINFO>(), dwFlags = 0x100u, hStdInput = input,
                hStdOutput = outPipe.ClientSafePipeHandle.DangerousGetHandle(),
                hStdError = errPipe.ClientSafePipeHandle.DangerousGetHandle()
            };
            var cmd = new StringBuilder(Quote(executable));
            if (arguments != null) foreach (string a in arguments) cmd.Append(' ').Append(Quote(a));
            envBlock = BuildEnv(environment ?? Array.Empty<string>(), out envLen);
            if (!CreateProcess(executable, cmd, IntPtr.Zero, IntPtr.Zero, true, 0x08000404u, envBlock, workingDirectory, ref si, out pi))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            outPipe.DisposeLocalCopyOfClientHandle();
            errPipe.DisposeLocalCopyOfClientHandle();

            if (forceAssignFailureForTest) throw new InvalidOperationException("fixture_forced_assign_failure");
            if (!AssignProcessToJobObject(job, pi.hProcess)) throw new Win32Exception(Marshal.GetLastWin32Error());
            assigned = true;
            outPump = StartPump(outPipe, stdoutPath, stdoutLimitBytes, job, outputLimitExitCode, pumpFailureExitCode);
            errPump = StartPump(errPipe, stderrPath, stderrLimitBytes, job, outputLimitExitCode, pumpFailureExitCode);
            if (ResumeThread(pi.hThread) == 0xffffffffu) throw new Win32Exception(Marshal.GetLastWin32Error());

            long deadline = Environment.TickCount64 + timeoutMilliseconds;
            bool timedOut = false, exited = false;
            while (true) {
                uint w = WaitForSingleObject(pi.hProcess, 25);
                if (w == 0) { exited = true; break; }
                if (w != 0x102) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (outPump.IsCompleted && (outPump.IsFaulted || outPump.IsCanceled || outPump.Result.Limit || outPump.Result.Failure.Length > 0)) break;
                if (errPump.IsCompleted && (errPump.IsFaulted || errPump.IsCanceled || errPump.Result.Limit || errPump.Result.Failure.Length > 0)) break;
                if (Environment.TickCount64 >= deadline) { timedOut = true; break; }
            }
            uint exitCode = 1;
            if (exited && !GetExitCodeProcess(pi.hProcess, out exitCode)) throw new Win32Exception(Marshal.GetLastWin32Error());
            DrainJob(job, 1); drained = true;
            PumpRes oRes = outPump.GetAwaiter().GetResult(), eRes = errPump.GetAwaiter().GetResult();
            string fail = oRes.Failure.Length > 0 && eRes.Failure.Length > 0 ? "stdout-" + oRes.Failure + "+stderr-" + eRes.Failure
                : oRes.Failure.Length > 0 ? "stdout-" + oRes.Failure : eRes.Failure.Length > 0 ? "stderr-" + eRes.Failure : "";
            return new AgentMobileDispatchRunResult {
                TimedOut = timedOut, ExitCode = unchecked((int)exitCode),
                StdoutLimitReached = oRes.Limit || exitCode == outputLimitExitCode,
                StderrLimitReached = eRes.Limit || exitCode == outputLimitExitCode,
                PumpFailure = fail
            };
        } catch (Exception ex) {
            try {
                if (pi.hProcess != IntPtr.Zero && !assigned) TerminateUnassigned(pi.hProcess);
                else if (assigned && job != IntPtr.Zero && !drained) { DrainJob(job, 1); drained = true; }
                if (outPump != null) outPump.GetAwaiter().GetResult();
                if (errPump != null) errPump.GetAwaiter().GetResult();
            } catch (Exception cl) { throw new InvalidOperationException("Dispatch process failed and cleanup incomplete", new AggregateException(ex, cl)); }
            throw;
        } finally {
            if (envBlock != IntPtr.Zero) { if (envLen > 0) Marshal.Copy(new byte[envLen], 0, envBlock, envLen); Marshal.FreeHGlobal(envBlock); }
            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            if (input != IntPtr.Zero && input != new IntPtr(-1)) CloseHandle(input);
            if (outPipe != null) outPipe.Dispose();
            if (errPipe != null) errPipe.Dispose();
            if (job != IntPtr.Zero) CloseHandle(job);
        }
    }
}
'@
    }
    return [AgentMobileDispatchRunner]
}

function Invoke-DispatchCodexVersionProbe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ExecutablePath,
        [ValidateRange(1, 30000)][int]$TimeoutMilliseconds = 5000,
        [switch]$ForceAssignFailureForTest
    )
    $runner = Initialize-DispatchNativeRunner
    $envList = [Collections.Generic.List[string]]::new()
    foreach ($n in @('SystemRoot','WINDIR','ComSpec','OS','TEMP','TMP','PATH','PATHEXT')) {
        $v = [Environment]::GetEnvironmentVariable($n, [EnvironmentVariableTarget]::Process)
        if ($null -ne $v) { $envList.Add("$n=$v") }
    }
    $full = [IO.Path]::GetFullPath($ExecutablePath)
    $outPath = [IO.Path]::GetTempFileName(); $errPath = [IO.Path]::GetTempFileName()
    try {
        $r = $runner::Run($full, [string[]]@('--version'), [IO.Path]::GetDirectoryName($full), 'NUL',
            $outPath, $errPath, $envList.ToArray(), 4096L, 4096L, [uint32]$TimeoutMilliseconds, 86u, 87u, [bool]$ForceAssignFailureForTest)
        if ($r.StdoutLimitReached -or $r.StderrLimitReached) { throw 'Codex version probe stdout/stderr exceeded byte limit' }
        if (-not [string]::IsNullOrEmpty($r.PumpFailure)) { throw "Codex version probe pump failed: $($r.PumpFailure)" }
        if ($r.TimedOut) { throw 'codex.exe --version 未在 5 秒内成功返回。' }
        if ($r.ExitCode -ne 0) { throw 'codex.exe --version 返回非零退出码。' }
        if ((Get-Item -LiteralPath $outPath -Force).Length -gt 4096) { throw 'codex.exe --version 输出异常过大。' }
        if ((Get-Item -LiteralPath $errPath -Force).Length -gt 4096) { throw 'codex.exe --version stderr 异常过大。' }
        return [IO.File]::ReadAllText($outPath, [Text.UTF8Encoding]::new($false, $true)).Trim()
    } finally {
        Remove-Item -LiteralPath $outPath, $errPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-DispatchBrainProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ExecutablePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][string]$PromptPath,
        [Parameter(Mandatory)][string]$TracePath,
        [Parameter(Mandatory)][string]$ErrorPath,
        [Parameter(Mandatory)][string]$ExpectedExecutableSha256,
        [Parameter(Mandatory)][bool]$RequireOpenAiSignature,
        [string]$CompanionExecutable = '',
        [string]$ExpectedCompanionSha256 = '',
        [hashtable]$SensitiveEnvironment = @{},
        [string[]]$PreserveEnvironmentNames = @(),
        [string[]]$EnvironmentAllowList = @(),
        [hashtable]$ChildEnvironmentOverrides = @{},
        [int]$TimeoutMilliseconds = 900000,
        [long]$StdoutLimitBytes = (16L * 1024L * 1024L),
        [long]$StderrLimitBytes = (4L * 1024L * 1024L)
    )
    if ([string]::IsNullOrWhiteSpace($CompanionExecutable) -xor [string]::IsNullOrWhiteSpace($ExpectedCompanionSha256)) {
        throw 'Codex companion executable 与 SHA-256 必须成对提供。'
    }
    $guards = [Collections.Generic.List[IO.FileStream]]::new()
    try {
        $targets = [Collections.Generic.List[hashtable]]::new()
        $targets.Add(@{ Path=$ExecutablePath; Sha=$ExpectedExecutableSha256; Label='dispatch brain executable'; SigLabel='Codex executable' })
        if (-not [string]::IsNullOrWhiteSpace($CompanionExecutable)) {
            $targets.Add(@{ Path=$CompanionExecutable; Sha=$ExpectedCompanionSha256; Label='Codex companion executable'; SigLabel='Codex companion executable' })
        }
        foreach ($t in $targets) {
            $item = Get-Item -LiteralPath $t.Path -Force -ErrorAction Stop
            if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
                -not [string]::IsNullOrWhiteSpace([string]$item.LinkType)) { throw "$($t.Label) 不是普通文件。" }
            $guard = [IO.File]::Open($item.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $guards.Add($guard)
            if ((Get-FileHash -InputStream $guard -Algorithm SHA256).Hash -cne $t.Sha) { throw "$($t.Label) 在验证后发生变化。" }
            if ($RequireOpenAiSignature) {
                $sig = Get-AuthenticodeSignature -LiteralPath $item.FullName
                if ($sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -cne $script:DispatchOpenAiSignerSubject) {
                    throw "$($t.SigLabel) 启动前签名复核失败。"
                }
            }
        }
        $envMap = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
        $procEnv = [Environment]::GetEnvironmentVariables([EnvironmentVariableTarget]::Process)
        if ($EnvironmentAllowList.Count -gt 0) {
            foreach ($n in $EnvironmentAllowList) { if ($procEnv.Contains($n)) { $envMap[$n] = [string]$procEnv[$n] } }
        } else {
            foreach ($e in $procEnv.GetEnumerator()) { $envMap[[string]$e.Key] = [string]$e.Value }
        }
        foreach ($n in @($PreserveEnvironmentNames)) { if ($procEnv.Contains($n)) { $envMap[$n] = [string]$procEnv[$n] } }
        foreach ($e in $ChildEnvironmentOverrides.GetEnumerator()) { $envMap[[string]$e.Key] = [string]$e.Value }
        foreach ($e in $SensitiveEnvironment.GetEnumerator()) { $envMap[[string]$e.Key] = [string]$e.Value }
        if ($null -ne (Get-Variable -Name 'DispatchLockLeaseEnvironmentVariable' -Scope Script -ErrorAction SilentlyContinue)) {
            [void]$envMap.Remove($script:DispatchLockLeaseEnvironmentVariable)
        }
        $envEntries = [string[]]@($envMap.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
        $envMap.Clear()
        $runner = Initialize-DispatchNativeRunner
        return $runner::Run([IO.Path]::GetFullPath($ExecutablePath), $Arguments, $WorkingDirectory, $PromptPath,
            $TracePath, $ErrorPath, $envEntries, $StdoutLimitBytes, $StderrLimitBytes, [uint32]$TimeoutMilliseconds, 86u, 87u, $false)
    } finally {
        foreach ($k in @($SensitiveEnvironment.Keys)) { $SensitiveEnvironment[$k] = $null; [void]$SensitiveEnvironment.Remove($k) }
        foreach ($g in $guards) { $g.Dispose() }
    }
}

function Select-DispatchCodexRootCandidates {
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$ToolchainCandidates = @(), [AllowEmptyCollection()][object[]]$OfficialCandidates = @())
    if (@($ToolchainCandidates).Count -gt 0) { return Select-DispatchCodexExecutableCandidate -Candidates @($ToolchainCandidates) }
    if (@($OfficialCandidates).Count -gt 0) { return Select-DispatchCodexExecutableCandidate -Candidates @($OfficialCandidates) }
    throw '找不到官方桌面应用 bundled codex.exe。'
}

function Test-DispatchOrdinaryNonLink($Item, [bool]$ExpectDir) {
    return ($Item.PSIsContainer -eq $ExpectDir) -and (($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and [string]::IsNullOrWhiteSpace([string]$Item.LinkType)
}

function Get-DispatchVerifiedCodexCandidatesInRoot {
    param([string]$RootPath, [string[]]$AncestorDirectories = @(), [string]$RootLabel, [switch]$AllowDirectExecutable)
    foreach ($dir in (@($AncestorDirectories) + @($RootPath))) {
        if (-not (Test-DispatchOrdinaryNonLink (Get-Item -LiteralPath $dir -Force -ErrorAction Stop) $true)) {
            throw "$RootLabel 路径含 reparse/link，拒绝启动。"
        }
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $files = [Collections.Generic.List[IO.FileInfo]]::new()
    $addIfLeaf = {
        param($p)
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $fi = Get-Item -LiteralPath $p -Force
            if ($seen.Add([IO.Path]::GetFullPath($fi.FullName))) { $files.Add($fi) }
        }
    }
    if ($AllowDirectExecutable) { & $addIfLeaf (Join-Path $RootPath 'codex.exe') }
    foreach ($sub in @(Get-ChildItem -LiteralPath $RootPath -Directory -Force)) {
        if (Test-DispatchOrdinaryNonLink $sub $true) { & $addIfLeaf (Join-Path $sub.FullName 'codex.exe') }
    }
    $probed = [Collections.Generic.List[object]]::new()
    foreach ($c in $files) {
        if (-not (Test-DispatchOrdinaryNonLink $c $false)) { throw 'codex.exe 候选是 reparse/link，拒绝启动。' }
        $g = [IO.File]::Open($c.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $sig = Get-AuthenticodeSignature -LiteralPath $c.FullName
            if ($sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -cne $script:DispatchOpenAiSignerSubject) {
                throw 'codex.exe 候选签名不是有效的 OpenAI OpCo 签名。'
            }
            $ver = ''; try { $ver = Invoke-DispatchCodexVersionProbe -ExecutablePath $c.FullName } catch { $ver = '' }
            $g.Position = 0
            $probed.Add([pscustomobject]@{ Path=[IO.Path]::GetFullPath($c.FullName); VersionOutput=$ver; Sha256=(Get-FileHash -InputStream $g -Algorithm SHA256).Hash })
        } finally { $g.Dispose() }
    }
    return ,$probed.ToArray()
}

function Test-DispatchCodexRequiresCompanionHost {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Contract)
    return $Contract -ceq '0.171'
}

function Resolve-DispatchTrustedCodexCompanionHost {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CodexExecutablePath)
    $cp = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($CodexExecutablePath))) 'codex-code-mode-host.exe'
    $item = Get-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { throw 'Codex 0.171.0 缺少同目录配套的 codex-code-mode-host.exe，拒绝启动。' }
    if (-not (Test-DispatchOrdinaryNonLink $item $false)) { throw 'codex-code-mode-host.exe 不是普通文件或含 reparse/link，拒绝启动。' }
    $g = [IO.File]::Open($item.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $item.FullName
        if ($sig.Status -ne 'Valid' -or [string]$sig.SignerCertificate.Subject -cne $script:DispatchOpenAiSignerSubject) {
            throw 'codex-code-mode-host.exe 签名不是有效的 OpenAI OpCo 签名。'
        }
        $g.Position = 0
        return [pscustomobject]@{ Path=[IO.Path]::GetFullPath($item.FullName); Sha256=(Get-FileHash -InputStream $g -Algorithm SHA256).Hash }
    } finally { $g.Dispose() }
}

function Resolve-DispatchTrustedCodexExecutable {
    [CmdletBinding()]
    param(
        [ref]$VersionOutput, [ref]$Sha256, [ref]$CompanionPath, [ref]$CompanionSha256,
        [string]$ToolchainBinRoot = '', [string]$OfficialBinRoot = ''
    )
    if ([string]::IsNullOrWhiteSpace($ToolchainBinRoot)) { $ToolchainBinRoot = Join-Path $script:DispatchBrainRepoRoot 'toolchain\codex' }
    $tcCands = @()
    if (Get-Item -LiteralPath $ToolchainBinRoot -Force -ErrorAction SilentlyContinue) {
        $tcCands = Get-DispatchVerifiedCodexCandidatesInRoot -RootPath $ToolchainBinRoot `
            -AncestorDirectories @((Split-Path -Parent ([IO.Path]::GetFullPath($ToolchainBinRoot)))) `
            -RootLabel 'Codex 钉定 toolchain\codex' -AllowDirectExecutable
    }
    $sel = if ($tcCands.Count -gt 0) { Select-DispatchCodexRootCandidates -ToolchainCandidates $tcCands }
    else {
        $anc = @()
        if ([string]::IsNullOrWhiteSpace($OfficialBinRoot)) {
            $lad = [IO.Path]::GetFullPath([Environment]::GetFolderPath('LocalApplicationData'))
            $OfficialBinRoot = Join-Path $lad 'OpenAI\Codex\bin'
            $anc = @($lad, (Join-Path $lad 'OpenAI'), (Join-Path $lad 'OpenAI\Codex'))
        }
        Select-DispatchCodexRootCandidates -OfficialCandidates (Get-DispatchVerifiedCodexCandidatesInRoot -RootPath $OfficialBinRoot -AncestorDirectories $anc -RootLabel 'Codex 官方 bin')
    }
    $cPath = ''; $cSha = ''
    if (Test-DispatchCodexRequiresCompanionHost -Contract $sel.Contract) {
        $comp = Resolve-DispatchTrustedCodexCompanionHost -CodexExecutablePath $sel.SelectedPath
        $cPath = $comp.Path; $cSha = $comp.Sha256
    }
    if ($sel.UnknownVersions.Count -gt 0) { Write-Warning ('忽略未验证的 Codex CLI 候选：' + ($sel.UnknownVersions -join ', ')) }
    if ($null -ne $VersionOutput) { $VersionOutput.Value = $sel.VersionOutput }
    if ($null -ne $Sha256) { $Sha256.Value = $sel.Sha256 }
    if ($null -ne $CompanionPath) { $CompanionPath.Value = $cPath }
    if ($null -ne $CompanionSha256) { $CompanionSha256.Value = $cSha }
    return $sel.SelectedPath
}

function New-DispatchCodexLaunchSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Profile,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$WorkspacePath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Model,
        [Parameter(Mandatory)][bool]$ModelWasExplicit,
        [Parameter(Mandatory)][ValidateSet(1,2)][int]$Leg,
        [string]$CodexExecutableOverride = '',
        [string]$CodexVersionOverride = '',
        [string]$CompanionExecutableOverride = '',
        [ValidateRange(0, 65535)][int]$GatewayPort = 0,
        [switch]$WeChatLandscapePrepare
    )
    if ([string]$Profile.Name -ceq 'mobile') { throw 'Codex mobile 尚无可信 npx runtime 契约；当前只允许 Codex + gateway。' }
    if ($GatewayPort -gt 0 -and ($GatewayPort -lt 1024 -or $GatewayPort -gt 65535)) {
        throw "Codex gateway 本地端口（-GatewayPort）必须在 1024..65535 范围内（实际：$GatewayPort）。"
    }
    $compExe = ''; $compSha = ''; $ver = ''; $sha = ''
    if ([string]::IsNullOrWhiteSpace($CodexExecutableOverride)) {
        if (-not [string]::IsNullOrWhiteSpace($CompanionExecutableOverride)) { throw 'Codex companion override 只能配合 Codex executable override 使用。' }
        $exe = Resolve-DispatchTrustedCodexExecutable -VersionOutput ([ref]$ver) -Sha256 ([ref]$sha) -CompanionPath ([ref]$compExe) -CompanionSha256 ([ref]$compSha)
        $reqSig = $true
    } else {
        if ([string]::IsNullOrWhiteSpace($CodexVersionOverride)) { throw 'Codex executable override 必须同时显式给出已验证版本。' }
        $exe = $CodexExecutableOverride; $ver = $CodexVersionOverride
        $sha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash; $reqSig = $false
        if (-not [string]::IsNullOrWhiteSpace($CompanionExecutableOverride)) {
            $ci = Get-Item -LiteralPath $CompanionExecutableOverride -Force -ErrorAction Stop
            if (-not (Test-DispatchOrdinaryNonLink $ci $false)) { throw 'codex-code-mode-host.exe 不是普通文件或含 reparse/link，拒绝启动。' }
            $compExe = [IO.Path]::GetFullPath($ci.FullName); $compSha = (Get-FileHash -LiteralPath $compExe -Algorithm SHA256).Hash
        }
    }
    $contract = Get-DispatchCodexVersionContract -VersionOutput $ver
    if ($null -eq $contract) { throw 'Codex launch spec 版本不在已验证的精确 allowlist 中。' }

    try { $cfgText = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 -ErrorAction Stop; $cfg = ConvertFrom-Json -InputObject $cfgText -Depth 30 -NoEnumerate -ErrorAction Stop }
    catch { throw '无法读取 Codex MCP 配置：文件不存在、不可读或不是有效 JSON。' }
    finally { $cfgText = $null }
    if (-not (Test-DispatchJsonObject $cfg)) { throw 'Codex MCP 配置顶层必须是 JSON object。' }
    $srvName = [string]$Profile.Name
    $mcpServers = Get-DispatchReqJsonObj $cfg 'mcpServers' 'Codex MCP 配置 mcpServers 必须是 JSON object。'
    $srv = Get-DispatchReqJsonObj $mcpServers $srvName "Codex MCP 配置 mcpServers.$srvName 必须是 JSON object。"

    $disabled = @(
        'apps','browser_use','browser_use_external','browser_use_full_cdp_access','computer_use','goals','hooks','image_generation',
        'code_mode','code_mode_only','in_app_browser','memories','multi_agent','multi_agent_v2','plugins','remote_plugin',
        'shell_snapshot','shell_tool','skill_mcp_dependency_install','skill_search','tool_call_mcp_elicitation','tool_suggest','workspace_dependencies'
    )
    $disabled += if ($contract -ceq '0.147') { @('code_mode_buffered_exec','plugin_hooks') } else { @('view_image') }
    if ($contract -cin @('0.167','0.171')) { $disabled += 'sleep_tool' }
    if ($contract -ceq '0.171') { $disabled += 'daemon_auto_start' }

    $argsList = [Collections.Generic.List[string]]::new()
    foreach ($a in @(
        'exec','--json','--ephemeral','--ignore-user-config','--ignore-rules','--strict-config',
        '--skip-git-repo-check','-C',$WorkspacePath,'--sandbox','read-only',
        '-c','mcp_servers={}','-c','project_doc_max_bytes=0','-c','tools.web_search=false',
        '-c','web_search="disabled"','-c','agents.enabled=false','-c','forced_login_method="chatgpt"',
        '-c','shell_environment_policy.inherit="none"',
        '-c',"mcp_servers.$srvName.enabled=true",'-c',"mcp_servers.$srvName.required=true",
        '-c',"mcp_servers.$srvName.default_tools_approval_mode=`"approve`""
    )) { $argsList.Add($a) }
    foreach ($f in $disabled) { $argsList.Add('--disable'); $argsList.Add($f) }

    $sensEnv = @{}
    $tp = $srv.PSObject.Properties['type']
    if ($null -eq $tp -or $tp.Value -isnot [string]) { throw "Codex MCP 配置 mcpServers.$srvName.type 必须是 JSON string。" }
    if ([string]$tp.Value -ceq 'stdio') { throw 'Codex stdio MCP 尚无可信宿主运行时契约，拒绝启动。' }
    if ([string]$tp.Value -cne 'http') { throw "Codex MCP 配置 mcpServers.$srvName.type 不受支持。" }

    $up = $srv.PSObject.Properties['url']
    if ($null -eq $up -or $up.Value -isnot [string]) { throw "Codex MCP 配置 mcpServers.$srvName.url 必须是 JSON string。" }
    if ($srvName -cne 'gateway' -or [string]$up.Value -cne 'http://127.0.0.1:8848/mcp') { throw 'Codex HTTP MCP 只接受本机 127.0.0.1 gateway。' }
    $effUrl = if ($GatewayPort -gt 0) { "http://127.0.0.1:$GatewayPort/mcp" } else { [string]$up.Value }
    $hdr = Get-DispatchReqJsonObj $srv 'headers' "Codex MCP 配置 mcpServers.$srvName.headers 必须是 JSON object。"
    $ap = $hdr.PSObject.Properties['Authorization']
    if ($null -eq $ap -or $ap.Value -isnot [string]) { throw "Codex MCP 配置 mcpServers.$srvName.headers.Authorization 必须是 JSON string。" }
    if ([string]$ap.Value -notmatch '(?i)^Bearer\s+([^\s]+)$') { throw "Codex MCP 配置 mcpServers.$srvName 缺少有效 Bearer token。" }
    $tok = [string]$Matches[1]
    if ($tok -ieq '<GATEWAY_TOKEN>') { throw "Codex MCP 配置 mcpServers.$srvName 仍是 Bearer token 占位符。" }
    $toProp = $srv.PSObject.Properties['timeout']
    if ($null -eq $toProp -or -not (Test-DispatchNonNegNum $toProp.Value) -or [double]$toProp.Value -le 0) {
        throw "Codex MCP 配置 mcpServers.$srvName.timeout 必须是大于 0 的 JSON number。"
    }
    $toSecNum = [math]::Ceiling(([double]$toProp.Value) / 1000.0)
    if ($toSecNum -gt [int]::MaxValue) { throw "Codex MCP 配置 mcpServers.$srvName.timeout 超出可支持范围。" }
    $tokEnv = 'AGENT_MOBILE_MCP_' + [guid]::NewGuid().ToString('N').ToUpperInvariant()
    try { $sensEnv[$tokEnv] = $tok } finally { $hdr.PSObject.Properties['Authorization'].Value = '' }
    $argsList.Add('-c'); $argsList.Add("mcp_servers.$srvName.url=$(ConvertTo-DispatchTomlString $effUrl)")
    $argsList.Add('-c'); $argsList.Add("mcp_servers.$srvName.bearer_token_env_var=$(ConvertTo-DispatchTomlString $tokEnv)")
    $argsList.Add('-c'); $argsList.Add("mcp_servers.$srvName.tool_timeout_sec=$([int]$toSecNum)")
    if ($WeChatLandscapePrepare) {
        $argsList.Add('-c'); $argsList.Add('mcp_servers.gateway.enabled_tools=["foreground_app","app_launch","ui_find","ui_action","keyboard_state"]')
    }
    if ($ModelWasExplicit) { $argsList.Add('--model'); $argsList.Add($Model) }
    $argsList.Add('-')
    $tok = $null; $cfg = $null; $srv = $null
    return [pscustomobject]@{
        Executable=[string]$exe; Arguments=[string[]]$argsList.ToArray(); SensitiveEnvironment=$sensEnv
        LedgerModel=$(if ($ModelWasExplicit) { $Model } else { '' }); ExpectedSha256=[string]$sha
        RequireOpenAiSignature=[bool]$reqSig; CompanionExecutable=[string]$compExe; ExpectedCompanionSha256=[string]$compSha
    }
}

function ConvertFrom-DispatchResultEnvelope($Result) {
    if ($null -eq $Result) { return $null }
    if ($Result -is [string]) {
        try { $p = ConvertFrom-Json -InputObject $Result -Depth 30 -NoEnumerate -ErrorAction Stop } catch { return $null }
        return $(if (Test-DispatchJsonObject $p) { $p } else { $null })
    }
    if (-not (Test-DispatchJsonObject $Result)) { return $null }
    $cp = $Result.PSObject.Properties['content']
    if ($null -ne $cp) {
        if ($cp.Value -isnot [Array]) { return $null }
        $texts = @($cp.Value | Where-Object {
            (Test-DispatchJsonObject $_) -and $null -ne $_.PSObject.Properties['type'] -and $_.PSObject.Properties['type'].Value -ceq 'text' -and
            $null -ne $_.PSObject.Properties['text'] -and $_.PSObject.Properties['text'].Value -is [string]
        })
        if ($texts.Count -eq 1) {
            try { $p = ConvertFrom-Json -InputObject $texts[0].PSObject.Properties['text'].Value -Depth 30 -NoEnumerate -ErrorAction Stop } catch { return $null }
            return $(if (Test-DispatchJsonObject $p) { $p } else { $null })
        }
    }
    $sp = $Result.PSObject.Properties['structured_content']
    if ($null -ne $sp -and (Test-DispatchJsonObject $sp.Value)) { return $sp.Value }
    return $null
}

function Resolve-DispatchGatewayResult {
    param([AllowNull()]$RawResult, [Parameter(Mandatory)][string]$Context)
    $envObj = ConvertFrom-DispatchResultEnvelope $RawResult
    if ($null -eq $envObj) { throw "$Context 缺少结构化结果。" }
    $nestedErr = $false
    $okProp = $envObj.PSObject.Properties['ok']; $ctProp = $envObj.PSObject.Properties['content']
    if ($null -ne $okProp -and $null -ne $ctProp) { throw "$Context 结果不能同时包含 ok 与 content。" }
    if ($null -eq $okProp -and $null -ne $ctProp) {
        if ($ctProp.Value -isnot [Array]) { throw "$Context 嵌套结果 content 必须是数组。" }
        if ($null -ne $envObj.PSObject.Properties['isError'] -and $null -ne $envObj.PSObject.Properties['is_error']) {
            throw "$Context 嵌套结果不能同时包含 isError 与 is_error。"
        }
        $ie = Get-DispatchProp $envObj 'isError'; if ($null -eq $ie) { $ie = Get-DispatchProp $envObj 'is_error' }
        if ($null -ne $ie -and $ie -isnot [bool]) { throw "$Context 嵌套结果的 isError 必须是 JSON boolean。" }
        $nestedErr = ($ie -eq $true)
        $blocks = @($ctProp.Value)
        if ($blocks.Count -lt 1) { throw "$Context 嵌套结果 content 不能为空。" }
        $texts = [Collections.Generic.List[string]]::new()
        foreach ($b in $blocks) {
            if (-not (Test-DispatchJsonObject $b)) { throw "$Context 嵌套结果 content block 必须是 JSON object。" }
            $bt = Get-DispatchProp $b 'type'
            if ($bt -isnot [string]) { throw "$Context 嵌套结果 content block type 必须是字符串。" }
            if ($bt -ceq 'text') {
                $tv = Get-DispatchProp $b 'text'
                if ($tv -isnot [string] -or [string]::IsNullOrEmpty([string]$tv)) { throw "$Context 嵌套结果 text block 缺少非空字符串正文。" }
                $texts.Add([string]$tv)
            } elseif ($bt -ceq 'image') {
                $dv = Get-DispatchProp $b 'data'
                $mv = Get-DispatchProp $b 'mimeType'; if ($null -eq $mv) { $mv = Get-DispatchProp $b 'mime_type' }
                if ($dv -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$dv) -or $mv -isnot [string] -or [string]$mv -notmatch '^image/[A-Za-z0-9.+-]+$') {
                    throw "$Context 嵌套结果 image block 缺少合法 data/mimeType。"
                }
            } else { throw "$Context 嵌套结果含未知 content block：$bt" }
        }
        if ($texts.Count -ne 1) { throw "$Context 嵌套结果必须包含且仅包含 1 个 text block。" }
        try { $unw = ConvertFrom-Json -InputObject $texts[0] -Depth 30 -NoEnumerate -ErrorAction Stop } catch { throw "$Context 嵌套结果 text 不是合法 JSON。" }
        if (-not (Test-DispatchJsonObject $unw)) { throw "$Context 嵌套结果 text 必须是 JSON object。" }
        if ($null -ne $unw.PSObject.Properties['content']) { throw "$Context 不支持多层嵌套 content 包装。" }
        $envObj = $unw
    }
    $rawErr = Get-DispatchProp $RawResult 'isError'; if ($null -eq $rawErr) { $rawErr = Get-DispatchProp $RawResult 'is_error' }
    if ($null -ne $rawErr -and $rawErr -isnot [bool]) { throw "$Context 的 isError 必须是 JSON boolean。" }
    if (-not (Test-DispatchJsonObject $envObj)) { throw "$Context 缺少 gateway 结构化结果。" }
    $ok = Get-DispatchProp $envObj 'ok'
    if ($ok -isnot [bool]) { throw "$Context 的结果缺少 JSON boolean ok。" }
    $out = if ($rawErr -eq $true -or $ok -ne $true -or $nestedErr) { 'gateway-tool-failure' } else { 'success' }
    return [pscustomobject]@{ Envelope=$envObj; Outcome=$out }
}

function Read-DispatchTraceTranscript {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$TracePath, [Parameter(Mandatory)][ValidateSet('codex')][string]$Brain, [switch]$AllowPartial)
    if (-not (Test-Path -LiteralPath $TracePath -PathType Leaf)) { throw "trace 不存在：$TracePath" }
    $callsById = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $calls = [Collections.Generic.List[object]]::new()
    $msgs = [Collections.Generic.List[object]]::new()
    $sid = ''; $thStart = 0; $tnStart = 0; $tnTerm = 0; $term = $null; $termSeen = $false
    $usage = $null; $sawErr = $false; $ord = 0; $termOrd = $null

    foreach ($line in Get-Content -LiteralPath $TracePath -Encoding utf8) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $ord++
        if ($termSeen) { throw 'Codex trace 的 turn.completed 终态之后仍有事件。' }
        try { $ev = ConvertFrom-Json -InputObject $line -Depth 40 -NoEnumerate -ErrorAction Stop } catch { throw 'Codex trace 含无法解析的非空 JSON 行。' }
        if (-not (Test-DispatchJsonObject $ev)) { throw 'Codex trace 的非空 JSON 行必须是顶层 JSON object。' }
        $evType = Get-DispatchReqJsonStr $ev 'type' 'Codex trace 事件缺少非空字符串 type。'
        switch ($evType) {
            'thread.started' {
                if (++$thStart -ne 1 -or $tnStart -gt 0 -or $calls.Count -gt 0) { throw 'Codex trace 的 thread.started 缺失、重复或错序。' }
                $sid = Get-DispatchReqJsonStr $ev 'thread_id' 'Codex thread.started 缺少非空字符串 thread_id。'
            }
            'turn.started' { if ($thStart -ne 1 -or ++$tnStart -ne 1) { throw 'Codex turn.started 重复或错序。' } }
            'item.started' {
                if ($thStart -ne 1 -or $tnStart -ne 1) { throw 'Codex item.started 早于 turn.started。' }
                $it = Get-DispatchReqJsonObj $ev 'item' 'Codex item.started 缺少 JSON object item。'
                $itType = Get-DispatchReqJsonStr $it 'type' 'Codex item.started 缺少非空字符串 item.type。'
                if ($itType -ceq 'reasoning') { continue }
                if ($itType -cne 'mcp_tool_call') { throw "Codex trace 含未授权 item.started 类型：$itType" }
                $id = Get-DispatchReqJsonStr $it 'id' 'Codex trace 含缺失或非字符串的 mcp_tool_call id。'
                if ($callsById.ContainsKey($id)) { throw 'Codex trace 含缺失或重复的 mcp_tool_call id。' }
                if ($calls.Count -gt 0 -and $calls[$calls.Count - 1].ResultCount -ne 1) { throw 'Codex trace 在上一 MCP 调用 completed 前启动了下一调用。' }
                $srv = Get-DispatchReqJsonStr $it 'server' 'Codex mcp_tool_call 缺少非空字符串 server。'
                $nm = Get-DispatchReqJsonStr $it 'tool' 'Codex mcp_tool_call 缺少非空字符串 tool。'
                $ag = Get-DispatchReqJsonObj $it 'arguments' 'Codex mcp_tool_call.arguments 必须是 JSON object。'
                $c = [pscustomobject]@{
                    Id=$id; Server=$srv; Name=$nm; RawName="mcp__${srv}__${nm}"; Input=$ag; ResultEnvelope=$null
                    ResultCount=0; Outcome='started'; Ordinal=$calls.Count; StartedOrdinal=$ord; CompletedOrdinal=$null
                    CompletedBeforeNext=$false; InputCanonical=($ag | ConvertTo-Json -Compress -Depth 40)
                }
                $callsById.Add($id, $c); $calls.Add($c)
            }
            'item.completed' {
                if ($thStart -ne 1) { throw 'Codex item.completed 早于 thread.started。' }
                $it = Get-DispatchReqJsonObj $ev 'item' 'Codex item.completed 缺少 JSON object item。'
                $itType = Get-DispatchReqJsonStr $it 'type' 'Codex item.completed 缺少非空字符串 item.type。'
                if ($itType -ceq 'error') { $sawErr = $true; continue }
                if ($tnStart -ne 1) { throw 'Codex item.completed 早于 turn.started。' }
                switch ($itType) {
                    'reasoning' { continue }
                    'agent_message' {
                        if ($it.text -isnot [string]) { throw 'Codex agent_message 缺少文本。' }
                        $msgs.Add([pscustomobject]@{ Text=[string]$it.text; Ordinal=$ord })
                    }
                    'mcp_tool_call' {
                        $id = Get-DispatchReqJsonStr $it 'id' 'Codex completed 含缺失或非字符串的 mcp_tool_call id。'
                        if (-not $callsById.ContainsKey($id)) { throw 'Codex trace 含孤儿 mcp_tool_call completed。' }
                        $c = $callsById[$id]
                        $cSrv = Get-DispatchReqJsonStr $it 'server' "Codex mcp_tool_call $id 的 completed 缺少非空字符串 server。"
                        $cNm = Get-DispatchReqJsonStr $it 'tool' "Codex mcp_tool_call $id 的 completed 缺少非空字符串 tool。"
                        $cAg = Get-DispatchReqJsonObj $it 'arguments' "Codex mcp_tool_call $id 的 completed.arguments 必须是 JSON object。"
                        if ($c.Server -cne $cSrv -or $c.Name -cne $cNm) { throw "Codex mcp_tool_call $id 的 started/completed 身份不一致。" }
                        if ($c.InputCanonical -cne ($cAg | ConvertTo-Json -Compress -Depth 40)) { throw "Codex mcp_tool_call $id 的 started/completed arguments 不一致。" }
                        if (++$c.ResultCount -ne 1) { throw "Codex mcp_tool_call $id 重复 completed。" }
                        $c.CompletedOrdinal = $ord
                        $st = Get-DispatchProp $it 'status'; $err = Get-DispatchProp $it 'error'; $raw = Get-DispatchProp $it 'result'
                        $failedGw = ($st -ceq 'failed' -and $c.Server -ceq 'gateway' -and $null -ne $raw)
                        if ($st -isnot [string] -or ($st -cne 'completed' -and -not $failedGw) -or $null -ne $err) {
                            $c.Outcome = 'failed'; $c.ResultEnvelope = $err; continue
                        }
                        if ($c.Server -ceq 'gateway') {
                            $rg = Resolve-DispatchGatewayResult -RawResult $raw -Context "Codex gateway mcp_tool_call $id"
                            $c.ResultEnvelope = $rg.Envelope
                            $c.Outcome = if ($failedGw -and $rg.Outcome -ceq 'success') { 'failed' } else { $rg.Outcome }
                        } else {
                            $c.ResultEnvelope = ConvertFrom-DispatchResultEnvelope $raw
                            if ($null -eq $c.ResultEnvelope) { throw "Codex mcp_tool_call $id 缺少结构化结果。" }
                            $c.Outcome = 'success'
                        }
                    }
                    default { throw "Codex trace 含未授权 item.completed 类型：$itType" }
                }
            }
            'turn.completed' {
                if ($thStart -ne 1 -or $tnStart -ne 1 -or ++$tnTerm -ne 1) { throw 'Codex turn.completed 重复或错序。' }
                $usage = Get-DispatchProp $ev 'usage'; $termSeen = $true; $termOrd = $ord
                $term = [pscustomobject]@{ Type='turn.completed'; Status='success'; Success=$true; Code='' }
            }
            'turn.failed' {
                if ($thStart -ne 1 -or $tnStart -ne 1 -or ++$tnTerm -ne 1) { throw 'Codex turn.failed 重复或错序。' }
                $termSeen = $true; $termOrd = $ord
                $term = [pscustomobject]@{ Type='turn.failed'; Status='failed'; Success=$false; Code=$(if ($sawErr) { 'codex-error' } else { 'turn-failed' }) }
            }
            'error' { $sawErr = $true }
            default { throw "Codex trace 含未知事件类型：$evType" }
        }
    }
    if ($thStart -ne 1 -or ($null -eq $term -and -not $AllowPartial) -or ($null -ne $term -and $tnTerm -ne 1)) {
        throw 'Codex trace 缺少唯一 thread/turn 终态。'
    }
    if ($null -ne $term -and $term.Success) {
        if ($sawErr) { throw 'Codex 成功终态之前出现 error diagnostics。' }
        if ($msgs.Count -lt 1) { throw 'Codex trace 缺少 agent_message 终态正文。' }
    }
    for ($i = 0; $i -lt $calls.Count; $i++) {
        $c = $calls[$i]
        $openTail = $AllowPartial -and $null -eq $term -and $i -eq $calls.Count - 1 -and $c.ResultCount -eq 0
        if ($c.ResultCount -ne 1 -and -not $openTail) { throw "Codex mcp_tool_call $($c.Id) 缺少唯一 completed。" }
        if ($c.ResultCount -eq 0) { $c.CompletedBeforeNext = $false; continue }
        $nextOrd = if ($i + 1 -lt $calls.Count) { [int]$calls[$i + 1].StartedOrdinal } elseif ($null -ne $term) { [int]$termOrd } else { $ord + 1 }
        $c.CompletedBeforeNext = [int]$c.CompletedOrdinal -lt $nextOrd
        if (-not $c.CompletedBeforeNext) { throw "Codex mcp_tool_call $($c.Id) 未在下一调用/终态前 completed。" }
    }
    if ($null -ne $term -and $term.Success) {
        $lastComp = -1; foreach ($c in $calls) { $lastComp = [math]::Max($lastComp, [int]$c.CompletedOrdinal) }
        $lastMsgOrd = [int]$msgs[$msgs.Count - 1].Ordinal
        if ($lastMsgOrd -le $lastComp -or $lastMsgOrd -ge [int]$termOrd) {
            throw 'Codex 最后 agent_message 必须晚于全部 MCP completed 且早于 turn.completed。'
        }
        if ($null -eq $usage -or -not (Test-DispatchJsonObject $usage)) { throw 'Codex turn.completed 缺少 JSON object usage。' }
        foreach ($f in @('input_tokens','cached_input_tokens','output_tokens')) {
            $fp = $usage.PSObject.Properties[$f]
            if ($null -eq $fp -or -not (Test-DispatchNonNegInt64 $fp.Value)) { throw "Codex turn.completed usage.$f 缺失或非法。" }
        }
        $cw = $usage.PSObject.Properties['cache_write_input_tokens']
        if ($null -ne $cw -and -not (Test-DispatchNonNegInt64 $cw.Value)) { throw 'Codex turn.completed usage.cache_write_input_tokens 非法。' }
    }
    $uVal = { param($k) if ($null -ne $usage -and $null -ne $usage.PSObject.Properties[$k]) { [long]$usage.PSObject.Properties[$k].Value } else { $null } }
    return [pscustomobject]@{
        Brain='codex'; Schema='codex-jsonl-v1'; SessionId=$sid; Terminal=$term
        FinalText=$(if ($msgs.Count -gt 0) { [string]$msgs[$msgs.Count - 1].Text } else { '' })
        Usage=[pscustomobject]@{
            InputTokens=(& $uVal 'input_tokens'); CachedInputTokens=(& $uVal 'cached_input_tokens')
            OutputTokens=(& $uVal 'output_tokens'); CacheWriteTokens=(& $uVal 'cache_write_input_tokens')
        }
        Turns=$(if ($null -ne $term) { 1 } else { $tnStart }); Calls=[object[]]$calls.ToArray()
    }
}
