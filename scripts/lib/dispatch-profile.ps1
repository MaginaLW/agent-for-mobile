#Requires -Version 7

function Get-ExecutorProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('gateway')][string]$Executor,
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)][string]$ScriptsRoot
    )
    [pscustomobject]@{
        Name = 'gateway'; McpConfigPath = Join-Path $RepoRoot 'configs\gateway-mcp.json'
        PreamblePath = Join-Path $ScriptsRoot 'prompts\gateway-executor-preamble.md'
        AllowedTools = 'mcp__gateway'; RequiresGatewayConfig = $true; RequiresPortForward = $true
    }
}

function Get-GatewayDevicePort { return 8848 }
function Get-GatewayPreflightPort { return 8848 }

$script:GatewayWirelessEndpointRegex = '(?<![0-9.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}:\d{1,5}(?!\d)'
$script:GatewayFullA11yComponent = 'dev.magina.gateway/dev.magina.gateway.a11y.GatewayA11yService'
$script:GatewayShortA11yComponent = 'dev.magina.gateway/.a11y.GatewayA11yService'

function ConvertTo-GatewayRedactedEndpointText {
    param([AllowNull()][AllowEmptyString()][string]$Text = '')
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return [regex]::Replace($Text, $script:GatewayWirelessEndpointRegex, '<wireless-endpoint>')
}

function ConvertTo-CommonDesensitizedText {
    param([AllowNull()][AllowEmptyString()][string]$Text = '', [int]$MaxLength = 0)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $clean = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    $clean = [regex]::Replace($clean, '(?i)\bBearer\s+[A-Za-z0-9._\-+/=]{8,}', 'Bearer <redacted>')
    $clean = [regex]::Replace($clean, '(?<![0-9A-Za-z_])[0-9a-fA-F]{32}(?![0-9A-Za-z_])', '<redacted-hex>')
    $clean = [regex]::Replace($clean, '(?i)(?<![A-Za-z0-9_])[A-Z]:[\\/][^\s"''<>|)\]]+', '<local-path>')
    $clean = [regex]::Replace($clean, '(?<![A-Za-z0-9_])/(?:Users|home)/[^\s"''<>|)\]]+', '<local-path>')
    $clean = [regex]::Replace($clean, '(?<!\d)1[3-9]\d{9}(?!\d)', '1**********')
    $clean = [regex]::Replace($clean, '(验证码[^\d]{0,6})\d{4,8}', '$1******')
    $clean = $clean.Trim()
    if ($MaxLength -gt 0 -and $clean.Length -gt $MaxLength) {
        $clean = $clean.Substring(0, $MaxLength).TrimEnd() + '...(truncated)'
    }
    return $clean
}

function Get-ObjectPropString {
    param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Object) { return '' }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return '' }
    return [string]$prop.Value
}

function Read-DispatchLedgerRows {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try { return @(Import-Csv -LiteralPath $Path -Encoding utf8) } catch { return @() }
}

function Get-DispatchStdoutObservation {
    param([AllowEmptyCollection()][string[]]$Lines = @(), [int]$MaxLines = 3)
    $list = [Collections.Generic.List[string]]::new()
    $capturing = $false
    foreach ($line in @($Lines)) {
        $text = [string]$line
        if (-not $capturing) {
            if ($text -match '^\s*[*_`]{0,3}(?:关键观察|待处理前置条件)[：:]\s*(.*)$') {
                $capturing = $true
                $first = $Matches[1].Trim()
                if ($first) { $list.Add($first) }
            }
            continue
        }
        $trimmed = $text.Trim()
        if (-not $trimmed -or $trimmed -match '^(?:note:|fail_reason:|trace:|health_snapshot:|>>>|─────|结果[：:]|剩余步骤[：:]|原因[：:]|屏幕现状[：:])') { break }
        $list.Add($trimmed)
        if ($list.Count -ge $MaxLines) { break }
    }
    if ($list.Count -eq 0) {
        foreach ($line in @($Lines)) {
            $t = ([string]$line).Trim()
            if ($t -match '^(?:预检失败|横屏就位预检失败)[：:]\s*(.+)$') { $list.Add($Matches[1].Trim()); break }
        }
    }
    return ($list -join ' ; ')
}

function Assert-GatewayValidSerial {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Serial)
    if ([string]::IsNullOrWhiteSpace($Serial)) { throw '设备序列号（-Serial）不能为空或空白。' }
    if ($Serial -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z' -or $Serial.Contains('..', [StringComparison]::Ordinal)) {
        throw '设备序列号（-Serial）格式非法。'
    }
    return $Serial
}

function Assert-GatewayLocalAdbServer {
    [CmdletBinding()]
    param()
    $adbSocket = [Environment]::GetEnvironmentVariable('ADB_SERVER_SOCKET', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrEmpty($adbSocket)) {
        if ($adbSocket -cnotmatch '\Atcp:(?:127\.0\.0\.1|localhost):(?<port>[0-9]+)\z') {
            throw 'ADB_SERVER_SOCKET 指向非本地回环地址，已 fail-closed 拒绝。'
        }
        $p = 0
        if (-not [int]::TryParse($Matches['port'], [ref]$p) -or $p -lt 1 -or $p -gt 65535) {
            throw 'ADB_SERVER_SOCKET 端口无效，已 fail-closed 拒绝。'
        }
    }
    $adbAddr = [Environment]::GetEnvironmentVariable('ANDROID_ADB_SERVER_ADDRESS', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrEmpty($adbAddr) -and $adbAddr -cne '127.0.0.1' -and $adbAddr -cne 'localhost') {
        throw 'ANDROID_ADB_SERVER_ADDRESS 指向非本地回环地址，已 fail-closed 拒绝。'
    }
}

