#Requires -Version 7
# P0 监督式测试设备准备、MCP 探测、腿末收尾与环境恢复。
# 对外稳定契约（供 dispatch-landscape / dispatch-offline）：Get-P0SingleDevice / Invoke-P0DeviceCommand / Set-P0GatewayConfigToken。

Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'dispatch-forensics.ps1')
. (Join-Path $PSScriptRoot 'p0-verify.ps1')

$script:P0PackageName = 'dev.magina.gateway'
$script:P0AccessibilityComponent = 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
$script:P0AccessibilityShortComponent = 'dev.magina.gateway/.a11y.GatewayA11yService'
$script:P0AccessibilityLabel = '执行网关'
$script:P0ImeComponent = 'dev.magina.gateway/.ime.GatewayIme'
$script:P0WechatPackage = 'com.tencent.mm'
$script:P0Port = 8848
# 腿末 teardown 唯一允许的三个 ADB 键码：MOVE_END / DEL / BACK
$script:P0KeyMoveEnd = 123; $script:P0KeyDelete = 67; $script:P0KeyBack = 4

function New-P0StartInfo([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    if ([IO.Path]::GetExtension($FilePath).Equals('.ps1', [StringComparison]::OrdinalIgnoreCase)) {
        $start.FileName = (Get-Process -Id $PID).Path
        foreach ($a in @('-NoProfile','-File',$FilePath)) { $start.ArgumentList.Add($a) }
    } else { $start.FileName = $FilePath }
    foreach ($a in $Arguments) { $start.ArgumentList.Add($a) }
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true; $start.RedirectStandardInput = $true
    return $start
}
function Invoke-P0External {
    param(
        [Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$Operation, [string]$Destination = '', [switch]$AllowFailure,
        [ValidateRange(0, 2147483647)][int]$TimeoutSec = 30
    )
    $start = New-P0StartInfo -FilePath $FilePath -Arguments $Arguments
    $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::new(); $proc.StartInfo = $start
    $toFile = -not [string]::IsNullOrEmpty($Destination); $stream = $null
    try {
        if (-not $proc.Start()) { throw "$Operation 失败。" }
        $proc.StandardInput.Close()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $outTask = if ($toFile) { $stream = [IO.File]::Open($Destination, 'Create', 'Write', 'None'); $proc.StandardOutput.BaseStream.CopyToAsync($stream) } else { $proc.StandardOutput.ReadToEndAsync() }
        if ($TimeoutSec -gt 0 -and -not $proc.WaitForExit($TimeoutSec * 1000)) { $proc.Kill($true); [void]$proc.WaitForExit(5000); throw "$Operation 超时。" }
        $proc.WaitForExit()
        $stdout = if ($toFile) { [void]$outTask.GetAwaiter().GetResult(); '' } else { $outTask.GetAwaiter().GetResult() }
        [void]$stderrTask.GetAwaiter().GetResult()
        if ($null -ne $stream) { $stream.Dispose(); $stream = $null }
        if ($proc.ExitCode -ne 0 -and -not $AllowFailure) {
            if ($toFile) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }
            throw "$Operation 失败。"
        }
        if (-not $toFile) { return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout } }
    } catch {
        if ($null -ne $stream) { $stream.Dispose(); $stream = $null }
        if ($toFile) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }
        if ($_.Exception.Message -in @("$Operation 失败。", "$Operation 超时。")) { throw }
        throw "$Operation 失败。"
    } finally { if ($null -ne $stream) { $stream.Dispose() }; $proc.Dispose() }
}
function Invoke-P0AdbText([Parameter(Mandatory)][string]$AdbPath, [Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Operation, [switch]$AllowFailure, [int]$TimeoutSec = 30) {
    if ($TimeoutSec -eq 0) {
        $cmdIdx = if ($Arguments.Count -ge 2 -and $Arguments[0] -ceq '-s') { 2 } else { 0 }
        if ($Arguments.Count -le $cmdIdx -or $Arguments[$cmdIdx] -cne 'install') { throw '只有安装调用可以不设置自动超时。' }
    }
    Invoke-P0External -FilePath $AdbPath -Arguments $Arguments -Operation $Operation -AllowFailure:$AllowFailure -TimeoutSec $TimeoutSec
}
function Get-P0SingleDevice([Parameter(Mandatory)][string]$AdbPath) {
    $r = Invoke-P0AdbText -AdbPath $AdbPath -Arguments @('devices') -Operation '设备发现'
    $devs = @($r.Stdout -split "`r?`n" | ForEach-Object { if ($_ -match '^([^\s]+)\s+device$') { $Matches[1] } })
    if ($devs.Count -ne 1) { throw "setup-fail：要求恰好一台已授权 adb 设备，实际 $($devs.Count) 台。" }
    return $devs[0]
}
function Invoke-P0DeviceCommand([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Operation, [switch]$AllowFailure, [int]$TimeoutSec = 30) {
    Invoke-P0AdbText -AdbPath $Session.AdbPath -Arguments (@('-s', $Session.Serial) + $Arguments) -Operation $Operation -AllowFailure:$AllowFailure -TimeoutSec $TimeoutSec
}

# ---------- 私密配置与统一 MCP HTTP 探测 ----------

function Move-P0PrivateFileAtomic([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination) { Move-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop }
function Remove-P0PrivateTemporaryFile([Parameter(Mandatory)][string]$Path) { if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } }
function Write-P0PrivateAtomicFile($Session, [string]$Destination, [string]$TemporaryPath, [scriptblock]$Writer, [string]$CleanupIssueTag, [string]$FailureMessage) {
    $opFailed = $false; $cleanFailed = $false
    if (-not $Session.PrivateTemporaryFiles.Contains($TemporaryPath)) { $Session.PrivateTemporaryFiles.Add($TemporaryPath) }
    try { & $Writer $TemporaryPath; Move-P0PrivateFileAtomic -Source $TemporaryPath -Destination $Destination; [void]$Session.PrivateTemporaryFiles.Remove($TemporaryPath) }
    catch { $opFailed = $true }
    finally {
        if (Test-Path -LiteralPath $TemporaryPath) {
            try { Remove-P0PrivateTemporaryFile -Path $TemporaryPath; [void]$Session.PrivateTemporaryFiles.Remove($TemporaryPath) }
            catch { $cleanFailed = $true; if (-not $Session.CleanupIssues.Contains($CleanupIssueTag)) { $Session.CleanupIssues.Add($CleanupIssueTag) } }
        } else { [void]$Session.PrivateTemporaryFiles.Remove($TemporaryPath) }
    }
    if ($opFailed -or $cleanFailed) { throw $FailureMessage }
}
function Set-P0GatewayConfigToken([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$Token) {
    if ($Token -notmatch '^[A-Za-z0-9._-]{8,256}$') { throw '私密配置同步失败。' }
    $cfgPath = [string]$Session.ConfigPath; $dir = Split-Path $cfgPath -Parent; New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $cfg = [ordered]@{ mcpServers = [ordered]@{ gateway = [ordered]@{ type = 'http'; url = 'http://127.0.0.1:8848/mcp'; timeout = 420000; headers = [ordered]@{ Authorization = "Bearer $Token" } } } }
    Write-P0PrivateAtomicFile $Session $cfgPath (Join-Path $dir ('.gateway-mcp.' + [guid]::NewGuid().ToString('N') + '.tmp')) `
        { param($p) $cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $p -Encoding utf8 -ErrorAction Stop } 'private_config_temp' '私密配置同步失败。'
}
function Read-P0GatewayConfigToken([Parameter(Mandatory)][string]$ConfigPath) {
    try {
        $gw = (Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json).mcpServers.gateway
        $auth = [string]$gw.headers.Authorization
        $m = [regex]::Match($auth, '^Bearer\s+(?<t>[A-Za-z0-9._-]{8,256})$', [Text.RegularExpressions.RegexOptions]::CultureInvariant)
        if ($gw.type -cne 'http' -or $gw.url -cne 'http://127.0.0.1:8848/mcp' -or -not $m.Success -or $auth.Contains('<GATEWAY_TOKEN>', [StringComparison]::Ordinal)) { return $null }
        return $m.Groups['t'].Value
    } catch { return $null }
}
function Invoke-P0McpRequest([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Method, [hashtable]$Params = @{}, [int]$Port = 8848, [int]$TimeoutSec = 10) {
    $token = $null; $client = $null; $req = $null; $resp = $null
    try {
        $auth = [string](Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 | ConvertFrom-Json).mcpServers.gateway.headers.Authorization
        if ($auth -notmatch '^Bearer\s+([^\s]+)$') { throw 'invalid config' }
        $token = $Matches[1]; $client = [Net.Http.HttpClient]::new(); $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "http://127.0.0.1:$Port/mcp")
        $req.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
        $req.Content = [Net.Http.StringContent]::new(([ordered]@{ jsonrpc = '2.0'; id = $Id; method = $Method; params = $Params } | ConvertTo-Json -Compress -Depth 6), [Text.Encoding]::UTF8, 'application/json')
        $resp = $client.Send($req); if (-not $resp.IsSuccessStatusCode) { throw 'http status' }
        $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        if ([string]$json.jsonrpc -cne '2.0' -or [string]$json.id -cne $Id -or $null -eq $json.result) { throw 'protocol mismatch' }
        return $json.result
    } finally { $token = $null; foreach ($d in @($resp,$req,$client)) { if ($null -ne $d) { $d.Dispose() } } }
}
function Invoke-P0McpTool([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$ToolName, [hashtable]$Arguments = @{}, [int]$Port = 8848, [int]$TimeoutSec = 20) {
    $res = Invoke-P0McpRequest -ConfigPath $ConfigPath -Id "p0-$ToolName" -Method 'tools/call' -Params @{ name = $ToolName; arguments = $Arguments } -Port $Port -TimeoutSec $TimeoutSec
    $text = [string]$res.content[0].text; if ([string]::IsNullOrWhiteSpace($text)) { throw 'empty tool payload' }
    $env = $text | ConvertFrom-Json; if ($env.ok -ne $true -or $null -eq $env.data) { throw 'tool returned error envelope' }; return $env.data
}
function Test-P0GatewayHealth([Parameter(Mandatory)][string]$ConfigPath, [string]$HealthProbePath = '', [int]$Port = 8848, [int]$TimeoutSec = 5) {
    if (-not [string]::IsNullOrWhiteSpace($HealthProbePath)) {
        if (-not (Test-Path -LiteralPath $HealthProbePath -PathType Leaf)) { throw 'setup-fail：缺少本地 gateway 健康探针。' }
        $h = Invoke-P0External -FilePath $HealthProbePath -Arguments @('-ConfigPath',$ConfigPath,'-Port',"$Port") -Operation 'gateway 本地 TCP/MCP 协议健康探测' -AllowFailure -TimeoutSec 10
        if ($h.ExitCode -ne 0) { throw 'setup-fail：gateway 本地端口或 MCP 协议未就绪。' }
        try { $j = $h.Stdout | ConvertFrom-Json } catch { throw 'setup-fail：gateway 健康探针响应无效。' }
        if ($j.ok -ne $true -or [string]$j.protocol -cne 'mcp-ping') { throw 'setup-fail：gateway 健康探针未确认 MCP ping。' }
        return
    }
    try { [void](Invoke-P0McpRequest -ConfigPath $ConfigPath -Id 'p0-health' -Method 'ping' -Port $Port -TimeoutSec $TimeoutSec) }
    catch { throw 'setup-fail：gateway 本地端口或 MCP 协议未就绪。' }
}
function Invoke-P0ProbeRegionPrecheck([Parameter(Mandatory)][string]$ConfigPath, [string]$PrecheckPath = '', [int]$Port = 8848, [int]$TimeoutSec = 20, [int]$ReadyRetries = 6, [int]$ReadyRetryDelayMs = 1000, [int]$NotReadyRetries = 10, [int]$NotReadyRetryDelayMs = 2000) {
    if (-not [string]::IsNullOrWhiteSpace($PrecheckPath)) {
        if (-not (Test-Path -LiteralPath $PrecheckPath -PathType Leaf)) { return [pscustomobject]@{ ExitCode = 1; Stdout = '' } }
        $args = @('-ConfigPath',$ConfigPath); if ($NotReadyRetries -ne 10) { $args += @('-NotReadyRetries',"$NotReadyRetries",'-NotReadyRetryDelayMs',"$NotReadyRetryDelayMs") }
        return Invoke-P0External -FilePath $PrecheckPath -Arguments $args -Operation '候选区只读预检' -AllowFailure -TimeoutSec 60
    }
    $data = $null; $attempts = 0; $waitedMs = 0; $lastErr = 'unknown'
    try {
        for ($round = 1; $round -le [Math]::Max(1, $NotReadyRetries); $round++) {
            $data = $null
            for ($a = 1; $a -le [Math]::Max(1, $ReadyRetries); $a++) {
                $attempts++
                try {
                    $cand = Invoke-P0McpTool -ConfigPath $ConfigPath -ToolName 'p0_probe_region_state' -Port $Port -TimeoutSec $TimeoutSec
                    if ($null -eq $cand.PSObject.Properties['empty']) { throw 'tool payload missing empty' }
                    $data = $cand; break
                } catch { $lastErr = "$($_.Exception.GetType().Name): $($_.Exception.Message)"; if ($a -lt $ReadyRetries) { Start-Sleep -Milliseconds $ReadyRetryDelayMs } }
            }
            if ($null -eq $data) { throw "重试 $ReadyRetries 次仍不可用（$lastErr）" }
            if (-not ($data.empty -eq $true -and (Get-P0OptionalProperty $data 'probe_ready') -eq $false)) { break }
            if ($round -lt $NotReadyRetries) { Start-Sleep -Milliseconds $NotReadyRetryDelayMs; $waitedMs += $NotReadyRetryDelayMs }
        }
    } catch {
        $reason = ("$($_.Exception.GetType().Name): $($_.Exception.Message)") -replace '[0-9a-f]{32}', '<redacted>'
        return [pscustomobject]@{ ExitCode = 1; Stdout = ([pscustomobject]@{ ok = $false; available = $false; reason = $reason; attempts = $attempts } | ConvertTo-Json -Compress) }
    }
    $probeReady = Get-P0OptionalProperty $data 'probe_ready'; $region = Get-P0OptionalProperty $data 'region'
    if ($data.empty -eq $true -and $probeReady -ne $false) {
        return [pscustomobject]@{ ExitCode = 0; Stdout = ([pscustomobject]@{ ok = $true; empty = $true; region = $region; attempts = $attempts } | ConvertTo-Json -Compress -Depth 4) }
    }
    if ($data.empty -ne $true) {
        $left = @($data.texts | ForEach-Object { "「$($_.text)」@$([string]::Join(',', $_.bounds))" })
        if ((Get-P0OptionalProperty $data 'visible_send_control') -eq $true) { $left += '底部出现可见「发送」控件' }
        return [pscustomobject]@{ ExitCode = 2; Stdout = ([pscustomobject]@{ ok = $false; empty = $false; region = $region; attempts = $attempts; remedy = '请在手机上清空微信输入框后重跑'; leftovers = $left } | ConvertTo-Json -Compress -Depth 4) }
    }
    return [pscustomobject]@{ ExitCode = 2; Stdout = ([pscustomobject]@{ ok = $false; empty = $true; probe_ready = $false; region = $region; attempts = $attempts; waited_ms = $waitedMs; remedy = '请把微信停在「文件传输助手」会话页后重跑'; reason = [string](Get-P0OptionalProperty $data 'reason') } | ConvertTo-Json -Compress -Depth 4) }
}

# ---------- 设备准备、无障碍重绑、前台目标 ----------

function Start-P0DeviceProvision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$AdbPath, [switch]$Provision,
        [string]$ApkPath = (Join-Path $RepoRoot 'app\gateway\build\outputs\apk\debug\gateway-debug.apk'),
        [string]$HealthProbePath = '', [int]$A11yBindTimeoutSec = 45
    )
    $configPath = Join-Path $RepoRoot 'configs\gateway-mcp.json'
    $configExisted = Test-Path -LiteralPath $configPath -PathType Leaf
    $session = [pscustomobject]@{
        RepoRoot = $RepoRoot; AdbPath = $AdbPath; Serial = (Get-P0SingleDevice -AdbPath $AdbPath); OriginalIme = ''
        OriginalAccessibilityServices = $null; OriginalAccessibilityEnabled = $null; AccessibilityRestorePending = $false
        ConfigPath = $configPath; ConfigExisted = $configExisted
        OriginalConfig = if ($configExisted) { [IO.File]::ReadAllBytes($configPath) } else { $null }
        ConfigRestorePending = $false; PortForwarded = $false
        DebugCleanupPending = [Collections.Generic.HashSet[string]]::new([string[]]@('control_file','confirmation_state','claimed_control','confirmation_screenshot'), [StringComparer]::Ordinal)
        RemoteControlStaging = [Collections.Generic.List[string]]::new()
        PrivateTemporaryFiles = [Collections.Generic.List[string]]::new()
        CleanupIssues = [Collections.Generic.List[string]]::new()
        SensitiveValues = [Collections.Generic.List[string]]::new()
    }
    try {
        $session.OriginalIme = (Invoke-P0DeviceCommand $session @('shell','settings','get','secure','default_input_method') '读取原输入法').Stdout.Trim()
        try {
            $rSvc = Invoke-P0DeviceCommand $session @('shell','settings','get','secure','enabled_accessibility_services') '读取原无障碍服务列表' -AllowFailure
            if ($rSvc.ExitCode -eq 0 -and $rSvc.Stdout.Trim() -notmatch '[\r\n]') { $session.OriginalAccessibilityServices = $rSvc.Stdout.Trim(); $session.AccessibilityRestorePending = $true }
            $rEn = Invoke-P0DeviceCommand $session @('shell','settings','get','secure','accessibility_enabled') '读取原无障碍总开关' -AllowFailure
            if ($rEn.ExitCode -eq 0 -and $rEn.Stdout.Trim() -in @('0','1')) { $session.OriginalAccessibilityEnabled = $rEn.Stdout.Trim() }
        } catch {}

        if ($Provision) {
            if (-not (Test-Path -LiteralPath $ApkPath -PathType Leaf)) { throw "setup-fail：缺少 debug APK：$ApkPath" }
            $null = Invoke-P0DeviceCommand $session @('install','-r',$ApkPath) '安装 debug APK' -TimeoutSec 0
            foreach ($perm in @('android.permission.POST_NOTIFICATIONS','android.permission.BLUETOOTH_CONNECT','android.permission.READ_MEDIA_IMAGES')) {
                $null = Invoke-P0DeviceCommand $session @('shell','pm','grant',$script:P0PackageName,$perm) '授予标准运行权限'
            }
            $null = Invoke-P0DeviceCommand $session @('shell','appops','set',$script:P0PackageName,'SYSTEM_ALERT_WINDOW','allow') '授予悬浮窗能力'
            Invoke-P0AccessibilityRebind -Session $session
            foreach ($step in @(
                @(@('shell','ime','enable',$script:P0ImeComponent), '启用 gateway 输入法'),
                @(@('shell','ime','set',$script:P0ImeComponent), '切换 gateway 输入法'),
                @(@('shell','am','start','-n',"$script:P0PackageName/.MainActivity"), '启动 gateway 面板'),
                @(@('shell','run-as',$script:P0PackageName,'am','start-foreground-service','--user','0','-n',"$script:P0PackageName/.GatewayService"), '启动 gateway 服务'),
                @(@('shell','dumpsys','deviceidle','whitelist',"+$script:P0PackageName"), '加入 deviceidle 白名单')
            )) { $null = Invoke-P0DeviceCommand $session $step[0] $step[1] }
            $privateToken = $null
            try {
                $xmlRes = Invoke-P0DeviceCommand $session @('exec-out','run-as',$script:P0PackageName,'cat','shared_prefs/gateway.xml') '私密配置同步'
                $privateToken = [string]([xml]$xmlRes.Stdout).SelectSingleNode('/map/string[@name="token"]').InnerText
                if ($privateToken -notmatch '^[A-Za-z0-9._-]{8,256}$') { throw 'invalid' }
            } catch { throw '私密配置同步失败。' }
            try { [void]$session.SensitiveValues.Add($privateToken); $session.ConfigRestorePending = $true; Set-P0GatewayConfigToken -Session $session -Token $privateToken }
            finally { $privateToken = $null }
        } else {
            $configured = Read-P0GatewayConfigToken -ConfigPath $configPath
            if ([string]::IsNullOrWhiteSpace($configured)) { throw 'setup-fail：gateway MCP 私密配置无效；请由 agent 使用 -Provision 同步。' }
            [void]$session.SensitiveValues.Add($configured); $configured = $null
        }

        $null = Invoke-P0DeviceCommand $session @('forward',"tcp:$script:P0Port","tcp:$script:P0Port") '建立 gateway 端口转发'
        $session.PortForwarded = $true
        $checks = @(
            @(@('shell','pm','path',$script:P0PackageName), '检查测试 App', { param($s) -not [string]::IsNullOrWhiteSpace($s) }, "setup-fail：设备缺少 $script:P0PackageName。"),
            @(@('shell','pm','path',$script:P0WechatPackage), '检查测试 App', { param($s) -not [string]::IsNullOrWhiteSpace($s) }, "setup-fail：设备缺少 $script:P0WechatPackage。"),
            @(@('shell','pidof',$script:P0PackageName), '检查 gateway 进程', { param($s) -not [string]::IsNullOrWhiteSpace($s) }, 'setup-fail：gateway 进程未运行。'),
            @(@('shell','dumpsys','activity','services',$script:P0PackageName), '复核 gateway 前台服务', { param($s) $s -match 'GatewayService' -and $s -match '(?i)(isForeground|foreground)\s*[=:]\s*true' }, 'setup-fail：gateway 前台服务未实际运行。'),
            @(@('shell','settings','get','secure','enabled_accessibility_services'), '复核 gateway 无障碍', { param($s) $m = @($s.Trim() -split ':' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }); ($script:P0AccessibilityComponent -cin $m -or $script:P0AccessibilityShortComponent -cin $m) }, 'setup-fail：gateway 无障碍未就绪。')
        )
        foreach ($c in $checks) {
            $r = Invoke-P0DeviceCommand $session $c[0] $c[1] -AllowFailure
            if ($r.ExitCode -ne 0 -or -not (& $c[2] $r.Stdout)) { throw $c[3] }
        }
        if (-not (Wait-P0AccessibilityBound -Session $session -TimeoutSec $A11yBindTimeoutSec)) { throw 'setup-fail：gateway 无障碍服务未实际 bound/connected。' }
        foreach ($c in @(
            @(@('shell','settings','get','secure','default_input_method'), '复核 gateway 输入法', { param($s) $s.Trim() -ceq $script:P0ImeComponent }, 'setup-fail：gateway 输入法未成为默认输入法。'),
            @(@('shell','appops','get',$script:P0PackageName,'SYSTEM_ALERT_WINDOW'), '复核悬浮窗能力', { param($s) $s -match '(?i)allow' }, 'setup-fail：悬浮窗能力未就绪。'),
            @(@('shell','dumpsys','deviceidle','whitelist'), '复核 deviceidle 白名单', { param($s) $s -match [regex]::Escape($script:P0PackageName) }, 'setup-fail：gateway 不在 deviceidle 白名单。')
        )) {
            $r = Invoke-P0DeviceCommand $session $c[0] $c[1] -AllowFailure
            if ($r.ExitCode -ne 0 -or -not (& $c[2] $r.Stdout)) { throw $c[3] }
        }
        Test-P0GatewayHealth -ConfigPath $configPath -HealthProbePath $HealthProbePath -Port $script:P0Port
        return $session
    } catch {
        $ex = $_.Exception
        $issues = @(try { Stop-P0DeviceProvision -Session $session } catch { @('device_provision_cleanup') })
        if ($issues.Count -gt 0) { $ex.Data['P0CleanupIssues'] = ($issues -join ',') }
        $session.SensitiveValues.Clear(); throw $ex
    }
}
function Invoke-P0AccessibilityRebind([Parameter(Mandatory)]$Session, [int]$RebindPauseMs = 300) {
    $gwSet = @($script:P0AccessibilityComponent, $script:P0AccessibilityShortComponent)
    $parse = { param([string]$Raw)
        $out = [Collections.Generic.List[string]]::new(); $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if ($Raw -cne 'null') { foreach ($p in ($Raw -split ':')) { $t = $p.Trim(); if ($t -and $seen.Add($t)) { $out.Add($t) } } }
        return $out.ToArray()
    }
    $preRaw = (Invoke-P0DeviceCommand $Session @('shell','settings','get','secure','enabled_accessibility_services') '读取无障碍配置').Stdout.Trim()
    if ($preRaw -ceq 'null') { $preRaw = '' }
    $prefix = if ($preRaw.StartsWith(':')) { ':' } else { '' }
    $preMembers = @(& $parse $preRaw); $preNonGw = @($preMembers | Where-Object { $_ -cnotin $gwSet })
    if ($preNonGw.Count -gt 0) { $null = Invoke-P0DeviceCommand $Session @('shell','settings','put','secure','enabled_accessibility_services',($prefix + ($preNonGw -join ':'))) '重置无障碍配置以触发重绑' }
    else { $null = Invoke-P0DeviceCommand $Session @('shell','settings','delete','secure','enabled_accessibility_services') '重置无障碍配置以触发重绑' -AllowFailure }
    if ($RebindPauseMs -gt 0) { Start-Sleep -Milliseconds $RebindPauseMs }

    $merged = [Collections.Generic.List[string]]::new(); $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($x in $preNonGw) { if ($seen.Add($x)) { $merged.Add($x) } }
    try {
        $postP = Invoke-P0DeviceCommand $Session @('shell','settings','get','secure','enabled_accessibility_services') '重绑前复读无障碍配置' -AllowFailure
        if ($postP.ExitCode -eq 0) { foreach ($x in @(& $parse $postP.Stdout.Trim())) { if ($x -cnotin $gwSet -and $seen.Add($x)) { $merged.Add($x) } } }
    } catch {}
    $unchanged = (@($preMembers | Where-Object { $_ -cin $gwSet }).Count -gt 0) -and ($merged.Count -eq $preNonGw.Count) -and ($preRaw -ne '')
    $targetVal = if ($unchanged) { $preRaw } else { $prefix + ((@($merged) + @($script:P0AccessibilityComponent)) -join ':') }
    try { $null = Invoke-P0DeviceCommand $Session @('shell','settings','put','secure','enabled_accessibility_services',$targetVal) '启用 gateway 无障碍' }
    catch {
        try {
            $rb = if ([string]::IsNullOrEmpty($preRaw)) { @('shell','settings','delete','secure','enabled_accessibility_services') } else { @('shell','settings','put','secure','enabled_accessibility_services',$preRaw) }
            $null = Invoke-P0DeviceCommand $Session $rb '回滚无障碍配置' -AllowFailure
        } catch {}; throw
    }
    $null = Invoke-P0DeviceCommand $Session @('shell','settings','put','secure','accessibility_enabled','1') '启用无障碍总开关'
}
function Wait-P0AccessibilityBound([Parameter(Mandatory)]$Session, [int]$TimeoutSec = 45) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ($true) {
        $p = Invoke-P0DeviceCommand $Session @('shell','dumpsys','accessibility') '复核无障碍绑定状态' -AllowFailure
        if ($p.ExitCode -eq 0 -and (Test-GatewayAccessibilityComponentBound -DumpsysText $p.Stdout -Component $script:P0AccessibilityComponent -Label $script:P0AccessibilityLabel)) { return $true }
        if ([DateTime]::UtcNow -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 1000
    }
}
function Test-P0TargetAppForeground([Parameter(Mandatory)]$Session) {
    $p = Invoke-P0DeviceCommand $Session @('shell','dumpsys','activity','activities') '查询当前前台 Activity' -AllowFailure
    return ($p.ExitCode -eq 0 -and ($p.Stdout -match "(?:mResumedActivity|topResumedActivity)\s*[:=].*\b$([regex]::Escape($script:P0WechatPackage))/"))
}
function Start-P0TargetApp([Parameter(Mandatory)]$Session) {
    if (Test-P0TargetAppForeground -Session $Session) { return }
    $r = Invoke-P0DeviceCommand $Session @('shell','cmd','package','resolve-activity','--brief','-c','android.intent.category.LAUNCHER',$script:P0WechatPackage) '解析微信启动组件' -AllowFailure
    $comp = @($r.Stdout -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match "^$([regex]::Escape($script:P0WechatPackage))/\S+$" } | Select-Object -Last 1)
    if ($r.ExitCode -ne 0 -or $comp.Count -ne 1) { throw 'setup-fail：无法解析微信启动组件。' }
    $null = Invoke-P0DeviceCommand $Session @('shell','am','start','-n',[string]$comp[0]) '启动微信测试目标'
}

# ---------- 腿末 teardown ----------

function Invoke-P0LegTeardown {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][int]$TypedLength, [AllowEmptyString()][string]$PrecheckPath = '', [AllowEmptyString()][string]$ExpectedNormalized = '', [int]$ExtraDeleteKeys = 8, [int]$MaxDeleteKeys = 64, [int]$MaxBackPresses = 2, [int]$ForegroundSettleMs = 1200)
    $issues = [Collections.Generic.List[string]]::new()
    $deleteKeys = [Math]::Min($MaxDeleteKeys, [Math]::Max(1, $TypedLength) + $ExtraDeleteKeys); $keyboard = 'unknown'
    try {
        if (-not (Test-P0TargetAppForeground -Session $Session)) {
            try { Start-P0TargetApp -Session $Session } catch { $issues.Add('teardown_relaunch_failed') }
            Start-Sleep -Milliseconds $ForegroundSettleMs
        }
        if (-not (Test-P0TargetAppForeground -Session $Session)) {
            $issues.Add('teardown_not_foreground')
            return [pscustomobject]@{ verdict = 'skipped_not_foreground'; detail = '腿末微信不在前台，未发送任何按键；输入框里的 marker 仍在'; keyboard = 'unknown'; delete_keys = 0; issues = @($issues | Select-Object -Unique); cleanup_issues = @() }
        }
        $null = Invoke-P0DeviceCommand $Session @('shell','input','keyevent',"$script:P0KeyMoveEnd") '腿末光标移到输入框末尾' -AllowFailure
        $del = Invoke-P0DeviceCommand $Session (@('shell','input','keyevent') + @(1..$deleteKeys | ForEach-Object { "$script:P0KeyDelete" })) '腿末清空输入框' -AllowFailure -TimeoutSec 60
        if ($del.ExitCode -ne 0) { $issues.Add('teardown_clear_keys') }
        for ($press = 0; $press -le $MaxBackPresses; $press++) {
            $p = Invoke-P0DeviceCommand $Session @('shell','dumpsys','input_method') '腿末查询输入法窗口状态' -AllowFailure
            $st = if ($p.ExitCode -eq 0) { Get-P0ImeWindowState $p.Stdout } else { [pscustomobject]@{ shown = $null; visible = $null } }
            if ($null -eq $st.visible) { $keyboard = 'unknown'; $issues.Add('teardown_ime_state_unknown'); break }
            if (-not $st.visible) { $keyboard = if ($st.shown -eq $true) { 'session_only' } elseif ($press -eq 0) { 'already_hidden' } else { 'hidden' }; break }
            if ($press -eq $MaxBackPresses) { $keyboard = 'still_visible'; $issues.Add('teardown_ime_still_visible'); break }
            $null = Invoke-P0DeviceCommand $Session @('shell','input','keyevent',"$script:P0KeyBack") '腿末收起键盘' -AllowFailure
        }
    } catch { $issues.Add('teardown_adb_failed') }
    $verdict = 'unverified'; $detail = '收尾核对调用失败'
    try {
        $chk = Invoke-P0ProbeRegionPrecheck -ConfigPath $Session.ConfigPath -PrecheckPath $PrecheckPath -NotReadyRetries 5 -NotReadyRetryDelayMs 1500
        $res = Get-P0TeardownVerdict -ExitCode $chk.ExitCode -Stdout ([string]$chk.Stdout) -ExpectedNormalized $ExpectedNormalized
        $verdict = $res.verdict; $detail = $res.detail
    } catch {}
    $cleanupIssues = @(); if ($verdict -eq 'dirty') { $issues.Add('device_leg_teardown'); $cleanupIssues = @('device_leg_teardown') }
    return [pscustomobject]@{ verdict = $verdict; detail = $detail; keyboard = $keyboard; delete_keys = $deleteKeys; issues = @($issues | Select-Object -Unique); cleanup_issues = $cleanupIssues }
}

# ---------- 测试控制、证据与审计采集 ----------

function Set-P0PrivateControlFile([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][hashtable]$Control) {
    $req = @('run_id','leg','nonce','expires_at_ms','tool','action','initial_package','stale_after_allow')
    if ((@($Control.Keys | ForEach-Object { [string]$_ } | Sort-Object) -join ',') -cne ((@($req | Sort-Object)) -join ',')) { throw '测试控制字段集合不匹配。' }
    if ($Control.ContainsKey('decision')) { throw '测试控制文件禁止包含确认决定。' }
    if ($Control.leg -notin @('allow','stale','deny') -or $Control.tool -cne 'press_key' -or $Control.action -cne 'enter' -or $Control.initial_package -cne $script:P0WechatPackage -or [bool]$Control.stale_after_allow -ne ($Control.leg -ceq 'stale')) { throw '测试控制值不在固定白名单。' }
    foreach ($n in @('control_file','confirmation_state','claimed_control','confirmation_screenshot')) { [void]$Session.DebugCleanupPending.Add($n) }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "p0-control-$($Control.nonce).json"; $remote = "/data/local/tmp/p0-control-$($Control.nonce).json"; $rmFailed = $false
    if (-not $Session.RemoteControlStaging.Contains($remote)) { $Session.RemoteControlStaging.Add($remote) }
    try {
        $Control | ConvertTo-Json -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
        $null = Invoke-P0DeviceCommand $Session @('push',$tmp,$remote) '上传测试控制文件'
        $null = Invoke-P0DeviceCommand $Session @('shell','run-as',$script:P0PackageName,'cp',$remote,'files/test-control.json') '武装监督式测试'
        $null = Invoke-P0DeviceCommand $Session @('shell','run-as',$script:P0PackageName,'chmod','600','files/test-control.json') '收紧测试控制权限'
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        try {
            if ((Invoke-P0DeviceCommand $Session @('shell','rm','-f',$remote) '清理控制中转文件' -AllowFailure).ExitCode -eq 0) {
                [void]$Session.RemoteControlStaging.Remove($remote)
                if ($Session.RemoteControlStaging.Count -eq 0) { [void]$Session.CleanupIssues.Remove('device_control_staging') }
            } else { $rmFailed = $true }
        } catch { $rmFailed = $true }
        if ($rmFailed -and -not $Session.CleanupIssues.Contains('device_control_staging')) { $Session.CleanupIssues.Add('device_control_staging') }
    }
    if ($rmFailed) { throw '清理控制中转文件失败。' }
}
function Get-P0ConfirmationState([Parameter(Mandatory)]$Session) {
    $r = Invoke-P0DeviceCommand $Session @('exec-out','run-as',$script:P0PackageName,'cat','files/test-confirmation-state.json') '读取确认状态' -AllowFailure
    if ($r.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($r.Stdout)) { return $null }
    try {
        $p = ConvertFrom-Json -InputObject $r.Stdout -NoEnumerate
        if ($null -eq $p -or $p.GetType() -ne [System.Management.Automation.PSCustomObject]) { return $null }
        return $p
    } catch { return $null }
}
function Save-P0PrivateEvidence([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string]$EvidenceFile, [Parameter(Mandatory)][string]$Destination) {
    if ($EvidenceFile -notmatch '^confirmation-[A-Za-z0-9._-]+\.png$') { throw '确认截图文件名无效。' }
    Invoke-P0External -FilePath $Session.AdbPath -Arguments @('-s',$Session.Serial,'exec-out','run-as',$script:P0PackageName,'cat',"cache/$EvidenceFile") -Destination $Destination -Operation '拉取确认截图'
    $bytes = [IO.File]::ReadAllBytes($Destination)
    if (-not (Test-P0PngEvidence -Bytes $bytes)) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue; throw '确认截图证据不是有效 PNG。' }
    $bytes = $null
}
function ConvertTo-P0AuditDay([string]$Text) {
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($Text, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    return $null
}
function Get-P0AuditCursor([Parameter(Mandatory)]$Session) {
    $dp = Invoke-P0DeviceCommand $Session @('shell','date','+%Y%m%d') '读取设备审计日期' -AllowFailure
    $day = $dp.Stdout.Trim(); if ($dp.ExitCode -ne 0 -or $null -eq (ConvertTo-P0AuditDay $day)) { throw '无法建立 gateway 审计游标：设备日期不可核定。' }
    $path = "files/audit/$day.jsonl"; $p = Invoke-P0DeviceCommand $Session @('exec-out','run-as',$script:P0PackageName,'wc','-l',$path) '读取 gateway 审计游标' -AllowFailure
    $count = 0L; $m = [regex]::Match([string]$p.Stdout, '\A[ \t]*([0-9]+)(?:[ \t]+' + [regex]::Escape($path) + ')?[ \t]*(?:\r?\n)?\z')
    if ($p.ExitCode -ne 0 -or -not $m.Success -or -not [int64]::TryParse($m.Groups[1].Value, [ref]$count) -or $count -eq [int64]::MaxValue) {
        throw '无法建立 gateway 审计游标：当天审计文件缺失、不可读或行数无效；先检查审计前置，不得假设为零。'
    }
    [pscustomobject]@{ Day = $day; Path = $path; LineCount = $count }
}
function Save-P0AuditIncrement([Parameter(Mandatory)]$Session, [Parameter(Mandatory)]$Cursor, [Parameter(Mandatory)][string]$Destination) {
    Invoke-P0External -FilePath $Session.AdbPath -Arguments @('-s',$Session.Serial,'exec-out','run-as',$script:P0PackageName,'tail','-n',"+$([int64]$Cursor.LineCount + 1)",[string]$Cursor.Path) -Destination $Destination -Operation '拉取本腿 gateway 审计增量'
    $dp = Invoke-P0DeviceCommand $Session @('shell','date','+%Y%m%d') '复核设备审计日期' -AllowFailure
    $today = $dp.Stdout.Trim(); $pt = ConvertTo-P0AuditDay $today; $pc = ConvertTo-P0AuditDay ([string]$Cursor.Day)
    if ($dp.ExitCode -ne 0 -or $null -eq $pt -or $null -eq $pc) { throw '审计结束日期无法核定；危险动作可能已执行，不得重试或换路。' }
    if ($today -ceq [string]$Cursor.Day) { return }
    if ($pt.Date -ne $pc.Date.AddDays(1)) { throw '审计日期跨度无法核定；危险动作可能已执行，不得重试或换路。' }
    $tail = Join-Path ([IO.Path]::GetTempPath()) ("p0-audit-rollover-" + [guid]::NewGuid().ToString('N') + '.jsonl')
    try {
        Invoke-P0External -FilePath $Session.AdbPath -Arguments @('-s',$Session.Serial,'exec-out','run-as',$script:P0PackageName,'tail','-n','+1',"files/audit/$today.jsonl") -Destination $tail -Operation '拉取跨零点后的 gateway 审计增量'
        $txt = Get-Content -LiteralPath $tail -Raw -Encoding utf8 -ErrorAction SilentlyContinue
        if (-not [string]::IsNullOrWhiteSpace($txt)) { Add-Content -LiteralPath $Destination -Value $txt -Encoding utf8 -NoNewline }
    } finally { Remove-Item -LiteralPath $tail -Force -ErrorAction SilentlyContinue }
}

# ---------- 清理与环境恢复 ----------

function Clear-P0DebugArtifacts([Parameter(Mandatory)]$Session, [switch]$BestEffort) {
    $issues = [Collections.Generic.List[string]]::new()
    foreach ($s in @(
        @('control_file', @('shell','run-as',$script:P0PackageName,'rm','-f','files/test-control.json')),
        @('confirmation_state', @('shell','run-as',$script:P0PackageName,'rm','-f','files/test-confirmation-state.json')),
        @('claimed_control', @('shell','run-as',$script:P0PackageName,'sh','-c',"'rm -f files/.test-control.claimed-*.json'")),
        @('confirmation_screenshot', @('shell','run-as',$script:P0PackageName,'sh','-c',"'rm -f cache/confirmation-*.png'"))
    )) {
        if (-not $Session.DebugCleanupPending.Contains($s[0])) { continue }
        try {
            if ((Invoke-P0DeviceCommand $Session $s[1] '清理监督式测试临时态' -AllowFailure).ExitCode -eq 0) { [void]$Session.DebugCleanupPending.Remove($s[0]) }
            else { $issues.Add("device_$($s[0])") }
        } catch { $issues.Add("device_$($s[0])") }
    }
    if ($issues.Count -gt 0 -and -not $BestEffort) { throw "监督式测试临时态清理失败：$($issues -join ',')" }
    return @($issues)
}
function Clear-P0RemoteControlStaging([Parameter(Mandatory)]$Session, [switch]$BestEffort) {
    $failed = $false
    foreach ($remote in @($Session.RemoteControlStaging)) {
        try { if ((Invoke-P0DeviceCommand $Session @('shell','rm','-f',$remote) '清理控制中转文件' -AllowFailure).ExitCode -eq 0) { [void]$Session.RemoteControlStaging.Remove($remote) } else { $failed = $true } } catch { $failed = $true }
    }
    if ($Session.RemoteControlStaging.Count -eq 0) { [void]$Session.CleanupIssues.Remove('device_control_staging') }
    if ($failed -and -not $BestEffort) { throw '控制中转文件清理失败。' }
    return @(if ($failed) { 'device_control_staging' })
}
function Clear-P0PrivateTemporaryFiles([Parameter(Mandatory)]$Session, [switch]$BestEffort) {
    $failed = $false
    foreach ($tmp in @($Session.PrivateTemporaryFiles)) {
        try { Remove-P0PrivateTemporaryFile -Path $tmp; if (Test-Path -LiteralPath $tmp) { throw 'remains' }; [void]$Session.PrivateTemporaryFiles.Remove($tmp) } catch { $failed = $true }
    }
    if ($Session.PrivateTemporaryFiles.Count -eq 0) { [void]$Session.CleanupIssues.Remove('private_config_temp'); [void]$Session.CleanupIssues.Remove('private_restore_temp') }
    if ($failed -and -not $BestEffort) { throw '私密临时文件清理失败。' }
    return @(if ($failed) { 'private_config_temp' })
}
function Restore-P0Config([Parameter(Mandatory)]$Session) {
    if (-not $Session.ConfigRestorePending) { return }
    if ($Session.ConfigExisted) {
        Write-P0PrivateAtomicFile $Session $Session.ConfigPath "$($Session.ConfigPath).restore-$([guid]::NewGuid().ToString('N')).tmp" `
            { param($p) [IO.File]::WriteAllBytes($p, $Session.OriginalConfig) } 'private_restore_temp' '私密配置恢复失败。'
    } elseif (Test-Path -LiteralPath $Session.ConfigPath) { Remove-Item -LiteralPath $Session.ConfigPath -Force -ErrorAction Stop }
    $Session.ConfigRestorePending = $false; $Session.OriginalConfig = $null; [void]$Session.CleanupIssues.Remove('private_restore_temp')
}
function Stop-P0DeviceProvision([Parameter(Mandatory)]$Session, [int]$A11yRestoreSettleMs = 400, [int]$A11yRestoreAttempts = 3) {
    $errors = [Collections.Generic.List[string]]::new()
    $addErr = { param([string]$e) if ($e -and -not $errors.Contains($e)) { $errors.Add($e) } }
    foreach ($i in @($Session.CleanupIssues)) { & $addErr $i }
    try { foreach ($i in @(Clear-P0DebugArtifacts -Session $Session -BestEffort)) { & $addErr $i } } catch { & $addErr 'device_debug_artifacts' }
    try { foreach ($i in @(Clear-P0RemoteControlStaging -Session $Session -BestEffort)) { & $addErr $i } } catch { & $addErr 'device_control_staging' }
    $imeRestored = $false
    if (-not [string]::IsNullOrWhiteSpace($Session.OriginalIme) -and $Session.OriginalIme -ne 'null') {
        try { if ((Invoke-P0DeviceCommand $Session @('shell','ime','set',$Session.OriginalIme) '恢复原输入法' -AllowFailure).ExitCode -eq 0) { $Session.OriginalIme = ''; $imeRestored = $true } else { & $addErr 'restore_ime' } } catch { & $addErr 'restore_ime' }
    }
    $origSvc = Get-P0OptionalProperty $Session 'OriginalAccessibilityServices'
    if ($null -ne $origSvc -and [bool](Get-P0OptionalProperty $Session 'AccessibilityRestorePending')) {
        $targetSvc = ([string]$origSvc).Trim(); $cleared = ($targetSvc -ceq 'null' -or $targetSvc -eq '')
        $origEn = Get-P0OptionalProperty $Session 'OriginalAccessibilityEnabled'; $targetEn = if ($null -ne $origEn -and $origEn -in @('0','1')) { [string]$origEn } else { $null }
        $checkA11y = {
            $sp = Invoke-P0DeviceCommand $Session @('shell','settings','get','secure','enabled_accessibility_services') '核对无障碍服务列表' -AllowFailure
            if ($sp.ExitCode -ne 0) { return [pscustomobject]@{ Ok = $false; ReadOk = $false; SvcOk = $false; EnOk = $false } }
            $cur = $sp.Stdout.Trim(); $sOk = if ($cleared) { $cur -ceq 'null' -or $cur -eq '' } else { $cur -ceq $targetSvc }; $eOk = $true
            if ($null -ne $targetEn) { $ep = Invoke-P0DeviceCommand $Session @('shell','settings','get','secure','accessibility_enabled') '核对无障碍总开关' -AllowFailure; $eOk = ($ep.ExitCode -eq 0 -and $ep.Stdout.Trim() -ceq $targetEn) }
            return [pscustomobject]@{ Ok = ($sOk -and $eOk); ReadOk = $true; SvcOk = $sOk; EnOk = $eOk }
        }
        $a11yOk = $false
        try {
            if ($imeRestored -and $A11yRestoreSettleMs -gt 0) { Start-Sleep -Milliseconds $A11yRestoreSettleMs }
            for ($attempt = 1; $attempt -le [Math]::Max(1, $A11yRestoreAttempts); $attempt++) {
                $st = & $checkA11y; if ($st.Ok) { $a11yOk = $true; break }
                if (-not $st.ReadOk) { if ($attempt -lt $A11yRestoreAttempts -and $A11yRestoreSettleMs -gt 0) { Start-Sleep -Milliseconds $A11yRestoreSettleMs }; continue }
                $wOk = $true
                if (-not $st.SvcOk) {
                    $wa = if ($cleared) { @('shell','settings','delete','secure','enabled_accessibility_services') } else { @('shell','settings','put','secure','enabled_accessibility_services',$targetSvc) }
                    if ((Invoke-P0DeviceCommand $Session $wa '恢复无障碍服务列表基线' -AllowFailure).ExitCode -ne 0) { $wOk = $false }
                }
                if ($wOk -and $null -ne $targetEn -and -not $st.EnOk -and (Invoke-P0DeviceCommand $Session @('shell','settings','put','secure','accessibility_enabled',$targetEn) '恢复无障碍总开关基线' -AllowFailure).ExitCode -ne 0) { $wOk = $false }
                if ($A11yRestoreSettleMs -gt 0) { Start-Sleep -Milliseconds $A11yRestoreSettleMs }
            }
            if (-not $a11yOk -and (& $checkA11y).Ok) { $a11yOk = $true }
        } catch { $a11yOk = $false }
        if ($a11yOk) { $Session.AccessibilityRestorePending = $false } else { & $addErr 'restore_accessibility_services' }
    }
    if ($Session.PortForwarded) {
        try { if ((Invoke-P0DeviceCommand $Session @('forward','--remove',"tcp:$script:P0Port") '移除 gateway 端口转发' -AllowFailure).ExitCode -eq 0) { $Session.PortForwarded = $false } else { & $addErr 'remove_port_forward' } } catch { & $addErr 'remove_port_forward' }
    }
    for ($pass = 1; $pass -le 2; $pass++) {
        $rf = $false
        try { Restore-P0Config -Session $Session } catch { $rf = $true; & $addErr 'restore_private_config' }
        try { foreach ($i in @(Clear-P0PrivateTemporaryFiles -Session $Session -BestEffort)) { & $addErr $i } } catch { & $addErr 'private_config_temp' }
        if (-not $rf) { break }
    }
    foreach ($i in @($Session.CleanupIssues)) { & $addErr $i }
    return @($errors | Select-Object -Unique)
}
