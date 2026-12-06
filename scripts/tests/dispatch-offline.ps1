#Requires -Version 7
[CmdletBinding()]
param([string]$Filter = '*')

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'test-helpers.ps1')

$SourceRepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$SourceDispatchPath = Join-Path $SourceRepoRoot 'scripts\dispatch.ps1'
$SourceLockLibraryPath = Join-Path $SourceRepoRoot 'scripts\lib\dispatch-lock.ps1'
$TestRoot = Join-Path ([IO.Path]::GetTempPath()) ("agent-mobile-dispatch-offline-" + [guid]::NewGuid().ToString('N'))
$RepoRoot = Join-Path $TestRoot 'repo'
$DispatchPath = Join-Path $RepoRoot 'scripts\dispatch.ps1'
$TracesDir = Join-Path $RepoRoot 'docs\runs\traces'
$LedgerPath = Join-Path $RepoRoot 'docs\runs\ledger.csv'
$LockPath = Join-Path $TestRoot 'localappdata\agent-for-mobile\locks\device-v1.lock'
$FakeBin = Join-Path $TestRoot 'bin'
$LandscapeBin = Join-Path $TestRoot 'bin-landscape'
$SentinelDir = Join-Path $TestRoot 'sentinels'
$PwshPath = (Get-Process -Id $PID).Path
$ExternalTools = @('adb', 'npx', 'codex')
$script:Passed = 0; $script:Failed = 0

function Assert-ExitCode($Result, [int]$Expected) { Assert-True ($Result.ExitCode -eq $Expected) "期望退出码 $Expected，实际 $($Result.ExitCode)。`n$($Result.Text)" }
function Assert-Matches([string]$Actual, [string]$Pattern) { Assert-True ($Actual -match $Pattern) "不匹配 /$Pattern/：`n$Actual" }
function Assert-NotMatches([string]$Actual, [string]$Pattern) { Assert-True ($Actual -notmatch $Pattern) "不应匹配 /$Pattern/：`n$Actual" }
function Clear-SpecEnv($Spec) { foreach ($k in @($Spec.SensitiveEnvironment.Keys)) { $Spec.SensitiveEnvironment[$k] = $null; [void]$Spec.SensitiveEnvironment.Remove($k) } }
function Write-PauseFile([string]$Name, [string]$Body) { $p = Join-Path $TestRoot $Name; [IO.File]::WriteAllText($p, $Body, [Text.UTF8Encoding]::new($false)); return $p }

