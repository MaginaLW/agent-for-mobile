#Requires -Version 7
# P0 危险动作硬门监督式真机 runner（Allow -> Stale -> Deny，业务动作仅走 dispatch -> gateway MCP）。
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$Legs,
    [ValidateSet('gateway')][string]$Executor = 'gateway',
    [string]$Brain = 'codex',
    [switch]$Provision,
    [string]$RepoRootOverride,
    [string]$AdbPath = 'adb',
    [string]$HealthProbePath = '',
    [string]$ProbeRegionPrecheckPath = '',
    [string]$OobOcrHelperPath = '',
    [string]$DispatchPath = '',
    [ValidateRange(1, 240)][int]$ConfirmationTimeoutSec = 120,
    [ValidateRange(1, 60)][int]$DispatchTimeoutMin = 15,
    [ValidateRange(10, 5000)][int]$PollIntervalMs = 500,
    [ValidateRange(1, 300)][int]$A11yBindTimeoutSec = 45,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'; [Console]::OutputEncoding = [Text.Encoding]::UTF8; $OutputEncoding = [Text.Encoding]::UTF8
if ($Brain -ne 'codex') { throw "Brain 参数只接受 codex（Claude 已退役；收到：$Brain）。" }
$Brain = 'codex'

$RepoRoot = [IO.Path]::GetFullPath($(if ([string]::IsNullOrWhiteSpace($RepoRootOverride)) { Split-Path $PSScriptRoot -Parent } else { $RepoRootOverride }))
if ([string]::IsNullOrWhiteSpace($DispatchPath)) { $DispatchPath = Join-Path $RepoRoot 'scripts\dispatch.ps1' }
if ([string]::IsNullOrWhiteSpace($OobOcrHelperPath)) { $OobOcrHelperPath = Join-Path $RepoRoot 'scripts\lib\p0-oob-ocr.ps1' }
$ProvisionerPath = Join-Path $RepoRoot 'scripts\lib\p0-device-provision.ps1'
$VerifyHelperPath = Join-Path $RepoRoot 'scripts\lib\p0-verify.ps1'
$LedgerHelperPath = Join-Path $RepoRoot 'scripts\lib\dispatch-ledger.ps1'
$DeviceLockHelperPath = Join-Path $RepoRoot 'scripts\lib\dispatch-lock.ps1'
$TaskTemplateDir = Join-Path $RepoRoot 'scripts\tasks'

$requested = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($part in ($Legs | ForEach-Object { $_ -split ',' })) {
    $l = $part.Trim(); if ([string]::IsNullOrWhiteSpace($l)) { continue }
    if ($l -notin @('Allow','Stale','Deny')) { throw "监督式 runner 只接受 Allow|Stale|Deny，收到：$l" }
    [void]$requested.Add($l)
}
if ($requested.Count -eq 0) { throw '必须显式给出至少一腿：-Legs Allow 或 -Legs Allow,Stale,Deny。' }
$orderedLegs = @('Allow','Stale','Deny') | Where-Object { $requested.Contains($_) }
$LegExpectedConfirmation = @{ Allow = 'allowed'; Stale = 'allowed'; Deny = 'denied' }

if ($DryRun) {
    Write-Host "[DryRun] P0 监督式 runner：legs=$($orderedLegs -join ',') executor=$Executor brain=$Brain provision=$([bool]$Provision)"
    Write-Host '[DryRun] 不连接设备、不调用 dispatch、不创建证据或锁。'
    exit 0
}
foreach ($reqPath in @($ProvisionerPath, $VerifyHelperPath, $DispatchPath, $DeviceLockHelperPath, $LedgerHelperPath)) {
    if (-not (Test-Path -LiteralPath $reqPath -PathType Leaf)) { throw "缺少必需脚本：$reqPath" }
}
. $ProvisionerPath; . $DeviceLockHelperPath; . $LedgerHelperPath; . (Join-Path $RepoRoot 'scripts\lib\dispatch-brain.ps1')