function Get-GatewayTransportType {
    param([AllowNull()][AllowEmptyString()][string]$Serial = '')
    if ([string]::IsNullOrWhiteSpace($Serial)) { return 'default' }
    if ($Serial -cmatch "\A$($script:GatewayWirelessEndpointRegex)\z" -or
        $Serial.Contains('._adb-tls-connect._tcp', [StringComparison]::OrdinalIgnoreCase)) { return 'wireless' }
    return 'usb'
}

function Invoke-GatewayAdbCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [Parameter(Mandatory)][string[]]$Arguments
    )
    $cmdArgs = [Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Serial)) {
        $cmdArgs.Add('-s'); $cmdArgs.Add((Assert-GatewayValidSerial -Serial $Serial))
    }
    foreach ($a in $Arguments) { $cmdArgs.Add($a) }

    $stdoutLines = [Collections.Generic.List[string]]::new()
    $stderrLines = [Collections.Generic.List[string]]::new()
    $global:LASTEXITCODE = 0
    $PSNativeCommandUseErrorActionPreference = $false
    $ErrorActionPreference = 'Continue'
    $raw = @(); $exitCode = 0
    try {
        $raw = @(& $AdbCommand @cmdArgs 2>&1)
        $exitCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    }
    catch {
        if (-not [string]::IsNullOrWhiteSpace($_.Exception.Message)) { $stderrLines.Add($_.Exception.Message) }
        $exitCode = if ($LASTEXITCODE -is [int] -and $LASTEXITCODE -ne 0) { [int]$LASTEXITCODE } else { 127 }
    }
    foreach ($item in $raw) {
        if ($item -is [Management.Automation.ErrorRecord]) { $stderrLines.Add("$($item.ToString())") }
        else { $stdoutLines.Add("$item") }
    }
    $outArr = @($stdoutLines.ToArray()); $errArr = @($stderrLines.ToArray())
    return [pscustomobject]@{
        ExitCode = $exitCode; StdoutLines = $outArr; StderrLines = $errArr
        Stdout = ($outArr -join "`n"); Stderr = ($errArr -join "`n"); Combined = (@($outArr + $errArr) -join "`n")
    }
}

function Resolve-GatewayAdbDeviceTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial
    )
    $makeRes = { param($ok,$status,$ser,$devs,$msg) [pscustomobject]@{ Ok=$ok; Status=$status; Serial=$ser; Devices=$devs; Message=$msg } }
    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) { $HasExplicitSerial = $true }
    $explicitMode = $HasExplicitSerial -or (-not [string]::IsNullOrEmpty($Serial))
    if ($explicitMode) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
    if (-not (Get-Command $AdbCommand -ErrorAction SilentlyContinue)) { return & $makeRes $false 'adb_missing' '' @() 'adb 不在 PATH' }

    if ($explicitMode) {
        $stateRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('get-state')
        $eff = @($stateRes.StdoutLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' } | ForEach-Object { $_.Trim() })
        $devState = if ($eff.Count -gt 0) { [string]$eff[-1] } else { '' }
        if ($stateRes.ExitCode -eq 0 -and $devState -ceq 'device') { return & $makeRes $true 'ok' $Serial @($Serial) '' }
        $diag = if ($devState -cin @('offline','unauthorized','recovery','sideload','authorizing','connecting')) { $devState }
            elseif ($stateRes.Combined -match '(?i)(unauthorized|offline|not found)') { $Matches[1].ToLowerInvariant() }
            elseif (-not [string]::IsNullOrWhiteSpace($devState)) { $devState }
            else {
                $tail = @($stateRes.StderrLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' }) | Select-Object -Last 1
                if ($tail) { ConvertTo-GatewayRedactedEndpointText -Text $tail.Trim() } else { "exit-$($stateRes.ExitCode)" }
            }
        return & $makeRes $false 'device_unavailable' '' @() "无已授权设备（serial=$(ConvertTo-GatewayRedactedEndpointText -Text $Serial)，adb get-state → $diag）"
    }

    $devicesRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Arguments @('devices')
    $headerIdx = -1
    for ($i = 0; $i -lt $devicesRes.StdoutLines.Count; $i++) {
        if (([string]$devicesRes.StdoutLines[$i]).Trim() -ceq 'List of devices attached') { $headerIdx = $i; break }
    }
    if ($devicesRes.ExitCode -ne 0 -or $headerIdx -lt 0) {
        return & $makeRes $false 'device_unavailable' '' @() "adb devices 查询失败或输出缺少 List of devices attached（exit=$($devicesRes.ExitCode)），已 fail-closed 中止。"
    }

    $online = [Collections.Generic.List[string]]::new()
    $others = [Collections.Generic.List[string]]::new()
    for ($i = $headerIdx + 1; $i -lt $devicesRes.StdoutLines.Count; $i++) {
        $rawLine = [string]$devicesRes.StdoutLines[$i]
        if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine -match '^\*\s*daemon\b') { continue }
        if ($rawLine.Trim() -match '^([^\s]+)\s+([^\s]+)$') {
            if ([string]$Matches[2] -ceq 'device') { $online.Add([string]$Matches[1]) }
            else { $others.Add("$(ConvertTo-GatewayRedactedEndpointText -Text ([string]$Matches[1]))($($Matches[2]))") }
        }
    }
    if ($online.Count -ge 2) {
        $safeList = (@($online.ToArray() | ForEach-Object { ConvertTo-GatewayRedactedEndpointText -Text $_ }) -join ', ')
        return & $makeRes $false 'multiple_devices' '' @($online.ToArray()) "检测到 $($online.Count) 台在线 adb 设备（$safeList），请显式传入 -Serial 指定唯一目标设备。"
    }
    if ($online.Count -eq 0) {
        $detail = if ($others.Count -gt 0) { "；已发现非就绪条目：$($others -join ', ')" } else { '' }
        return & $makeRes $false 'device_unavailable' '' @() "无已授权在线设备（adb devices 在线数=0${detail}）"
    }
    $resolved = Assert-GatewayValidSerial -Serial $online[0]
    return & $makeRes $true 'ok' $resolved @($resolved) ''
}