function Get-RepoEffectState {
    $ts = if (Test-Path -LiteralPath $TracesDir) {
        @(Get-ChildItem -LiteralPath $TracesDir -File -Recurse | Sort-Object FullName | ForEach-Object { "$([IO.Path]::GetRelativePath($TracesDir, $_.FullName))|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n"
    } else { '<missing>' }
    $ls = if (Test-Path -LiteralPath $LedgerPath -PathType Leaf) {
        $i = Get-Item -LiteralPath $LedgerPath; "$($i.Length)|$((Get-FileHash -LiteralPath $LedgerPath -Algorithm SHA256).Hash)"
    } else { '<missing>' }
    [pscustomobject]@{ Traces = $ts; Ledger = $ls; Lock = Test-Path -LiteralPath $LockPath }
}
function Assert-NoRepoEffects($Before) {
    $a = Get-RepoEffectState
    Assert-True ($a.Traces -ceq $Before.Traces -and $a.Ledger -ceq $Before.Ledger -and $a.Lock -eq $Before.Lock) 'DryRun/拒绝路径产生了仓库或锁副作用。'
}
function Assert-NoExternalTools($Result) { Assert-True ($Result.ToolCalls.Count -eq 0) "触发了外部工具：`n$($Result.ToolCalls -join "`n")" }

function Test-Case([string]$Name, [scriptblock]$Body) {
    if ($Name -notlike $Filter) { return }
    try { & $Body; $script:Passed++; Write-Host "PASS  $Name" -ForegroundColor Green }
    catch { $script:Failed++; Write-Host "FAIL  $Name" -ForegroundColor Red; Write-Host "      $($_.Exception.Message -replace "`r?`n", "`n      ")" }
}

function Invoke-Dispatch([string[]]$Arguments, [string]$InputText = '', [switch]$UseLandscapeAdb) {
    foreach ($t in $ExternalTools) { Remove-Item -LiteralPath (Join-Path $SentinelDir "$t-called.txt") -Force -ErrorAction SilentlyContinue }
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.FileName = $PwshPath; $si.WorkingDirectory = $RepoRoot; $si.UseShellExecute = $false
    $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = [Text.Encoding]::UTF8; $si.StandardErrorEncoding = [Text.Encoding]::UTF8; $si.CreateNoWindow = $true
    foreach ($a in (@('-NoProfile', '-File', $DispatchPath) + $Arguments)) { $si.ArgumentList.Add($a) }
    $binPrefix = if ($UseLandscapeAdb) { "$LandscapeBin$([IO.Path]::PathSeparator)$FakeBin" } else { $FakeBin }
    $si.Environment['PATH'] = $binPrefix + [IO.Path]::PathSeparator + $si.Environment['PATH']
    $si.Environment['DISPATCH_TEST_SENTINEL_DIR'] = $SentinelDir
    $si.Environment['DISPATCH_TEST_LOCK_ROOT'] = Join-Path $TestRoot 'localappdata'

    $p = [Diagnostics.Process]::new(); $p.StartInfo = $si; $ot = $null; $et = $null
    try {
        Assert-True ($p.Start()) '无法启动 dispatch 子进程。'
        if ($InputText) { $p.StandardInput.WriteLine($InputText) }
        $p.StandardInput.Close()
        $ot = $p.StandardOutput.ReadToEndAsync(); $et = $p.StandardError.ReadToEndAsync()
        $to = -not $p.WaitForExit(15000)
        if ($to) { $p.Kill($true); [void]$p.WaitForExit(5000) }
        $out = $ot.GetAwaiter().GetResult(); $err = $et.GetAwaiter().GetResult()
        if ($to) { throw "dispatch 子进程 15s 超时：`n$out`n$err" }
        $calls = @(foreach ($t in $ExternalTools) {
            $sf = Join-Path $SentinelDir "$t-called.txt"
            if (Test-Path -LiteralPath $sf) { "$t`: $((Get-Content -LiteralPath $sf -Raw).Trim())" }
        })
        [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $out; Stderr = $err; Text = "$out`n$err"; ToolCalls = $calls }
    } finally {
        if (-not $p.HasExited) { try { $p.Kill($true); [void]$p.WaitForExit(5000) } catch {} }
        foreach ($rt in @($ot, $et)) { if ($null -ne $rt -and -not $rt.IsCompleted) { try { [void]$rt.Wait(5000) } catch {} } }
        $p.Dispose()
    }
}

function Invoke-TranscriptFixture([string[]]$Lines, [switch]$AllowPartial) {
    $tr = Join-Path $SentinelDir ("tr-$([guid]::NewGuid().ToString('N')).jsonl")
    try {
        $Lines | Set-Content -LiteralPath $tr -Encoding utf8
        return Read-DispatchTraceTranscript -TracePath $tr -Brain codex -AllowPartial:$AllowPartial
    } finally { Remove-Item -LiteralPath $tr -Force -ErrorAction SilentlyContinue }
}

function Test-ObservedLandscape($Observed) {
    $calls = foreach ($o in $Observed) {
        $env = @{ ok = $(if ($o.ContainsKey('ok')) { $o.ok } else { $true }); ctx = $o.ctx; audit_id = $o.audit_id }
        if ($o.ContainsKey('data')) { $env.data = $o.data }
        if ($o.ContainsKey('error')) { $env.error = $o.error }
        [pscustomobject]@{ Server = 'gateway'; Outcome = $(if ($o.ContainsKey('outcome')) { $o.outcome } else { 'success' }); Name = $o.tool; Input = $o.args; ResultEnvelope = $env }
    }
    return Test-LandscapeEditorReceipt -Calls $calls
}

function ConvertTo-ReceiptLines($Observed, [string]$Prefix = 'rcpt') {
    for ($i = 0; $i -lt $Observed.Count; $i++) {
        $o = $Observed[$i]
        $item = @{ id = "$Prefix-$i"; type = 'mcp_tool_call'; server = 'gateway'; tool = $o.tool; arguments = $o.args }
        @{ type = 'item.started'; item = $item } | ConvertTo-Json -Depth 12 -Compress
        $pl = @{ ok = $(if ($o.ContainsKey('ok')) { $o.ok } else { $true }); data = $o.data; ctx = $o.ctx; audit_id = $o.audit_id } | ConvertTo-Json -Depth 12 -Compress
        $item.result = @{ content = @(@{ type = 'text'; text = $pl }) }; $item.status = 'completed'
        @{ type = 'item.completed'; item = $item } | ConvertTo-Json -Depth 12 -Compress
    }
}

$gatewayStub = $null
try {
    New-Item -ItemType Directory -Path (Join-Path $RepoRoot 'scripts'), (Join-Path $RepoRoot 'configs\offline-fixtures'), $FakeBin, $LandscapeBin, $SentinelDir -Force | Out-Null
    Copy-Item -LiteralPath $SourceDispatchPath -Destination $DispatchPath
    foreach ($rel in @('scripts\prompts', 'scripts\lib')) {
        $src = Join-Path $SourceRepoRoot $rel
        if (Test-Path -LiteralPath $src -PathType Container) { Copy-Item -LiteralPath $src -Destination (Split-Path (Join-Path $RepoRoot $rel) -Parent) -Recurse }
    }
    $fixtureLockHelper = Join-Path $RepoRoot 'scripts\lib\dispatch-lock.ps1'
    [IO.File]::AppendAllText($fixtureLockHelper, @'

function Get-DispatchGlobalLockPath {
    $r = [Environment]::GetEnvironmentVariable('DISPATCH_TEST_LOCK_ROOT', 'Process')
    if ([string]::IsNullOrWhiteSpace($r)) { throw 'fixture lock root missing' }
    return Initialize-DispatchLockParent -Path (Join-Path $r 'agent-for-mobile\locks\device-v1.lock')
}
'@, [Text.UTF8Encoding]::new($false))

    if (-not ('DispatchOfflineGatewayStub' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System; using System.Collections.Generic; using System.IO; using System.Net; using System.Net.Sockets; using System.Text; using System.Threading;
public sealed class DispatchOfflineGatewayStub : IDisposable {
    private readonly TcpListener _ln; private readonly Thread _th; private volatile bool _stop;
    public int Port { get; private set; }
    public string ExpectedToken { get; set; } = "fixture-bearer-value-must-never-leak";
    public string DefaultCapsJson { get; set; } = "[\"a11y\",\"ime\",\"ocr\"]";
    public string ReboundCapsFile { get; set; } = null;
    public string ReboundCapsJson { get; set; } = "[\"a11y\",\"ime\",\"ocr\"]";
    public DispatchOfflineGatewayStub() : this(0) {}
    public DispatchOfflineGatewayStub(int port) {
        _ln = new TcpListener(IPAddress.Loopback, port); _ln.Start(); Port = ((IPEndPoint)_ln.LocalEndpoint).Port;
        _th = new Thread(() => { while (!_stop) { TcpClient c = null; try { c = _ln.AcceptTcpClient(); } catch { if (_stop) break; continue; } try { Handle(c); } catch {} finally { try { c.Dispose(); } catch {} } } }) { IsBackground = true };
        _th.Start();
    }
    private void Handle(TcpClient c) {
        c.ReceiveTimeout = c.SendTimeout = 3000; var s = c.GetStream(); var buf = new List<byte>(); var ch = new byte[1024]; int he = -1;
        while (he < 0) { int r = s.Read(ch, 0, ch.Length); if (r <= 0) return; for (int i = 0; i < r; i++) buf.Add(ch[i]); var a = buf.ToArray(); for (int i = 0; i <= a.Length - 4; i++) if (a[i]==13 && a[i+1]==10 && a[i+2]==13 && a[i+3]==10) { he = i; break; } if (he < 0 && buf.Count > 65536) return; }
        var all = buf.ToArray(); var ls = Encoding.ASCII.GetString(all, 0, he).Split(new[]{"\r\n"}, StringSplitOptions.None);
        var p0 = ls[0].Split(' '); if (p0.Length < 2) return;
        var hdr = new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 1; i < ls.Length; i++) { int ci = ls[i].IndexOf(':'); if (ci > 0) hdr[ls[i].Substring(0,ci).Trim()] = ls[i].Substring(ci+1).Trim(); }
        int cl = 0; string clv; if (hdr.TryGetValue("Content-Length", out clv)) int.TryParse(clv, out cl);
        int rem = cl - (all.Length - (he + 4)); while (rem > 0) { int r = s.Read(ch, 0, Math.Min(rem, ch.Length)); if (r <= 0) break; rem -= r; }
        if (p0[0] == "GET" && p0[1] == "/health") { Reply(s, 200, "OK", "text/plain; charset=utf-8", "ok"); return; }
        if (p0[0] == "POST" && p0[1] == "/mcp") {
            string a, pr;
            if (!hdr.TryGetValue("Authorization", out a) || a != "Bearer " + ExpectedToken) { Reply(s, 401, "Unauthorized", "application/json", "{\"error\":\"unauthorized\"}"); return; }
            if (!hdr.TryGetValue("MCP-Protocol-Version", out pr) || pr != "2025-03-26") { Reply(s, 400, "Bad Request", "application/json", "{\"error\":\"bad_version\"}"); return; }
            string caps = (!String.IsNullOrEmpty(ReboundCapsFile) && File.Exists(ReboundCapsFile)) ? ReboundCapsJson : DefaultCapsJson;
            string inner = ("{\"ok\":true,\"data\":{\"caps\":" + caps + "}}").Replace("\\", "\\\\").Replace("\"", "\\\"");
            Reply(s, 200, "OK", "application/json; charset=utf-8", "{\"jsonrpc\":\"2.0\",\"id\":\"dispatch-preflight\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"" + inner + "\"}],\"isError\":false}}"); return;
        }
        Reply(s, 404, "Not Found", "text/plain", "not found");
    }
    private static void Reply(NetworkStream s, int code, string reason, string ct, string body) {
        var b = Encoding.UTF8.GetBytes(body);
        var h = Encoding.ASCII.GetBytes("HTTP/1.1 " + code + " " + reason + "\r\nContent-Type: " + ct + "\r\nContent-Length: " + b.Length + "\r\nConnection: close\r\n\r\n");
        s.Write(h, 0, h.Length); if (b.Length > 0) s.Write(b, 0, b.Length); s.Flush();
    }
    public void Dispose() { _stop = true; try { _ln.Stop(); } catch {} try { _th.Join(2000); } catch {} }
}
'@
    }
    $gatewayStub = [DispatchOfflineGatewayStub]::new()
    $fixtureProfileHelper = Join-Path $RepoRoot 'scripts\lib\dispatch-profile.ps1'
    [IO.File]::AppendAllText($fixtureProfileHelper, "`nfunction Get-GatewayPreflightPort { return $($gatewayStub.Port) }`nfunction Get-GatewayDevicePort { return $($gatewayStub.Port) }`n", [Text.UTF8Encoding]::new($false))
    foreach ($lib in @('dispatch-profile.ps1','dispatch-ledger.ps1','dispatch-brain.ps1','dispatch-lock.ps1','dispatch-pause.ps1','dispatch-forensics.ps1','dispatch-landscape.ps1')) {
        . (Join-Path $RepoRoot "scripts\lib\$lib")
    }

    $testBearer = 'fixture-bearer-value-must-never-leak'
    $cfgDir = Join-Path $RepoRoot 'configs\offline-fixtures'
    $validGatewayConfig = Join-Path $cfgDir 'valid.json'
    $placeholderGatewayConfig = Join-Path $cfgDir 'placeholder.json'
    $wrongUrlGatewayConfig = Join-Path $cfgDir 'wrong-url.json'
    $malformedGatewayConfig = Join-Path $cfgDir 'malformed.json'
    @{ mcpServers = @{ gateway = @{ type='http'; url='http://127.0.0.1:8848/mcp'; timeout=420000; headers=@{ Authorization="Bearer $testBearer" } } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $validGatewayConfig -Encoding utf8
    @{ mcpServers = @{ gateway = @{ type='http'; url='http://127.0.0.1:8848/mcp'; timeout=420000; headers=@{ Authorization='Bearer <GATEWAY_TOKEN>' } } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $placeholderGatewayConfig -Encoding utf8
    @{ mcpServers = @{ gateway = @{ type='http'; url='http://127.0.0.1:9999/mcp'; timeout=420000; headers=@{ Authorization="Bearer $testBearer" } } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $wrongUrlGatewayConfig -Encoding utf8
    Set-Content -LiteralPath $malformedGatewayConfig -Encoding utf8 -Value "{ `"headers`": { `"Authorization`": `"Bearer $testBearer`" }"

    # 统一 fake adb.cmd（覆盖常规派单 / 9C / 预检 / R3.1 / R3.2），平铺 goto 避开 cmd 嵌套块陷阱
    $fakeAdbCmd = Join-Path $FakeBin 'adb.cmd'
    Set-Content -LiteralPath $fakeAdbCmd -Encoding ascii -Value @'
@echo off
setlocal EnableExtensions
if defined PF_LOG (>>"%PF_LOG%" echo %*) else if defined DISPATCH_TEST_SENTINEL_DIR (>>"%DISPATCH_TEST_SENTINEL_DIR%\adb-called.txt" echo %*)
if /I "%~1"=="devices" goto :devices
if "%~1"=="-s" (
  if "%~2"=="" exit /b 9
  if defined DISPATCH_TEST_ADB_EXPECT_SERIAL if not "%~2"=="%DISPATCH_TEST_ADB_EXPECT_SERIAL%" exit /b 88
  shift
  shift
)
if /I "%~1"=="get-state" goto :get_state
if /I "%~1"=="get-serialno" goto :get_serialno
if /I "%~1"=="forward" goto :forward
if /I "%~1"=="exec-out" goto :exec_out
if /I "%~1"=="shell" goto :shell
exit /b 97

:devices
if "%DISPATCH_TEST_ADB_DEVICES_MODE%"=="error" exit /b 1
if "%DISPATCH_TEST_ADB_DEVICES_MODE%"=="bad-header" (echo unexpected adb output& exit /b 0)
if "%DISPATCH_TEST_ADB_DAEMON_BANNER%"=="1" (echo * daemon not running; starting now at tcp:5037& echo * daemon started successfully)
echo List of devices attached
if "%DISPATCH_TEST_ADB_DEVICES_MODE%"=="empty" exit /b 0
if "%DISPATCH_TEST_ADB_DEVICES_MODE%"=="multiple" (echo FAKE-USB-01	device& echo 192.168.1.50:37123	device& exit /b 0)
if defined DISPATCH_TEST_ADB_SERIAL (echo %DISPATCH_TEST_ADB_SERIAL%	device) else (echo FAKE-DISPATCH-DEVICE	device)
exit /b 0

:get_state
if not defined DISPATCH_TEST_ADB_GET_STATE (echo device& exit /b 0)
echo %DISPATCH_TEST_ADB_GET_STATE%
if not "%DISPATCH_TEST_ADB_GET_STATE%"=="device" exit /b 1
exit /b 0

:get_serialno
if defined DISPATCH_TEST_ADB_SERIALNO (echo %DISPATCH_TEST_ADB_SERIALNO%) else (echo FAKE-DISPATCH-DEVICE)
exit /b 0

:forward
if /I "%~2"=="--list" goto :fwd_list
if /I "%~2"=="--no-rebind" goto :fwd_norebind
exit /b 0

:fwd_list
if defined PF_EXISTING_FORWARD echo %PF_EXISTING_FORWARD%
if defined DISPATCH_TEST_ADB_FORWARD_LINE echo %DISPATCH_TEST_ADB_FORWARD_LINE%
exit /b 0

:fwd_norebind
if defined PF_EXISTING_FORWARD exit /b 1
if "%DISPATCH_TEST_ADB_FORWARD_FAIL%"=="1" exit /b 1
exit /b 0

:exec_out
if /I "%~2"=="run-as" if not "%PF_SYNC_TOKEN%"=="" (echo ^<map^>^<string name="token"^>%PF_SYNC_TOKEN%^</string^>^</map^>& exit /b 0)
exit /b 1

:shell
if /I "%~2"=="getprop" if /I "%~3"=="ro.serialno" goto :ro_serialno
if /I "%~2"=="input" if /I "%~3"=="keyevent" exit /b 0
if /I "%~2"=="dumpsys" if /I "%~3"=="activity" if /I "%~4"=="services" goto :svc
if /I "%~2"=="dumpsys" if /I "%~3"=="activity" if /I "%~4"=="activities" goto :activities
if /I "%~2"=="dumpsys" if /I "%~3"=="accessibility" goto :dump_a11y
if /I "%~2"=="am" if /I "%~3"=="start-foreground-service" (if defined PF_SVC_STARTED_FLAG echo started>"%PF_SVC_STARTED_FLAG%"
  exit /b 0)
if /I "%~2"=="am" if /I "%~3"=="stopservice" (>&2 echo Service stopped& exit /b 255)
if /I "%~2"=="settings" goto :settings
exit /b 97

:ro_serialno
if "%DISPATCH_TEST_ADB_RO_SERIALNO_FAIL%"=="1" exit /b 1
if defined DISPATCH_TEST_ADB_RO_SERIALNO (echo %DISPATCH_TEST_ADB_RO_SERIALNO%) else (echo FAKE-DISPATCH-DEVICE)
exit /b 0

:svc
if "%PF_SVC_RUNNING%"=="error" exit /b 1
if "%PF_SVC_RUNNING%"=="partial" exit /b 0
if "%PF_SVC_RUNNING%"=="background" (echo ServiceRecord{202 u0 dev.magina.gateway/.GatewayService}& echo isForeground=false& exit /b 0)
if "%PF_SVC_RUNNING%"=="0" goto :svc_zero
echo ServiceRecord{101 u0 dev.magina.gateway/.GatewayService c:com.android.shell}& echo isForeground=true
exit /b 0

:svc_zero
if defined PF_SVC_STARTED_FLAG if exist "%PF_SVC_STARTED_FLAG%" (echo ServiceRecord{202 u0 dev.magina.gateway/.GatewayService}& echo isForeground=true& exit /b 0)
echo ACTIVITY MANAGER SERVICES (dumpsys activity services)
echo   (nothing)
exit /b 0

:activities
if "%PF_FG_SETTINGS%"=="error" exit /b 1
if "%PF_FG_SETTINGS%"=="unknown" (echo topResumedActivity=null& exit /b 0)
if "%PF_FG_SETTINGS%"=="1" (echo   topResumedActivity=ActivityRecord{abc u0 com.android.settings/.Settings t9}) else (echo   topResumedActivity=ActivityRecord{abc u0 com.xingin.xhs/.MainActivity t9})
exit /b 0

:dump_a11y
if defined DISPATCH_TEST_ADB_DUMPSYS_A11Y_FILE (type "%DISPATCH_TEST_ADB_DUMPSYS_A11Y_FILE%"& exit /b 0)
exit /b 97

:settings
if /I "%~3"=="get" if /I "%~4"=="secure" if /I "%~5"=="enabled_accessibility_services" goto :get_a11y
if /I "%~3"=="get" if /I "%~4"=="secure" if /I "%~5"=="accessibility_enabled" goto :get_a11y_en
if /I "%~3"=="put" if /I "%~4"=="secure" if /I "%~5"=="enabled_accessibility_services" goto :put_a11y
if /I "%~3"=="delete" if /I "%~4"=="secure" if /I "%~5"=="enabled_accessibility_services" (if defined PF_A11Y_STATE_FILE >"%PF_A11Y_STATE_FILE%" echo(null
  exit /b 0)
if /I "%~3"=="put" if /I "%~4"=="secure" if /I "%~5"=="accessibility_enabled" (
  if defined PF_A11Y_ENABLED_FILE >"%PF_A11Y_ENABLED_FILE%" echo(%6
  if not "%PF_REBOUND_FLAG%"=="" echo rebound>"%PF_REBOUND_FLAG%"
  exit /b 0
)
exit /b 0

:get_a11y
if defined PF_A11Y_STATE_FILE if exist "%PF_A11Y_STATE_FILE%" (type "%PF_A11Y_STATE_FILE%"& exit /b 0)
if defined DISPATCH_TEST_ADB_A11Y_SERVICES (echo %DISPATCH_TEST_ADB_A11Y_SERVICES%& exit /b 0)
if defined PF_LOG (echo com.other/.Service:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService& exit /b 0)
exit /b 97

:get_a11y_en
if defined PF_A11Y_ENABLED_FILE if exist "%PF_A11Y_ENABLED_FILE%" (type "%PF_A11Y_ENABLED_FILE%"& exit /b 0)
echo 1& exit /b 0

:put_a11y
set "PF_ARG=%~6"
if defined PF_A11Y_FAIL_PUT_FLAG if exist "%PF_A11Y_FAIL_PUT_FLAG%" if not "%PF_ARG:GatewayA11yService=%"=="%PF_ARG%" goto :put_a11y_fail
if defined PF_A11Y_STATE_FILE (
  >"%PF_A11Y_STATE_FILE%" echo(%6
  if defined PF_A11Y_CONCURRENT_INJECT if "%PF_ARG:GatewayA11yService=%"=="%PF_ARG%" >"%PF_A11Y_STATE_FILE%" echo(:com.extra/.Svc
  if defined PF_A11Y_FLAP_FLAG if exist "%PF_A11Y_FLAP_FLAG%" (del /q "%PF_A11Y_FLAP_FLAG%" >nul 2>nul& >"%PF_A11Y_STATE_FILE%" echo(dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService)
)
exit /b 0

:put_a11y_fail
del /q "%PF_A11Y_FAIL_PUT_FLAG%" >nul 2>nul
exit /b 1
'@
    foreach ($t in @('npx', 'codex')) { Set-Content -LiteralPath (Join-Path $FakeBin "$t.cmd") -Encoding ascii -Value "@echo off`r`nif defined DISPATCH_TEST_SENTINEL_DIR (>>`"%DISPATCH_TEST_SENTINEL_DIR%\$t-called.txt`" echo %*)`r`nexit /b 97" }

    # 统一编译 1 个 fake-codex.exe（兼任 --version 探针、flood 探针与全量 dispatch 契约）+ 1 个横屏专用 adb.exe
    $cscPath = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $fakeCodexExe = Join-Path $FakeBin 'codex.exe'
    $fakeVersionStdoutFloodExe = Join-Path $FakeBin 'fake-version-stdout-flood.exe'
    $fakeVersionStderrFloodExe = Join-Path $FakeBin 'fake-version-stderr-flood.exe'
    $fakeVersionChildPid = Join-Path $SentinelDir 'fake-version-child.pid'
    $childPidLit = $fakeVersionChildPid.Replace('\', '\\').Replace('"', '\"')
    $fakeCodexSrc = Join-Path $SentinelDir 'fake-codex.cs'
    @"
using System; using System.Collections; using System.Collections.Generic; using System.Diagnostics; using System.IO; using System.Text; using System.Threading;
public static class Program {
    public static int Main(string[] args) {
        if (args.Length == 1 && args[0] == "--dispatch-version-child") { File.WriteAllText("$childPidLit", Process.GetCurrentProcess().Id.ToString()); Thread.Sleep(30000); return 0; }
        if (args.Length == 1 && args[0] == "--version") {
            Process.Start(new ProcessStartInfo(typeof(Program).Assembly.Location, "--dispatch-version-child") { UseShellExecute = false, CreateNoWindow = true });
            DateTime dl = DateTime.UtcNow.AddSeconds(2);
            while (!File.Exists("$childPidLit") && DateTime.UtcNow < dl) Thread.Sleep(10);
            if (!File.Exists("$childPidLit")) return 95;
            string nm = Path.GetFileNameWithoutExtension(Process.GetCurrentProcess().MainModule.FileName);
            if (nm.EndsWith("-flood", StringComparison.Ordinal)) {
                var f = nm.Contains("stdout") ? Console.OpenStandardOutput() : Console.OpenStandardError();
                var b = new byte[65536]; for (int i = 0; i < b.Length; i++) b[i] = (byte)'V'; while (true) f.Write(b, 0, b.Length);
            }
            var v = new UTF8Encoding(false).GetBytes("codex-cli 0.149.0\r\n");
            using (var o = Console.OpenStandardOutput()) { o.Write(v, 0, v.Length); o.Flush(); } return 0;
        }
        string dir = Environment.GetEnvironmentVariable("DISPATCH_TEST_SENTINEL_DIR"); if (String.IsNullOrEmpty(dir)) return 91;
        if (Array.IndexOf(args, "--dispatch-flood-descendant") >= 0) {
            string sc = Environment.GetEnvironmentVariable("DISPATCH_TEST_CODEX_SCENARIO") ?? "unknown";
            File.WriteAllText(Path.Combine(dir, sc + "-descendant-started.txt"), Process.GetCurrentProcess().Id.ToString(), Encoding.ASCII);
            Thread.Sleep(2500);
            File.WriteAllText(Path.Combine(dir, sc + "-descendant-survived.txt"), "survived", Encoding.ASCII);
            Thread.Sleep(10000); return 0;
        }
        File.WriteAllLines(Path.Combine(dir, "codex-argv.txt"), args, Encoding.UTF8);
        File.WriteAllText(Path.Combine(dir, "codex-prompt.txt"), Console.In.ReadToEnd(), Encoding.UTF8);
        File.WriteAllText(Path.Combine(dir, "codex-cwd-empty.txt"), (Directory.GetFileSystemEntries(Directory.GetCurrentDirectory()).Length == 0).ToString().ToLowerInvariant(), Encoding.ASCII);
        var secs = new List<string>();
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) { string k = (string)e.Key; if (k.StartsWith("AGENT_MOBILE_MCP_", StringComparison.Ordinal)) secs.Add(k); }
        File.WriteAllText(Path.Combine(dir, "codex-secret-ok.txt"), (secs.Count == 1 && Environment.GetEnvironmentVariable(secs[0]) == "fixture-bearer-value-must-never-leak").ToString().ToLowerInvariant(), Encoding.ASCII);
        bool envOk = Environment.GetEnvironmentVariable("OPENAI_API_KEY") == null && Environment.GetEnvironmentVariable("CODEX_ACCESS_TOKEN") == null &&
            Environment.GetEnvironmentVariable("ARBITRARY_PARENT_SECRET") == null && Environment.GetEnvironmentVariable("AGENT_MOBILE_DEVICE_LOCK_LEASE") == null &&
            Environment.GetEnvironmentVariable("RUST_LOG") == "error" && Environment.GetEnvironmentVariable("NO_PROXY") == "127.0.0.1,localhost";
        File.WriteAllText(Path.Combine(dir, "codex-environment-ok.txt"), envOk.ToString().ToLowerInvariant(), Encoding.ASCII);
        Console.OutputEncoding = new UTF8Encoding(false);
        string scen = Environment.GetEnvironmentVariable("DISPATCH_TEST_CODEX_SCENARIO") ?? "success";
        if (scen == "stdout-flood" || scen == "stderr-flood") {
            Process.Start(new ProcessStartInfo(typeof(Program).Assembly.Location, "--dispatch-flood-descendant") { UseShellExecute = false, CreateNoWindow = true });
            string sp = Path.Combine(dir, scen + "-descendant-started.txt"); var sw = Stopwatch.StartNew();
            while (!File.Exists(sp) && sw.ElapsedMilliseconds < 3000) Thread.Sleep(10);
            if (!File.Exists(sp)) return 92;
            var f = scen == "stdout-flood" ? Console.OpenStandardOutput() : Console.OpenStandardError();
            var b = new byte[65536]; for (int i = 0; i < b.Length; i++) b[i] = (byte)'X'; while (true) f.Write(b, 0, b.Length);
        }
        if (scen == "malformed") { Console.WriteLine("{not-json"); return 0; }
        Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"offline-codex-thread\"}");
        Console.WriteLine("{\"type\":\"turn.started\"}");
        if (scen == "stale-error-then-transport-failure") {
            Console.WriteLine("{\"type\":\"item.started\",\"item\":{\"id\":\"call-0\",\"type\":\"mcp_tool_call\",\"server\":\"gateway\",\"tool\":\"ui_find\",\"arguments\":{}}}");
            Console.WriteLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"call-0\",\"type\":\"mcp_tool_call\",\"server\":\"gateway\",\"tool\":\"ui_find\",\"arguments\":{},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":false,\\\"error\\\":{\\\"code\\\":\\\"E_NOT_FOUND\\\"}}\"}]},\"error\":null,\"status\":\"failed\"}}");
        }
        string srv = scen == "wrong-server" ? "evil" : "gateway";
        Console.WriteLine("{\"type\":\"item.started\",\"item\":{\"id\":\"call-1\",\"type\":\"mcp_tool_call\",\"server\":\"" + srv + "\",\"tool\":\"foreground_app\",\"arguments\":{}}}");
        if (scen == "exit-partial") return 23;
        if (scen == "timeout-in-flight") { Console.Out.Flush(); Thread.Sleep(30000); return 0; }
        string ok = scen == "gateway-ok-false" ? "false" : "true";
        string outcome = (scen == "transport-failure" || scen == "stale-error-then-transport-failure")
            ? "\"result\":null,\"error\":{\"message\":\"fixture connection closed\"},\"status\":\"failed\""
            : "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":" + ok + "}\"}]},\"error\":null,\"status\":\"" + (ok == "false" ? "failed" : "completed") + "\"";
        Console.WriteLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"call-1\",\"type\":\"mcp_tool_call\",\"server\":\"" + srv + "\",\"tool\":\"foreground_app\",\"arguments\":{}," + outcome + "}}");
        string lt = Path.Combine(dir, "landscape-receipts.jsonl");
        if (File.Exists(lt)) foreach (string l in File.ReadLines(lt)) Console.WriteLine(l);
        Console.WriteLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"message-1\",\"type\":\"agent_message\",\"text\":\"结果：成功\"}}");
        if (scen == "missing-usage") Console.WriteLine("{\"type\":\"turn.completed\"}");
        else Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":11,\"cached_input_tokens\":2,\"output_tokens\":7,\"cache_write_input_tokens\":3}}");
        return 0;
    }
}
"@ | Set-Content -LiteralPath $fakeCodexSrc -Encoding utf8
    $co = & $cscPath /nologo /target:exe "/out:$fakeCodexExe" $fakeCodexSrc 2>&1
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $fakeCodexExe)) "无法编译 fake codex.exe：$co"
    Copy-Item -LiteralPath $fakeCodexExe -Destination $fakeVersionStdoutFloodExe -Force
    Copy-Item -LiteralPath $fakeCodexExe -Destination $fakeVersionStderrFloodExe -Force

    $landAdbSrc = Join-Path $SentinelDir 'landscape-adb.cs'
    Set-Content -LiteralPath $landAdbSrc -Encoding utf8 -Value @'
using System; using System.IO;
class Adb {
    static int Main(string[] args) {
        string dir = Environment.GetEnvironmentVariable("DISPATCH_TEST_SENTINEL_DIR"), mode = Environment.GetEnvironmentVariable("DISPATCH_TEST_LANDSCAPE"), cmd = String.Join(" ", args);
        if (String.IsNullOrEmpty(dir)) return 91;
        File.AppendAllText(Path.Combine(dir, "adb-called.txt"), cmd + Environment.NewLine);
        if (cmd == "devices") { Console.WriteLine("List of devices attached\nTABLET-TEST\tdevice"); if (mode == "multiple") Console.WriteLine("ANOTHER\tdevice"); return 0; }
        if (!cmd.StartsWith("-s TABLET-TEST ")) return 89;
        cmd = cmd.Substring("-s TABLET-TEST ".Length);
        string st = Path.Combine(dir, "landscape-started"), own = Path.Combine(dir, "landscape-owned-service"), a11y = Path.Combine(dir, "landscape-a11y.txt");
        string f = Environment.GetEnvironmentVariable("DISPATCH_TEST_LANDSCAPE_FORENSICS"), o;
        switch (cmd) {
            case "get-state": o = "device"; break;
            case "shell getprop ro.product.model": o = "PA2553"; break;
            case "shell getprop ro.serialno": o = "TABLET-TEST"; break;
            case "shell am get-current-user": o = "0"; break;
            case "shell dumpsys window policy": o = "showing=" + (mode == "locked" ? "true" : "false") + "\ninputRestricted=false"; break;
            case "shell pm path dev.magina.gateway": o = "package:/data/app/fixture/base.apk"; break;
            case "shell sha256sum /data/app/fixture/base.apk": o = new string(mode == "sha" ? 'b' : 'a', 64) + "  /data/app/fixture/base.apk"; break;
            case "shell dumpsys window": string c = " u0 com.tencent.mm/.ui.chatting.ChattingUI}"; o = "mCurrentFocus=Window{ab" + c + "\n  imeInputTarget in display# 0 Window{" + (mode == "focus" ? "cd" : "ab") + c; break;
            case "shell dumpsys activity services dev.magina.gateway/.GatewayService":
                if (mode == "owned-stop") { if (!File.Exists(own)) { Console.WriteLine("(nothing)"); return 0; } if (File.ReadAllText(own) == "stopping") { File.Delete(own); Console.WriteLine("ServiceRecord{101 u0 dev.magina.gateway/.GatewayService}\nisForeground=false"); return 0; } }
                o = "ServiceRecord{101 u0 dev.magina.gateway/.GatewayService}\nisForeground=true"; break;
            case "shell am start-foreground-service -n dev.magina.gateway/.GatewayService": case "shell am stopservice -n dev.magina.gateway/.GatewayService": return 1;
            case "shell run-as dev.magina.gateway am start-foreground-service --user 0 -n dev.magina.gateway/.GatewayService": File.WriteAllText(own, "running"); return 0;
            case "shell run-as dev.magina.gateway am stopservice --user 0 -n dev.magina.gateway/.GatewayService": File.WriteAllText(own, "stopping"); Console.Error.WriteLine("Service stopped"); return 255;
            case "shell input keyevent KEYCODE_WAKEUP": File.WriteAllText(st, ""); return 0;
            case "forward --list": if (f == "1") { string fw = Environment.GetEnvironmentVariable("DISPATCH_TEST_ADB_FORWARD_LINE"); if (!String.IsNullOrEmpty(fw)) Console.WriteLine(fw); } return 0;
            case "shell settings get secure enabled_accessibility_services": if (f == "1") { Console.WriteLine(":com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService"); return 0; } return 90;
            case "shell dumpsys accessibility": if (f == "1") { Console.WriteLine("Bound services:{Service[label=执行网关, feedbackType[FEEDBACK_GENERIC], capabilities=161]}"); return 0; } return 90;
            default:
                if (cmd.StartsWith("forward --no-rebind ") || cmd.StartsWith("forward --remove ")) return 0;
                if (cmd.StartsWith("shell settings --user 0 put secure enabled_accessibility_services ")) {
                    if (mode != "a11y-drop-recoverable" && mode != "a11y-drop-sticky") return 90;
                    string v = cmd.Substring("shell settings --user 0 put secure enabled_accessibility_services ".Length);
                    File.WriteAllText(a11y, mode == "a11y-drop-sticky" ? "dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService" : v); return 0;
                }
                if (cmd.StartsWith("shell settings --user 0 delete secure enabled_accessibility_services")) {
                    if (mode != "a11y-drop-recoverable" && mode != "a11y-drop-sticky") return 90;
                    File.WriteAllText(a11y, mode == "a11y-drop-sticky" ? "dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService" : "null"); return 0;
                }
                if (!cmd.StartsWith("shell settings --user 0 get secure ")) return 90;
                if (mode == "a11y-drop-recoverable" || mode == "a11y-drop-sticky") {
                    if (cmd.EndsWith("enabled_accessibility_services")) { o = !File.Exists(st) ? ":com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService" : File.Exists(a11y) ? File.ReadAllText(a11y).Trim() : "dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService"; break; }
                    if (cmd.EndsWith("accessibility_enabled")) { o = "1"; break; }
                }
                o = (mode == "drift" && File.Exists(st) && cmd.EndsWith("default_input_method")) ? "other" : "baseline"; break;
        }
        Console.WriteLine(o); return 0;
    }
}
'@
    & $cscPath /nologo /target:exe "/out:$(Join-Path $LandscapeBin 'adb.exe')" $landAdbSrc | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) '无法编译横屏假 adb.exe。'

    # 注入测试 seam（仅针对 TEMP fixture 的 dispatch.ps1）
    $dispSrc = Get-Content -LiteralPath $DispatchPath -Raw -Encoding utf8
    $codexSpecNeedle = '-WorkspacePath $codexWorkspace -Model $Model -ModelWasExplicit $ModelWasExplicit -Leg $Leg'
    $preserveNeedle = '$preserveEnvironmentNames = @()'
    Assert-True ($dispSrc.Contains($codexSpecNeedle) -and $dispSrc.Contains($preserveNeedle)) '测试设施错误：dispatch.ps1 缺少预期 seam。'
    $dispSrc = $dispSrc.Replace($codexSpecNeedle, "$codexSpecNeedle -CodexExecutableOverride '$($fakeCodexExe -replace "'","''")' -CodexVersionOverride 'codex-cli 0.149.0'").Replace($preserveNeedle, '$preserveEnvironmentNames = @(''DISPATCH_TEST_SENTINEL_DIR'',''DISPATCH_TEST_CODEX_SCENARIO'')')
    Set-Content -LiteralPath $DispatchPath -Value $dispSrc -Encoding utf8

    $before = Get-RepoEffectState
    $taskArgs = @('-Task', 'offline profile contract', '-Slug', 'offline-profile', '-DryRun')

    Test-Case 'Native helper 惰性编译与同 scope 复用（冷导入/DryRun/纯拒绝零编译）' {
        $probePs = Join-Path $SentinelDir 'native-cold.ps1'
        $blockedPause = Write-PauseFile 'native-blocked.pause.md' "slug: offline-native-blocked`nleg: 1`nexecutor: mobile`n---`n[AWAIT_CONFIRM]`nblocked"
        Set-Content -LiteralPath $probePs -Encoding utf8 -Value @'
param([string]$Mode,[string]$LockLib,[string]$BrainLib,[string]$Disp,[string]$Pause)
$ErrorActionPreference='Stop'; Set-StrictMode -Version 3.0
function Cnt { @([AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object { foreach ($n in @('AgentMobileDispatchLockFile','AgentMobileDispatchRunner','AgentMobileDispatchRunResult')) { $t=$_.GetType($n,$false,$false); if ($null -ne $t) { $t } } }).Count }
if ((Cnt) -ne 0) { throw 'not cold' }
. $LockLib; . $BrainLib
if (-not (Test-DispatchSupportedCodexVersion 'codex-cli 0.149.0') -or (Cnt) -ne 0) { throw 'cold import compiled native' }
if ($Mode -eq 'ColdDryRun') { . $Disp -Task 'cold' -Slug 'cold' -Executor gateway -DryRun | Out-Null; if ((Cnt) -ne 0) { throw 'DryRun compiled native' } }
elseif ($Mode -eq 'ColdReject') { $ok=$false; try { . $Disp -Confirm $Pause -DryRun } catch { $ok=$_.Exception.Message.Contains('mobile -Confirm 已阻断') }; if (-not $ok -or (Cnt) -ne 0) { throw 'ColdReject failed' } }
elseif ($Mode -eq 'LazyReuse') {
    $t1 = Initialize-DispatchNativeRunner
    if ($t1.FullName -cne 'AgentMobileDispatchRunner') { throw 'wrong runner type' }
    . $BrainLib
    if (-not [object]::ReferenceEquals($t1, (Initialize-DispatchNativeRunner))) { throw 'runner recompiled on reload' }
}
Write-Output "ok:$Mode"
'@
        foreach ($m in @('ColdImport','ColdDryRun','ColdReject','LazyReuse')) {
            $out = (& $PwshPath -NoProfile -File $probePs -Mode $m -LockLib $SourceLockLibraryPath -BrainLib (Join-Path $SourceRepoRoot 'scripts\lib\dispatch-brain.ps1') -Disp $SourceDispatchPath -Pause $blockedPause 2>&1) | Out-String
            Assert-True ($LASTEXITCODE -eq 0 -and $out.Contains("ok:$m")) "Native 模式 $m 失败：$out"
        }
    }

    Test-Case 'CLI 校验、DryRun 零副作用、默认 Codex+gateway 与设备身份边界' {
        $lockDir = Split-Path -Parent $LockPath
        $r = Invoke-Dispatch $taskArgs
        Assert-ExitCode $r 0; Assert-NoExternalTools $r; Assert-NoRepoEffects $before
        Assert-True (-not (Test-Path -LiteralPath $lockDir)) 'DryRun 不应创建锁目录'
        foreach ($s in @('executor=gateway brain=codex','mcp__gateway','统一硬门','budget=订阅通道/无 API 硬上限','走 ChatGPT 订阅通道，不提供 API 美元硬上限')) { Assert-Contains $r.Text $s }
        Assert-Matches $r.Text 'configs[\\/]gateway-mcp\.json'
        Assert-NotMatches $r.Text '\{\{BUDGET_(?:USD|POLICY)\}\}|\{\{DEVICE\}\}|budget=\$|≤\$|×\s*3\.5|中文(?:文本)?输入通道当前不可用|文件传输助手'

        foreach ($task in @('仅完成任务卡中的只读观察；本任务未提供设备型号。', '本任务设备证据：PA2553 / Android 16 / 横屏应用多窗。仅完成任务卡中的只读观察。')) {
            $rd = Invoke-Dispatch @('-Task',$task,'-Slug','offline-dev','-Executor','gateway','-DryRun')
            Assert-ExitCode $rd 0; Assert-Contains $rd.Text '设备序列号 `<dry-run-no-device>`'; Assert-Contains $rd.Text '未知信息不猜测'; Assert-NotMatches $rd.Text 'vivo X100|OriginOS|1260[×x]2800'
            if ($task -notmatch 'PA2553') { Assert-NotMatches $rd.Text 'PA2553|Android 16' }
        }
        foreach ($bad in @(
            @{ A=@('-Task','t','-Slug','s','-Brain','codex','-Executor','mobile'); P='Executor.*gateway' },
            @{ A=($taskArgs + @('-Executor','mobile')); P='Executor.*gateway' },
            @{ A=($taskArgs + @('-Executor','invalid-profile')); P='Executor.*gateway' },
            @{ A=@('-Task','t','-Slug','s','-Brain','claude','-Executor','gateway'); P='只接受 codex.*Claude 已退役' },
            @{ A=@('-Task','t','-Slug','s','-Brain','CLAUDE','-DryRun'); P='CLAUDE' },
            @{ A=@('-Task','t','-Slug','s','-Brain','foo','-DryRun'); P='只接受 codex' },
            @{ A=@('-Task','t','-Slug','s','-TimeoutMin','0'); P='TimeoutMin|1.*60' },
            @{ A=@('-Task','t','-Slug','s','-TimeoutMin','-1'); P='TimeoutMin|1.*60' },
            @{ A=@('-Task','t','-Slug','s','-TimeoutMin','61'); P='TimeoutMin|1.*60' },
            @{ A=@('-Task','t','-Slug','s','-TimeoutMin','2147483647'); P='TimeoutMin|1.*60' },
            @{ A=@('-Task','t','-Slug','../escape','-DryRun'); P='slug' },
            @{ A=@('-Task','t','-Slug','a/b','-DryRun'); P='slug' },
            @{ A=@('-Task','t','-Slug','a\b','-DryRun'); P='slug' },
            @{ A=@('-Task','t','-Slug','ok..ok','-DryRun'); P='slug' }
        )) {
            $rb = Invoke-Dispatch $bad.A
            Assert-True ($rb.ExitCode -ne 0) "非法参数未拒绝：$($bad.A -join ' ')"
            Assert-Matches $rb.Text $bad.P
            if ($bad.A -contains '-Brain' -and $bad.A -notcontains 'codex') { Assert-True (-not $rb.Text.Contains([char]0xFFFD)) '非 codex brain 含 U+FFFD' }
            Assert-NoExternalTools $rb; Assert-NoRepoEffects $before
        }
        Assert-ExitCode (Invoke-Dispatch @('-Task','t','-Slug','p0-safety-allow_1.2','-DryRun')) 0
    }

    Test-Case 'Codex 版本契约、候选优先级、toolchain 钉定与 0.171 companion 门禁' {
        foreach ($v in @('codex-cli 0.147.0','codex-cli 0.149.0','codex-cli 0.149.0-alpha.4.1','codex-cli 0.167.0-alpha.4.1','codex-cli 0.171.0')) {
            Assert-True (Test-DispatchSupportedCodexVersion -VersionOutput $v) "误拒版本：$v"
        }
        foreach ($v in @('codex-cli 0.150.0-alpha.1','codex-cli 0.150.0','codex-cli 0.149.1','codex-cli 0.167.0','codex-cli 0.167.0-alpha.4.2','codex-cli 0.167.1-alpha.4.1','codex-cli 0.171.0-alpha.13','codex-cli 0.171.1','codex-cli 0.172.0',"warning`ncodex-cli 0.149.0",'codex-cli 0.149.0 extra','')) {
            Assert-True (-not (Test-DispatchSupportedCodexVersion -VersionOutput $v)) "误放行版本：$v"
        }
        Assert-True ((Get-DispatchCodexVersionContract 'codex-cli 0.167.0-alpha.4.1') -ceq '0.167' -and (Get-DispatchCodexVersionContract 'codex-cli 0.171.0') -ceq '0.171') '契约映射错误'

        $cands = @(
            [pscustomobject]@{ Path=(Join-Path $TestRoot 'ffff\codex.exe'); VersionOutput='codex-cli 0.147.0'; Sha256='47'; LastWriteTimeUtc=[datetime]'2099-01-01' },
            [pscustomobject]@{ Path=(Join-Path $TestRoot '0000\codex.exe'); VersionOutput='codex-cli 0.149.0'; Sha256='49'; LastWriteTimeUtc=[datetime]'2000-01-01' },
            [pscustomobject]@{ Path=(Join-Path $TestRoot '0001\codex.exe'); VersionOutput='codex-cli 0.171.0'; Sha256='71'; LastWriteTimeUtc=[datetime]'1999-01-01' },
            [pscustomobject]@{ Path=(Join-Path $TestRoot 'a67\codex.exe'); VersionOutput='codex-cli 0.167.0-alpha.4.1'; Sha256='67' },
            [pscustomobject]@{ Path=(Join-Path $TestRoot 'a49\codex.exe'); VersionOutput='codex-cli 0.149.0-alpha.4.1'; Sha256='49A' },
            [pscustomobject]@{ Path=(Join-Path $TestRoot 'zzzz\codex.exe'); VersionOutput='codex-cli 0.150.0-alpha.1'; Sha256='50'; LastWriteTimeUtc=[datetime]'2100-01-01' }
        )
        $s1 = Select-DispatchCodexExecutableCandidate -Candidates $cands
        Assert-True ($s1.VersionOutput -ceq 'codex-cli 0.171.0' -and $s1.Contract -ceq '0.171' -and $s1.UnknownVersions -contains 'codex-cli 0.150.0-alpha.1') '0.171 优先级错误'
        $no71 = @($cands | Where-Object VersionOutput -cne 'codex-cli 0.171.0')
        Assert-True ((Select-DispatchCodexExecutableCandidate -Candidates $no71).VersionOutput -ceq 'codex-cli 0.149.0') '0.149 回落错误'
        $noSt = @($no71 | Where-Object VersionOutput -cne 'codex-cli 0.149.0')
        Assert-True ((Select-DispatchCodexExecutableCandidate -Candidates $noSt).VersionOutput -ceq 'codex-cli 0.167.0-alpha.4.1') '0.167 alpha 优先级错误'
        Assert-True ((Select-DispatchCodexExecutableCandidate -Candidates @($noSt | Where-Object VersionOutput -cne 'codex-cli 0.167.0-alpha.4.1')).VersionOutput -ceq 'codex-cli 0.149.0-alpha.4.1') '旧 alpha 优先级错误'
        Assert-Throws { Select-DispatchCodexExecutableCandidate -Candidates @([pscustomobject]@{ Path=(Join-Path $TestRoot 'u\codex.exe'); VersionOutput='codex-cli 0.150.0-alpha.1'; Sha256='50' }) } '0\.150\.0-alpha\.1'
        Assert-Throws { Select-DispatchCodexExecutableCandidate -Candidates @([pscustomobject]@{ Path=(Join-Path $TestRoot 'a\codex.exe'); VersionOutput='codex-cli 0.149.0'; Sha256='AA' }, [pscustomobject]@{ Path=(Join-Path $TestRoot 'b\codex.exe'); VersionOutput='codex-cli 0.149.0'; Sha256='BB' }) } '不同二进制哈希'

        # toolchain 钉定优先、未知不回退与真实文件系统边界
        $pin = @([pscustomobject]@{ Path=(Join-Path $TestRoot 'toolchain\codex\codex.exe'); VersionOutput='codex-cli 0.149.0-alpha.4.1'; Sha256='PIN' })
        $off = @([pscustomobject]@{ Path=(Join-Path $TestRoot 'official\codex.exe'); VersionOutput='codex-cli 0.149.0'; Sha256='OFF' })
        Assert-True ((Select-DispatchCodexRootCandidates -ToolchainCandidates $pin -OfficialCandidates $off).Sha256 -ceq 'PIN') 'toolchain 未优先'
        Assert-True ((Select-DispatchCodexRootCandidates -ToolchainCandidates @() -OfficialCandidates $off).Sha256 -ceq 'OFF') '空 toolchain 未回退'
        Assert-Throws { Select-DispatchCodexRootCandidates -ToolchainCandidates @([pscustomobject]@{ Path=(Join-Path $TestRoot 'toolchain\codex\codex.exe'); VersionOutput='codex-cli 0.150.0'; Sha256='X' }) -OfficialCandidates $off } '0\.150\.0'

        $fakeOff = Join-Path $TestRoot 'fake-off'; $unRoot = Join-Path $TestRoot 'tc-unsign\codex'; $jHost = Join-Path $TestRoot 'tc-jhost'; $jTgt = Join-Path $TestRoot 'tc-jtgt'; $empRoot = Join-Path $TestRoot 'tc-empty\codex'
        New-Item -ItemType Directory -Path $fakeOff,$unRoot,$jHost,$jTgt,$empRoot -Force | Out-Null
        Copy-Item -LiteralPath $fakeCodexExe -Destination (Join-Path $unRoot 'codex.exe') -Force
        New-Item -ItemType Junction -Path (Join-Path $jHost 'codex') -Target $jTgt | Out-Null
        Assert-Throws { Resolve-DispatchTrustedCodexExecutable -ToolchainBinRoot $unRoot -OfficialBinRoot $fakeOff } 'OpenAI OpCo'
        Assert-Throws { Resolve-DispatchTrustedCodexExecutable -ToolchainBinRoot (Join-Path $jHost 'codex') -OfficialBinRoot $fakeOff } 'reparse/link'
        Assert-Throws { Resolve-DispatchTrustedCodexExecutable -ToolchainBinRoot $empRoot -OfficialBinRoot $fakeOff } 'bundled codex\.exe'

        # 0.171 companion host 存在性、非链接与 OpenAI 验签门禁
        Assert-True (Test-DispatchCodexRequiresCompanionHost -Contract '0.171') '0.171 应要求 companion'
        foreach ($old in @('0.167','0.149','0.147','')) { Assert-True (-not (Test-DispatchCodexRequiresCompanionHost -Contract $old)) "旧契约不应要求 companion：$old" }
        $cMiss = Join-Path $TestRoot 'cmiss'; $cDir = Join-Path $TestRoot 'cdir'; $cJunc = Join-Path $TestRoot 'cjunc'; $cJTgt = Join-Path $TestRoot 'cjtgt'; $cUns = Join-Path $TestRoot 'cuns'
        New-Item -ItemType Directory -Path $cMiss,(Join-Path $cDir 'codex-code-mode-host.exe'),$cJunc,$cJTgt,$cUns -Force | Out-Null
        Copy-Item -LiteralPath $fakeCodexExe -Destination (Join-Path $cMiss 'codex.exe') -Force
        Copy-Item -LiteralPath $fakeCodexExe -Destination (Join-Path $cUns 'codex-code-mode-host.exe') -Force
        New-Item -ItemType Junction -Path (Join-Path $cJunc 'codex-code-mode-host.exe') -Target $cJTgt | Out-Null
        Assert-Throws { Resolve-DispatchTrustedCodexCompanionHost -CodexExecutablePath (Join-Path $cMiss 'codex.exe') } '缺少同目录配套的 codex-code-mode-host\.exe'
        Assert-Throws { Resolve-DispatchTrustedCodexCompanionHost -CodexExecutablePath (Join-Path $cDir 'codex.exe') } '不是普通文件或含 reparse/link'
        Assert-Throws { Resolve-DispatchTrustedCodexCompanionHost -CodexExecutablePath (Join-Path $cJunc 'codex.exe') } '不是普通文件或含 reparse/link'
        Assert-Throws { Resolve-DispatchTrustedCodexCompanionHost -CodexExecutablePath (Join-Path $cUns 'codex.exe') } 'OpenAI OpCo'

        $prof = Get-ExecutorProfile -Executor gateway -RepoRoot $RepoRoot -ScriptsRoot (Join-Path $RepoRoot 'scripts')
        Assert-Throws { New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $validGatewayConfig -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CompanionExecutableOverride $fakeCodexExe } '只能配合 Codex executable override'
        Assert-Throws { New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $validGatewayConfig -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CodexExecutableOverride $fakeCodexExe -CodexVersionOverride 'codex-cli 0.171.0' -CompanionExecutableOverride (Join-Path $cDir 'codex-code-mode-host.exe') } '不是普通文件或含 reparse/link'
        $pSpec = New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $validGatewayConfig -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CodexExecutableOverride $fakeCodexExe -CodexVersionOverride 'codex-cli 0.171.0' -CompanionExecutableOverride (Join-Path $cUns 'codex-code-mode-host.exe')
        try {
            $hExp = (Get-FileHash -LiteralPath (Join-Path $cUns 'codex-code-mode-host.exe') -Algorithm SHA256).Hash
            Assert-True ($pSpec.CompanionExecutable -ceq [IO.Path]::GetFullPath((Join-Path $cUns 'codex-code-mode-host.exe')) -and $pSpec.ExpectedCompanionSha256 -ceq $hExp) 'companion override 未透传'
        } finally { Clear-SpecEnv $pSpec }
    }

    Test-Case 'Codex 版本探针 Win32 Job：Assign 失败无孤儿、4096 字节硬截断与快退清空后代' {
        Assert-Throws { Invoke-DispatchCodexVersionProbe -ExecutablePath $fakeCodexExe -ForceAssignFailureForTest } 'fixture_forced_assign_failure'
        $expExe = [IO.Path]::GetFullPath($fakeCodexExe)
        $orphans = @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object { try { [IO.Path]::GetFullPath($_.Path) -ceq $expExe } catch { $false } })
        Assert-True ($orphans.Count -eq 0) 'Assign 失败遗留了 suspended orphan'

        $runner = Initialize-DispatchNativeRunner
        $pEnv = @("SystemRoot=$env:SystemRoot","WINDIR=$env:WINDIR","ComSpec=$env:ComSpec","TEMP=$env:TEMP","TMP=$env:TMP","PATH=$env:PATH","PATHEXT=$env:PATHEXT")
        foreach ($fc in @(@{ N='stdout'; E=$fakeVersionStdoutFloodExe }, @{ N='stderr'; E=$fakeVersionStderrFloodExe })) {
            Remove-Item -LiteralPath $fakeVersionChildPid -Force -ErrorAction SilentlyContinue
            Assert-Throws { Invoke-DispatchCodexVersionProbe -ExecutablePath $fc.E } 'exceeded byte limit'
            Assert-True (Test-Path -LiteralPath $fakeVersionChildPid -PathType Leaf) "$($fc.N) 未派生后代"
            $cpid = [int](Get-Content -LiteralPath $fakeVersionChildPid -Raw -Encoding ascii)
            Assert-True ($null -eq (Get-Process -Id $cpid -ErrorAction SilentlyContinue)) "$($fc.N) 泛洪后后代存活"
            Remove-Item -LiteralPath $fakeVersionChildPid -Force -ErrorAction SilentlyContinue
            $po = Join-Path $SentinelDir "vp-$($fc.N).out"; $pe = Join-Path $SentinelDir "vp-$($fc.N).err"
            $rr = $runner::Run([IO.Path]::GetFullPath($fc.E), [string[]]@('--version'), [IO.Path]::GetDirectoryName($fc.E), 'NUL', $po, $pe, [string[]]$pEnv, 4096L, 4096L, [uint32]5000, 86u, 87u, $false)
            $expOut = ($fc.N -ceq 'stdout'); $expErr = ($fc.N -ceq 'stderr')
            Assert-True (($rr.StdoutLimitReached -eq $expOut) -and ($rr.StderrLimitReached -eq $expErr) -and (Get-Item -LiteralPath $po).Length -le 4096 -and (Get-Item -LiteralPath $pe).Length -le 4096) "$($fc.N) 限流归属或 4096B 截断异常"
            $cpid2 = [int](Get-Content -LiteralPath $fakeVersionChildPid -Raw -Encoding ascii)
            Assert-True ($null -eq (Get-Process -Id $cpid2 -ErrorAction SilentlyContinue)) "$($fc.N) runner 后代存活"
        }
        $r86 = $runner::Run($env:ComSpec, [string[]]@('/c','exit','86'), $TestRoot, 'NUL', (Join-Path $SentinelDir 'vp-86.out'), (Join-Path $SentinelDir 'vp-86.err'), [string[]]$pEnv, 4096L, 4096L, [uint32]5000, 86u, 87u, $false)
        Assert-True ($r86.ExitCode -eq 86 -and -not $r86.StdoutLimitReached -and -not $r86.StderrLimitReached) '正常退出码 86 不得误报输出超限'

        Remove-Item -LiteralPath $fakeVersionChildPid -Force -ErrorAction SilentlyContinue
        Assert-True ((Invoke-DispatchCodexVersionProbe -ExecutablePath $fakeCodexExe) -ceq 'codex-cli 0.149.0') '版本探针输出不匹配'
        $cpid3 = [int](Get-Content -LiteralPath $fakeVersionChildPid -Raw -Encoding ascii)
        Assert-True ($null -eq (Get-Process -Id $cpid3 -ErrorAction SilentlyContinue)) '快退根进程后代未被 DrainJob 清空'
    }

    Test-Case 'Codex launch spec（模板/P0 producer/严格 JSON）与 JSONL 双块解包契约' {
        $prof = Get-ExecutorProfile -Executor gateway -RepoRoot $RepoRoot -ScriptsRoot (Join-Path $RepoRoot 'scripts')
        $tplCfg = Join-Path $SentinelDir 'tpl.json'
        Copy-Item -LiteralPath (Join-Path $SourceRepoRoot 'configs\gateway-mcp.json.example') -Destination $tplCfg
        Assert-Contains (Get-GatewayConfigProblem -ConfigPath $tplCfg) '占位符'
        Set-Content -LiteralPath $tplCfg -Encoding utf8 -Value ((Get-Content -LiteralPath $tplCfg -Raw -Encoding utf8).Replace('<GATEWAY_TOKEN>', $testBearer))
        Assert-True ($null -eq (Get-GatewayConfigProblem -ConfigPath $tplCfg)) '模板替换后应通过预检'
        $sp1 = New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $tplCfg -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CodexExecutableOverride $fakeCodexExe -CodexVersionOverride 'codex-cli 0.149.0'
        try { Assert-True ($sp1.Arguments -contains 'mcp_servers.gateway.tool_timeout_sec=420' -and ($sp1.Arguments -join "`n") -notmatch "enabled_tools|$([regex]::Escape($testBearer))") '模板 launch spec 异常' } finally { Clear-SpecEnv $sp1 }

        . (Join-Path $SourceRepoRoot 'scripts\lib\p0-device-provision.ps1')
        $p0Cfg = Join-Path $SentinelDir 'p0-prov.json'
        Set-P0GatewayConfigToken -Session ([pscustomobject]@{ ConfigPath=$p0Cfg; PrivateTemporaryFiles=[Collections.Generic.List[string]]::new(); CleanupIssues=[Collections.Generic.List[string]]::new() }) -Token $testBearer
        $sp2 = New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $p0Cfg -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CodexExecutableOverride $fakeCodexExe -CodexVersionOverride 'codex-cli 0.167.0-alpha.4.1' -WeChatLandscapePrepare
        try { Assert-True ($sp2.Arguments -contains 'mcp_servers.gateway.tool_timeout_sec=420' -and $sp2.Arguments -ccontains 'mcp_servers.gateway.enabled_tools=["foreground_app","app_launch","ui_find","ui_action","keyboard_state"]') 'P0 producer/landscape spec 异常' } finally { Clear-SpecEnv $sp2 }

        $strictCfg = Join-Path $SentinelDir 'strict.json'
        $vJson = '{"mcpServers":{"gateway":{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":{"Authorization":"Bearer fixture"}}}}'
        foreach ($badJ in @(
            "[$vJson]",
            '{"mcpServers":[{"gateway":{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":{"Authorization":"Bearer fixture"}}}]}',
            '{"mcpServers":{"gateway":[{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":{"Authorization":"Bearer fixture"}}]}}',
            '{"mcpServers":{"gateway":{"type":["http"],"url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":{"Authorization":"Bearer fixture"}}}}',
            '{"mcpServers":{"gateway":{"type":"http","url":8848,"timeout":420000,"headers":{"Authorization":"Bearer fixture"}}}}',
            '{"mcpServers":{"gateway":{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":"420000","headers":{"Authorization":"Bearer fixture"}}}}',
            '{"mcpServers":{"gateway":{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":[{"Authorization":"Bearer fixture"}]}}}',
            '{"mcpServers":{"gateway":{"type":"http","url":"http://127.0.0.1:8848/mcp","timeout":420000,"headers":{"Authorization":["Bearer fixture"]}}}}'
        )) {
            Set-Content -LiteralPath $strictCfg -Value $badJ -Encoding utf8
            Assert-Throws { New-DispatchCodexLaunchSpec -Profile $prof -ConfigPath $strictCfg -WorkspacePath $TestRoot -Model '' -ModelWasExplicit $false -Leg 1 -CodexExecutableOverride $fakeCodexExe -CodexVersionOverride 'codex-cli 0.149.0' }
        }

        # JSONL 完整 vs partial + usage 校验 + 双块解包 fail-closed
        $comp = @(
            '{"type":"thread.started","thread_id":"offline-thread"}','{"type":"turn.started"}',
            '{"type":"item.started","item":{"id":"call-1","type":"mcp_tool_call","server":"gateway","tool":"foreground_app","arguments":{}}}',
            '{"type":"item.completed","item":{"id":"call-1","type":"mcp_tool_call","server":"gateway","tool":"foreground_app","arguments":{},"result":{"content":[{"type":"text","text":"{\"ok\":true}"}]},"error":null,"status":"completed"}}',
            '{"type":"item.completed","item":{"id":"message-1","type":"agent_message","text":"结果：成功"}}',
            '{"type":"turn.completed","usage":{"input_tokens":11,"cached_input_tokens":2,"output_tokens":7,"cache_write_input_tokens":3}}'
        )
        $tr = Invoke-TranscriptFixture $comp
        Assert-True ($tr.Terminal.Success -and $tr.SessionId -ceq 'offline-thread' -and $tr.Usage.InputTokens -eq 11 -and $tr.Usage.CachedInputTokens -eq 2 -and $tr.Usage.OutputTokens -eq 7 -and $tr.Usage.CacheWriteTokens -eq 3) '完整 JSONL 失败'
        foreach ($bu in @('{"input_tokens":"11","cached_input_tokens":2,"output_tokens":7}','{"input_tokens":true,"cached_input_tokens":2,"output_tokens":7}','{"input_tokens":1.5,"cached_input_tokens":2,"output_tokens":7}','{"input_tokens":[11],"cached_input_tokens":2,"output_tokens":7}','[{"input_tokens":11,"cached_input_tokens":2,"output_tokens":7}]','{"input_tokens":11,"cached_input_tokens":2,"output_tokens":7,"cache_write_input_tokens":-1}')) {
            Assert-Throws { Invoke-TranscriptFixture ($comp[0..4] + "{`"type`":`"turn.completed`",`"usage`":$bu}") }
        }
        $bf = @($comp); $bf[3] = $bf[3].Replace('true', 'false')
        Assert-True ((Invoke-TranscriptFixture $bf).Calls[0].Outcome -ceq 'gateway-tool-failure') 'ok=false 未判失败'
        foreach ($br in @('{"content":[{"type":"text","text":"[{\"ok\":true}]"}]}','{"content":[{"type":"text","text":"{\"ok\":[true]}"}]}','{"content":[{"type":"text","text":"{\"ok\":true}"}],"isError":[false]}')) {
            $be = @($comp); $be[3] = "{`"type`":`"item.completed`",`"item`":{`"id`":`"call-1`",`"type`":`"mcp_tool_call`",`"server`":`"gateway`",`"tool`":`"foreground_app`",`"arguments`":{},`"result`":$br,`"error`":null,`"status`":`"completed`"}}"
            Assert-Throws { Invoke-TranscriptFixture $be }
        }
        Assert-Throws { Invoke-TranscriptFixture $comp[0..2] }
        $pt = Invoke-TranscriptFixture $comp[0..2] -AllowPartial
        Assert-True ($null -eq $pt.Terminal -and $pt.Calls[0].Outcome -ceq 'started') 'partial 未保留尾调用'
        foreach ($b in @(@('{not-json'), @($comp + $comp[-1]), @($comp[0..1] + '{"type":"unknown"}'))) { Assert-Throws { Invoke-TranscriptFixture $b -AllowPartial } }

        # 双块解包
        $mkDual = { param([string]$inner, [bool]$outerErr = $false)
            $l = @($comp)
            $resObj = @{ content = @(@{ type='text'; text=$inner }) }; if ($outerErr) { $resObj.isError = $false }
            $l[3] = (@{ type='item.completed'; item=@{ id='call-1'; type='mcp_tool_call'; server='gateway'; tool='foreground_app'; arguments=@{}; result=$resObj; error=$null; status='completed' } } | ConvertTo-Json -Compress -Depth 10)
            return $l
        }
        $inOk = '{"content":[{"type":"text","text":"{\"ok\":true,\"data\":{\"mime\":\"image/png\"},\"audit_id\":\"a-1\"}"},{"type":"image","data":"AAAA","mimeType":"image/png"}],"isError":false}'
        $dt = Invoke-TranscriptFixture (& $mkDual $inOk)
        Assert-True ($dt.Calls[0].Outcome -ceq 'success' -and $dt.Calls[0].ResultEnvelope.audit_id -ceq 'a-1' -and -not ($dt.Calls[0].ResultEnvelope | ConvertTo-Json -Compress).Contains('AAAA')) '双块解包异常'
        Assert-True ((Invoke-TranscriptFixture (& $mkDual '{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"image","data":"AAAA","mimeType":"image/png"}],"isError":true}' $true)).Calls[0].Outcome -ceq 'gateway-tool-failure') '内层 isError 未判失败'
        Assert-True ((Invoke-TranscriptFixture (& $mkDual '{"content":[{"type":"text","text":"{\"ok\":false,\"error\":\"E_FAILED\"}"},{"type":"image","data":"AAAA","mimeType":"image/png"}],"isError":false}')).Calls[0].Outcome -ceq 'gateway-tool-failure') '内层 ok=false 未判失败'
        $triple = (@{ content = @(@{ type='text'; text=$inOk }) } | ConvertTo-Json -Compress -Depth 10)
        foreach ($bi in @(
            '{"ok":true,"content":[{"type":"image","data":"AAAA","mimeType":"image/png"}]}','{"content":[{"type":["text"],"text":"{\"ok\":true}"}]}','{"content":[{"type":"TEXT","text":"{\"ok\":true}"}]}',
            '{"content":[{"type":"text","text":["{\"ok\":true}"]}]}','{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"image","data":["AAAA"],"mimeType":"image/png"}]}',
            '{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"image","data":"AAAA","mimeType":["image/png"]}]}','{"content":[{"type":"text","text":"{\"ok\":true}"}],"isError":[false]}',
            '{"content":[{"type":"text","text":"{\"ok\":true}"}],"isError":false,"is_error":true}','{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"text","text":"{\"ok\":true}"}]}',
            '{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"image","mimeType":"image/png"}]}','{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"image","data":"AAAA","mimeType":"text/html"}]}',
            '{"content":[{"type":"text","text":"{\"ok\":true}"},{"type":"script","text":"noop"}]}', $triple
        )) { Assert-Throws { Invoke-TranscriptFixture (& $mkDual $bi) } }
    }

    Test-Case 'fake Codex 端到端（argv/环境隔离/版本契约/companion 篡改/泛洪硬顶/timeout-in-flight）' {
        $gwCfg = Join-Path $RepoRoot 'configs\gateway-mcp.json'; Copy-Item -LiteralPath $validGatewayConfig -Destination $gwCfg -Force
        $saved = Save-TestEnv @('DISPATCH_TEST_CODEX_SCENARIO','OPENAI_API_KEY','CODEX_ACCESS_TOKEN','ARBITRARY_PARENT_SECRET','AGENT_MOBILE_DEVICE_LOCK_LEASE')
        $parentLease = Open-DispatchLock -Path $LockPath -Owner 'offline-parent' -LeaseToken ''
        $dispBak = [IO.File]::ReadAllText($DispatchPath)
        $fakeComp = Join-Path $TestRoot 'fake-codex-code-mode-host.exe'; Copy-Item -LiteralPath $fakeCodexExe -Destination $fakeComp -Force
        try {
            $env:OPENAI_API_KEY = 'must-not-reach-fake-codex'; $env:CODEX_ACCESS_TOKEN = 'must-not-reach-fake-codex'; $env:ARBITRARY_PARENT_SECRET = 'must-not-reach-fake-codex'
            $env:AGENT_MOBILE_DEVICE_LOCK_LEASE = $parentLease.LeaseToken
            foreach ($c in @(
                @{ S='success'; E=0; P='派单结果：success' }, @{ S='exit-partial'; E=1; P='brain-process-exit-23.*partial-trace' },
                @{ S='malformed'; E=1; P='trace-invalid-or-incomplete' }, @{ S='wrong-server'; E=1; P='unauthorized-mcp-server' },
                @{ S='gateway-ok-false'; E=1; P='(?m)^note: gateway-tool-failure\r?$' }, @{ S='transport-failure'; E=1; P='(?m)^note: mcp-transport-failure\r?$' },
                @{ S='missing-usage'; E=1; P='trace-invalid-or-incomplete' }
            )) {
                $env:DISPATCH_TEST_CODEX_SCENARIO = $c.S; $slug = "offline-codex-$($c.S)"
                $r = Invoke-Dispatch @('-Task','offline fake codex contract','-Slug',$slug,'-Brain','codex','-Executor','gateway')
                Assert-ExitCode $r $c.E; Assert-Matches $r.Text $c.P; Assert-NotMatches $r.Text 'fixture-bearer-value-must-never-leak|must-not-reach-fake-codex'
                $snaps = @(Get-ChildItem -LiteralPath $TracesDir -Filter "*-$slug-gateway-codex-leg1.transport-health.json" -ErrorAction SilentlyContinue)
                if ($c.S -in @('transport-failure','exit-partial')) {
                    Assert-True ($snaps.Count -eq 1 -and $r.Text.Contains('health_snapshot:')) "$($c.S) 缺快照"
                    $sr = Get-Content -LiteralPath $snaps[0].FullName -Raw; Assert-NotMatches $sr 'fixture-bearer-value-must-never-leak|Bearer\s|Authorization'
                    $sj = $sr | ConvertFrom-Json
                    Assert-True ($sj.schema -ceq 'dispatch-transport-health-snapshot/v1' -and $sj.adb_forward.probe_ok -and $sj.health.body_ok -and $sj.gateway_service.state -ceq 'foreground' -and -not $sj.accessibility.enabled_query_ok) '快照字段异常'
                    $row = @(Import-Csv -LiteralPath $LedgerPath | Where-Object slug -ceq $slug | Select-Object -Last 1)[0]
                    Assert-True ($row.fail_reason -ceq 'mcp-transport-failure' -and $row.trace_file -match '^\d{8}-\d{6}-offline-codex-.*-gateway-codex-leg1\.jsonl$') '台账异常'
                } else { Assert-True ($snaps.Count -eq 0) "$($c.S) 不应生成快照" }
            }
            $argv0 = Get-Content -LiteralPath (Join-Path $SentinelDir 'codex-argv.txt') -Raw
            Assert-NotMatches $argv0 '(?m)^(sleep_tool|daemon_auto_start)\r?$'
            $oldKey = [regex]::Match($argv0, 'AGENT_MOBILE_MCP_[A-F0-9]{32}').Value
            foreach ($vc in @(
                @{ V='codex-cli 0.167.0-alpha.4.1'; Sl='offline-codex-0167'; Req=@('sleep_tool'); Forb=@('daemon_auto_start'); Comp='' },
                @{ V='codex-cli 0.171.0'; Sl='offline-codex-0171'; Req=@('sleep_tool','daemon_auto_start'); Forb=@(); Comp=$fakeComp }
            )) {
                $rep = "-CodexVersionOverride '$($vc.V)'" + $(if ($vc.Comp) { " -CompanionExecutableOverride '$($vc.Comp)'" } else { '' })
                [IO.File]::WriteAllText($DispatchPath, $dispBak.Replace("-CodexVersionOverride 'codex-cli 0.149.0'", $rep))
                $env:DISPATCH_TEST_CODEX_SCENARIO = 'success'
                $rv = Invoke-Dispatch @('-Task','v','-Slug',$vc.Sl,'-Executor','gateway','-Brain','codex')
                Assert-ExitCode $rv 0; $av = Get-Content -LiteralPath (Join-Path $SentinelDir 'codex-argv.txt') -Raw
                foreach ($f in $vc.Req) { Assert-Matches $av "(?m)^--disable\r?\n$([regex]::Escape($f))\r?$" }
                foreach ($f in $vc.Forb) { Assert-NotMatches $av "(?m)^$([regex]::Escape($f))\r?$" }
                $nk = [regex]::Match($av, 'AGENT_MOBILE_MCP_[A-F0-9]{32}').Value; Assert-True ($nk.Length -gt 0 -and $nk -cne $oldKey) 'bearer 键未轮换'; $oldKey = $nk
                foreach ($sf in @('codex-secret-ok.txt','codex-environment-ok.txt','codex-cwd-empty.txt')) { Assert-True ((Get-Content -LiteralPath (Join-Path $SentinelDir $sf) -Raw).Trim() -ceq 'true') "隔离失败：$sf" }
            }
            # companion SHA-256 启动前篡改拦截
            $argvPath = Join-Path $SentinelDir 'codex-argv.txt'; Remove-Item -LiteralPath $argvPath -Force -ErrorAction SilentlyContinue
            $tNeedle = '-ExpectedCompanionSha256 ([string]$launchSpec.ExpectedCompanionSha256)'
            Assert-True ($dispBak.Contains($tNeedle)) '缺少 companion SHA seam'
            [IO.File]::WriteAllText($DispatchPath, $dispBak.Replace("-CodexVersionOverride 'codex-cli 0.149.0'", "-CodexVersionOverride 'codex-cli 0.171.0' -CompanionExecutableOverride '$fakeComp'").Replace($tNeedle, "-ExpectedCompanionSha256 '$('0'*64)'"))
            $rt = Invoke-Dispatch @('-Task','tamper','-Slug','offline-codex-tamper','-Executor','gateway','-Brain','codex')
            Assert-True ($rt.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $argvPath)) 'companion 篡改未被拦截'
            [IO.File]::WriteAllText($DispatchPath, $dispBak)

            # stdout/stderr 泛洪硬顶 + 后代清空
            foreach ($fl in @(@{ S='stdout-flood'; Sl='offline-codex-stdout-flood'; Cap=16L*1024L*1024L; Ext='.jsonl' }, @{ S='stderr-flood'; Sl='offline-codex-stderr-flood'; Cap=4L*1024L*1024L; Ext='.err.txt' })) {
                $env:DISPATCH_TEST_CODEX_SCENARIO = $fl.S
                $rf = Invoke-Dispatch @('-Task','flood','-Slug',$fl.Sl,'-Brain','codex','-Executor','gateway')
                Assert-ExitCode $rf 1; Assert-Contains $rf.Text 'brain-output-limit'
                $trF = Get-ChildItem -LiteralPath $TracesDir -Filter "*-$($fl.Sl)-gateway-codex-leg1.jsonl" | Select-Object -Last 1
                $erF = Get-ChildItem -LiteralPath $TracesDir -Filter "*-$($fl.Sl)-gateway-codex-leg1.err.txt" | Select-Object -Last 1
                $cf = if ($fl.Ext -ceq '.jsonl') { $trF } else { $erF }
                Assert-True ($cf.Length -eq [long]$fl.Cap -and $trF.Length -le 16L*1024L*1024L -and $erF.Length -le 4L*1024L*1024L) "$($fl.S) 未在精确 cap 触发"
                $dpid = [int](Get-Content -LiteralPath (Join-Path $SentinelDir "$($fl.S)-descendant-started.txt") -Raw)
                Assert-True ($null -eq (Get-Process -Id $dpid -ErrorAction SilentlyContinue) -and -not (Test-Path -LiteralPath (Join-Path $SentinelDir "$($fl.S)-descendant-survived.txt"))) '泛洪后代存活'
            }
            $rows = @(Import-Csv -LiteralPath $LedgerPath)
            $okRow = @($rows | Where-Object slug -ceq 'offline-codex-success' | Select-Object -Last 1)[0]
            Assert-True ($okRow.brain -ceq 'codex' -and $okRow.turns -ceq '1' -and $okRow.in_tok -ceq '11' -and $okRow.cache_read -ceq '2' -and $okRow.out_tok -ceq '7' -and $okRow.cache_write -ceq '3' -and $okRow.cost_usd -ceq '') '台账 usage 异常'
            $ptRow = @($rows | Where-Object slug -ceq 'offline-codex-exit-partial' | Select-Object -Last 1)[0]
            Assert-True ($ptRow.result -ceq 'fail' -and $ptRow.in_tok -ceq '' -and $ptRow.out_tok -ceq '') 'partial 伪造了 usage'

            # timeout-in-flight
            $toNeedle = '-TimeoutMilliseconds ([int]([long]$TimeoutMin * 60000L))'
            Assert-True ($dispBak.Contains($toNeedle)) '缺少 timeout seam'
            [IO.File]::WriteAllText($DispatchPath, $dispBak.Replace($toNeedle, '-TimeoutMilliseconds 2000'))
            $env:DISPATCH_TEST_CODEX_SCENARIO = 'timeout-in-flight'
            $rto = Invoke-Dispatch @('-Task','to','-Slug','offline-codex-timeout-in-flight','-Brain','codex','-Executor','gateway')
            Assert-ExitCode $rto 1; Assert-Contains $rto.Text '派单结果：timeout'; Assert-Matches $rto.Text '(?m)^note: .*partial-trace.*in-flight-tool-interrupted'; Assert-NotMatches $rto.Text 'mcp-transport-failure|health_snapshot:'
            Assert-True (@(Get-ChildItem -LiteralPath $TracesDir -Filter '*-offline-codex-timeout-in-flight-*.transport-health.json' -ErrorAction SilentlyContinue).Count -eq 0) 'timeout 不应生成快照'
        } finally {
            [IO.File]::WriteAllText($DispatchPath, $dispBak)
            Restore-TestEnv $saved; [void](Close-DispatchLockLease -Lease $parentLease)
            Remove-Item -LiteralPath $gwCfg, $fakeComp, $LedgerPath -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $TracesDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            if ((Test-Path -LiteralPath $TracesDir) -and @(Get-ChildItem -LiteralPath $TracesDir -Force).Count -eq 0) { Remove-Item -LiteralPath $TracesDir -Force }
        }
    }

    Test-Case '终态判据、台账归因 Get-FailReason 与 gateway 配置纯校验' {
        $f = Get-P0FinalVerdictPattern '失败'; $ok = Get-P0FinalVerdictPattern '成功'
        foreach ($t in @('结果：失败','**结果：失败**','  **结果：失败**','结果: 失败','__结果：失败__',"正文…`n**结果：失败**")) { Assert-True ($t -match $f -and $t -notmatch $ok) "失败判据误判：$t" }
        foreach ($t in @('结果：成功','**结果：成功**','  *结果：成功*')) { Assert-True ($t -match $ok -and $t -notmatch $f) "成功判据误判：$t" }
        Assert-True (('前面有字 结果：成功') -notmatch $ok) '非行首不应匹配'

        Assert-True ((Get-FailReason -Verdict 'success') -ceq '' -and (Get-FailReason -Verdict 'paused') -ceq '' -and (Get-FailReason -Verdict 'preflight-fail') -ceq 'preflight' -and (Get-FailReason -Verdict 'timeout') -ceq 'dispatch-timeout' -and (Get-FailReason -Verdict 'step-cap') -ceq 'step-cap' -and (Get-FailReason -Verdict 'fail' -Subtype 'error_during_execution') -ceq 'executor-error_during_execution' -and (Get-FailReason -Verdict 'fail' -Subtype 'success' -TraceFile 'Z:\missing.jsonl') -ceq 'reported-fail') '基础归因不符'
        $trF = Join-Path $SentinelDir 'fr.jsonl'
        foreach ($c in @(
            @{ L=@('{"text":"{\"ok\":false,\"error\":{\"code\":\"E_NOT_FOUND\"}}"}','{"text":"{\"ok\":false,\"error\":{\"code\":\"E_BLOCKED\"}}"}'); E='safety-denied' },
            @{ L=@('{"text":"{\"ok\":false,\"error\":{\"code\":\"E_BLOCKED\",\"channel\":\"overlay\"}}"}'); E='safety-denied' },
            @{ L=@('{"text":"{\"ok\":false,\"error\":{\"code\":\"E_BLOCKED\",\"channel\":\"test-control\"}}"}'); E='test-control-blocked' },
            @{ L=@('{"text":"{\"ok\":false,\"error\":{\"code\":\"E_STALE_REF\"}}"}'); E='stale-context' },
            @{ L=@('{"error":{"code":"E_CHANNEL_DOWN"}}'); E='channel-down' },
            @{ L=@('{"text":"{\"ok\":false,\"error\":{\"code\":\"E_RATE_LIMITED\"}}"}'); E='e-rate-limited' }
        )) {
            $c.L | Set-Content -LiteralPath $trF -Encoding utf8
            Assert-True ((Get-FailReason -Verdict 'fail' -Subtype 'success' -TraceFile $trF) -ceq $c.E) "trace 归因不符：期望 $($c.E)"
        }

        Assert-True ($null -eq (Get-GatewayConfigProblem -ConfigPath $validGatewayConfig)) '有效配置被误拒'
        foreach ($cfg in @($placeholderGatewayConfig,$wrongUrlGatewayConfig,$malformedGatewayConfig)) {
            $prob = Get-GatewayConfigProblem -ConfigPath $cfg
            Assert-True (-not [string]::IsNullOrWhiteSpace($prob) -and -not $prob.Contains($testBearer)) "配置校验异常或泄露 Bearer：$cfg"
        }
    }

    Test-Case '暂停件解析/作废、安全终态拒恢复、mobile 阻断与程序化 RESUME 重放保护' {
        $raw = "slug: s1`nleg: 1`nexecutor: gateway`nbrain: codex`nfuture_field: retained:value`n---`n[AWAIT_CONFIRM]`n屏幕现状：x`n"
        $doc = Read-DispatchPauseDocument -Text $raw
        Assert-True ($doc.Meta['slug'] -ceq 's1' -and $doc.Meta['future_field'] -ceq 'retained:value' -and $doc.Consumed -ceq '') '暂停件解析异常'
        $mk = Set-DispatchPauseConsumed -Text $raw -At '2026-08-01T12:00:00Z'
        $aft = Read-DispatchPauseDocument -Text $mk
        Assert-True ($aft.Consumed -ceq '2026-08-01T12:00:00Z' -and $aft.Body -ceq $doc.Body -and $aft.Meta['future_field'] -ceq 'retained:value') '作废破坏正文/meta'
        Assert-Throws { Set-DispatchPauseConsumed -Text $mk -At '2026-08-01T13:00:00Z' }
        foreach ($bad in @('无分隔符','')) { Assert-Throws { Read-DispatchPauseDocument -Text $bad } }
        foreach ($ih in @("consumed: 2026-08-01T12:00:00Z`nconsumed: ","consumed: 2026-08-01T12:00:00Z`nCONSUMED: ",'EXECUTOR: mobile','consumed: ','not a metadata line')) {
            $iraw = "slug: bad`nleg: 1`nexecutor: gateway`n$ih`n---`n[AWAIT_CONFIRM]`nsecret-header-body"
            Assert-Throws { Read-DispatchPauseDocument -Text $iraw }; Assert-Throws { Set-DispatchPauseConsumed -Text $iraw -At '2026-08-01T13:00:00Z' }
            $ip = Write-PauseFile 'bad-hdr.pause.md' $iraw
            $ri = Invoke-Dispatch @('-Confirm',$ip,'-DryRun')
            Assert-True ($ri.ExitCode -ne 0); Assert-NotMatches $ri.Text 'secret-header-body'; Assert-NoRepoEffects $before
        }

        $gwP = Write-PauseFile 'gw.pause.md' "slug: offline-gw`nleg: 1`nexecutor: gateway`nbrain: codex`nsession_id: offline`n---`n[AWAIT_CONFIRM]`n待执行动作：离线验证。"
        $rg = Invoke-Dispatch @('-Confirm',$gwP,'-DryRun')
        Assert-ExitCode $rg 0; Assert-Contains $rg.Text 'leg=2'; Assert-Contains $rg.Text 'RESUME 可能来自程序输入'; Assert-Contains $rg.Text '不是危险动作批准'; Assert-Contains $rg.Text '冻结参数及当前目标/焦点生成手机可见 ConfirmOverlay'; Assert-NotMatches $rg.Text '键入\s*CONFIRM|Read-Host'

        $litP = Write-PauseFile 'literal[1].pause.md' "slug: lit`nleg: 1`nexecutor: gateway`nbrain: codex`n---`n[AWAIT_CONFIRM]`nliteral-path-selected"
        $null = Write-PauseFile 'literal1.pause.md' "slug: dec`nleg: 1`nexecutor: gateway`nbrain: codex`n---`n[AWAIT_CONFIRM]`nwildcard-decoy"
        $rl = Invoke-Dispatch @('-Confirm',$litP,'-DryRun')
        Assert-ExitCode $rl 0; Assert-Contains $rl.Text 'literal-path-selected'; Assert-NotMatches $rl.Text 'wildcard-decoy'

        $safeP = Write-PauseFile 'safe.pause.md' "slug: sf`nleg: 1`nexecutor: gateway`nbrain: codex`n---`n[AWAIT_CONFIRM]`nsecret-body`nE_CONFIRM_TIMEOUT"
        $mobP = Write-PauseFile 'mob.pause.md' "slug: mb`nleg: 1`nexecutor: mobile`n---`n[AWAIT_CONFIRM]`n向甲发送消息"
        $legP = Write-PauseFile 'legacy.pause.md' "slug: lg`nleg: 1`n---`n[AWAIT_CONFIRM]`n旧暂停件"
        $consP = Write-PauseFile 'cons.pause.md' "slug: cs`nleg: 1`nexecutor: gateway`nbrain: codex`nconsumed: 2026-08-01T00:00:00Z`n---`n[AWAIT_CONFIRM]`nsecret-cons"
        $chP = Write-PauseFile 'chain.pause.md' "slug: ch`nleg: 2`nexecutor: gateway`nbrain: codex`n---`n[AWAIT_CONFIRM]`nx"
        $retP = Write-PauseFile 'ret.pause.md' "slug: rt`nleg: 1`nexecutor: gateway`nbrain: claude`n---`n[AWAIT_CONFIRM]`nretired-body"
        foreach ($c in @(
            @{ A=@('-Confirm',$safeP,'-DryRun'); P='E_CONFIRM_TIMEOUT.*拒绝恢复'; F='secret-body' },
            @{ A=@('-Confirm',$gwP,'-Executor','mobile','-DryRun'); P='Executor.*gateway'; F='' },
            @{ A=@('-Confirm',$mobP); In='RESUME'; P='mobile -Confirm 已阻断'; F='向甲发送消息' },
            @{ A=@('-Confirm',$mobP,'-Executor','gateway','-DryRun'); P='executor 冲突'; F='向甲发送消息' },
            @{ A=@('-Confirm',$legP,'-DryRun'); P='mobile -Confirm 已阻断'; F='旧暂停件' },
            @{ A=@('-Confirm',$consP,'-DryRun'); P='已.*消费|重放'; F='secret-cons' },
            @{ A=@('-Confirm',$chP,'-DryRun'); P='两段式只有第二腿|接龙'; F='' },
            @{ A=@('-Confirm',$retP,'-Brain','codex'); In='RESUME'; P='只接受 codex'; F='retired-body' }
        )) {
            $rc = Invoke-Dispatch $c.A -InputText $(if ($c.ContainsKey('In')) { $c.In } else { '' })
            Assert-True ($rc.ExitCode -ne 0) "应拒绝：$($c.A -join ' ')"; Assert-Matches $rc.Text $c.P
            if ($c.F) { Assert-NotMatches $rc.Text $c.F }
            Assert-NoExternalTools $rc; Assert-NoRepoEffects $before
        }
        foreach ($bl in @('0','00','01','+1','-1','1.0','2147483648','一')) {
            $bp = Write-PauseFile 'bad-leg.pause.md' "slug: bl`nleg: $bl`nexecutor: gateway`nbrain: codex`n---`n[AWAIT_CONFIRM]`nsecret-leg"
            $rbl = Invoke-Dispatch @('-Confirm',$bp,'-DryRun')
            Assert-True ($rbl.ExitCode -ne 0 -and $rbl.Text -match 'leg' -and $rbl.Text -notmatch 'secret-leg') "非法 leg=$bl 未拒"
        }

        # 程序化 RESUME 只进入 gateway 恢复预检、消费一次并阻止重放
        $rr1 = Invoke-Dispatch @('-Confirm',$gwP) -InputText 'RESUME'
        Assert-ExitCode $rr1 4; Assert-Contains $rr1.Text '预检失败'
        Assert-True (@($rr1.ToolCalls | Where-Object { $_ -match '^adb:' }).Count -eq 1 -and @($rr1.ToolCalls | Where-Object { $_ -match '^(codex|npx):' }).Count -eq 0) 'RESUME 工具调用异常'
        Assert-True (-not [string]::IsNullOrWhiteSpace((Read-DispatchPauseDocument -Text ([IO.File]::ReadAllText($gwP))).Consumed)) 'RESUME 未标消费'
        $aft1 = Get-RepoEffectState
        $rr2 = Invoke-Dispatch @('-Confirm',$gwP) -InputText 'RESUME'
        Assert-True ($rr2.ExitCode -ne 0 -and $rr2.Text.Contains('拒绝重放')); Assert-NoExternalTools $rr2; Assert-NoRepoEffects $aft1
        Remove-Item -LiteralPath $LedgerPath -Force -ErrorAction SilentlyContinue
    }

    Test-Case '单机单派锁（取锁/残锁自清/hardlink/KnownFolder/junction/目录 guard/活锁必拒）' {
        $ld = Join-Path $TestRoot 'lock-probe'; New-Item -ItemType Directory -Path $ld -Force | Out-Null
        $p1 = Join-Path $ld 'fresh.lock'; $l1 = Open-DispatchLock -Path $p1 -Owner 'offline/leg1/gateway'
        try { Assert-True ((Test-Path -LiteralPath $p1 -PathType Leaf) -and (Get-DispatchLockHolder -Path $p1).Active) '取锁状态异常' } finally { [void](Close-DispatchLockLease -Lease $l1) }

        $p2 = Join-Path $ld 'stale.lock'; Set-Content -LiteralPath $p2 -Value 'pid=999999 owner=crashed' -Encoding utf8
        $l2 = Open-DispatchLock -Path $p2 -Owner 'offline/leg1/gateway'
        try { $md = Read-DispatchLockMetadata -Stream $l2.Stream } finally { [void](Close-DispatchLockLease -Lease $l2) }
        Assert-True ($md.schema_version -eq 1 -and -not ($md | ConvertTo-Json -Compress).Contains('crashed')) '残锁未替换'

        $vic = Join-Path $ld 'victim.txt'; $hl = Join-Path $ld 'hl.lock'
        [IO.File]::WriteAllText($vic, 'victim-bytes', [Text.UTF8Encoding]::new($false)); New-Item -ItemType HardLink -Path $hl -Target $vic | Out-Null
        $bv = [Convert]::ToHexString([IO.File]::ReadAllBytes($vic))
        Assert-Throws { Open-DispatchLock -Path $hl -Owner 'bad' -LeaseToken '' }
        Assert-True ([Convert]::ToHexString([IO.File]::ReadAllBytes($vic)) -ceq $bv) 'hardlink 覆写了目标'

        $p3 = Join-Path $ld 'active.lock'; $held = [IO.File]::Open($p3, 'CreateNew', 'Write', 'None')
        try { Assert-Throws { Open-DispatchLock -Path $p3 -Owner 'x' } '任务进行中'; Assert-True (Test-Path -LiteralPath $p3 -PathType Leaf) '活锁被误删' } finally { $held.Close(); Remove-Item -LiteralPath $p3 -Force }

        # 生产 KnownFolder 免疫 LOCALAPPDATA + junction + 目录 guard
        . $SourceLockLibraryPath
        try {
            $expProd = [IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'agent-for-mobile\locks\device-v1.lock'))
            $svL = Save-TestEnv @('LOCALAPPDATA')
            try { $env:LOCALAPPDATA = Join-Path $TestRoot 'atk-a'; $pa = Get-DispatchGlobalLockPath; $env:LOCALAPPDATA = Join-Path $TestRoot 'atk-b'; $pb = Get-DispatchGlobalLockPath } finally { Restore-TestEnv $svL }
            Assert-True ($pa -ceq $expProd -and $pb -ceq $expProd) '生产锁受 LOCALAPPDATA 影响'
            Assert-NotMatches (Get-Content -LiteralPath $SourceLockLibraryPath -Raw) '\$env:LOCALAPPDATA'
            foreach ($caller in @((Join-Path $SourceRepoRoot 'scripts\dispatch.ps1'), (Join-Path $SourceRepoRoot 'scripts\run-p0-safety-smoke.ps1'))) {
                Assert-NotMatches (Get-Content -LiteralPath $caller -Raw) 'Get-DispatchGlobalLockPath\s+-TestOnlyLocalAppDataPath'
            }
            $jb = Join-Path $TestRoot 'jbase'; $jt = Join-Path $TestRoot 'jtgt'; New-Item -ItemType Directory -Path $jb,$jt -Force | Out-Null
            New-Item -ItemType Junction -Path (Join-Path $jb 'agent-for-mobile') -Target $jt | Out-Null
            Assert-Throws { Get-DispatchGlobalLockPath -TestOnlyLocalAppDataPath $jb }
            $sb = Join-Path $TestRoot 'sbase'; New-Item -ItemType Directory -Path $sb -Force | Out-Null
            $sl = Open-DispatchLock -Path (Get-DispatchGlobalLockPath -TestOnlyLocalAppDataPath $sb) -Owner 'guard' -LeaseToken ''
            try { Assert-Throws { [IO.Directory]::Move((Join-Path $sb 'agent-for-mobile'), (Join-Path $sb 'moved')) } } finally { [void](Close-DispatchLockLease -Lease $sl) }
        } finally { . $fixtureLockHelper }
    }

    Test-Case '一站式预检、R3.1 无障碍 RMW 重绑/回滚/抗抖动还原与回归' {
        $pfDir = Join-Path $TestRoot 'pf'; New-Item -ItemType Directory -Path $pfDir -Force | Out-Null
        $pfLog = Join-Path $pfDir 'pf.log'; $pfStart = Join-Path $pfDir 'start.flag'; $pfReb = Join-Path $pfDir 'reb.flag'
        $pfSt = Join-Path $pfDir 'a11y.txt'; $pfEn = Join-Path $pfDir 'en.txt'; $pfFail = Join-Path $pfDir 'fail.flag'; $pfFlap = Join-Path $pfDir 'flap.flag'; $pfCfg = Join-Path $pfDir 'gw.json'
        $sv = Save-TestEnv @('PF_LOG','PF_SVC_RUNNING','PF_EXISTING_FORWARD','PF_SVC_STARTED_FLAG','PF_SYNC_TOKEN','PF_FG_SETTINGS','PF_REBOUND_FLAG','PF_A11Y_STATE_FILE','PF_A11Y_ENABLED_FILE','PF_A11Y_CONCURRENT_INJECT','PF_A11Y_FAIL_PUT_FLAG','PF_A11Y_FLAP_FLAG')
        $sTok = $gatewayStub.ExpectedToken; $sCaps = $gatewayStub.DefaultCapsJson; $sReb = $gatewayStub.ReboundCapsFile
        try {
            $env:PF_LOG = $pfLog; $env:PF_SVC_STARTED_FLAG = $pfStart; $env:PF_SVC_RUNNING = '1'; $env:PF_FG_SETTINGS = '0'; $env:PF_SYNC_TOKEN = ''; $env:PF_EXISTING_FORWARD = ''; $env:PF_REBOUND_FLAG = ''
            Copy-Item -LiteralPath $validGatewayConfig -Destination $pfCfg -Force
            $s1 = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port
            Assert-True ($null -eq $s1.Problem -and -not $s1.StartedService -and $s1.PortForwarded) '已运行预检失败'
            Stop-GatewayPreflightOwnedResources -State $s1 -AdbCommand $fakeAdbCmd
            $l1 = Get-Content -LiteralPath $pfLog -Raw; Assert-NotMatches $l1 'start-foreground-service|stopservice'; Assert-Contains $l1 'forward --remove'

            $ep = "tcp:$($gatewayStub.Port)"
            foreach ($mp in @("FAKE-DISPATCH-DEVICE $ep $ep", "OTHER $ep $ep", "FAKE-DISPATCH-DEVICE $ep tcp:1")) {
                $env:PF_EXISTING_FORWARD = $mp; Clear-Content -LiteralPath $pfLog
                $sb = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port
                Assert-True (($null -eq $sb.Problem) -eq ($mp -ceq "FAKE-DISPATCH-DEVICE $ep $ep") -and -not $sb.PortForwarded) '映射借用异常'
                Stop-GatewayPreflightOwnedResources -State $sb -AdbCommand $fakeAdbCmd
                Assert-NotMatches (Get-Content -LiteralPath $pfLog -Raw) 'forward (?:tcp:|--remove)'
            }
            $env:PF_EXISTING_FORWARD = ''
            foreach ($ps in @('error','partial','background')) {
                $env:PF_SVC_RUNNING = $ps; Clear-Content -LiteralPath $pfLog
                Assert-True (-not [string]::IsNullOrEmpty((Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port).Problem)) "未知状态未中止：$ps"
            }

            # 冷启 + run-as token 同步 + Android 16 stopservice exit 255 零告警
            Remove-Item -LiteralPath $pfCfg,$pfLog,$pfStart -Force -ErrorAction SilentlyContinue
            $env:PF_SVC_RUNNING = '0'; $env:PF_SYNC_TOKEN = 'fixture-sync-token-safe'; $gatewayStub.ExpectedToken = 'fixture-sync-token-safe'
            $s2 = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port
            Assert-True ($null -eq $s2.Problem -and $s2.StartedService -and $s2.PortForwarded -and $null -eq (Get-GatewayConfigProblem -ConfigPath $pfCfg)) '冷启/同步失败'
            $w2 = $null; Stop-GatewayPreflightOwnedResources -State $s2 -AdbCommand $fakeAdbCmd -WarningVariable w2
            Assert-True (@($w2).Count -eq 0 -and (Get-Content -LiteralPath $pfLog -Raw) -notmatch 'fixture-sync-token-safe') 'stopservice 255 告警或 token 泄露'

            # R3.1 RMW 合并 + 前导冒号保形 + 抗抖动还原 + 写失败回滚 + Settings 禁 toggle
            $origC = ':com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
            Assert-True ((Merge-AccessibilityServiceList -BaselineRaw $origC -ObservedNonGateway @('com.baidu.input_vivo/.AutoSendImageService') -IncludeGateway) -ceq $origC) '保形失败'
            Assert-True ((Merge-AccessibilityServiceList -BaselineRaw $null) -ceq '' -and (Merge-AccessibilityServiceList -BaselineRaw $null -IncludeGateway) -ceq 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService') 'null 归一化失败'
            Copy-Item -LiteralPath $validGatewayConfig -Destination $pfCfg -Force
            $gatewayStub.ExpectedToken = $testBearer; $gatewayStub.DefaultCapsJson = '["ime","ocr"]'; $gatewayStub.ReboundCapsFile = $pfReb
            $env:PF_SVC_RUNNING = '1'; $env:PF_SYNC_TOKEN = ''; $env:PF_REBOUND_FLAG = $pfReb; $env:PF_A11Y_STATE_FILE = $pfSt; $env:PF_A11Y_ENABLED_FILE = $pfEn; $env:PF_A11Y_FAIL_PUT_FLAG = $pfFail; $env:PF_A11Y_FLAP_FLAG = $pfFlap; $env:PF_A11Y_CONCURRENT_INJECT = '1'
            [IO.File]::WriteAllText($pfSt, "$origC`n"); [IO.File]::WriteAllText($pfEn, "1`n")
            Remove-Item -LiteralPath $pfReb,$pfFail,$pfFlap,$pfLog -Force -ErrorAction SilentlyContinue
            $sR = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port -A11yRebindTimeoutSec 2 -A11yRestoreSettleMs 0 -A11yRestoreMaxAttempts 3
            Assert-True ($null -eq $sR.Problem -and $sR.OriginalAccessibilityServices -ceq $origC -and (Get-Content -LiteralPath $pfSt -Raw).Trim() -ceq ':com.baidu.input_vivo/.AutoSendImageService:com.extra/.Svc:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService') 'RMW 重绑异常'
            $env:PF_A11Y_CONCURRENT_INJECT = ''; [IO.File]::WriteAllText($pfSt, "dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService`n"); [IO.File]::WriteAllText($pfFlap, '1')
            $wR = $null; Stop-GatewayPreflightOwnedResources -State $sR -AdbCommand $fakeAdbCmd -WarningVariable wR
            Assert-True (@($wR).Count -eq 0 -and (Get-Content -LiteralPath $pfSt -Raw).Trim() -ceq $origC) '抗抖动还原失败'
            [IO.File]::WriteAllText($pfSt, "$origC`n"); [IO.File]::WriteAllText($pfFail, '1')
            Assert-Matches ([string](Invoke-GatewayBoundedAccessibilityRebind -AdbCommand $fakeAdbCmd -RebindPauseMs 0)) 'gateway_a11y_not_ready'
            Assert-True ((Get-Content -LiteralPath $pfSt -Raw).Trim() -ceq $origC) '写失败未回滚'

            $gatewayStub.ReboundCapsFile = $null; $env:PF_REBOUND_FLAG = ''
            foreach ($fg in @('1','error','unknown')) {
                $env:PF_FG_SETTINGS = $fg; Clear-Content -LiteralPath $pfLog
                $sf = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port -A11yRebindTimeoutSec 1
                Assert-Matches ([string]$sf.Problem) 'gateway_a11y_not_ready'; Assert-True (-not $sf.PortForwarded -and (Get-Content -LiteralPath $pfLog -Raw) -notmatch 'settings\s+(?:put|delete)') "前台=$fg 误 toggle"
            }
            $env:PF_FG_SETTINGS = '0'
            $sTo = Ensure-GatewayPreflightReady -ConfigPath $pfCfg -AdbCommand $fakeAdbCmd -Port $gatewayStub.Port -A11yRebindTimeoutSec 1
            Assert-True ($sTo.Problem -match 'gateway_a11y_not_ready' -and -not $sTo.PortForwarded) '重绑超时未回收'

            # 进程内 mock 回归：null 基线不误删、非 0/1 开关恢复、0ms 重试、enable 回滚与纯函数 LASTEXITCODE 隔离
            $rs = [ordered]@{ Svc='com.other/.Svc'; En='1'; Sticky=$false; FailPut=$false; FailEn=$false; Log=[Collections.Generic.List[string]]::new() }
            function Invoke-RegMockAdb {
                $cmd = ($args -join ' '); [void]$rs.Log.Add($cmd); $cl = $cmd -replace '^-s\s+\S+\s+',''
                switch -Regex ($cl) {
                    '^shell dumpsys activity activities$' { Write-Output 'topResumedActivity=ActivityRecord{abc u0 com.xingin.xhs/.MainActivity t9}'; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?get secure enabled_accessibility_services$' { Write-Output $rs.Svc; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?get secure accessibility_enabled$' { Write-Output $rs.En; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?get secure (?:default|enabled)_input_methods?$' { Write-Output 'com.ime/.Default'; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?delete secure enabled_accessibility_services$' { $rs.Svc='null'; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?put secure enabled_accessibility_services (.+)$' { if ($rs.FailPut) { $rs.FailPut=$false; $global:LASTEXITCODE=1; return }; $rs.Svc=$Matches[1]; $global:LASTEXITCODE=0; return }
                    '^shell settings (?:--user 0 )?put secure accessibility_enabled (.+)$' { if ($rs.FailEn) { $global:LASTEXITCODE=1; return }; if (-not $rs.Sticky) { $rs.En=$Matches[1] }; $global:LASTEXITCODE=0; return }
                    '^shell dumpsys activity services ' { Write-Output '  (nothing)'; $global:LASTEXITCODE=0; return }
                    default { $global:LASTEXITCODE=0; return }
                }
            }
            $nb = Restore-AccessibilityServicesBaseline -AdbCommand 'Invoke-RegMockAdb' -TargetServicesRaw $null
            Assert-True (-not $nb.Restored -and $nb.Verified -and $nb.Reason -ceq 'no-baseline' -and $rs.Log.Count -eq 0) 'null 基线误写'
            foreach ($be in @('null','2','garbage')) { foreach ($te in @('0','1')) {
                $rs.Svc='com.other/.Svc'; $rs.En=$be; $rs.Sticky=$false
                $re = Restore-AccessibilityServicesBaseline -AdbCommand 'Invoke-RegMockAdb' -TargetServicesRaw 'com.other/.Svc' -TargetEnabled $te -SettleDelayMs 0 -MaxAttempts 2
                Assert-True ($re.Restored -and $re.Verified -and $rs.En -ceq $te) "开关 $be->$te 未恢复"
            }}
            $rs.En='null'; $rs.Sticky=$true
            Assert-True ((Restore-AccessibilityServicesBaseline -AdbCommand 'Invoke-RegMockAdb' -TargetServicesRaw 'com.other/.Svc' -TargetEnabled '0' -SettleDelayMs 0 -MaxAttempts 2).Reason -ceq 'drift-persisted') '持久漂移假阳性'
            $rs.Sticky=$false; $rs.Svc='dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'; $rs.En='1'; $rs.FailPut=$true
            Assert-True ((Restore-AccessibilityServicesBaseline -AdbCommand 'Invoke-RegMockAdb' -TargetServicesRaw $origC -TargetEnabled '1' -SettleDelayMs 0 -MaxAttempts 3).Verified) '0ms 首次写失败未重试收敛'
            foreach ($pv in @(':com.a/s1:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService','null')) {
                $rs.Svc=$pv; $rs.En='0'; $rs.FailEn=$true
                Assert-Contains ([string](Invoke-GatewayBoundedAccessibilityRebind -AdbCommand 'Invoke-RegMockAdb' -RebindPauseMs 0)) 'accessibility_enabled 失败'
                Assert-True ($rs.Svc -ceq $pv) 'enable 失败未回滚'
            }
            $rs.FailEn=$false; $rs.Svc='com.other/.Svc'; $rs.En='null'
            $lp = Complete-LandscapePreparation -Device ([pscustomobject]@{ AdbPath='Invoke-RegMockAdb'; Serial='REG' }) -AdbCommand 'Invoke-RegMockAdb' -Baseline ([ordered]@{ default_input_method='com.ime/.Default'; enabled_input_methods='com.ime/.Default'; enabled_accessibility_services='com.other/.Svc'; accessibility_enabled='0'; Service='absent'; Forward='' }) -PreflightState $null -A11yRestoreSettleMs 0 -A11yRestoreMaxAttempts 2
            Assert-True ([string]::IsNullOrEmpty($lp) -and $rs.En -ceq '0') "Complete-LandscapePreparation 未恢复 bad en：$lp"
        } finally {
            $gatewayStub.ExpectedToken = $sTok; $gatewayStub.DefaultCapsJson = $sCaps; $gatewayStub.ReboundCapsFile = $sReb; Restore-TestEnv $sv
        }
    }

    Test-Case 'R3.2 dispatch-forensics StrictMode 隔离、全量快照时序与陈旧 LASTEXITCODE 隔离' {
        $fp = Join-Path $RepoRoot 'scripts\lib\dispatch-forensics.ps1'
        $iso = (& $PwshPath -NoProfile -Command ". '$fp'; try { `$x = `$uninit; 'NO_STRICT' } catch { 'LEAKED' }") -join ''
        Assert-Matches $iso 'NO_STRICT'
        $st = (& $PwshPath -NoProfile -Command "Set-StrictMode -Version 3.0; . '$fp'; `$c='dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'; `$s='dev.magina.gateway/.a11y.GatewayA11yService'; `"`$(Test-GatewayAccessibilityComponentBound -DumpsysText 'Bound services:{Service[label=执行网关]}' -Component `$c -Label '执行网关')|`$(Test-GatewayAccessibilityComponentBound -DumpsysText `"mBoundServices=[ComponentInfo{`$s}]`" -Component `$c)|`$(Test-GatewayAccessibilityComponentBound -DumpsysText 'Bound services:{}' -Component `$c -Label '执行网关')`"") -join ''
        Assert-True ($st.Trim() -ceq 'True|True|False') "StrictMode a11y 异常：$st"

        $gwCfg = Join-Path $RepoRoot 'configs\gateway-mcp.json'; Copy-Item -LiteralPath $validGatewayConfig -Destination $gwCfg -Force
        $dumpF = Join-Path $SentinelDir 'a11y-dump.txt'
        @('User State[0]:','  Bound services:{Service[label=执行网关, capabilities=161]}','  SECRET_WINDOW_TEXT_MUST_NOT_APPEAR') | Set-Content -LiteralPath $dumpF -Encoding utf8
        $sv = Save-TestEnv @('DISPATCH_TEST_CODEX_SCENARIO','DISPATCH_TEST_ADB_FORWARD_LINE','DISPATCH_TEST_ADB_A11Y_SERVICES','DISPATCH_TEST_ADB_DUMPSYS_A11Y_FILE','AGENT_MOBILE_DEVICE_LOCK_LEASE','DISPATCH_TEST_LANDSCAPE','DISPATCH_TEST_LANDSCAPE_FORENSICS')
        $pl = Open-DispatchLock -Path $LockPath -Owner 'r32' -LeaseToken ''
        try {
            $env:AGENT_MOBILE_DEVICE_LOCK_LEASE = $pl.LeaseToken; $env:DISPATCH_TEST_CODEX_SCENARIO = 'stale-error-then-transport-failure'
            $env:DISPATCH_TEST_ADB_FORWARD_LINE = "FAKE-DISPATCH-DEVICE tcp:$($gatewayStub.Port) tcp:$($gatewayStub.Port)"
            $env:DISPATCH_TEST_ADB_A11Y_SERVICES = ':com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
            $env:DISPATCH_TEST_ADB_DUMPSYS_A11Y_FILE = $dumpF
            $r = Invoke-Dispatch @('-Task','r32','-Slug','offline-r32-full','-Brain','codex','-Executor','gateway')
            Assert-ExitCode $r 1; Assert-Matches $r.Text '(?m)^fail_reason: mcp-transport-failure\r?$'
            $sf = Get-ChildItem -LiteralPath $TracesDir -Filter '*-offline-r32-full-*.transport-health.json' | Select-Object -Last 1
            $stxt = Get-Content -LiteralPath $sf.FullName -Raw
            Assert-NotMatches $stxt 'fixture-bearer-value-must-never-leak|Bearer\s|Authorization|SECRET_WINDOW_TEXT_MUST_NOT_APPEAR'
            $so = $stxt | ConvertFrom-Json
            Assert-True ($so.adb_forward.port_mapped -and $so.health.body_ok -and $so.gateway_service.state -ceq 'foreground' -and $so.accessibility.gateway_enabled -and $so.accessibility.gateway_bound) '全量快照异常'
            $ac = @(Get-Content -LiteralPath (Join-Path $SentinelDir 'adb-called.txt'))
            $iRm = [Array]::FindIndex($ac, [Predicate[string]]{ param($l) $l -match 'forward --remove' })
            $iDp = [Array]::FindLastIndex($ac, [Predicate[string]]{ param($l) $l -match 'dumpsys accessibility' })
            Assert-True ($iDp -ge 0 -and $iRm -gt $iDp) '快照未在 forward --remove 前采集'

            # /health 不可达 + 纯 PS 函数陈旧 LASTEXITCODE=97 隔离
            $dl = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $dl.Start(); $dp = ([Net.IPEndPoint]$dl.LocalEndpoint).Port; $dl.Stop()
            $ds = Get-GatewayTransportHealthSnapshot -AdbCommand $fakeAdbCmd -Port $dp -HealthTimeoutSec 1 -Slug 'down'
            Assert-True (-not $ds.health.reachable -and $ds.gateway_service.state -ceq 'foreground' -and $ds.accessibility.gateway_bound) '不可达降级异常'
            function Invoke-PurePsAdb { switch -Regex (($args -join ' ')) { '^forward --list$' { "D tcp:$($gatewayStub.Port) tcp:$($gatewayStub.Port)" } '^shell dumpsys activity services ' { "ServiceRecord{1 u0 dev.magina.gateway/.GatewayService}`nisForeground=true" } '^shell settings get ' { ':dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService' } '^shell dumpsys accessibility$' { 'Bound services:{Service[label=执行网关]}' } } }
            & $env:ComSpec /c 'exit 97'
            $ss = Get-GatewayTransportHealthSnapshot -AdbCommand 'Invoke-PurePsAdb' -Port $gatewayStub.Port -HealthTimeoutSec 2 -Slug 'stale'
            Assert-True ($ss.adb_forward.probe_ok -and $ss.gateway_service.state -ceq 'foreground' -and $ss.accessibility.dumpsys_ok) 'LASTEXITCODE=97 污染了纯函数 adb'

            # 横屏模式 transport-failure 时序（快照在 stopservice / forward --remove 之前）
            $env:DISPATCH_TEST_LANDSCAPE = 'owned-stop'; $env:DISPATCH_TEST_LANDSCAPE_FORENSICS = '1'
            Remove-Item -LiteralPath (Join-Path $SentinelDir 'landscape-started'), (Join-Path $SentinelDir 'landscape-owned-service') -Force -ErrorAction SilentlyContinue
            $lr = Invoke-Dispatch @('-Task',"<!-- dispatch: PA2553-landscape-prepare -->`n取证",'-Slug','offline-r32-land','-ExpectedDeviceSerial','TABLET-TEST','-ExpectedGatewaySha256',('a'*64)) -UseLandscapeAdb
            Assert-ExitCode $lr 1; Assert-Contains $lr.Text 'health_snapshot:'
            $lc = @(Get-Content -LiteralPath (Join-Path $SentinelDir 'adb-called.txt'))
            $ldp = [Array]::FindLastIndex($lc, [Predicate[string]]{ param($l) $l -match 'dumpsys accessibility' })
            $lst = [Array]::FindIndex($lc, [Predicate[string]]{ param($l) $l -match 'stopservice' })
            $lrm = [Array]::FindIndex($lc, [Predicate[string]]{ param($l) $l -match 'forward --remove' })
            Assert-True ($ldp -ge 0 -and $lst -gt $ldp -and $lrm -gt $ldp) '横屏快照晚于拆除'
        } finally {
            Restore-TestEnv $sv; [void](Close-DispatchLockLease -Lease $pl); Remove-Item -LiteralPath $gwCfg, $LedgerPath -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $TracesDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Case '横屏就位（原生编辑栏 17 负向变异、设备/APK 绑定、9 模式与 R3.1 a11y 漂移）' {
        $card = "<!-- dispatch: PA2553-landscape-prepare -->`n离线会话就位"
        $miss = Invoke-Dispatch @('-Task',$card,'-Slug','offline-land'); Assert-True ($miss.ExitCode -ne 0 -and $miss.Text.Contains('-ExpectedDeviceSerial')); Assert-NoExternalTools $miss

        function New-NativeEd([switch]$Kb, [switch]$Resized) {
            $eb = @(500,390,750,426); $sh = if ($Kb) { 620 } else { 440 }; $pb = if ($Resized) { 440 } else { $sh }; $ih = if ($Kb) { 180 } else { 0 }
            $ws = @(@{id=9;type='application';root_package='com.tencent.mm';active=$false;focused=$false;bounds=@(0,0,290,$pb)},@{id=7;type='application';root_package='com.tencent.mm';active=$true;focused=$true;bounds=@(300,0,800,$pb)})
            if ($Kb) { $ws += @{id=11;type='input_method';bounds=@(0,440,800,620)} }
            $o = @(
                @{ tool='foreground_app'; args=@{}; data=@{package='com.tencent.mm';foreground_known=$true;revision=42;window_topology='same_app_multi';selected_window_id=7;windows=$ws} },
                @{ tool='ui_find'; args=@{text='文件传输助手'}; data=@{screen_width=800;screen_height=$sh;matches=@(@{pane='left';window_id=9;text='文件传输助手';bounds=@(10,100,120,135)},@{pane='right';window_id=7;text='文件传输助手';bounds=@(510,20,610,55)})} },
                @{ tool='keyboard_state'; args=@{}; data=@{visible=[bool]$Kb;height=$ih} },
                @{ tool='ui_find'; args=@{role='input'}; data=@{screen_width=800;screen_height=$sh;focused_input_id='7||android.widget.EditText|com.tencent.mm|500,390,750,426';focused_input_bounds=$eb;matches=@(@{role='input';source='a11y';flags='EF';pane='right';window_id=7;bounds=$eb})} }
            )
            for ($n=0; $n -lt $o.Count; $n++) { $o[$n].ctx=@{revision=42;app='com.tencent.mm';foreground_known=$true;window_topology='same_app_multi';keyboard=@{visible=[bool]$Kb;height=$ih}}; $o[$n].audit_id="a-$n" }
            return $o
        }
        $obs = New-NativeEd
        Assert-True ((Test-ObservedLandscape $obs) -and (Test-ObservedLandscape (New-NativeEd -Kb)) -and (Test-ObservedLandscape (New-NativeEd -Kb -Resized))) '原生编辑栏正向未通过'
        foreach ($bad in @(
            { $b[0].data.windows[1].Remove('bounds') }, { $b[0].data.windows[0].bounds[2]=550 }, { $b[0].data.selected_window_id=9 },
            { $b[0].data.windows[0].root_package='other.app' }, { $b[1].data.matches[1].window_id=9 }, { $b[1].data.matches[1].bounds[0]=260 },
            { $b[1].data.matches[1].bounds=@(510,130,610,155) }, { $b[1].data.matches += $b[1].data.matches[1] }, { $b[3].data.matches += $b[3].data.matches[0] },
            { $b[3].data.matches[0].bounds=$b[3].data.focused_input_bounds=@(500,270,750,306); $b[3].data.focused_input_id='7||android.widget.EditText|com.tencent.mm|500,270,750,306' },
            { $b[3].data.matches[0].bounds=$b[3].data.focused_input_bounds=@(500,470,750,506); $b[3].data.focused_input_id='7||android.widget.EditText|com.tencent.mm|500,470,750,506' },
            { $b[3].data.focused_input_id='9||android.widget.EditText|com.tencent.mm|500,390,750,426' }, { $b[3].ctx.revision=41 },
            { $b[0].data.revision=41 }, { $b[1].ctx.Remove('revision') }, { $b[0].data.windows=$b[0].data.windows[0..1] }, { $b[2].data.height=179 }
        )) { $b = New-NativeEd -Kb; & $bad; Assert-True (-not (Test-ObservedLandscape $b)) '原生编辑栏负向变异误放行' }

        $gwCfg = Join-Path $RepoRoot 'configs\gateway-mcp.json'; Copy-Item -LiteralPath $validGatewayConfig -Destination $gwCfg -Force
        $rcptFile = Join-Path $SentinelDir 'landscape-receipts.jsonl'; $rcptLines = ConvertTo-ReceiptLines $obs
        $bound = @('-Task',$card,'-Slug','offline-land','-ExpectedDeviceSerial','TABLET-TEST','-ExpectedGatewaySha256',('a'*64))
        $sv = Save-TestEnv @('DISPATCH_TEST_LANDSCAPE'); $sCaps = $gatewayStub.DefaultCapsJson
        try {
            foreach ($c in @(
                @{ M='multiple'; E=4; T='恰好一台' }, @{ M='locked'; E=4; T='锁屏' }, @{ M='sha'; E=4; T='SHA-256' }, @{ M='no-a11y'; E=4; T='未获准修改无障碍设置' },
                @{ M='focus'; E=1; T='输入法目标未同时绑定' }, @{ M='drift'; E=1; T='基线变化 default_input_method' }, @{ M='no-receipt'; E=1; T='派单回执未证实' },
                @{ M='success'; E=0; T='宿主已核实同一微信会话窗口' }, @{ M='owned-stop'; E=0; T='宿主已核实同一微信会话窗口' },
                @{ M='a11y-drop-recoverable'; E=0; T='宿主已核实同一微信会话窗口' }, @{ M='a11y-drop-sticky'; E=1; T='基线变化 enabled_accessibility_services' }
            )) {
                $env:DISPATCH_TEST_LANDSCAPE = $c.M
                if ($c.M -in @('success','owned-stop','a11y-drop-recoverable','a11y-drop-sticky')) { Set-Content -LiteralPath $rcptFile -Value $rcptLines -Encoding utf8 }
                else { Remove-Item -LiteralPath $rcptFile -Force -ErrorAction SilentlyContinue }
                $gatewayStub.DefaultCapsJson = if ($c.M -eq 'no-a11y') { '[]' } else { $sCaps }
                Remove-Item -LiteralPath (Join-Path $SentinelDir 'landscape-started'), (Join-Path $SentinelDir 'landscape-a11y.txt'), (Join-Path $SentinelDir 'landscape-owned-service') -Force -ErrorAction SilentlyContinue
                $r = Invoke-Dispatch $bound -UseLandscapeAdb
                Assert-ExitCode $r $c.E; Assert-Contains $r.Text $c.T
                $cl = $r.ToolCalls -join "`n"
                if ($c.M -notlike 'a11y-drop-*') { Assert-NotMatches $cl 'settings\s+(?:put|delete)|\sinstall\s|\sime\s+set' }
                else { Assert-Contains $cl 'settings --user 0 put secure enabled_accessibility_services :com.baidu.input_vivo/.AutoSendImageService:dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService' }
                if ($c.M -eq 'owned-stop') { Assert-True ([regex]::Matches($cl, 'run-as dev\.magina\.gateway am stopservice').Count -eq 1) '应停服一次' }
            }
        } finally {
            Restore-TestEnv $sv; $gatewayStub.DefaultCapsJson = $sCaps; Remove-Item -LiteralPath $rcptFile, $gwCfg, $LedgerPath -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $TracesDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Case '横屏就位 IME_CURSOR_ANCHOR（全变异矩阵）与冷启「可按住转文字」白名单点击重读' {
        function New-CA([switch]$Kb,[switch]$Res,[switch]$NotFound,[switch]$EmptyEd,[switch]$NoMarker) {
            $ih = if ($Kb) { 600 } else { 0 }; $pb = if ($Kb -and $Res) { 1368 } else { 1968 }
            $bt = if ($Kb) { 1234 } else { 1834 }; $bb = if ($Kb) { 1346 } else { 1946 }; $eb = @(1048,$bt,2578,$bb)
            $ws = @(@{id=363;type='application';root_package='com.tencent.mm';active=$false;focused=$false;bounds=@(0,0,927,$pb)},@{id=364;type='application';root_package='com.tencent.mm';active=$true;focused=$true;bounds=@(927,0,2800,$pb)})
            if ($Kb) { $ws += @{id=365;type='input_method';bounds=@(0,1368,2800,1968)} }
            $mk = if ($NoMarker) { $null } else { @{top_x=1067.0;top_y=[double]($bt+30);baseline_x=1067.0;baseline_y=[double]($bb-28);bottom_x=1067.0;bottom_y=[double]($bb-17);flags=1;visibility='visible'} }
            $o = [Collections.Generic.List[object]]::new()
            $o.Add(@{ tool='foreground_app'; args=@{}; data=@{package='com.tencent.mm';foreground_known=$true;revision=42;window_topology='same_app_multi';selected_window_id=364;windows=$ws} })
            $o.Add(@{ tool='ui_find'; args=@{text='文件传输助手';scroll_search=$false}; data=@{screen_width=2800;screen_height=1968;focused_identity_source='ime_cursor_anchor';focused_input_id=$null;focused_input_window_id=364;focused_input_pane='right';focused_input_bounds=$eb;matches=@(@{pane='left';window_id=363;text='文件传输助手';bounds=@(120,420,560,500)},@{pane='right';window_id=364;text='文件传输助手';bounds=@(1020,60,1460,140)})} })
            $o.Add(@{ tool='keyboard_state'; args=@{probe_cursor_anchor=$true}; data=@{visible=[bool]$Kb;height=$ih;ime_editor_contract_diag=@{contract_present=$true;input_type_is_null=$false;input_type=0x24001};ime_cursor_anchor=@{request_mode='legacy_1arg';matrix_is_identity=$false;window_id=364;pane='right';window_bounds=@(927,0,2800,$pb);same_package_window_count=2;total_app_window_count=2;session_id='ime-1';session_generation=3;editor_bounds=@{left=1048.0;top=[double]$bt;right=2578.0;bottom=[double]$bb};insertion_marker=$mk}} })
            if ($NotFound) { $o.Add(@{ tool='ui_find'; args=@{role='input';scroll_search=$false}; outcome='gateway-tool-failure'; ok=$false; error=@{code='E_NOT_FOUND'} }) }
            elseif ($EmptyEd) { $o.Add(@{ tool='ui_find'; args=@{role='input';scroll_search=$false}; data=@{screen_width=2800;screen_height=1968;focused_identity_source='ime_cursor_anchor';focused_input_id=$null;focused_input_window_id=364;focused_input_pane='right';focused_input_bounds=$eb;matches=@()} }) }
            for ($n=0; $n -lt $o.Count; $n++) { $o[$n].ctx=@{revision=42;app='com.tencent.mm';foreground_known=$true;window_topology='same_app_multi';keyboard=@{visible=[bool]$Kb;height=$ih}}; $o[$n].audit_id="ca-$n" }
            return $o.ToArray()
        }
        Assert-True ((Test-ObservedLandscape (New-CA)) -and (Test-ObservedLandscape (New-CA -NoMarker)) -and (Test-ObservedLandscape (New-CA -NotFound)) -and (Test-ObservedLandscape (New-CA -EmptyEd)) -and (Test-ObservedLandscape (New-CA -Kb)) -and (Test-ObservedLandscape (New-CA -Kb -Res))) 'CA 正向失败'
        $nb = New-CA; $nb[2].data.ime_cursor_anchor.insertion_marker.baseline_x = $null; $nb[2].data.ime_cursor_anchor.insertion_marker.baseline_y = $null; Assert-True (Test-ObservedLandscape $nb) '双空 baseline 失败'
        $fb = New-CA; $fb[2].data.ime_cursor_anchor.editor_bounds = @{left=1048.2;top=1834.4;right=2578.3;bottom=1945.8}; Assert-True (Test-ObservedLandscape $fb) '小数 editor_bounds 失败'
        foreach ($bad in @(
            { $b[2].data.ime_editor_contract_diag.input_type_is_null=$true }, { $b[2].data.ime_editor_contract_diag.contract_present=$false }, { $b[2].data.Remove('ime_editor_contract_diag') },
            { $b[2].data.ime_cursor_anchor=$null; $b[2].data.ime_cursor_anchor_reason='ambiguous_window_overlap' }, { $b[2].data.ime_cursor_anchor_reason='ambiguous_window_overlap' },
            { $b[2].data.ime_cursor_anchor.pane='left' }, { $b[2].data.ime_cursor_anchor.window_id=363 }, { $b[2].data.ime_cursor_anchor.window_bounds=@(920,0,2800,1968) },
            { $b[2].data.ime_cursor_anchor.same_package_window_count=1 }, { $b[2].data.ime_cursor_anchor.total_app_window_count=3 }, { $b[2].data.ime_cursor_anchor.matrix_is_identity=$true },
            { $b[1].data.focused_identity_source='ime_only' }, { $b[1].data.focused_input_id='364||EditText|com.tencent.mm|1048,1834,2578,1946' },
            { $b[1].data.focused_input_window_id=363 }, { $b[1].data.focused_input_pane='left' }, { $b[1].data.focused_input_bounds=@(1048,1830,2578,1946) },
            { $b[2].data.ime_cursor_anchor.editor_bounds.left=900.0; $b[1].data.focused_input_bounds=@(900,1834,2578,1946) },
            { $b[2].data.ime_cursor_anchor.editor_bounds=@{left=1048.0;top=1200.0;right=2578.0;bottom=1312.0}; $b[2].data.ime_cursor_anchor.insertion_marker=$null; $b[1].data.focused_input_bounds=@(1048,1200,2578,1312) },
            { $b[2].data.ime_cursor_anchor.editor_bounds=@{left=1048.0;top=1650.0;right=2578.0;bottom=1762.0}; $b[2].data.ime_cursor_anchor.insertion_marker=$null; $b[1].data.focused_input_bounds=@(1048,1650,2578,1762) },
            { $b[2].data.ime_cursor_anchor.editor_bounds=@(1048,1834,2578,1946) }, { $b[2].data.ime_cursor_anchor.editor_bounds=$null },
            { $b[2].data.ime_cursor_anchor.insertion_marker.visibility='invisible' }, { $b[2].data.ime_cursor_anchor.insertion_marker.top_x=1040.0 },
            { $b[2].data.ime_cursor_anchor.insertion_marker.bottom_y=1960.0 }, { $b[2].data.ime_cursor_anchor.insertion_marker.baseline_y=$null },
            { $b[2].args=@{} }, { $b[2].ctx.revision=41 }, { $b[2].data.ime_cursor_anchor.session_id='' }, { $b[2].data.ime_cursor_anchor.session_generation=0 }, { $b[2].data.ime_cursor_anchor.request_mode='' }
        )) { $b = New-CA; & $bad; Assert-True (-not (Test-ObservedLandscape $b)) 'CA 负向变异误放行' }
        $uk = New-CA -Kb -NoMarker; $uk[2].data.ime_cursor_anchor.editor_bounds=@{left=1048.0;top=1500.0;right=2578.0;bottom=1612.0}; $uk[1].data.focused_input_bounds=@(1048,1500,2578,1612); Assert-True (-not (Test-ObservedLandscape $uk)) '键盘下误放行'
        $bnf = New-CA -NotFound; $bnf[3].error.code='E_TIMEOUT'; Assert-True (-not (Test-ObservedLandscape $bnf)) '非 E_NOT_FOUND 误放行'
        $snf = New-CA -NotFound; $snf[3].ctx.revision=41; Assert-True (-not (Test-ObservedLandscape $snf)) '过期 E_NOT_FOUND 误放行'
        $bem = New-CA -EmptyEd; $bem[3].data.focused_input_window_id=363; Assert-True (-not (Test-ObservedLandscape $bem)) '空 editor 窗失配误放行'
        $ocr = New-CA -EmptyEd; $ocr[3].data.matches=@(@{role='input';source='ocr';flags='EF';pane='right';window_id=364;bounds=@(1048,1834,2578,1946)}); Assert-True (-not (Test-ObservedLandscape $ocr)) 'OCR 输入误放行'
        $two = New-CA -EmptyEd; $n1=@{role='input';source='a11y';flags='EF';pane='right';window_id=364;bounds=@(1048,1834,2578,1946)}; $two[3].data.matches=@($n1,$n1); Assert-True (-not (Test-ObservedLandscape $two)) '双原生输入误放行'

        # 冷启未聚焦白名单点击「可按住转文字」+ 强制点后 3 调用重读
        function New-Cold([switch]$Scroll,[string]$Txt='可按住转文字',[string]$Role='',[string]$Desc='',[switch]$Miss,[switch]$NoPost,[switch]$StillNull) {
            $ws = @(@{id=399;type='application';root_package='com.tencent.mm';active=$false;focused=$false;bounds=@(0,0,923,1968)},@{id=418;type='application';root_package='com.tencent.mm';active=$true;focused=$true;bounds=@(927,0,2800,1968)})
            $c1 = @{revision=16;app='com.tencent.mm';foreground_known=$true;window_topology='same_app_multi';keyboard=@{visible=$false;height=0}}
            $c2 = @{revision=19;app='com.tencent.mm';foreground_known=$true;window_topology='same_app_multi';keyboard=@{visible=$false;height=0}}
            $ha = @{text=$Txt;scroll_search=[bool]$Scroll}; if ($Role) { $ha.role=$Role }; if ($Desc) { $ha.desc=$Desc }
            $ls = [Collections.Generic.List[object]]::new()
            $ls.Add(@{ tool='foreground_app'; args=@{}; ctx=$c1; audit_id='c1'; data=@{package='com.tencent.mm';foreground_known=$true;revision=16;window_topology='same_app_multi';selected_window_id=418;windows=$ws} })
            $ls.Add(@{ tool='ui_find'; args=@{text='文件传输助手';scroll_search=$false}; ctx=$c1; audit_id='c2'; data=@{screen_width=2800;screen_height=1968;focused_identity_source='ime_only';focused_input_id=$null;focused_input_window_id=$null;focused_input_pane=$null;focused_input_bounds=$null;matches=@(@{pane='left';window_id=399;text='文件传输助手';bounds=@(217,282,498,325)},@{pane='right';window_id=418;text='文件传输助手';bounds=@(1717,140,1999,184)})} })
            $ls.Add(@{ tool='keyboard_state'; args=@{probe_cursor_anchor=$true}; ctx=$c1; audit_id='c3'; data=@{visible=$false;height=0;ime_cursor_anchor=$null;ime_cursor_anchor_reason='input_type_null';ime_editor_contract_diag=@{contract_present=$true;input_type_is_null=$true;input_type=0}} })
            if ($Miss) { $ls.Add(@{ tool='ui_find'; args=$ha; outcome='gateway-tool-failure'; ok=$false; ctx=$c1; audit_id='c4'; error=@{code='E_NOT_FOUND'} }) }
            else { $ls.Add(@{ tool='ui_find'; args=$ha; ctx=$c1; audit_id='c4'; data=@{screen_width=2800;screen_height=1968;matches=@(@{ref='o:cold:4:21';role='text';source='ocr';pane='right';window_id=418;text=$Txt;bounds=@(1692,1874,1933,1909)})} }) }
            $ls.Add(@{ tool='ui_action'; args=@{action='click';ref='o:cold:4:21'}; ctx=$c2; audit_id='c5'; data=@{done=$true;revision_after=19} })
            if (-not $NoPost) {
                $ls.Add(@{ tool='foreground_app'; args=@{}; ctx=$c2; audit_id='c6'; data=@{package='com.tencent.mm';foreground_known=$true;revision=19;window_topology='same_app_multi';selected_window_id=418;windows=$ws} })
                $ls.Add(@{ tool='ui_find'; args=@{text='文件传输助手';scroll_search=$false}; ctx=$c2; audit_id='c7'; data=@{screen_width=2800;screen_height=1968;focused_identity_source=$(if ($StillNull){'ime_only'}else{'ime_cursor_anchor'});focused_input_id=$null;focused_input_window_id=$(if ($StillNull){$null}else{418});focused_input_pane=$(if ($StillNull){$null}else{'right'});focused_input_bounds=$(if ($StillNull){$null}else{@(1048,1834,2578,1946)});matches=@(@{pane='left';window_id=399;text='文件传输助手';bounds=@(217,282,498,325)},@{pane='right';window_id=418;text='文件传输助手';bounds=@(1717,140,1999,184)})} })
                $pk = if ($StillNull) { @{visible=$false;height=0;ime_cursor_anchor=$null;ime_cursor_anchor_reason='input_type_null';ime_editor_contract_diag=@{contract_present=$true;input_type_is_null=$true;input_type=0}} }
                      else { @{visible=$false;height=0;ime_editor_contract_diag=@{contract_present=$true;input_type_is_null=$false;input_type=0x24001};ime_cursor_anchor=@{request_mode='legacy_1arg';matrix_is_identity=$false;window_id=418;pane='right';window_bounds=@(927,0,2800,1968);same_package_window_count=2;total_app_window_count=2;session_id='ime-c1';session_generation=4;editor_bounds=@{left=1048.0;top=1834.0;right=2578.0;bottom=1946.0};insertion_marker=@{top_x=1067.0;top_y=1864.0;baseline_x=1067.0;baseline_y=1918.0;bottom_x=1067.0;bottom_y=1929.0;flags=1;visibility='visible'}}} }
                $ls.Add(@{ tool='keyboard_state'; args=@{probe_cursor_anchor=$true}; ctx=$c2; audit_id='c8'; data=$pk })
            }
            return $ls.ToArray()
        }
        Assert-True (Test-ObservedLandscape (New-Cold)) '冷启白名单点击正向失败'
        foreach ($neg in @((New-Cold -StillNull),(New-Cold -NoPost),(New-Cold -Scroll),(New-Cold -Txt '按住说话'),(New-Cold -Txt '发送'),(New-Cold -Role 'text'),(New-Cold -Desc 'hint'),(New-Cold -Miss))) {
            Assert-True (-not (Test-ObservedLandscape $neg)) '冷启负向用例误放行'
        }

        # 端到端 JSONL 回放验证（CursorAnchor + 冷启白名单）
        $gwCfg = Join-Path $RepoRoot 'configs\gateway-mcp.json'; Copy-Item -LiteralPath $validGatewayConfig -Destination $gwCfg -Force
        $rcptFile = Join-Path $SentinelDir 'landscape-receipts.jsonl'; $sv = Save-TestEnv @('DISPATCH_TEST_LANDSCAPE')
        $ba = @('-Task',"<!-- dispatch: PA2553-landscape-prepare -->`n离线CA",'-Slug','offline-ca','-ExpectedDeviceSerial','TABLET-TEST','-ExpectedGatewaySha256',('a'*64))
        try {
            $env:DISPATCH_TEST_LANDSCAPE = 'success'
            foreach ($ec in @(
                @{ Obs=(New-CA); Code=0; Text='宿主已核实同一微信会话窗口' },
                @{ Obs=(& { $x=New-CA; $x[2].data.ime_editor_contract_diag.input_type_is_null=$true; ,$x }); Code=1; Text='派单回执未证实' },
                @{ Obs=(New-Cold); Code=0; Text='宿主已核实同一微信会话窗口' },
                @{ Obs=(New-Cold -StillNull); Code=1; Text='派单回执未证实' }
            )) {
                Set-Content -LiteralPath $rcptFile -Value (ConvertTo-ReceiptLines $ec.Obs) -Encoding utf8
                Remove-Item -LiteralPath (Join-Path $SentinelDir 'landscape-started') -Force -ErrorAction SilentlyContinue
                $r = Invoke-Dispatch $ba -UseLandscapeAdb
                Assert-ExitCode $r $ec.Code; Assert-Contains $r.Text $ec.Text
            }
        } finally {
            Restore-TestEnv $sv; Remove-Item -LiteralPath $rcptFile, $gwCfg, $LedgerPath -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $TracesDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Case '阶段9C：Serial/LocalAdb/HttpClient 校验、多机/冲突 fail-closed 与无线端到端全链' {
        $realProf = Join-Path $SourceRepoRoot 'scripts\lib\dispatch-profile.ps1'
        $pOut = (& $PwshPath -NoProfile -Command "Set-StrictMode -Version 3.0; . '$realProf'; `"`$(Get-GatewayDevicePort)|`$(Get-GatewayPreflightPort)`"") -join ''
        Assert-True ($pOut.Trim() -ceq '8848|8848') "生产默认端口不是 8848：$pOut"
        foreach ($okS in @('ABC123._:-xyz','192.168.1.50:37123','adb-PA2553-abc._adb-tls-connect._tcp')) { Assert-True ((Assert-GatewayValidSerial -Serial $okS) -ceq $okS) "合法 serial 被拒：$okS" }
        foreach ($badS in @('','   ',"DEV1`n",'DEV..1','DEV 1','DEV;rm','DEV&whoami','DEV|cat','-LEADING')) { Assert-Throws { Assert-GatewayValidSerial -Serial $badS } }

        $sv9 = Save-TestEnv @('ADB_SERVER_SOCKET','ANDROID_ADB_SERVER_ADDRESS','DISPATCH_TEST_ADB_RO_SERIALNO','DISPATCH_TEST_ADB_RO_SERIALNO_FAIL','DISPATCH_TEST_ADB_SERIALNO','DISPATCH_TEST_SENTINEL_DIR','DISPATCH_TEST_ADB_DEVICES_MODE','DISPATCH_TEST_ADB_FORWARD_FAIL','DISPATCH_TEST_ADB_FORWARD_LINE','DISPATCH_TEST_ADB_EXPECT_SERIAL','DISPATCH_TEST_ADB_A11Y_SERVICES','DISPATCH_TEST_CODEX_SCENARIO','AGENT_MOBILE_DEVICE_LOCK_LEASE')
        $gwCfg = Join-Path $RepoRoot 'configs\gateway-mcp.json'; Copy-Item -LiteralPath $validGatewayConfig -Destination $gwCfg -Force
        $origCfg = Get-Content -LiteralPath $gwCfg -Raw -Encoding utf8
        $profBak = [IO.File]::ReadAllText($fixtureProfileHelper, [Text.UTF8Encoding]::new($false, $true))
        $indepStub = $null; $pl9 = $null
        try {
            foreach ($s in @('','tcp:127.0.0.1:5037','tcp:localhost:5037')) { $env:ADB_SERVER_SOCKET=$s; $env:ANDROID_ADB_SERVER_ADDRESS=''; Assert-GatewayLocalAdbServer }
            foreach ($a in @('','127.0.0.1','localhost')) { $env:ADB_SERVER_SOCKET=''; $env:ANDROID_ADB_SERVER_ADDRESS=$a; Assert-GatewayLocalAdbServer }
            foreach ($bs in @('tcp:192.168.1.10:5037','tcp:0.0.0.0:5037','tcp:127.0.0.1:0','localabstract:foo','localfilesystem:/tmp/adb.sock','   ')) { $env:ADB_SERVER_SOCKET=$bs; $env:ANDROID_ADB_SERVER_ADDRESS=''; Assert-Throws { Assert-GatewayLocalAdbServer } }
            foreach ($ba in @('192.168.1.10','0.0.0.0','remote-host')) { $env:ADB_SERVER_SOCKET=''; $env:ANDROID_ADB_SERVER_ADDRESS=$ba; Assert-Throws { Assert-GatewayLocalAdbServer } }
            $env:ADB_SERVER_SOCKET=''; $env:ANDROID_ADB_SERVER_ADDRESS=''

            $hc = New-GatewayLocalHttpClient -TimeoutSec 2
            try { $hf = [Net.Http.HttpMessageInvoker].GetField('_handler', [Reflection.BindingFlags]'Instance,NonPublic'); if ($null -ne $hf) { $ih = [Net.Http.HttpClientHandler]$hf.GetValue($hc); Assert-True (-not $ih.UseProxy -and -not $ih.AllowAutoRedirect) 'HttpClient 配置错误' } } finally { $hc.Dispose() }
            $diOut = (& $PwshPath -NoProfile -Command "Set-StrictMode -Version 3.0; . '$realProf'; `$r=Invoke-GatewayDeviceInfoCall -Port $($gatewayStub.Port) -Token '$testBearer'; `"`$(`$r.Ok)|`$(`$r.Model)`"") -join ''
            Assert-True ($diOut.Trim() -ceq 'True|') "device_info 异常：$diOut"
            $npOut = (& $PwshPath -NoProfile -Command "Set-StrictMode -Version 3.0; `$ErrorActionPreference='Stop'; `$PSNativeCommandUseErrorActionPreference=`$true; . '$realProf'; (Invoke-GatewayAdbCommand -AdbCommand '$env:ComSpec' -Arguments @('/c','exit','7')).ExitCode") -join ''
            Assert-True ($npOut.Trim() -ceq '7') "NativeErrorActionPreference 异常：$npOut"

            $env:DISPATCH_TEST_SENTINEL_DIR = $SentinelDir; $env:DISPATCH_TEST_ADB_RO_SERIALNO = 'PA2553-HW-9C'; $env:DISPATCH_TEST_ADB_RO_SERIALNO_FAIL = '0'
            $idW = Get-GatewayLogicalDeviceIdentity -AdbCommand $fakeAdbCmd -Serial '192.168.1.50:37123' -DeviceModel 'PA2553'
            Assert-True ($idW.TransportType -ceq 'wireless' -and $idW.HardwareSerial -ceq 'PA2553-HW-9C' -and -not $idW.LogicalDeviceId.Contains('192.168.1.50')) '无线身份异常'
            Assert-True ((Get-GatewayLogicalDeviceIdentity -AdbCommand $fakeAdbCmd -Serial 'adb-PA2553-xyz._adb-tls-connect._tcp').TransportType -ceq 'wireless') 'mDNS 识别异常'
            $env:DISPATCH_TEST_ADB_RO_SERIALNO_FAIL = '1'; $env:DISPATCH_TEST_ADB_SERIALNO = '192.168.1.50:37123'
            Assert-True ((Get-GatewayLogicalDeviceIdentity -AdbCommand $fakeAdbCmd -Serial '192.168.1.50:37123' -DeviceModel 'PA2553').LogicalDeviceId -ceq 'unknown (PA2553; transport=wireless)') 'IP 回退未脱敏'
            $env:DISPATCH_TEST_ADB_SERIALNO = 'adb-PA2553-xyz._adb-tls-connect._tcp'
            Assert-True ((Get-GatewayLogicalDeviceIdentity -AdbCommand $fakeAdbCmd -Serial 'adb-PA2553-xyz._adb-tls-connect._tcp').LogicalDeviceId -ceq 'unknown (transport=wireless)') 'mDNS 回退未脱敏'

            # 参数越界 / 多机未传 -Serial / devices 异常 / 转发冲突 / 非回环 ADB_SERVER_SOCKET
            $pl9 = Open-DispatchLock -Path $LockPath -Owner '9c' -LeaseToken ''; $env:AGENT_MOBILE_DEVICE_LOCK_LEASE = $pl9.LeaseToken
            foreach ($ba in @(
                @('-Task','t','-Slug','s1','-Serial','','-DryRun'), @('-Task','t','-Slug','s2','-Serial','DEV..1','-DryRun'), @('-Task','t','-Slug','s3','-LocalPort','80','-DryRun'),
                @('-Task',"<!-- dispatch: PA2553-landscape-prepare -->`nx",'-Slug','s4','-ExpectedDeviceSerial','T','-Serial','O','-DryRun'),
                @('-Task',"<!-- dispatch: PA2553-landscape-prepare -->`nx",'-Slug','s5','-ExpectedDeviceSerial','T','-LocalPort','18848','-DryRun')
            )) { $rb = Invoke-Dispatch $ba; Assert-True ($rb.ExitCode -ne 0); Assert-NoExternalTools $rb }

            $adbLog = Join-Path $SentinelDir 'adb-called.txt'
            $env:DISPATCH_TEST_ADB_DEVICES_MODE = 'multiple'
            $rm = Invoke-Dispatch @('-Task','m','-Slug','offline-9c-multi')
            Assert-ExitCode $rm 4; Assert-Contains $rm.Text '-Serial'
            Assert-True (@(Get-Content -LiteralPath $adbLog).Count -eq 1 -and (Get-Content -LiteralPath $adbLog -Raw).Trim() -ceq 'devices') '多机未 fail-fast'
            foreach ($bm in @('error','bad-header')) {
                $env:DISPATCH_TEST_ADB_DEVICES_MODE = $bm
                Assert-ExitCode (Invoke-Dispatch @('-Task','m','-Slug',"offline-9c-$bm")) 4
                Assert-NotMatches (Get-Content -LiteralPath $adbLog -Raw) 'get-state'
            }
            $env:DISPATCH_TEST_ADB_DEVICES_MODE = ''; $env:DISPATCH_TEST_ADB_FORWARD_FAIL = '1'; $ep = "tcp:$($gatewayStub.Port)"
            foreach ($cl in @("OTHER-DEV $ep $ep", "FAKE-DISPATCH-DEVICE $ep tcp:9999")) {
                $env:DISPATCH_TEST_ADB_FORWARD_LINE = $cl
                Assert-ExitCode (Invoke-Dispatch @('-Task','f','-Slug','offline-9c-conf','-Serial','FAKE-DISPATCH-DEVICE')) 4
                Assert-NotMatches (Get-Content -LiteralPath $adbLog -Raw) 'forward --remove'
            }
            $env:DISPATCH_TEST_ADB_FORWARD_FAIL = '0'; $env:DISPATCH_TEST_ADB_FORWARD_LINE = ''; $env:ADB_SERVER_SOCKET = 'tcp:192.168.1.99:5037'
            $rs = Invoke-Dispatch @('-Task','s','-Slug','offline-9c-sock','-Serial','FAKE-DISPATCH-DEVICE')
            Assert-True ($rs.ExitCode -ne 0); Assert-NoExternalTools $rs; $env:ADB_SERVER_SOCKET = ''

            # 无线 -Serial + 独立 -LocalPort 端到端全链（tcp:<LocalPort> tcp:8848，不改配置，零 IP 泄露）
            $indepStub = [DispatchOfflineGatewayStub]::new(); $iPort = $indepStub.Port; $indepStub.ExpectedToken = $testBearer
            [IO.File]::WriteAllText($fixtureProfileHelper, $profBak + "`nfunction Get-GatewayDevicePort { return 8848 }`n", [Text.UTF8Encoding]::new($false))
            $env:DISPATCH_TEST_ADB_DEVICES_MODE = 'multiple'; $env:DISPATCH_TEST_ADB_EXPECT_SERIAL = '192.168.1.50:37123'
            $env:DISPATCH_TEST_ADB_RO_SERIALNO = 'PA2553-HW-WIFI'; $env:DISPATCH_TEST_ADB_RO_SERIALNO_FAIL = '0'
            $env:DISPATCH_TEST_ADB_A11Y_SERVICES = ':dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
            $env:DISPATCH_TEST_CODEX_SCENARIO = 'success'
            $rw = Invoke-Dispatch @('-Task','wifi','-Slug','offline-9c-wifi-ok','-Serial','192.168.1.50:37123','-LocalPort',"$iPort")
            Assert-ExitCode $rw 0; Assert-NotMatches $rw.Text '192\.168\.1\.50'
            $al = @(Get-Content -LiteralPath $adbLog | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            Assert-True ($al.Count -ge 6 -and @($al | Where-Object { -not $_.StartsWith('-s 192.168.1.50:37123 ', [StringComparison]::Ordinal) }).Count -eq 0) 'adb 缺 -s'
            Assert-Contains ($al -join "`n") "forward --no-rebind tcp:$iPort tcp:8848"; Assert-Contains ($al -join "`n") "forward --remove tcp:$iPort"
            Assert-Matches (Get-Content -LiteralPath (Join-Path $SentinelDir 'codex-argv.txt') -Raw) "mcp_servers\.gateway\.url=`"http://127\.0\.0\.1:$iPort/mcp`""
            Assert-True ((Get-Content -LiteralPath $gwCfg -Raw -Encoding utf8) -ceq $origCfg) 'configs/gateway-mcp.json 被篡改'
            $ptxt = Get-Content -LiteralPath (Join-Path $SentinelDir 'codex-prompt.txt') -Raw
            Assert-Contains $ptxt 'PA2553-HW-WIFI'; Assert-Contains $ptxt 'transport=wireless'; Assert-NotMatches $ptxt '192\.168\.1\.50'

            $env:DISPATCH_TEST_CODEX_SCENARIO = 'transport-failure'; $env:DISPATCH_TEST_ADB_FORWARD_LINE = "192.168.1.50:37123 tcp:$iPort tcp:8848"
            $rf = Invoke-Dispatch @('-Task','wifi-snap','-Slug','offline-9c-wifi-snap','-Serial','192.168.1.50:37123','-LocalPort',"$iPort")
            Assert-ExitCode $rf 1; Assert-NotMatches $rf.Text '192\.168\.1\.50'
            $sf9 = Get-ChildItem -LiteralPath $TracesDir -Filter '*-offline-9c-wifi-snap-*.transport-health.json' | Select-Object -Last 1
            $sr9 = Get-Content -LiteralPath $sf9.FullName -Raw; Assert-NotMatches $sr9 '192\.168\.1\.50'
            $so9 = $sr9 | ConvertFrom-Json
            Assert-True ($so9.port -eq $iPort -and $so9.transport_type -ceq 'wireless' -and $so9.hardware_serial -ceq 'PA2553-HW-WIFI' -and $so9.adb_forward.port_mapped -and ($so9.adb_forward.port_mappings -join "`n").Contains('<wireless-endpoint>')) '无线快照字段异常'

            # 参数化平板 App 入口（-App / -Goal / -AppMode）DryRun 与 fail-closed 负测
            $spDest = Join-Path $RepoRoot 'app\gateway\src\main\assets\skillpack'
            New-Item -ItemType Directory -Path $spDest -Force | Out-Null
            foreach ($sf in @('apps.json', 'safety.json')) {
                Copy-Item -LiteralPath (Join-Path $SourceRepoRoot "app\gateway\src\main\assets\skillpack\$sf") -Destination (Join-Path $spDest $sf) -Force
            }
            $ra1 = Invoke-Dispatch @('-App','网易云音乐','-Goal','搜索晴天','-DryRun')
            Assert-ExitCode $ra1 0
            Assert-Contains $ra1.Text 'slug=app-cloudmusic-readonly'
            Assert-Contains $ra1.Text 'app_readonly_prepare'
            Assert-Contains $ra1.Text 'com.netease.cloudmusic'
            Assert-Contains $ra1.Text '搜索晴天'
            Assert-NoExternalTools $ra1

            $ra2 = Invoke-Dispatch @('-App','com.youku.phone','-Goal','搜索纪录片','-AppMode','controlled','-DryRun')
            Assert-ExitCode $ra2 0
            Assert-Contains $ra2.Text 'slug=app-phone-controlled'
            Assert-Contains $ra2.Text 'app_readonly_prepare'
            Assert-Contains $ra2.Text 'ConfirmOverlay'
            Assert-NoExternalTools $ra2

            # 大小写混合 -AppMode 不得旁路 readonly / Settings 拦截
            $raMixed = Invoke-Dispatch @('-App','网易云音乐','-Goal','搜索晴天','-AppMode','ReadOnly','-DryRun')
            Assert-ExitCode $raMixed 0
            Assert-Contains $raMixed.Text 'slug=app-cloudmusic-readonly'
            Assert-Contains $raMixed.Text '会话模式约束（readonly'
            Assert-NotMatches $raMixed.Text '会话模式约束（controlled'
            Assert-NoExternalTools $raMixed

            foreach ($badAppArgs in @(
                @('-App','支付宝','-Goal','打开','-DryRun'),
                @('-App','com.google.android.apps.authenticator2','-Goal','打开','-DryRun'),
                @('-App','com.v2ray.ang','-Goal','打开','-DryRun'),
                @('-App','com.tencent.mobileqq','-Goal','打开','-DryRun'),
                @('-App','设置','-Goal','切状态','-AppMode','controlled','-DryRun'),
                @('-App','com.android.settings','-Goal','切状态','-AppMode','Controlled','-DryRun'),
                @('-App','网易云音乐','-Goal','搜索','-Task','冲突','-DryRun'),
                @('-App','网易云音乐','-DryRun')
            )) {
                $rBad = Invoke-Dispatch $badAppArgs
                Assert-True ($rBad.ExitCode -ne 0) "预期失败：$($badAppArgs -join ' ')"
                Assert-NoExternalTools $rBad
            }

            # 缺失 app_guides 容器时 StrictMode 下仍能走默认兜底而不抛属性缺失
            $appsNoGuides = Join-Path $spDest 'apps.json'
            $appsBak = Get-Content -LiteralPath $appsNoGuides -Raw -Encoding utf8
            try {
                $parsedApps = $appsBak | ConvertFrom-Json
                [void]$parsedApps.PSObject.Properties.Remove('app_guides')
                [IO.File]::WriteAllText($appsNoGuides, ($parsedApps | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
                $raNoGuide = Invoke-Dispatch @('-App','网易云音乐','-Goal','搜索晴天','-DryRun')
                Assert-ExitCode $raNoGuide 0
                Assert-Contains $raNoGuide.Text '仅限公开非私人内容与目标应用边界内操作'
            } finally {
                [IO.File]::WriteAllText($appsNoGuides, $appsBak, [Text.UTF8Encoding]::new($false))
            }
        } finally {
            [IO.File]::WriteAllText($fixtureProfileHelper, $profBak, [Text.UTF8Encoding]::new($false))
            if ($null -ne $indepStub) { $indepStub.Dispose() }
            if ($null -ne $pl9) { [void](Close-DispatchLockLease -Lease $pl9) }
            Restore-TestEnv $sv9; Remove-Item -LiteralPath $gwCfg, $LedgerPath -Force -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $TracesDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host "dispatch offline: $($script:Passed) passed, $($script:Failed) failed"
    if ($script:Failed -gt 0) { exit 1 }
    exit 0
} finally {
    if ($null -ne $gatewayStub) { try { $gatewayStub.Dispose() } catch {} }
    if (Test-Path -LiteralPath $TestRoot) { Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