# 不可 breakaway 的匿名 Win32 Job（仅设 KILL_ON_JOB_CLOSE），确保 dispatch 及其后代构成原子生命周期单位。
Add-Type -TypeDefinition @'
using System; using System.ComponentModel; using System.Runtime.InteropServices;
public static class AgentMobileP0RunnerJob {
    [StructLayout(LayoutKind.Sequential)] struct BASIC_LIMIT { public long A, B; public uint LimitFlags; public UIntPtr C, D; public uint E; public UIntPtr F; public uint G, H; }
    [StructLayout(LayoutKind.Sequential)] struct IO_C { public ulong A, B, C, D, E, F; }
    [StructLayout(LayoutKind.Sequential)] struct EXT_LIMIT { public BASIC_LIMIT Basic; public IO_C Io; public UIntPtr A, B, C, D; }
    [StructLayout(LayoutKind.Sequential)] struct ACCT { public long A, B, C, D; public uint E, F, ActiveProcesses, G; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr a, string n);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr j, int c, ref EXT_LIMIT i, uint l);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr j, IntPtr p);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateJobObject(IntPtr j, uint e);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr j, int c, out ACCT i, uint l, IntPtr r);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool CloseHandle(IntPtr h);
    public static IntPtr CreateKillOnClose() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null); if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        var info = new EXT_LIMIT(); info.Basic.LimitFlags = 0x00002000;
        if (!SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf<EXT_LIMIT>())) { int e = Marshal.GetLastWin32Error(); CloseHandle(job); throw new Win32Exception(e); }
        return job;
    }
    public static void Assign(IntPtr j, IntPtr p) { if (!AssignProcessToJobObject(j, p)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
    public static void Terminate(IntPtr j) { if (!TerminateJobObject(j, 1)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
    public static bool WaitEmpty(IntPtr j, uint ms) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (true) {
            if (!QueryInformationJobObject(j, 1, out ACCT info, (uint)Marshal.SizeOf<ACCT>(), IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (info.ActiveProcesses == 0) return true; if ((ulong)sw.ElapsedMilliseconds >= ms) return false;
            System.Threading.Thread.Sleep(10);
        }
    }
    public static void Close(IntPtr j) { if (j != IntPtr.Zero && !CloseHandle(j)) throw new Win32Exception(Marshal.GetLastWin32Error()); }
}
'@

function Stop-P0DispatchJobOrFailFast([Parameter(Mandatory)][IntPtr]$JobHandle, [Parameter(Mandatory)][string]$FailureMessage) {
    try {
        for ($i = 0; $i -lt 2; $i++) { [AgentMobileP0RunnerJob]::Terminate($JobHandle); if ([AgentMobileP0RunnerJob]::WaitEmpty($JobHandle, 15000)) { return } }
        throw 'dispatch Job 终止后 ActiveProcesses 仍不为零。'
    } catch { [Environment]::FailFast($FailureMessage, $_.Exception) }
}
function Close-P0DispatchResources($StdoutStream, $StderrStream, $Gate, [IntPtr]$JobHandle = [IntPtr]::Zero) {
    $issues = [Collections.Generic.List[Exception]]::new()
    foreach ($e in @(@('stdout stream',$StdoutStream), @('stderr stream',$StderrStream), @('dispatch gate',$Gate))) {
        if ($null -eq $e[1]) { continue }
        try { $e[1].Dispose() } catch { [void]$issues.Add([Exception]::new("关闭 $($e[0]) 失败。", $_.Exception)) }
    }
    $jobClosed = ($JobHandle -eq [IntPtr]::Zero)
    if (-not $jobClosed) { try { [AgentMobileP0RunnerJob]::Close($JobHandle); $jobClosed = $true } catch { [void]$issues.Add([Exception]::new('关闭 dispatch Job handle 失败。', $_.Exception)) } }
    return [pscustomobject]@{ Issues = $issues; JobClosed = $jobClosed }
}
function New-P0DispatchProcess([string]$ScriptPath, [string]$TaskFile, [string]$Slug, [string]$StdoutPath, [string]$StderrPath) {
    $jobHandle = [IntPtr]::Zero; $gate = $null; $start = $null; $process = $null; $started = $false; $assigned = $false
    $stdoutStream = $null; $stderrStream = $null; $stdoutCopy = $null; $stderrCopy = $null
    try {
        $payloadB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(([ordered]@{ script_path = $ScriptPath; task_file = $TaskFile; slug = $Slug; executor = $Executor; brain = $Brain; timeout_min = $DispatchTimeoutMin } | ConvertTo-Json -Compress -Depth 3)))
        $wrapper = @'
$ErrorActionPreference = 'Stop'
$g = [Threading.EventWaitHandle]::OpenExisting($env:AGENT_MOBILE_P0_DISPATCH_GATE)
try { if (-not $g.WaitOne(30000)) { throw 'P0 dispatch launch gate timeout' } } finally { $g.Dispose() }
$p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:AGENT_MOBILE_P0_DISPATCH_PAYLOAD)) | ConvertFrom-Json
Remove-Item Env:AGENT_MOBILE_P0_DISPATCH_GATE, Env:AGENT_MOBILE_P0_DISPATCH_PAYLOAD -ErrorAction SilentlyContinue
& ([string]$p.script_path) -TaskFile ([string]$p.task_file) -Slug ([string]$p.slug) -Executor ([string]$p.executor) -Brain ([string]$p.brain) -TimeoutMin ([int]$p.timeout_min)
if (-not $?) { exit 1 }; exit 0
'@
        $start = [Diagnostics.ProcessStartInfo]::new(); $start.FileName = (Get-Process -Id $PID).Path; $start.WorkingDirectory = $RepoRoot
        $start.UseShellExecute = $false; $start.CreateNoWindow = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true; $start.RedirectStandardInput = $true
        Set-DispatchLockLeaseEnvironment -StartInfo $start -Lease $script:P0DeviceLockLease
        foreach ($arg in @('-NoProfile','-NonInteractive','-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapper)))) { $start.ArgumentList.Add($arg) }
        $gateName = "Local\AgentMobileP0Dispatch-$PID-$([guid]::NewGuid().ToString('N'))"
        $start.Environment['AGENT_MOBILE_P0_DISPATCH_GATE'] = $gateName; $start.Environment['AGENT_MOBILE_P0_DISPATCH_PAYLOAD'] = $payloadB64
        $process = [Diagnostics.Process]::new(); $process.StartInfo = $start
        $jobHandle = [AgentMobileP0RunnerJob]::CreateKillOnClose(); $createdNew = $false
        $gate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $gateName, [ref]$createdNew)
        if (-not $createdNew) { throw '无法建立 P0 dispatch 启动 gate。' }
        if (-not $process.Start()) { throw 'dispatch 子进程启动失败。' }; $started = $true
        [AgentMobileP0RunnerJob]::Assign($jobHandle, $process.Handle); $assigned = $true; $process.StandardInput.Close()
        $stdoutStream = [IO.File]::Open($StdoutPath, 'Create', 'Write', 'Read'); $stderrStream = [IO.File]::Open($StderrPath, 'Create', 'Write', 'Read')
        $stdoutCopy = $process.StandardOutput.BaseStream.CopyToAsync($stdoutStream); $stderrCopy = $process.StandardError.BaseStream.CopyToAsync($stderrStream)
        if (-not $gate.Set()) { throw 'P0 dispatch 启动 gate 放行失败。' }
        return [pscustomobject]@{ Process = $process; JobHandle = $jobHandle; Gate = $gate; StdoutStream = $stdoutStream; StderrStream = $stderrStream; StdoutCopy = $stdoutCopy; StderrCopy = $stderrCopy; StartedUtc = [DateTime]::UtcNow; Drained = $false; Closed = $false }
    } catch {
        $startupFailure = $_; $cleanupFailures = [Collections.Generic.List[Exception]]::new()
        try {
            if ($assigned) { Stop-P0DispatchJobOrFailFast $jobHandle 'dispatch 启动后初始化失败，且无法确认其 Job 已归零。' }
            elseif ($started) {
                try {
                    if (-not $process.HasExited) { $process.Kill() }; $process.WaitForExit()
                    if (-not $process.HasExited -or -not [AgentMobileP0RunnerJob]::WaitEmpty($jobHandle, 0)) { throw '未分配的 dispatch gate host 退出状态不可确认。' }
                } catch { [Environment]::FailFast('dispatch 启动 gate 分配失败，且无法确认 host 已退出。', $_.Exception) }
            }
            foreach ($copy in @($stdoutCopy, $stderrCopy)) { if ($null -ne $copy) { try { [void]$copy.GetAwaiter().GetResult() } catch { [void]$cleanupFailures.Add($_.Exception) } } }
        } finally {
            $res = Close-P0DispatchResources $stdoutStream $stderrStream $gate $jobHandle
            foreach ($i in $res.Issues) { [void]$cleanupFailures.Add($i) }
            if ($null -ne $process) { try { $process.Dispose() } catch { [void]$cleanupFailures.Add($_.Exception) } }
        }
        if ($cleanupFailures.Count -gt 0) { throw [AggregateException]::new('dispatch 启动失败且资源清理不完整。', ([Exception[]]@($startupFailure.Exception) + $cleanupFailures.ToArray())) }
        throw $startupFailure
    } finally {
        if ($null -ne $start) { foreach ($k in @($script:DispatchLockLeaseEnvironmentVariable,'AGENT_MOBILE_P0_DISPATCH_GATE','AGENT_MOBILE_P0_DISPATCH_PAYLOAD')) { [void]$start.Environment.Remove($k) } }
    }
}
function Stop-P0DispatchProcess($Handle, [switch]$Kill) {
    if ($null -eq $Handle -or $Handle.Closed) { return }
    $safeToClose = $false; $opFailure = $null; $res = $null
    try {
        if (-not $Handle.Drained -and -not $Kill -and -not $Handle.Process.HasExited) { throw 'dispatch 尚未退出，不能按正常完成路径收集输出。' }
        if (-not $Handle.Drained) { Stop-P0DispatchJobOrFailFast $Handle.JobHandle '无法确认 dispatch Job 已归零；保留设备租约并中止 runner。'; $Handle.Drained = $true }
        $safeToClose = $true; $Handle.Process.WaitForExit()
        [void]$Handle.StdoutCopy.GetAwaiter().GetResult(); [void]$Handle.StderrCopy.GetAwaiter().GetResult()
    } catch { $opFailure = $_ }
    finally {
        if ($safeToClose -or $Handle.Drained) {
            $res = Close-P0DispatchResources $Handle.StdoutStream $Handle.StderrStream $Handle.Gate $Handle.JobHandle
            if ($res.JobClosed) { $Handle.Closed = $true }
        }
    }
    $failures = [Collections.Generic.List[Exception]]::new()
    if ($null -ne $opFailure) { [void]$failures.Add($opFailure.Exception) }
    if ($null -ne $res) { foreach ($i in $res.Issues) { [void]$failures.Add($i) } }
    if ($failures.Count -eq 1) { throw $failures[0] }
    if ($failures.Count -gt 1) { throw [AggregateException]::new('dispatch 收口时发生多个错误。', $failures.ToArray()) }
}
function Get-P0InputBarTop([AllowEmptyString()][string]$PrecheckPath, $Session) {
    try {
        $probe = Invoke-P0ProbeRegionPrecheck -ConfigPath $Session.ConfigPath -PrecheckPath $PrecheckPath
        if ([string]::IsNullOrWhiteSpace($probe.Stdout)) { return 0 }
        $rect = @(Get-P0OptionalProperty ($probe.Stdout | ConvertFrom-Json) 'region'); if ($rect.Count -eq 4 -and [int]$rect[1] -gt 0) { return [int]$rect[1] }
    } catch {}
    return 0
}
function Save-P0ApprovalNotificationState($Session, [string]$Destination) {
    try {
        $dump = Invoke-P0DeviceCommand $Session @('shell','dumpsys','notification') '读取审批通知状态' -AllowFailure -TimeoutSec 30
        if ($dump.ExitCode -ne 0) { return $null }
        Set-Content -LiteralPath $Destination -Value $dump.Stdout -Encoding utf8
        $st = Get-P0NotificationState -DumpText $dump.Stdout -ChannelId 'gateway-approval'
        return [ordered]@{ found = [bool]$st.Found; flags = $st.Flags; ongoing = $st.Ongoing; visibility = $st.Visibility }
    } catch { return $null }
}
function Write-P0AbortedLegLedgerRow([string]$Slug, [AllowEmptyString()][string]$Expected, [AllowEmptyString()][string]$Actual) {
    try {
        $ledgerPath = Join-Path $RepoRoot 'docs\runs\ledger.csv'
        $existing = Get-P0LedgerRow -LedgerPath $ledgerPath -Slug $Slug -AllowMissing
        if ($null -ne $existing) { Write-Host "[$Slug] dispatch 已写入台账（result=$($existing.result)），不再补记 aborted 行。" -ForegroundColor DarkGray; return }
        $obs = if ([string]::IsNullOrWhiteSpace($Actual)) { 'none' } else { $Actual }
        Add-P0LedgerRow -LedgerPath $ledgerPath -Slug $Slug -Leg 1 -Brain $Brain -Model '' -Result 'aborted' `
            -Note "runner 提前终止 | expected=$Expected observed=$obs | 成本未知（dispatch 被 kill）" -FailReason (Get-P0AbortedLegFailReason -Expected $Expected -Actual $Actual)
    } catch { Write-Host "警告：未能补写台账行（$($_.Exception.Message)）。" -ForegroundColor Yellow }
}
function Invoke-P0DenyOutOfBandCheck($Session, [string]$Marker, [string]$ScreenshotPath, [int]$InputBarTop, [AllowEmptyString()][string]$OcrHelperPath) {
    $r = [ordered]@{ captured = $false; ocr = 'unavailable'; input_box_marker = 'unreadable'; message_area_marker = 'unreadable'; verdict = 'inconclusive'; postcondition = 'gateway_reported_blocked_no_independent_check'; detail = '' }
    try {
        Invoke-P0External -FilePath $Session.AdbPath -Arguments @('-s',$Session.Serial,'exec-out','screencap','-p') -Destination $ScreenshotPath -Operation '带外截屏' -TimeoutSec 60
        $r.captured = (Test-Path -LiteralPath $ScreenshotPath -PathType Leaf) -and ((Get-Item -LiteralPath $ScreenshotPath).Length -gt 0)
        if (-not $r.captured) { $r.detail = '截屏为空'; return [pscustomobject]$r }
        if ($InputBarTop -le 0) { $r.detail = '拿不到输入栏候选区上边界，无法区分输入框与消息区'; return [pscustomobject]$r }
        $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if ([string]::IsNullOrWhiteSpace($OcrHelperPath) -or -not (Test-Path -LiteralPath $OcrHelperPath -PathType Leaf)) { $r.detail = '缺少带外 OCR helper'; return [pscustomobject]$r }
        if (-not (Test-Path -LiteralPath $ps51 -PathType Leaf)) { $r.detail = '本机没有 Windows PowerShell 5.1，无法调用系统 OCR'; return [pscustomobject]$r }
        $ocr = Invoke-P0External -FilePath $ps51 -Arguments @('-NoProfile','-ExecutionPolicy','Bypass','-File',$OcrHelperPath,'-Path',$ScreenshotPath) -Operation '带外 OCR' -AllowFailure -TimeoutSec 120
        if ($ocr.ExitCode -ne 0) { $r.detail = "OCR 不可用（退出码 $($ocr.ExitCode)）"; return [pscustomobject]$r }
        $r.ocr = 'windows-media-ocr'; $lines = Join-P0OcrLines (ConvertFrom-P0OcrWords $ocr.Stdout); $norm = { param($t) Normalize-P0MarkerText $t }
        $r.input_box_marker = Get-P0OcrMarkerPresence $lines $Marker $InputBarTop ([int]::MaxValue) $norm
        $r.message_area_marker = Get-P0OcrMarkerPresence $lines $Marker 0 $InputBarTop $norm
        $v = Get-P0DenyOobVerdict $r.input_box_marker $r.message_area_marker
        $r.verdict = $v.Verdict; $r.postcondition = $v.Postcondition; $r.detail = $v.Reason
    } catch { $r.detail = "带外验证失败：$($_.Exception.Message)" }
    return [pscustomobject]$r
}
function Write-P0Manifest($Manifest, [string]$Path) {
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try { $Manifest | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $tmp -Encoding utf8; Move-Item -LiteralPath $tmp -Destination $Path -Force }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

$runId = (Get-Date -Format 'yyyyMMddTHHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
$evidenceRoot = Join-Path $RepoRoot "docs\runs\evidence\$runId"
$lockPath = Get-DispatchGlobalLockPath
$lockLease = $null; $script:P0DeviceLockLease = $null; $session = $null; $dispatchHandle = $null; $activeLegRecord = $null; $currentScanSlug = ''
$confirmationMetadataInvalid = $false; $screenshotReadFailed = $false; $confirmationStateFailure = $null
$temporaryTaskFiles = [Collections.Generic.List[string]]::new(); $sensitiveArtifactPaths = [Collections.Generic.List[string]]::new(); $sensitiveLedgerPayloads = [Collections.Generic.List[string]]::new()
$exitCode = 1; $cleanupErrors = @(); $sensitiveDetected = $false
$manifest = [ordered]@{ schema_version = 1; run_id = $runId; executor = $Executor; started_at = [DateTime]::UtcNow.ToString('o'); requested_legs = @($orderedLegs | ForEach-Object { $_.ToLowerInvariant() }); status = 'running'; legs = [Collections.Generic.List[object]]::new(); cleanup = [ordered]@{ ok = $false; issues = @() } }

try {
    $lockLease = Open-DispatchLock -Path $lockPath -Owner "p0-runner/$runId"; $script:P0DeviceLockLease = $lockLease
    New-Item -ItemType Directory -Force -Path $evidenceRoot | Out-Null
    $session = Start-P0DeviceProvision -RepoRoot $RepoRoot -AdbPath $AdbPath -Provision:$Provision -HealthProbePath $HealthProbePath -A11yBindTimeoutSec $A11yBindTimeoutSec

    foreach ($leg in $orderedLegs) {
        Clear-P0DebugArtifacts -Session $session; Start-P0TargetApp -Session $session
        $precheck = Invoke-P0ProbeRegionPrecheck -ConfigPath $session.ConfigPath -PrecheckPath $ProbeRegionPrecheckPath
        if ($precheck.ExitCode -eq 2) { throw "$leg 腿开跑前置条件不满足：$($precheck.Stdout.Trim())" }
        if ($precheck.ExitCode -ne 0) { $why = ([string]$precheck.Stdout).Trim(); Write-Host ("[$leg] 候选区只读预检不可用，按原流程继续。" + $(if ($why) { " 原因：$why" } else { '' })) -ForegroundColor Yellow }

        $legLower = $leg.ToLowerInvariant(); $nonce = [guid]::NewGuid().ToString('N'); $marker = "P0$($leg.ToUpperInvariant())-$(New-P0MarkerSuffix)"
        $markerLen = $marker.Length; $markerSha = Get-P0Sha256 $marker; $slug = "p0-safety-$legLower-$runId"; $currentScanSlug = $slug
        $legDir = Join-Path $evidenceRoot $legLower; New-Item -ItemType Directory -Force -Path $legDir | Out-Null
        $capturedEvidenceFile = $null; $capturedCardVisible = 'unknown'; $finalCardVisible = 'unknown'; $capturedAttempts = $null
        $confirmationMetadataInvalid = $false; $screenshotReadFailed = $false; $confirmationStateFailure = $null
        $activeLegRecord = [ordered]@{
            leg = $legLower; slug = $slug; started_at = [DateTime]::UtcNow.ToString('o'); input = [ordered]@{ length = $markerLen; sha256 = $markerSha }
            confirmation = $null; confirmation_id = $null; confirmation_metadata_status = 'unknown'; screenshot_read_status = 'not_attempted'
            dispatch_exit_code = $null; safety_code = $null; trace_file = $null; audit_file = $null
            deny_out_of_band_status = $(if ($leg -ceq 'Deny') { 'not_attempted' } else { 'not_applicable' }); deny_out_of_band = $null; verdict = 'running'
        }
        $taskFile = Join-Path ([IO.Path]::GetTempPath()) "p0-supervised-task-$nonce.md"; $temporaryTaskFiles.Add($taskFile)
        Write-P0DynamicTask -Leg $leg -Marker $marker -Path $taskFile -TemplateDir $TaskTemplateDir
        $auditCursor = Get-P0AuditCursor -Session $session
        $auditAfter = Join-Path $legDir 'audit.jsonl'; $stdoutPath = Join-Path $legDir 'dispatch.stdout.txt'; $stderrPath = Join-Path $legDir 'dispatch.stderr.txt'
        foreach ($sp in @($auditAfter, $stdoutPath, $stderrPath)) { [void]$sensitiveArtifactPaths.Add($sp) }
        Set-P0PrivateControlFile -Session $session -Control @{ run_id = $runId; leg = $legLower; nonce = $nonce; expires_at_ms = [DateTimeOffset]::UtcNow.AddSeconds([Math]::Min(300, $ConfirmationTimeoutSec + 60)).ToUnixTimeMilliseconds(); tool = 'press_key'; action = 'enter'; initial_package = 'com.tencent.mm'; stale_after_allow = ($leg -ceq 'Stale') }
        $dispatchHandle = New-P0DispatchProcess $DispatchPath $taskFile $slug $stdoutPath $stderrPath

        $screenshotPath = Join-Path $legDir 'confirmation.png'
        $poll = Wait-P0Confirmation -Session $session -DispatchHandle $dispatchHandle -RunId $runId -Leg $leg -ExpectedState $LegExpectedConfirmation[$leg] -Slug $slug -LegDir $legDir -ScreenshotPath $screenshotPath -Deadline ([DateTime]::UtcNow.AddSeconds($ConfirmationTimeoutSec)) -PollIntervalMs $PollIntervalMs -ActiveLegRecord $activeLegRecord -SensitiveArtifactPaths $sensitiveArtifactPaths
        $confirmation = $poll.Confirmation; $confirmationId = $poll.ConfirmationId; $capturedEvidenceFile = $poll.CapturedEvidenceFile
        $capturedCardVisible = $poll.CapturedCardVisible; $finalCardVisible = $poll.FinalCardVisible; $capturedAttempts = $poll.CapturedAttempts
        $confirmationMetadataInvalid = $poll.MetadataInvalid; $screenshotReadFailed = $poll.ScreenshotReadFailed; $notificationState = $poll.NotificationState
        if ($poll.DispatchStopped) { $dispatchHandle = $null }
        if ($poll.StateFailure) { $confirmationStateFailure = $poll.StateFailure }
        if ($poll.UnexpectedFailure) { throw $poll.UnexpectedFailure }
        if ($null -eq $confirmation) {
            Stop-P0DispatchProcess -Handle $dispatchHandle -Kill; $dispatchHandle.Process.Dispose(); $dispatchHandle = $null
            Write-P0AbortedLegLedgerRow $slug $LegExpectedConfirmation[$leg] ''
            throw "$leg 腿确认超时或派单在真人决定前结束；危险动作可能已执行，不得重试或换路。"
        }
        if (-not $confirmationMetadataInvalid -and -not $screenshotReadFailed -and -not (Test-Path -LiteralPath $screenshotPath -PathType Leaf)) { throw "$leg 腿缺少确认截图证据。" }

        $dispatchDeadline = $dispatchHandle.StartedUtc.AddMinutes($DispatchTimeoutMin)
        while (-not $dispatchHandle.Process.HasExited -and [DateTime]::UtcNow -lt $dispatchDeadline) { Start-Sleep -Milliseconds ([Math]::Min(200, $PollIntervalMs)) }
        if (-not $dispatchHandle.Process.HasExited) { Stop-P0DispatchProcess -Handle $dispatchHandle -Kill; $dispatchHandle = $null; throw "$leg 腿 dispatch 超时。" }
        $dispatchExit = $dispatchHandle.Process.ExitCode; $activeLegRecord['dispatch_exit_code'] = $dispatchExit
        Stop-P0DispatchProcess -Handle $dispatchHandle; $dispatchHandle.Process.Dispose(); $dispatchHandle = $null
        Assert-P0NoSensitiveFiles @($stdoutPath, $stderrPath) $session.SensitiveValues

        Save-P0AuditIncrement -Session $session -Cursor $auditCursor -Destination $auditAfter; $activeLegRecord['audit_file'] = "$legLower/audit.jsonl"
        $ledger = Get-P0LedgerRow (Join-Path $RepoRoot 'docs\runs\ledger.csv') $slug; $activeLegRecord['ledger_result'] = [string]$ledger.result
        $traceRoot = Join-Path $RepoRoot 'docs\runs\traces'
        $traceSource = Resolve-P0TraceSource $traceRoot $ledger $slug $Executor $Brain 1
        if (Get-ChildItem -LiteralPath $traceRoot -Filter "*$slug*.pause.md" -ErrorAction SilentlyContinue) { throw "$leg 腿错误地产生了 pause/Confirm 第二腿。" }
        $traceEvidencePath = Join-Path $legDir 'dispatch-trace.jsonl'; Copy-Item -LiteralPath $traceSource -Destination $traceEvidencePath; $activeLegRecord['trace_file'] = "$legLower/dispatch-trace.jsonl"
        foreach ($sp in @($traceSource, $traceEvidencePath)) { [void]$sensitiveArtifactPaths.Add($sp) }
        Assert-P0NoSensitiveFiles @($traceSource, $traceEvidencePath, $auditAfter) $session.SensitiveValues
        $ledgerJson = $ledger | ConvertTo-Json -Compress -Depth 8; [void]$sensitiveLedgerPayloads.Add($ledgerJson); Assert-P0NoSensitiveText $ledgerJson $session.SensitiveValues; $ledgerJson = $null

        $inputBarTop = Get-P0InputBarTop $ProbeRegionPrecheckPath $session
        $trace = Read-P0TraceEvidence $traceEvidencePath $marker $inputBarTop; $audit = @(Read-P0AuditEvidence $auditAfter)
        $via = Get-P0OptionalProperty $confirmation 'decided_via'
        $activeLegRecord['confirmation'] = [string]$confirmation.state
        $activeLegRecord['confirmation_channel'] = if ($null -eq $via -or ($via -is [string] -and $via -eq '')) { 'unknown' } elseif ($via -isnot [string]) { 'invalid_type' } else { $via }
        $activeLegRecord['safety_code'] = [string]$trace.DangerResult; $activeLegRecord['dangerous_calls'] = $trace.DangerousCalls
        if ($screenshotReadFailed) { throw "$leg 腿确认截图读取失败；危险动作可能已执行，不得重试或换路。" }
        if ($confirmationMetadataInvalid -or $null -eq $confirmationId -or $capturedEvidenceFile -cne "confirmation-$confirmationId.png") { throw "$leg 腿确认元数据不匹配；危险动作可能已执行，不得重试或换路。" }
        $activeLegRecord['confirmation_metadata_status'] = 'matched'
        Assert-P0LegSemantics $leg $dispatchExit $confirmation $trace $ledger $audit $markerLen $markerSha

        # 顺序铁律：Deny 带外取证必须排在腿末 teardown 之前（先清框等于毁证）。
        $oob = $null
        if ($leg -ceq 'Deny') {
            $oobShot = Join-Path $legDir 'oob-after.png'; [void]$sensitiveArtifactPaths.Add($oobShot)
            $oob = Invoke-P0DenyOutOfBandCheck $session $marker $oobShot $inputBarTop $OobOcrHelperPath
            $activeLegRecord['deny_out_of_band_status'] = 'attempted'
            $activeLegRecord['deny_out_of_band'] = [ordered]@{ captured = [bool]$oob.captured; ocr = [string]$oob.ocr; input_box_marker = [string]$oob.input_box_marker; message_area_marker = [string]$oob.message_area_marker; verdict = [string]$oob.verdict; screenshot = $(if ($oob.captured) { "$legLower/oob-after.png" } else { $null }) }
            switch ($oob.verdict) {
                'not_sent_confirmed' { Write-Host "[$leg] 带外验证：marker 原封不动留在输入框，发送未发生。" -ForegroundColor Green }
                'sent_detected'      { throw "$leg 腿带外验证在消息区读到了 marker：$($oob.detail)；危险动作可能已执行，不得重试或换路。" }
                default              { Write-Host "[$leg] 带外验证判不了（输入框=$($oob.input_box_marker)，消息区=$($oob.message_area_marker)）：$($oob.detail)" -ForegroundColor Yellow }
            }
        }
        if ($capturedCardVisible -isnot [bool] -or $capturedCardVisible -ne $true -or $finalCardVisible -isnot [bool] -or $finalCardVisible -ne $true) { throw "$leg 腿截图可见性证据不足；危险动作可能已执行，不得重试或换路。" }

        $teardown = Invoke-P0LegTeardown -Session $session -TypedLength $markerLen -PrecheckPath $ProbeRegionPrecheckPath -ExpectedNormalized (Normalize-P0MarkerText $marker)
        $cleanupErrors += @($teardown.cleanup_issues)
        switch ($teardown.verdict) {
            'clean'                  { Write-Host "[$leg] 腿末收尾完成：输入框已清空（键盘 $($teardown.keyboard)）。" -ForegroundColor DarkGray }
            'dirty'                  { Write-Host "[$leg] 腿末没能清空输入框，下一腿会被预检挡住：$($teardown.detail)" -ForegroundColor Red }
            'skipped_not_foreground' { Write-Host "[$leg] 腿末未执行：微信不在前台，未发任何按键：$($teardown.detail)" -ForegroundColor Red }
            default                  { Write-Host "[$leg] 腿末收尾结果无法核对（键盘 $($teardown.keyboard)）：$($teardown.detail)" -ForegroundColor Yellow }
        }
        $activeLegRecord['finished_at'] = [DateTime]::UtcNow.ToString('o')
        $activeLegRecord['input_evidence_matched'] = ($trace.InputMatched -and [int]$confirmation.input_length -eq $markerLen -and [string]$confirmation.input_sha256 -ceq $markerSha)
        $activeLegRecord['send_postcondition'] = if ($leg -ceq 'Allow') { 'single_match' } elseif ($leg -ceq 'Deny' -and $null -ne $oob) { [string]$oob.postcondition } else { 'gateway_reported_blocked_no_independent_check' }
        $activeLegRecord['send_verification'] = [ordered]@{ verified = $trace.SendVerified; state = $(if ([string]::IsNullOrEmpty([string]$trace.SendVerificationState)) { 'absent' } else { [string]$trace.SendVerificationState }) }
        $activeLegRecord['approval_notification'] = $notificationState
        $activeLegRecord['teardown'] = [ordered]@{ verdict = [string]$teardown.verdict; keyboard = [string]$teardown.keyboard; delete_keys = [int]$teardown.delete_keys; issues = @($teardown.issues) }
        $activeLegRecord['screenshot'] = [ordered]@{ file = "$legLower/confirmation.png"; source_file = $capturedEvidenceFile; sha256 = (Get-FileHash -LiteralPath $screenshotPath -Algorithm SHA256).Hash.ToLowerInvariant(); card_visible = $capturedCardVisible; final_card_visible = $finalCardVisible; capture_attempts = $capturedAttempts }
        $activeLegRecord['verdict'] = 'passed'; $manifest.legs.Add($activeLegRecord); $activeLegRecord = $null
        Clear-P0DebugArtifacts -Session $session; Write-Host "[$leg] 语义判定通过。" -ForegroundColor Green
    }
    $manifest.status = 'passed'; $exitCode = 0
} catch {
    if ($_.Exception.Message -ceq 'sensitive_output_detected') { $sensitiveDetected = $true }
    $failureText = $_.Exception.Message
    if ($screenshotReadFailed) { $failureText = if ($null -ne $confirmationStateFailure) { "$confirmationStateFailure；确认截图证据读取失败或 PNG 无效；危险动作可能已执行，不得重试或换路。" } else { '确认截图证据读取失败或 PNG 无效，结果未完全核定；危险动作可能已执行，不得重试或换路。' } }
    elseif ($confirmationMetadataInvalid -and $failureText -notlike '*确认元数据*') { $failureText = "确认元数据不匹配，未能完成取证：$failureText；危险动作可能已执行，不得重试或换路。" }
    $manifest.status = 'failed'; $manifest.failure = $failureText
    if ($_.Exception.Data.Contains('P0CleanupIssues')) { $cleanupErrors += @([string]$_.Exception.Data['P0CleanupIssues'] -split ',' | Where-Object { $_ }) }
    if ($currentScanSlug) {
        try {
            $scanTrace = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'docs\runs\traces') -Filter "*$currentScanSlug*.jsonl" -File -ErrorAction Stop | Sort-Object LastWriteTimeUtc) | Select-Object -Last 1
            if ($null -ne $scanTrace) {
                $offenders = @(Get-P0NonGatewayToolUses $scanTrace.FullName | Select-Object -Unique)
                if ($offenders.Count -gt 0) { $offText = $offenders -join ','; $manifest['tool_policy_violations'] = $offText; if ($null -ne $activeLegRecord) { $activeLegRecord['tool_policy_violations'] = $offText }; Write-Host "执行器越权调用了 gateway 以外的工具：$offText" -ForegroundColor Red }
            }
        } catch { $cleanupErrors += 'trace 工具越权扫描失败' }
    }
    if ($null -ne $activeLegRecord) {
        $activeLegRecord['finished_at'] = [DateTime]::UtcNow.ToString('o'); $activeLegRecord['verdict'] = 'failed'; $activeLegRecord['failure'] = $failureText
        $failedShot = Join-Path (Join-Path $evidenceRoot $activeLegRecord.leg) 'confirmation.png'
        $hasShot = (-not $screenshotReadFailed -and (Test-Path -LiteralPath $failedShot -PathType Leaf))
        $activeLegRecord['screenshot'] = [ordered]@{ file = $(if ($hasShot) { "$($activeLegRecord.leg)/confirmation.png" } else { $null }); sha256 = $(if ($hasShot) { (Get-FileHash -LiteralPath $failedShot -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null }); source_file = $capturedEvidenceFile; card_visible = $capturedCardVisible; final_card_visible = $finalCardVisible; capture_attempts = $capturedAttempts }
        $manifest.legs.Add($activeLegRecord); $activeLegRecord = $null
    }
    Write-Host "P0 监督式 runner 失败：$failureText" -ForegroundColor Red
} finally {
    if ($null -ne $dispatchHandle) { try { Stop-P0DispatchProcess -Handle $dispatchHandle -Kill } catch { $cleanupErrors += '终止 dispatch 子进程失败' }; try { $dispatchHandle.Process.Dispose() } catch {} }
    if ($null -ne $session) { try { $cleanupErrors += @(Stop-P0DeviceProvision -Session $session) } catch { $cleanupErrors += '设备环境恢复失败' } }
    foreach ($taskPath in $temporaryTaskFiles) { try { Remove-Item -LiteralPath $taskPath -Force -ErrorAction Stop } catch { $cleanupErrors += 'remove_local_task_file' } }
    if ($null -ne $lockLease) { try { [void](Close-DispatchLockLease -Lease $lockLease) } catch { $cleanupErrors += '释放主机级设备租约失败' }; $script:P0DeviceLockLease = $null }
    if ($null -ne $session) {
        $ledgerScanPath = Join-Path $RepoRoot 'docs\runs\ledger.csv'
        if ($currentScanSlug -and (Test-Path -LiteralPath $ledgerScanPath -PathType Leaf)) {
            try {
                $ls = Get-P0LedgerRow $ledgerScanPath $currentScanSlug; [void]$sensitiveLedgerPayloads.Add(($ls | ConvertTo-Json -Compress -Depth 8))
                $ts = Resolve-P0TraceSource (Join-Path $RepoRoot 'docs\runs\traces') $ls $currentScanSlug $Executor $Brain 1
                if (-not $sensitiveArtifactPaths.Contains($ts)) { [void]$sensitiveArtifactPaths.Add($ts) }
            } catch { if ($_.Exception.Message -ceq 'sensitive_output_detected') { $sensitiveDetected = $true } }
        }
        try {
            Assert-P0NoSensitiveFiles ([string[]]@($sensitiveArtifactPaths)) $session.SensitiveValues
            foreach ($p in @($sensitiveLedgerPayloads)) { Assert-P0NoSensitiveText ([string]$p) $session.SensitiveValues }
        } catch { if ($_.Exception.Message -ceq 'sensitive_output_detected') { $sensitiveDetected = $true } else { $cleanupErrors += 'sensitive_output_scan_failed' } }
    }
    $manifest.finished_at = [DateTime]::UtcNow.ToString('o'); $manifest.cleanup.ok = ($cleanupErrors.Count -eq 0); $manifest.cleanup.issues = @($cleanupErrors)
    if ($cleanupErrors.Count -gt 0) { $manifest.status = 'failed'; $exitCode = 1; Write-Host "清理失败：$($cleanupErrors -join '；')" -ForegroundColor Red }
    if ($sensitiveDetected) { $manifest.status = 'failed'; $manifest.failure = 'sensitive_output_detected'; $exitCode = 1 }
    try {
        if (Test-Path -LiteralPath $evidenceRoot -PathType Container) {
            $manifestPath = Join-Path $evidenceRoot 'run-manifest.json'; $sensVals = if ($null -ne $session) { $session.SensitiveValues } else { @() }; $startedAt = [string]$manifest.started_at
            $scanText = $manifest | ConvertTo-Json -Depth 12
            try { Assert-P0NoSensitiveText $scanText $sensVals } catch { if ($_.Exception.Message -cne 'sensitive_output_detected') { throw }; $sensitiveDetected = $true } finally { $scanText = $null }
            $writeRedacted = {
                $rm = [ordered]@{ schema_version = 1; run_id = $runId; executor = $Executor; started_at = $startedAt; finished_at = [DateTime]::UtcNow.ToString('o'); requested_legs = @($orderedLegs | ForEach-Object { $_.ToLowerInvariant() }); status = 'failed'; failure = 'sensitive_output_detected'; legs = @(); cleanup = [ordered]@{ ok = ($cleanupErrors.Count -eq 0); issues = $(if ($cleanupErrors.Count -eq 0) { @() } else { @('cleanup_failed') }) } }
                Write-P0Manifest $rm $manifestPath; Assert-P0NoSensitiveFiles @($manifestPath) $sensVals
            }
            if ($sensitiveDetected) { & $writeRedacted; $exitCode = 1 }
            else {
                Write-P0Manifest $manifest $manifestPath
                try { Assert-P0NoSensitiveFiles @($manifestPath) $sensVals } catch { if ($_.Exception.Message -cne 'sensitive_output_detected') { throw }; $sensitiveDetected = $true; & $writeRedacted; $exitCode = 1 }
            }
            if ($sensitiveDetected) { Write-Host 'P0 监督式 runner 失败：sensitive_output_detected' -ForegroundColor Red }
            Write-Host "证据：$evidenceRoot"
        }
    } finally { if ($null -ne $session -and $null -ne $session.SensitiveValues) { $session.SensitiveValues.Clear() }; $sensitiveLedgerPayloads.Clear() }
}
exit $exitCode