function Get-GatewayLogicalDeviceIdentity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$AdbCommand, [AllowEmptyString()][string]$Serial = '', [AllowEmptyString()][string]$DeviceModel = '')
    $transport = Get-GatewayTransportType -Serial $Serial
    $hw = ''
    foreach ($cmd in @(@('shell','getprop','ro.serialno'), @('get-serialno'))) {
        $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments $cmd
        if ($res.ExitCode -eq 0) {
            $cand = @($res.StdoutLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^\*\s*daemon\b' }) | Select-Object -Last 1
            if ($null -ne $cand) { $hw = ([string]$cand).Trim() }
        }
        if (-not [string]::IsNullOrWhiteSpace($hw) -and $hw -cne 'unknown') { break }
    }
    if ([string]::IsNullOrWhiteSpace($hw) -or (Get-GatewayTransportType -Serial $hw) -ceq 'wireless') { $hw = 'unknown' }
    $modelClean = if ([string]::IsNullOrWhiteSpace($DeviceModel)) { '' } else { $DeviceModel.Trim() }
    $suffix = if ($modelClean) { "($modelClean; transport=$transport)" } else { "(transport=$transport)" }
    return [pscustomobject]@{
        HardwareSerial = $hw; TransportType = $transport; DeviceModel = $modelClean; LogicalDeviceId = "$hw $suffix"
    }
}

function Get-GatewayConfigProblem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return 'gateway MCP 私密配置不存在。请从 example 复制后填写手机生成的 token。'
    }
    try { $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return 'gateway MCP 私密配置不是有效 JSON。' }
    $gw = $config.mcpServers.gateway
    if ($null -eq $gw) { return 'gateway MCP 私密配置缺少 mcpServers.gateway。' }
    if ([string]$gw.type -cne 'http') { return 'gateway MCP 私密配置的 type 必须为 http。' }
    if ([string]$gw.url -cne 'http://127.0.0.1:8848/mcp') { return 'gateway MCP 私密配置的 URL 必须为本机 127.0.0.1:8848/mcp。' }
    $auth = [string]$gw.headers.Authorization
    if ([string]::IsNullOrWhiteSpace($auth) -or $auth -notmatch '(?i)^Bearer\s+([^\s]+)$') {
        return 'gateway MCP 私密配置缺少有效的 Bearer token。'
    }
    if ([string]::IsNullOrWhiteSpace($Matches[1]) -or $Matches[1] -ieq '<GATEWAY_TOKEN>') {
        return 'gateway MCP 私密配置仍是 token 占位符。'
    }
    return $null
}

function Get-GatewayConfigToken {
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (Get-GatewayConfigProblem -ConfigPath $ConfigPath) { return $null }
    try {
        $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ([string]$cfg.mcpServers.gateway.headers.Authorization -match '(?i)^Bearer\s+([^\s]+)$') { return $Matches[1] }
    } catch {}
    return $null
}

function Set-GatewayConfigTokenFile {
    param([Parameter(Mandatory)][string]$ConfigPath, [Parameter(Mandatory)][string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token) -or $Token -notmatch '^[A-Za-z0-9._-]{8,256}$') { return $false }
    $dir = Split-Path -Parent $ConfigPath
    if (-not [string]::IsNullOrWhiteSpace($dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = Join-Path $dir ('.gateway-mcp.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $payload = [ordered]@{
        mcpServers = [ordered]@{
            gateway = [ordered]@{
                type = 'http'; url = 'http://127.0.0.1:8848/mcp'; timeout = 420000
                headers = [ordered]@{ Authorization = "Bearer $Token" }
            }
        }
    } | ConvertTo-Json -Depth 5
    try {
        Set-Content -LiteralPath $tmp -Value $payload -Encoding utf8 -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force -ErrorAction Stop
        return $true
    }
    catch { return $false }
    finally {
        $payload = $null
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Read-GatewayDeviceTokenViaRunAs {
    param([Parameter(Mandatory)][string]$AdbCommand, [AllowEmptyString()][string]$Serial = '')
    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('exec-out','run-as','dev.magina.gateway','cat','shared_prefs/gateway.xml')
    if ($res.ExitCode -ne 0 -or $res.StdoutLines.Count -eq 0) { return $null }
    $text = $res.Stdout
    try {
        $m = [regex]::Match($text, '<string\s+name=["'']token["'']\s*>([^<\s]+)</string>')
        if ($m.Success -and [string]$m.Groups[1].Value -match '^[A-Za-z0-9._-]{8,256}$') { return [string]$m.Groups[1].Value }
        return $null
    } finally { $text = $null }
}

function Get-GatewayForegroundServiceState {
    param([Parameter(Mandatory)][string]$AdbCommand, [AllowEmptyString()][string]$Serial = '')
    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('shell','dumpsys','activity','services','dev.magina.gateway/.GatewayService')
    if ($res.ExitCode -ne 0) { return 'unknown' }
    if ($res.Combined -match 'ServiceRecord\{[^\r\n]*dev\.magina\.gateway/\.GatewayService(?:\s+[^\r\n}]*)?\}' -and
        $res.Combined -match '(?i)\b(?:isForeground|foreground)\s*[=:]\s*true\b') { return 'foreground' }
    if ($res.Combined -notmatch 'ServiceRecord\{' -and $res.Combined -match '(?m)^\s*\(nothing\)\s*$') { return 'absent' }
    return 'unknown'
}

function New-GatewayLocalHttpClient {
    param([int]$TimeoutSec = 3)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false; $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    return $client
}

function Wait-GatewayHealthEndpoint {
    param([Parameter(Mandatory)][int]$Port, [int]$TimeoutSec = 5)
    $client = New-GatewayLocalHttpClient -TimeoutSec 2
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
        while ($true) {
            $resp = $null
            try {
                $resp = $client.GetAsync("http://127.0.0.1:$Port/health").GetAwaiter().GetResult()
                if ($resp.IsSuccessStatusCode -and $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult().Trim() -ceq 'ok') { return $true }
            } catch {}
            finally { if ($null -ne $resp) { $resp.Dispose() } }
            if ([DateTime]::UtcNow -ge $deadline) { return $false }
            Start-Sleep -Milliseconds 250
        }
    } finally { $client.Dispose() }
}

function Invoke-GatewayDeviceInfoCall {
    param([Parameter(Mandatory)][int]$Port, [Parameter(Mandatory)][string]$Token)
    $fail = { param($p,$u=$false) [pscustomobject]@{ Ok=$false; Unauthorized=$u; Problem=$p; Caps=@(); Model='' } }
    $client = New-GatewayLocalHttpClient -TimeoutSec 5; $req = $null; $resp = $null
    try {
        $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "http://127.0.0.1:$Port/mcp")
        $req.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Token)
        [void]$req.Headers.TryAddWithoutValidation('MCP-Protocol-Version', '2025-03-26')
        $req.Content = [Net.Http.StringContent]::new('{"jsonrpc":"2.0","id":"dispatch-preflight","method":"tools/call","params":{"name":"device_info","arguments":{}}}', [Text.Encoding]::UTF8, 'application/json')
        $resp = $client.Send($req)
        $code = [int]$resp.StatusCode
        if ($code -eq 401) { return & $fail 'gateway Bearer token 鉴权失败（HTTP 401）。' $true }
        if (-not $resp.IsSuccessStatusCode) { return & $fail "gateway MCP /mcp 返回 HTTP $code。" }
        $rpc = ConvertFrom-Json -InputObject ($resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()) -Depth 20 -ErrorAction Stop
        $content = @($rpc.result.content)
        if ($content.Count -lt 1 -or [string]::IsNullOrWhiteSpace([string]$content[0].text)) { return & $fail 'gateway device_info 响应缺少结构化正文。' }
        $envObj = ConvertFrom-Json -InputObject ([string]$content[0].text) -Depth 20 -ErrorAction Stop
        if ($envObj.ok -ne $true) { return & $fail 'gateway device_info 返回 ok=false。' }
        $data = if ($null -ne $envObj.PSObject.Properties['data']) { $envObj.PSObject.Properties['data'].Value } else { $null }
        $caps = @(); $model = ''
        if ($null -ne $data) {
            if ($null -ne $data.PSObject.Properties['caps'] -and $null -ne $data.caps) { $caps = @($data.caps | ForEach-Object { [string]$_ }) }
            $model = Get-ObjectPropString -Object $data -Name 'model'
        }
        return [pscustomobject]@{ Ok=$true; Unauthorized=$false; Problem=$null; Caps=$caps; Model=$model }
    }
    catch { return & $fail 'gateway MCP device_info 调用失败。' }
    finally {
        if ($null -ne $resp) { $resp.Dispose() }
        if ($null -ne $req) { $req.Dispose() }
        $client.Dispose()
    }
}

function ConvertFrom-AccessibilityServiceList {
    param([AllowNull()]$Raw = $null)
    if ($null -eq $Raw) { return [pscustomobject]@{ Raw=$null; Normalized=''; LeadingColon=$false; Members=@() } }
    $trimmed = ([string]$Raw).Trim()
    if ($trimmed -ceq 'null' -or [string]::IsNullOrEmpty($trimmed)) {
        return [pscustomobject]@{ Raw=''; Normalized=''; LeadingColon=$false; Members=@() }
    }
    $leading = $trimmed.StartsWith(':')
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $members = [Collections.Generic.List[string]]::new()
    foreach ($p in @($trimmed -split ':')) {
        $item = $p.Trim()
        if (-not [string]::IsNullOrWhiteSpace($item) -and $seen.Add($item)) { $members.Add($item) }
    }
    $norm = if ($members.Count -eq 0) { '' } elseif ($leading) { ':' + ($members -join ':') } else { $members -join ':' }
    return [pscustomobject]@{ Raw=$trimmed; Normalized=$norm; LeadingColon=$leading; Members=@($members.ToArray()) }
}

function Merge-AccessibilityServiceList {
    param(
        [AllowNull()]$BaselineRaw = $null,
        [AllowEmptyCollection()][string[]]$ObservedNonGateway = @(),
        [switch]$IncludeGateway,
        [string]$GatewayFullComponent = $script:GatewayFullA11yComponent,
        [string]$GatewayShortComponent = $script:GatewayShortA11yComponent
    )
    $base = ConvertFrom-AccessibilityServiceList -Raw $BaselineRaw
    $isGw = { param($x) $x -ceq $GatewayFullComponent -or $x -ceq $GatewayShortComponent }
    $baseNonGw = @($base.Members | Where-Object { -not (& $isGw $_) })
    $baseHasGw = @($base.Members | Where-Object { & $isGw $_ }).Count -gt 0
    $merged = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in @($baseNonGw + @($ObservedNonGateway))) {
        if (-not [string]::IsNullOrWhiteSpace($item) -and -not (& $isGw $item) -and $seen.Add($item)) { $merged.Add($item) }
    }
    if ($IncludeGateway -and $baseHasGw -and $merged.Count -eq $baseNonGw.Count -and -not [string]::IsNullOrEmpty($base.Raw)) {
        $same = $true
        for ($i = 0; $i -lt $baseNonGw.Count; $i++) { if ($merged[$i] -cne $baseNonGw[$i]) { $same = $false; break } }
        if ($same) { return $base.Raw }
    }
    if ($IncludeGateway) { $merged.Add($GatewayFullComponent) }
    if ($merged.Count -eq 0) { return '' }
    return $(if ($base.LeadingColon) { ':' + ($merged -join ':') } else { $merged -join ':' })
}

function Invoke-GatewaySettingsCommand {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [switch]$UserZero,
        [Parameter(Mandatory)][string[]]$SettingsArgs
    )
    $cmd = [Collections.Generic.List[string]]::new()
    $cmd.Add('shell'); $cmd.Add('settings')
    if ($UserZero) { $cmd.Add('--user'); $cmd.Add('0') }
    foreach ($a in $SettingsArgs) { $cmd.Add($a) }
    $res = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments $cmd.ToArray()
    return [pscustomobject]@{ ExitCode = $res.ExitCode; Stdout = $res.Combined.Trim() }
}

function Restore-AccessibilityServicesBaseline {
    param(
        [Parameter(Mandatory)][string]$AdbCommand,
        [AllowEmptyString()][string]$Serial = '',
        [AllowNull()]$TargetServicesRaw = $null,
        [AllowNull()]$TargetEnabled = $null,
        [switch]$UserZero,
        [int]$SettleDelayMs = 500,
        [int]$MaxAttempts = 3
    )
    if ($null -eq $TargetServicesRaw) { return [pscustomobject]@{ Restored=$false; Verified=$true; Reason='no-baseline' } }
    $targetNorm = ([string]$TargetServicesRaw).Trim()
    $targetCleared = ($targetNorm -ceq 'null' -or [string]::IsNullOrEmpty($targetNorm))
    $targetEn = if ($null -eq $TargetEnabled) { $null } else { ([string]$TargetEnabled).Trim() }
    $validEn = ($null -ne $targetEn -and $targetEn -cin @('0','1'))
    if ($MaxAttempts -lt 1) { $MaxAttempts = 1 }
    $didWrite = $false

    $checkMatch = {
        $rSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero -SettingsArgs @('get','secure','enabled_accessibility_services')
        if ($rSvc.ExitCode -ne 0) { return @{ ReadOk=$false; SvcOk=$false; EnOk=$false } }
        $cCleared = ($rSvc.Stdout -ceq 'null' -or [string]::IsNullOrEmpty($rSvc.Stdout))
        $svcOk = if ($targetCleared) { $cCleared } else { $rSvc.Stdout -ceq $targetNorm }
        $enOk = $true
        if ($validEn) {
            $rEn = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero -SettingsArgs @('get','secure','accessibility_enabled')
            $enOk = ($rEn.ExitCode -eq 0 -and $rEn.Stdout -ceq $targetEn)
        }
        return @{ ReadOk=$true; SvcOk=$svcOk; EnOk=$enOk }
    }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $st = & $checkMatch
        if (-not $st.ReadOk) {
            if ($attempt -lt $MaxAttempts) { if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }; continue }
            return [pscustomobject]@{ Restored=$didWrite; Verified=$false; Reason='read-services-failed' }
        }
        if ($st.SvcOk -and $st.EnOk) {
            return [pscustomobject]@{ Restored=$didWrite; Verified=$true; Reason=$(if ($didWrite) { 'restored' } else { 'already-matched' }) }
        }
        if (-not $st.SvcOk) {
            $sArgs = if ($targetCleared) { @('delete','secure','enabled_accessibility_services') } else { @('put','secure','enabled_accessibility_services',$targetNorm) }
            $wSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero -SettingsArgs $sArgs
            if ($wSvc.ExitCode -ne 0) {
                if ($attempt -lt $MaxAttempts) { if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }; continue }
                return [pscustomobject]@{ Restored=$didWrite; Verified=$false; Reason='write-services-failed' }
            }
            $didWrite = $true
        }
        if ($validEn -and -not $st.EnOk) {
            $wEn = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -UserZero:$UserZero -SettingsArgs @('put','secure','accessibility_enabled',$targetEn)
            if ($wEn.ExitCode -ne 0) {
                if ($attempt -lt $MaxAttempts) { if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }; continue }
                return [pscustomobject]@{ Restored=$didWrite; Verified=$false; Reason='write-enabled-failed' }
            }
            $didWrite = $true
        }
        if ($SettleDelayMs -gt 0) { Start-Sleep -Milliseconds $SettleDelayMs }
    }
    $final = & $checkMatch
    if ($final.ReadOk -and $final.SvcOk -and $final.EnOk) { return [pscustomobject]@{ Restored=$didWrite; Verified=$true; Reason='restored' } }
    return [pscustomobject]@{ Restored=$didWrite; Verified=$false; Reason='drift-persisted' }
}

function Invoke-GatewayBoundedAccessibilityRebind {
    param([Parameter(Mandatory)][string]$AdbCommand, [AllowEmptyString()][string]$Serial = '', [int]$RebindPauseMs = 300)
    $act = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $Serial -Arguments @('shell','dumpsys','activity','activities')
    if ($act.ExitCode -eq 0 -and $act.Combined -match '(?m)(?:topResumedActivity|mResumedActivity)\s*[:=][^\r\n]*\bcom\.android\.settings/') {
        return 'gateway_a11y_not_ready：当前前台为系统设置（com.android.settings），为避开安全中心监控不自动重绑，请先退回桌面或目标 App 后重试。'
    }
    if ($act.ExitCode -ne 0 -or $act.Combined -notmatch '(?:topResumedActivity|mResumedActivity)\s*[:=]\s*ActivityRecord\{[^}\r\n]*\bu\d+\s+[\w.]+/') {
        return 'gateway_a11y_not_ready：无法确认当前前台应用，已停止预检。'
    }
    $full = $script:GatewayFullA11yComponent; $short = $script:GatewayShortA11yComponent
    $curRead = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('get','secure','enabled_accessibility_services')
    if ($curRead.ExitCode -ne 0) { return 'gateway_a11y_not_ready：无法读取 enabled_accessibility_services 进行无障碍重绑。' }
    $pre = ConvertFrom-AccessibilityServiceList -Raw $curRead.Stdout
    $preNonGw = @($pre.Members | Where-Object { $_ -cne $full -and $_ -cne $short })
    $rollback = {
        $rbArgs = if ([string]::IsNullOrEmpty($pre.Raw)) { @('delete','secure','enabled_accessibility_services') } else { @('put','secure','enabled_accessibility_services',$pre.Raw) }
        [void](Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs $rbArgs)
    }
    $resetArgs = if ($preNonGw.Count -gt 0) {
        $v = if ($pre.LeadingColon) { ':' + ($preNonGw -join ':') } else { $preNonGw -join ':' }
        @('put','secure','enabled_accessibility_services',$v)
    } else { @('delete','secure','enabled_accessibility_services') }
    if ((Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs $resetArgs).ExitCode -ne 0) {
        return 'gateway_a11y_not_ready：重置 enabled_accessibility_services 失败。'
    }
    if ($RebindPauseMs -gt 0) { Start-Sleep -Milliseconds $RebindPauseMs }

    $obs = @()
    $post = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('get','secure','enabled_accessibility_services')
    if ($post.ExitCode -eq 0) {
        $obs = @((ConvertFrom-AccessibilityServiceList -Raw $post.Stdout).Members | Where-Object { $_ -cne $full -and $_ -cne $short })
    }
    $target = Merge-AccessibilityServiceList -BaselineRaw $pre.Raw -ObservedNonGateway $obs -IncludeGateway -GatewayFullComponent $full -GatewayShortComponent $short
    if ((Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('put','secure','enabled_accessibility_services',$target)).ExitCode -ne 0) {
        & $rollback; return 'gateway_a11y_not_ready：重新写入 enabled_accessibility_services 失败。'
    }
    if ((Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $Serial -SettingsArgs @('put','secure','accessibility_enabled','1')).ExitCode -ne 0) {
        & $rollback; return 'gateway_a11y_not_ready：启用 accessibility_enabled 失败。'
    }
    return $null
}

function Stop-GatewayPreflightOwnedResources {
    [CmdletBinding()]
    param([AllowNull()]$State, [string]$AdbCommand = 'adb', [int]$A11yRestoreSettleMs = -1, [int]$A11yRestoreMaxAttempts = -1)
    if ($null -eq $State) { return }
    $ser = (Get-ObjectPropString -Object $State -Name 'Serial').Trim()
    if ($State.StartedService) {
        $stop = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $ser -Arguments @('shell','am','stopservice','-n','dev.magina.gateway/.GatewayService')
        if ($stop.ExitCode -ne 0 -and $stop.Combined -notmatch '(?i)Service stopped') {
            $svc = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $ser
            if ($svc -eq 'foreground') {
                $rStop = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $ser -Arguments @('shell','run-as','dev.magina.gateway','am','stopservice','--user','0','-n','dev.magina.gateway/.GatewayService')
                if ($rStop.ExitCode -ne 0 -and $rStop.Combined -notmatch '(?i)Service stopped') { Write-Warning '所属应用身份停止本轮 GatewayService 失败。' }
            }
            elseif ($svc -ne 'absent') { Write-Warning '无法核实本轮 GatewayService 的停止状态。' }
        }
        $State.StartedService = $false
    }
    if ($State.PortForwarded -eq $true) {
        [void](Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $ser -Arguments @('forward','--remove',"tcp:$($State.Port)"))
        $State.PortForwarded = $false
    }
    $skipProp = $State.PSObject.Properties['SkipAccessibilityBaselineRestore']
    $origProp = $State.PSObject.Properties['OriginalAccessibilityServices']
    if (-not ($null -ne $skipProp -and [bool]$skipProp.Value) -and $null -ne $origProp -and $null -ne $origProp.Value) {
        $enProp = $State.PSObject.Properties['OriginalAccessibilityEnabled']
        $sProp = $State.PSObject.Properties['AccessibilityRestoreSettleMs']
        $aProp = $State.PSObject.Properties['AccessibilityRestoreMaxAttempts']
        $settle = if ($A11yRestoreSettleMs -ge 0) { $A11yRestoreSettleMs } elseif ($null -ne $sProp -and $null -ne $sProp.Value) { [int]$sProp.Value } else { 500 }
        $maxAtt = if ($A11yRestoreMaxAttempts -ge 1) { $A11yRestoreMaxAttempts } elseif ($null -ne $aProp -and $null -ne $aProp.Value) { [int]$aProp.Value } else { 3 }
        try {
            $r = Restore-AccessibilityServicesBaseline -AdbCommand $AdbCommand -Serial $ser -TargetServicesRaw $origProp.Value -TargetEnabled $(if ($null -ne $enProp) { $enProp.Value } else { $null }) -SettleDelayMs $settle -MaxAttempts $maxAtt
            if (-not $r.Verified) { Write-Warning "收尾未能还原 enabled_accessibility_services 基线（$($r.Reason)）。" }
        }
        catch { Write-Warning "收尾还原 enabled_accessibility_services 基线异常：$($_.Exception.Message)" }
        $State.OriginalAccessibilityServices = $null
        if ($null -ne $skipProp) { $State.SkipAccessibilityBaselineRestore = $true }
    }
}

function Ensure-GatewayPreflightReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$AdbCommand = 'adb',
        [AllowEmptyString()][string]$Serial = '',
        [switch]$HasExplicitSerial,
        [ValidateRange(0, 65535)][int]$Port = (Get-GatewayPreflightPort),
        [ValidateRange(0, 65535)][int]$RemotePort = 0,
        [int]$HealthTimeoutSec = 5,
        [int]$A11yRebindTimeoutSec = 8,
        [switch]$SkipAccessibilityRebind,
        [int]$A11yRestoreSettleMs = 500,
        [int]$A11yRestoreMaxAttempts = 3
    )
    if ($PSBoundParameters.ContainsKey('Serial') -and -not $PSBoundParameters.ContainsKey('HasExplicitSerial')) { $HasExplicitSerial = $true }
    if ($HasExplicitSerial -or -not [string]::IsNullOrEmpty($Serial)) { $Serial = Assert-GatewayValidSerial -Serial $Serial }
    $effPort = if ($Port -eq 0) { [int](Get-GatewayPreflightPort) } else { $Port }
    if ($effPort -lt 1024 -or $effPort -gt 65535) { throw "本地转发端口（-Port）必须在 1024..65535 范围内（实际：$effPort）。" }
    $effRemote = if ($RemotePort -eq 0) { [int](Get-GatewayDevicePort) } else { $RemotePort }
    if ($effRemote -lt 1024 -or $effRemote -gt 65535) { throw "设备侧网关端口（-RemotePort）必须在 1024..65535 范围内（实际：$effRemote）。" }
    Assert-GatewayLocalAdbServer

    $state = [pscustomobject]@{
        Problem = $null; StartedService = $false; PortForwarded = $false
        Port = $effPort; RemotePort = $effRemote; Serial = ''; TransportType = 'default'
        HardwareSerial = ''; DeviceModel = ''; LogicalDeviceId = ''
        OriginalAccessibilityServices = $null; OriginalAccessibilityEnabled = $null
        SkipAccessibilityBaselineRestore = [bool]$SkipAccessibilityRebind
        AccessibilityRestoreSettleMs = $A11yRestoreSettleMs; AccessibilityRestoreMaxAttempts = $A11yRestoreMaxAttempts
    }
    $fail = { param($msg, [bool]$cleanup = $true) $state.Problem = $msg; if ($cleanup) { Stop-GatewayPreflightOwnedResources -State $state -AdbCommand $AdbCommand }; return $state }
    $applyId = {
        param($model)
        $id = Get-GatewayLogicalDeviceIdentity -AdbCommand $AdbCommand -Serial $resolvedSerial -DeviceModel $model
        $state.TransportType = $id.TransportType; $state.HardwareSerial = $id.HardwareSerial
        $state.DeviceModel = $id.DeviceModel; $state.LogicalDeviceId = $id.LogicalDeviceId
    }

    $target = Resolve-GatewayAdbDeviceTarget -AdbCommand $AdbCommand -Serial $Serial -HasExplicitSerial:$HasExplicitSerial
    if (-not $target.Ok) { return & $fail $target.Message $false }
    $resolvedSerial = $target.Serial
    $state.Serial = $resolvedSerial; $state.TransportType = Get-GatewayTransportType -Serial $resolvedSerial

    if ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -Arguments @('shell','input','keyevent','KEYCODE_WAKEUP')).ExitCode -ne 0) {
        return & $fail '设备唤醒失败（adb shell input keyevent）。' $false
    }
    if (-not $SkipAccessibilityRebind) {
        try {
            $rSvc = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -SettingsArgs @('get','secure','enabled_accessibility_services')
            if ($rSvc.ExitCode -eq 0 -and $rSvc.Stdout -notmatch '[\r\n]') {
                $state.OriginalAccessibilityServices = $rSvc.Stdout
                $rEn = Invoke-GatewaySettingsCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -SettingsArgs @('get','secure','accessibility_enabled')
                if ($rEn.ExitCode -eq 0 -and $rEn.Stdout -in @('0','1')) { $state.OriginalAccessibilityEnabled = $rEn.Stdout }
            }
        } catch {}
    }

    $svcState = Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolvedSerial
    if ($svcState -eq 'unknown') { return & $fail '无法确认 GatewayService 正在前台运行或尚未启动，已停止预检。' $false }
    if ($svcState -eq 'absent') {
        $startExit = (Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -Arguments @('shell','am','start-foreground-service','-n','dev.magina.gateway/.GatewayService')).ExitCode
        if ($startExit -ne 0) {
            $startExit = (Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -Arguments @('shell','run-as','dev.magina.gateway','am','start-foreground-service','--user','0','-n','dev.magina.gateway/.GatewayService')).ExitCode
        }
        if ($startExit -ne 0) { return & $fail 'gateway 前台服务未运行且自动拉起失败。若设备处于冷态无进程，请先显式运行 scripts/bootstrap-gateway.ps1。' $false }
        $state.StartedService = $true
        $deadline = [DateTime]::UtcNow.AddSeconds(3); $running = $false
        while ($true) {
            if ((Get-GatewayForegroundServiceState -AdbCommand $AdbCommand -Serial $resolvedSerial) -eq 'foreground') { $running = $true; break }
            if ([DateTime]::UtcNow -ge $deadline) { break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $running) { return & $fail 'gateway 前台服务启动后未进入前台运行状态。' }
    }

    $localEp = "tcp:$effPort"; $remoteEp = "tcp:$effRemote"
    if ((Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -Arguments @('forward','--no-rebind',$localEp,$remoteEp)).ExitCode -eq 0) {
        $state.PortForwarded = $true
    }
    else {
        $listRes = Invoke-GatewayAdbCommand -AdbCommand $AdbCommand -Serial $resolvedSerial -Arguments @('forward','--list')
        $listed = @($listRes.StdoutLines | ForEach-Object { $_.Trim() -replace '\s+', ' ' } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($listRes.ExitCode -ne 0 -or -not [Linq.Enumerable]::Contains([string[]]$listed, "$resolvedSerial $localEp $remoteEp", [StringComparer]::Ordinal)) {
            return & $fail "gateway 端口转发失败，未确认 $localEp -> $remoteEp 属于当前设备的同一映射。"
        }
    }

    $cfgProb = Get-GatewayConfigProblem -ConfigPath $ConfigPath
    if ($cfgProb -and ($cfgProb -like '*不存在*' -or $cfgProb -like '*占位符*')) {
        $devTok = Read-GatewayDeviceTokenViaRunAs -AdbCommand $AdbCommand -Serial $resolvedSerial
        try { if ($devTok) { [void](Set-GatewayConfigTokenFile -ConfigPath $ConfigPath -Token $devTok) } } finally { $devTok = $null }
        $cfgProb = Get-GatewayConfigProblem -ConfigPath $ConfigPath
    }
    if ($cfgProb) { return & $fail $cfgProb }
    if (-not (Wait-GatewayHealthEndpoint -Port $effPort -TimeoutSec $HealthTimeoutSec)) {
        return & $fail "gateway 本地 /health 探测超时（127.0.0.1:$effPort）。"
    }

    $token = Get-GatewayConfigToken -ConfigPath $ConfigPath
    try {
        $probe = Invoke-GatewayDeviceInfoCall -Port $effPort -Token $token
        if ($probe.Unauthorized) {
            $devTok = Read-GatewayDeviceTokenViaRunAs -AdbCommand $AdbCommand -Serial $resolvedSerial
            try {
                if ($devTok -and $devTok -cne $token -and (Set-GatewayConfigTokenFile -ConfigPath $ConfigPath -Token $devTok)) {
                    $token = $devTok; $probe = Invoke-GatewayDeviceInfoCall -Port $effPort -Token $token
                }
            } finally { $devTok = $null }
        }
        if (-not $probe.Ok) { return & $fail $probe.Problem }
        $devModel = Get-ObjectPropString -Object $probe -Name 'Model'
        if ('a11y' -in $probe.Caps) { & $applyId $devModel; return $state }
        if ($SkipAccessibilityRebind) { return & $fail 'gateway_a11y_not_ready：准备任务未获准修改无障碍设置。' }
        $rebindErr = Invoke-GatewayBoundedAccessibilityRebind -AdbCommand $AdbCommand -Serial $resolvedSerial
        if ($rebindErr) { return & $fail $rebindErr }
        $rebindDeadline = [DateTime]::UtcNow.AddSeconds($A11yRebindTimeoutSec)
        while ($true) {
            Start-Sleep -Milliseconds 400
            $recheck = Invoke-GatewayDeviceInfoCall -Port $effPort -Token $token
            if ($recheck.Ok -and 'a11y' -in $recheck.Caps) {
                $m = Get-ObjectPropString -Object $recheck -Name 'Model'
                & $applyId $(if (-not [string]::IsNullOrWhiteSpace($m)) { $m } else { $devModel })
                return $state
            }
            if ([DateTime]::UtcNow -ge $rebindDeadline) { break }
        }
        return & $fail 'gateway_a11y_not_ready：单次无障碍重绑后 a11y 仍未就绪，请人工在系统无障碍设置中重开网关服务。'
    }
    finally { $token = $null }
}
